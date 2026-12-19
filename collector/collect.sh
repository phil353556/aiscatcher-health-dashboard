#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 phil353556
# This program is free software; see the LICENSE file (GNU GPL v3 or later). It comes WITHOUT ANY WARRANTY.
#
# =============================================================================
# collect.sh : AIS-catcher health collector (run every minute from cron)
#
# What it does, in two steps:
#   1. MEASURE (on every run): queries /api/v1/health, derives the station state
#      (ok / degraded / down / unknown) and appends ONE JSON line to
#      $DATA_DIR/YYYY-MM-DD.jsonl  (day in UTC).
#   1b. ALERTS (only if NTFY_URL and NTFY_TOPIC are set in collect.conf): sends an
#      ntfy notification when the station state CHANGES and stays the same for
#      ALERT_CONFIRM consecutive measures (default 3 = 3 minutes), so that a
#      one-off curl failure is ignored. A message is also sent on recovery.
#      The confirmed state is kept in collector/alert.state (outside the web root).
#      Test your settings with:  ./collect.sh --test-ntfy
#   2. MAINTENANCE (once an hour, at minute :05):
#        - aggregates each finished day into hourly points in
#          $DATA_DIR/hourly/YYYY-MM-DD.jsonl  (kept forever by default, ~5 KB/day)
#        - deletes per-minute files older than RAW_KEEP_DAYS days, but only if
#          their hourly aggregate exists.
#
# Format of a per-minute line (JSON array, fixed indexes, read by api.php):
#   [0] epoch ts   [1] state   [2] msgs/min   [3] channel A   [4] channel B
#   [5] age of last message (s)   [6] frequency offset ppm   [7] checks {name: status}
#   [8] receivers {id: [label, carries, status, input, msgs/min, age]}
#   [9] issues     [[level, type, station, code, since, value, unit, method], ...]
# API unreachable or key rejected  ->  line  [ts,"down"]
#
# Requirements: bash, curl, jq (>= 1.5). No database, no daemon.
# =============================================================================
export PATH=/usr/local/bin:/usr/bin:/bin
DIR="$(cd "$(dirname "$0")" && pwd)"
. "$DIR/collect.conf"          # defines KEY and DATA_DIR (+ options, see collect.conf.example)
URL="${URL:-http://127.0.0.1:8119/api/v1/health}"
RAW_KEEP_DAYS="${RAW_KEEP_DAYS:-30}"
HOURLY_KEEP_DAYS="${HOURLY_KEEP_DAYS:-0}"   # 0 = never delete the hourly history
HOURLY_DIR="$DATA_DIR/hourly"
mkdir -p "$DATA_DIR" "$HOURLY_DIR"

# --- Notification language: NTFY_LANG=en|fr in collect.conf (default: en) ----------
# To add a language: copy the "*)" block (English), translate it and put it before "*)".
NTFY_LANG="${NTFY_LANG:-en}"
case "$NTFY_LANG" in
  fr) CL=" :"; T_DOWN="Station AIS : hors service"; T_DEG="Station AIS : dégradée"
      T_OK="Station AIS : rétablie"; T_UNK="Station AIS : état inconnu"
      S_ok="OK"; S_degraded="dégradé"; S_down="hors service"; S_unknown="inconnu"
      T_STATE="État"; T_WAS="était"; T_FOR="depuis"; T_API="API /health injoignable ou clé refusée."
      T_INC="Incidents"; T_SINCE="depuis"; T_VALUE="valeur"; T_MPM="Messages par minute"
      U_D="j"; U_H="h"; U_MIN="min"
      T_TEST_T="Test du collecteur AIS"; T_TEST_M="Les notifications ntfy fonctionnent."
      T_SENT="Notification envoyée (ou ntfy non configuré : vérifier NTFY_URL et NTFY_TOPIC)."
      T_FAIL="Échec de l'envoi : vérifier NTFY_URL, NTFY_TOPIC et le jeton." ;;
  *)  CL=":"; T_DOWN="AIS station: down"; T_DEG="AIS station: degraded"
      T_OK="AIS station: recovered"; T_UNK="AIS station: unknown state"
      S_ok="OK"; S_degraded="degraded"; S_down="down"; S_unknown="unknown"
      T_STATE="State"; T_WAS="was"; T_FOR="for"; T_API="/health API unreachable or key rejected."
      T_INC="Issues"; T_SINCE="since"; T_VALUE="value"; T_MPM="Messages per minute"
      U_D="d"; U_H="h"; U_MIN="min"
      T_TEST_T="AIS collector test"; T_TEST_M="ntfy notifications are working."
      T_SENT="Notification sent (or ntfy not configured: check NTFY_URL and NTFY_TOPIC)."
      T_FAIL="Sending failed: check NTFY_URL, NTFY_TOPIC and the token." ;;
esac

# --- ntfy notification ($1 title, $2 message, $3 priority 1-5, $4 comma-separated tags) ---
# Published as JSON (POST to the server root): accents and line breaks are handled properly.
# Optional authentication: NTFY_TOKEN ("tk_..." token) or NTFY_USER + NTFY_PASS.
# Return code 0 = sent (or ntfy not configured), anything else = failed (will be retried).
notify() {
  [ -n "${NTFY_URL:-}" ] && [ -n "${NTFY_TOPIC:-}" ] || return 0
  local auth=()
  [ -n "${NTFY_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
  [ -n "${NTFY_USER:-}" ] && auth=(-u "$NTFY_USER:${NTFY_PASS:-}")
  jq -nc --arg topic "$NTFY_TOPIC" --arg title "$1" --arg msg "$2" --argjson prio "$3" \
        --arg tags "$4" --arg click "${DASHBOARD_URL:-}" \
    '{topic:$topic, title:$title, message:$msg, priority:$prio, tags:($tags|split(","))}
     + (if $click != "" then {click:$click} else {} end)' \
  | curl -sf -m 10 "${auth[@]}" -H "Content-Type: application/json" -d @- "$NTFY_URL" >/dev/null 2>&1
}
hdur() {   # seconds -> "2 d 3 h" / "5 h 10 min" / "12 min" (units depend on the language)
  local s=$1
  if   [ "$s" -ge 86400 ]; then echo "$((s/86400)) $U_D $((s%86400/3600)) $U_H"
  elif [ "$s" -ge 3600 ];  then echo "$((s/3600)) $U_H $((s%3600/60)) $U_MIN"
  else echo "$((s/60)) $U_MIN"; fi
}
if [ "${1:-}" = "--test-ntfy" ]; then
  if notify "$T_TEST_T" "$T_TEST_M" 3 "white_check_mark"; then
    echo "$T_SENT"; exit 0
  else echo "$T_FAIL" >&2; exit 1; fi
fi

# --- Hourly aggregation of a per-minute file ($1) -> one JSON line per hour ---
# Fields: t (start of hour), n (measures), nd (measures with data), ok/un/dg/dn
# (number of ok / unknown / degraded / down measures), msgs,a,b,ppm (averages), age (max),
# rx {id: average msgs/min}, rxm {id: [label, carries]}, iss (issues seen during the hour:
# last reading of each one, with the timestamp of that reading appended at index [8]).
rollup() {
  jq -c -s '
    map(select(type == "array" and (.[0] | type) == "number"))
    | group_by(.[0] / 3600 | floor)[]
    | . as $rows
    | [ $rows[] | select(.[1] != "down" and .[2] != null) ] as $d
    | def avg(f): [ $d[] | f | select(. != null) ]
                  | if length > 0 then (add / length * 10 | round / 10) else null end;
    { t: (($rows[0][0] / 3600 | floor) * 3600),
      n: ($rows | length),
      nd: ($d | length),
      ok: ([ $rows[] | select(.[1] == "ok") ] | length),
      un: ([ $rows[] | select(.[1] == "unknown") ] | length),
      dn: ([ $rows[] | select(.[1] == "down") ] | length),
      dg: ([ $rows[] | select(.[1] != "ok" and .[1] != "unknown" and .[1] != "down") ] | length),
      msgs: avg(.[2]), a: avg(.[3]), b: avg(.[4]), ppm: avg(.[6]),
      age: ([ $d[] | .[5] | select(. != null) ] | max),
      rx: ( [ $d[] | (.[8] // {}) | to_entries[] | select(.value[4] != null) ]
            | group_by(.key)
            | map({ key: .[0].key, value: (([ .[].value[4] ] | add) / length * 10 | round / 10) })
            | from_entries ),
      rxm: ( ($d | last | (.[8] // {})) | map_values([ .[0], .[1] ]) ),
      iss: ( [ $rows[] | .[0] as $t | (.[9] // [])[] | . + [$t] ]
             | group_by(.[1:5]) | map(.[-1]) ) }' "$1"
}

# --- Step 1: measure -----------------------------------------------------------
now=$(date +%s)
# Station state derived from /health:
#   down     if the AIS status is "down" or a "down" level issue is open
#   degraded if the AIS status is neither ok nor unknown, or a "degraded" issue is open
#   unknown  if the AIS status is "unknown" with no issue; ok otherwise
line=$(curl -sf -m 8 -H "Authorization: Bearer $KEY" "$URL" 2>/dev/null | jq -c --argjson t "$now" '
  [.stations[]][0].ais as $a | select($a != null)
  | ($a.status // "unknown") as $as
  | [ (.issues // [])[] | [.level, .type, .station, .code, .since, .value, .unit, .method] ] as $is
  | ( if ($as == "down") or any($is[]; .[0] == "down") then "down"
      elif ($as != "ok" and $as != "unknown") or any($is[]; .[0] == "degraded") then "degraded"
      elif $as == "unknown" then "unknown"
      else "ok" end ) as $s
  | [ $t, $s, $a.msgs_1m, $a.ch_a_1m, $a.ch_b_1m, $a.last_msg_age_s, $a.rf.freq_offset_ppm, $a.checks,
      ($a.receivers // {} | map_values([.label, .carries, .status, .input, .msgs_1m, .last_msg_age_s])),
      $is ]' 2>/dev/null)
[ -n "$line" ] || line="[$now,\"down\"]"          # API unreachable / key rejected / invalid JSON
echo "$line" >> "$DATA_DIR/$(date -u +%F).jsonl"

# --- Step 1b: ntfy alert on state change ---------------------------------------
# alert.state: "<confirmed state> <pending state> <pending count> <since (epoch)> <pending start (epoch)>"
ALERT_CONFIRM="${ALERT_CONFIRM:-3}"
STATE_FILE="$DIR/alert.state"
new=$(jq -r '.[1] // "down"' <<<"$line")
conf=""; pend="-"; cnt=0; since=$now; pend_ts=$now
[ -f "$STATE_FILE" ] && read -r conf pend cnt since pend_ts < "$STATE_FILE"
if [ -z "$conf" ]; then                       # first run: remember the state, no alert
  conf=$new; pend="-"; cnt=0; since=$now
elif [ "$new" = "$conf" ]; then               # unchanged state: cancel any pending change
  pend="-"; cnt=0
else                                          # different state: count consecutive measures
  if [ "$new" = "$pend" ]; then cnt=$((cnt+1)); else pend=$new; cnt=1; pend_ts=$now; fi
  if [ "$cnt" -ge "$ALERT_CONFIRM" ]; then
    case "$new" in
      down)     title="$T_DOWN"; prio=4; tags="rotating_light" ;;
      degraded) title="$T_DEG"; prio=3; tags="warning" ;;
      ok)       title="$T_OK"; prio=3; tags="white_check_mark" ;;
      *)        title="$T_UNK"; prio=2; tags="grey_question" ;;
    esac
    sl() { case "$1" in ok) echo "$S_ok";; degraded) echo "$S_degraded";; down) echo "$S_down";; *) echo "$S_unknown";; esac; }
    msg="$T_STATE$CL $(sl "$new") ($T_WAS $(sl "$conf") $T_FOR $(hdur $((pend_ts - since))))."
    if [ "$new" = "down" ] && [ "$(jq 'length' <<<"$line")" -le 2 ]; then
      msg="$msg"$'\n'"$T_API"                 # a bare [ts,"down"] line means the API did not answer
    fi
    iss=$(jq -r --arg since "$T_SINCE" --arg val "$T_VALUE" '(.[9] // []) | map("- \(.[3]) (\(.[1])) \($since) \(.[4])"
                 + (if .[5] != null then ", \($val) \(.[5]) \(.[6] // "")" else "" end)) | join("\n")' <<<"$line" 2>/dev/null)
    [ -n "$iss" ] && msg="$msg"$'\n'"$T_INC$CL"$'\n'"$iss"
    msgs=$(jq -r '.[2] // empty' <<<"$line" 2>/dev/null)
    [ -n "$msgs" ] && msg="$msg"$'\n'"$T_MPM$CL $msgs"
    if notify "$title" "$msg" "$prio" "$tags"; then   # if sending fails, retry at the next measure
      conf=$new; since=$pend_ts; pend="-"; cnt=0
    fi
  fi
fi
echo "$conf $pend $cnt $since $pend_ts" > "$STATE_FILE"

# --- Step 2: hourly maintenance ------------------------------------------------
if [ "$(date +%M)" = "05" ]; then
  today=$(date -u +%F)
  for raw in "$DATA_DIR"/*.jsonl; do
    [ -e "$raw" ] || continue
    day=$(basename "$raw" .jsonl)
    out="$HOURLY_DIR/$day.jsonl"
    # finished days without an aggregate: create it (automatic catch-up if cron missed an hour)
    if [ "$day" != "$today" ] && [ ! -s "$out" ]; then
      rollup "$raw" > "$out.tmp" && mv "$out.tmp" "$out"
    fi
    # purge the per-minute detail, only if the aggregate exists
    if [ -s "$out" ] && [ -n "$(find "$raw" -mtime +"$RAW_KEEP_DAYS" 2>/dev/null)" ]; then
      rm -f "$raw"
    fi
  done
  if [ "$HOURLY_KEEP_DAYS" -gt 0 ]; then
    find "$HOURLY_DIR" -name '*.jsonl' -mtime +"$HOURLY_KEEP_DAYS" -delete
  fi
fi
exit 0
