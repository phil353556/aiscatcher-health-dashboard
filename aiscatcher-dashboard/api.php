<?php
/**
 * SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 Phil353556
 * This program is free software; see the LICENSE file (GNU GPL v3 or later). It comes WITHOUT ANY WARRANTY.
 *
 * api.php: JSON API of the dashboard (read-only).
 * Call: api.php?days=N   (N = 1..3650, default 7)
 *
 * Reads the files written by collector/collect.sh:
 *   data/YYYY-MM-DD.jsonl         one line per minute   (detail, kept RAW_KEEP_DAYS days)
 *   data/hourly/YYYY-MM-DD.jsonl  one line per hour     (permanent aggregate)
 * Source used: per-minute detail for periods of 14 days or less, hourly aggregate beyond that;
 * if the preferred file is missing for a day (current day, purged detail), the other one is used.
 * The result is reduced to about 360 points per curve ("buckets" of $step seconds).
 */
header('Content-Type: application/json');
header('Cache-Control: no-store');

$dir  = __DIR__ . '/data';
$days = max(1, min(3650, (int)($_GET['days'] ?? 7)));
$now  = time();
$from = $now - $days * 86400;
$step = max(60, (int)ceil($days * 86400 / 360));
$useHourly = $days > 14;
// Severity of a state (the worst state of a bucket is the one shown in the availability bar)
$rank = ['ok' => 0, 'unknown' => 1, 'down' => 3];   // any other state (degraded...) = 2

/** Reads a .jsonl file and yields each decoded line (invalid lines are skipped). */
function rows(string $f) {
    $fh = @fopen($f, 'r');
    if (!$fh) return;
    while (($l = fgets($fh)) !== false) {
        $r = json_decode($l, true);
        if (is_array($r)) yield $r;
    }
    fclose($fh);
}

/** Adds values to bucket $k: weighted sums for the averages, max for the age. */
function put(array &$B, int $k, int $st, array $vals, int $w, array $rx, $age): void {
    $b = &$B[$k];
    $b ??= ['st' => 0, 's' => [], 'w' => [], 'rx' => [], 'age' => null];
    $b['st'] = max($b['st'], $st);
    foreach ($vals as $m => $x) if ($x !== null) {
        $b['s'][$m] = ($b['s'][$m] ?? 0) + $x * $w;
        $b['w'][$m] = ($b['w'][$m] ?? 0) + $w;
    }
    foreach ($rx as $id => $x) if ($x !== null) {
        $b['rx'][$id][0] = ($b['rx'][$id][0] ?? 0) + $x * $w;
        $b['rx'][$id][1] = ($b['rx'][$id][1] ?? 0) + $w;
    }
    if ($age !== null) $b['age'] = max($b['age'] ?? 0, $age);
}

$B = []; $meta = []; $inc = [];
$cnt = ['n' => 0, 'ok' => 0, 'unknown' => 0, 'degraded' => 0, 'down' => 0];
// Issue: key = type|station|code|since; the most recent reading is kept
$addInc = function (array $i) use (&$inc) {
    $key = implode('|', array_slice($i, 1, 5 - 1));
    if (!isset($inc[$key]) || $i[8] >= $inc[$key][8]) $inc[$key] = $i;
};

// Walk through the days of the period (UTC dates, like the file names)
for ($d = strtotime(gmdate('Y-m-d', $from) . ' UTC'); $d <= $now; $d += 86400) {
    $day = gmdate('Y-m-d', $d);
    $raw = "$dir/$day.jsonl"; $hr = "$dir/hourly/$day.jsonl";
    $file = null;
    foreach ($useHourly ? [$hr, $raw] : [$raw, $hr] as $c) if (is_file($c)) { $file = $c; break; }
    if (!$file) continue;
    $isHourly = ($file === $hr);

    foreach (rows($file) as $r) {
        if ($isHourly) {                                   // hourly line (object)
            if (!isset($r['t']) || $r['t'] + 3600 <= $from) continue;
            $cnt['n'] += $r['n']; $cnt['ok'] += $r['ok']; $cnt['unknown'] += $r['un'];
            $cnt['degraded'] += $r['dg']; $cnt['down'] += $r['dn'];
            $st = $r['dn'] > 0 ? 3 : ($r['dg'] > 0 ? 2 : ($r['un'] > 0 ? 1 : 0));
            put($B, intdiv($r['t'], $step) * $step, $st,
                ['msgs' => $r['msgs'], 'a' => $r['a'], 'b' => $r['b'], 'ppm' => $r['ppm']],
                max(1, (int)$r['nd']), $r['rx'] ?? [], $r['age']);
            if (!empty($r['rxm'])) $meta = $r['rxm'];
            foreach ($r['iss'] ?? [] as $i) $addInc($i);
        } else {                                           // per-minute line (array)
            if (($r[0] ?? 0) < $from) continue;
            $s = $r[1] ?? 'down';
            $cnt['n']++;
            $cnt[in_array($s, ['ok', 'unknown', 'down'], true) ? $s : 'degraded']++;
            $rx = [];
            foreach ($r[8] ?? [] as $id => $x) $rx[$id] = $x[4] ?? null;
            put($B, intdiv($r[0], $step) * $step, $rank[$s] ?? 2,
                ['msgs' => $r[2] ?? null, 'a' => $r[3] ?? null, 'b' => $r[4] ?? null, 'ppm' => $r[6] ?? null],
                1, $rx, $r[5] ?? null);
            if (!empty($r[8])) $meta = array_map(fn($x) => [$x[0], $x[1]], $r[8]);
            foreach ($r[9] ?? [] as $i) { $i[8] = $r[0]; $addInc($i); }
        }
    }
}

// Curve points
ksort($B);
$pts = [];
foreach ($B as $k => $b) {
    $avg = fn($m) => isset($b['w'][$m]) ? round($b['s'][$m] / $b['w'][$m], 1) : null;
    $pts[] = ['t' => $k, 'st' => $b['st'], 'msgs' => $avg('msgs'), 'a' => $avg('a'), 'b' => $avg('b'),
              'ppm' => $avg('ppm'), 'age' => $b['age'],
              'rx' => array_map(fn($x) => round($x[0] / $x[1], 1), $b['rx'])];
}

// Latest known measurement (independent of the requested period)
$last = null;
$files = glob("$dir/*.jsonl");
if ($files) { rsort($files); foreach (rows($files[0]) as $r) $last = $r; }
$latest = null; $lastTs = 0;
if ($last) {
    $lastTs = $last[0];
    $rx = [];
    foreach ($last[8] ?? [] as $id => $x) $rx[$id] = ['label' => $x[0], 'carries' => $x[1], 'status' => $x[2],
        'input' => $x[3], 'msgs_1m' => $x[4], 'last_msg_age_s' => $x[5]];
    $latest = ['ts' => $last[0], 'status' => $last[1] ?? 'down', 'msgs' => $last[2] ?? null, 'a' => $last[3] ?? null,
        'b' => $last[4] ?? null, 'age' => $last[5] ?? null, 'ppm' => $last[6] ?? null,
        'checks' => $last[7] ?? new stdClass, 'rx' => $rx ?: new stdClass, 'issues' => count($last[9] ?? [])];
}

// Issues of the period, newest first ("ongoing" = still present at the latest measurement)
usort($inc, fn($x, $y) => strcmp($y[4], $x[4]));
$incidents = array_map(fn($i) => ['level' => $i[0], 'type' => $i[1], 'station' => $i[2], 'code' => $i[3],
    'since' => $i[4], 'value' => $i[5], 'unit' => $i[6], 'method' => $i[7], 'last' => $i[8],
    'ongoing' => $i[8] >= $lastTs - 150], array_slice($inc, 0, 200));

echo json_encode(['now' => $now, 'from' => $from, 'to' => $now, 'step' => $step, 'counts' => $cnt,
    'pts' => $pts, 'latest' => $latest, 'rxmeta' => $meta ?: new stdClass, 'incidents' => $incidents]);
