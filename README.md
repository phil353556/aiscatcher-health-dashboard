# AIS-catcher station health dashboard

🇬🇧 English · [🇫🇷 Français](README.fr.md)

A lightweight web page that shows the **health of an [AIS-catcher](https://github.com/jvde-github/AIS-catcher) station** (AIS and ADS-B receivers)
and its **history** from 1 day up to several years, with optional **ntfy alerts** when the station state changes.

It reads the station's `/api/v1/health` endpoint, so it answers *"is my station healthy, and since when is it not?"*
It complements statistics tools such as [AISSeaStats](https://github.com/Crchlnn/AISSeaStats), which answer *"what did I receive?"*

## Features

- **Station state**: `ok`, `degraded`, `down` (plus `unknown`), derived from the AIS status and the open `issues[]` (e.g. `rate_low`).
- **Availability bar** with the percentage of each state over the chosen period (1 to 3650 days, configurable).
- **Current state**: messages per minute (channels A/B), last-message age, frequency offset (ppm), health checks, each receiver (AIS and ADS-B).
- **Issues table**: code, start, duration, value, ongoing or ended.
- **Interactive charts**: click a curve in the legend, or a button, to hide it. Choices are remembered in the browser.
- **Languages**: English and French, chosen from a flag drop-down at the top right. Adding a language is a single JSON file.
- **ntfy notifications** on state change and recovery (English or French).
- **Light on resources**: a cron job, `curl` and `jq` on the collecting machine. No database, no daemon, no JavaScript library or CDN.

## How it works

```
AIS-catcher host                collecting machine (cron, every minute)              web server (PHP)
/api/v1/health  ──(Bearer)──►   collector/collect.sh ──► data/YYYY-MM-DD.jsonl    ──►  api.php ──► index.html
                                      │                  data/hourly/YYYY-MM-DD.jsonl
                                      └──► ntfy (on state change)
```

- One line per minute is stored (about 360 KB per day, kept 30 days by default).
- Each finished day is aggregated into hourly points (about 5 KB per day, kept forever by default). Periods longer than 14 days use them.
- If the API does not answer or rejects the key, a `down` line is stored, so an unreachable station shows as down.

## Prerequisites

| Component | Requirement |
|---|---|
| AIS-catcher | A version exposing `GET /api/v1/health` (with `stations[].ais`, `issues[]`), and its API key (Bearer token) |
| Collecting machine | Linux with `cron`, `bash`, `curl`, `jq` 1.5 or later (`sudo apt install curl jq`) |
| Web server | Apache (or any server) with PHP 8.0 or later. The reference setup is a `php:8.x-apache` Docker container |
| Shared folder | The collector must write into the `data/` folder that the web server reads (same machine, or a shared mount) |
| Browser | Any recent browser (JavaScript enabled) |
| ntfy (optional) | A reachable ntfy server and a topic; a token if it requires authentication |

The collecting machine does not have to be the AIS-catcher host. Collecting from another machine also lets you detect when the AIS-catcher host itself is down.

## Installation

1. **Site**: copy `aiscatcher-dashboard/` into the web root (for example `./web/html/` bind-mounted in the container). It needs no write access from PHP.
2. **Collector**: copy `collector/` **outside** the web root (it holds the API key), for example `~/aiscatcher-collector`:
   ```
   cd ~/aiscatcher-collector
   cp collect.conf.example collect.conf && chmod 600 collect.conf
   nano collect.conf        # KEY, DATA_DIR, URL (and ntfy settings if wanted)
   chmod +x collect.sh
   ./collect.sh && tail -n1 <DATA_DIR>/*.jsonl      # test: one line must appear
   ```
   `DATA_DIR` is the path, as seen from the collecting machine, of `aiscatcher-dashboard/data`.
3. **Schedule** it with `crontab -e`:
   ```
   * * * * * /home/<user>/aiscatcher-collector/collect.sh
   ```
4. **Open** `http://<web-server>/aiscatcher-dashboard/`. Data appears after the first minute.

## Configuration (`collector/collect.conf`)

| Variable | Default | Meaning |
|---|---|---|
| `KEY` | (required) | API key sent as `Authorization: Bearer` |
| `DATA_DIR` | (required) | Folder where measurements are written (the site's `data/`) |
| `URL` | `http://127.0.0.1:8119/api/v1/health` | Health endpoint of AIS-catcher |
| `RAW_KEEP_DAYS` | `30` | Days of per-minute detail to keep |
| `HOURLY_KEEP_DAYS` | `0` | Days of hourly history to keep (`0` = forever) |
| `NTFY_URL`, `NTFY_TOPIC` | empty (alerts off) | ntfy server and topic |
| `NTFY_TOKEN` or `NTFY_USER` + `NTFY_PASS` | empty | ntfy authentication, if required |
| `NTFY_LANG` | `en` | Notification language: `en` or `fr` |
| `DASHBOARD_URL` | empty | Link opened when tapping a notification |
| `ALERT_CONFIRM` | `3` | Consecutive measures (1 per minute) before alerting; ignores one-off failures |

Test the notifications with `./collect.sh --test-ntfy`.

## Station states

| State | Condition (computed by `collect.sh` from `/health`) |
|---|---|
| OK | AIS status `ok` and no open issue |
| Degraded | an open issue of level `degraded` (e.g. `rate_low`), or an abnormal AIS status |
| Down | an issue of level `down`, AIS status `down`, or API unreachable / key rejected |
| Unknown | AIS status `unknown` without issues |
| No data | nothing recorded (cron stopped, or collector not installed yet) |

Each cell of the availability bar shows the **worst** state of its time slot. The percentages above the bar are computed over the measurements received.

## Alerts

A notification is sent when the state changes and stays the same for `ALERT_CONFIRM` consecutive measures, and again on recovery.
It lists the previous state and its duration, the open issues (`code`, `since`, `value`) or "API unreachable", and the message rate.
If ntfy cannot be reached, sending is retried at the next measure. The confirmed state is stored in `collector/alert.state`.
Alerts come from the collecting machine: if it is off or offline, nothing is sent.

## Adding a language

1. Copy `aiscatcher-dashboard/lang/en.json` to `lang/<code>.json` (for example `de.json`) and translate the values.
2. Fill the `_meta` block: `name` (shown in the menu), `locale` (for dates and numbers, e.g. `de-DE`) and `flag` (inline SVG).
3. Add the code to the `LANGS` list at the top of the script in `index.html`.

Missing keys fall back to English. Notification texts live in the `case "$NTFY_LANG"` block of `collect.sh`.

## Troubleshooting

- **"No measurement yet"**: run `collect.sh` by hand; check `crontab -l` and the permissions on `DATA_DIR`.
- **Everything is red (down)**: the API does not answer or rejects the key. Test with `curl -s -H "Authorization: Bearer $KEY" "<URL>" | jq .`
- **"No recent measurement"**: the cron job stopped more than 3 minutes ago.
- **Data files downloadable**: `data/.htaccess` only works if Apache allows `AllowOverride`. The files do not contain the key.
- **Backup**: copying `data/hourly/` is enough to keep the long-term history.

## Layout

```
LICENSE                   GNU GPL v3
aiscatcher-dashboard/     site: index.html, api.php, lang/*.json, data/ (written by the collector)
collector/                collect.sh, collect.conf.example (keep outside the web root)
```

Dates and file names are in UTC; the page displays times in the browser's time zone. Code comments are in English.

## Credits

Developed by Phil353556 with the assistance of [Claude](https://claude.ai) (Anthropic).
The author directed, tested and deployed the project.

## License

Copyright (C) 2026 Phil353556. Released under the [GNU General Public License v3.0 or later](LICENSE) (`GPL-3.0-or-later`),
the same family of licenses as AIS-catcher and AISSeaStats. This program comes with **no warranty**.
