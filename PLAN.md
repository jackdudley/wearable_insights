# Personal Health Data Platform: Build Plan

**Goal:** see how training and daily habits affect sleep, recovery and how your days feel. The goal is honest numbers, not a product.

**Status:** plan v1, 2026-09-27. All SQL and Python in this file were run against Postgres 16 with synthetic data. The ingestion, joins, lags, baselines and stats labels behaved as described.

---

## 0. Overview

### 0.1 Decisions

| Area | Decision |
|---|---|
| Storage | Postgres 16+, four schemas: `raw` (replayable source payloads), `core` (typed, one row per real thing), `analytics` (daily table, stats results), `ops` (tokens, config, job log) |
| WHOOP | Official API v2, OAuth with refresh token, polling |
| Garmin | intervals.icu API downloads the **original FIT files**; the Garmin data export backfills history |
| Journal | Telegram bot using long polling (no public endpoint) |
| Stats | Nightly Python job (pandas + statsmodels) that writes result rows |
| Dashboards | Metabase with a read-only DB user. Streamlit isn't needed because journaling lives in Telegram |
| LLM | Claude API for the weekly narrative and note tagging only |
| Hosting | Docker Compose on one small VPS (~4 GB RAM), reached privately over Tailscale |

### 0.2 Architecture

```
SOURCES                         INGEST (worker container)            POSTGRES
WHOOP API v2 ─────────────────► whoop sync ──────────────────────► raw.whoop_record ──┐
intervals.icu API ────────────► icu sync ───┐                                          │ views
Garmin data export (once) ────► backfill ───┴► raw.fit_file ──► FIT parser ──► core.* ◄┘
You ◄──► Telegram bot (check-in, RPE) ─────────────────────────────────────► core.journal_*, core.session_rpe
                                                                               │
                                                     analytics.daily  ◄────────┘   one row per day, lags explicit
                                                        │          │
                                   stats job (nightly) ─┘          └──► Metabase dashboards
                                        │
                                        ▼
                         analytics.insight_result ──► Metabase "Insights" tab
                                        │
                                        ▼
                weekly digest: forest plot + LLM narrative ──► Telegram
```

### 0.3 Source of truth

| Metric | Owner | Note |
|---|---|---|
| Sleep (duration, stages, efficiency, onset/wake) | WHOOP | Worn 24/7 |
| Recovery %, HRV (RMSSD), RHR, resp. rate, skin temp, SpO2 | WHOOP | Measured during sleep |
| Day strain | WHOOP | Wrist-based even when you wear the strap, so use it for trends only |
| Workout HR, zones, pace, distance, ascent, GPS | Garmin | HRM-Pro Plus when worn; `hr_source` records which |
| Workouts not started on the watch | WHOOP (unmatched workouts) | Fills gaps such as lifts |
| Caffeine, alcohol, sunlight, energy, stress, RPE, notes | Journal | Can't be sensed |
| Garmin sleep, HRV status, Body Battery; WHOOP zone minutes | **Ignored** | Duplicates of the above |

### 0.4 Data map

Every object in the system, and its grain (what one row represents):

| Object | Kind | One row per… | Written by | Read by |
|---|---|---|---|---|
| `raw.whoop_record` | table | WHOOP record (latest version) | A sync | `core.whoop_*` views |
| `raw.fit_file` | table | original FIT file | B sync/backfill | B parser |
| `core.whoop_cycle / _sleep / _recovery / _workout` | views | cycle / sleep / recovery / workout | — | D |
| `core.whoop_day` | view | wake date | — | D |
| `core.activity` | table | Garmin activity | B parser | D, F |
| `core.activity_sample` | table | recorded second of an activity | B parser | TRIMP, zones, later DFA |
| `core.activity_zone` | table | activity × HR zone | B parser | F |
| `core.workout_match` | view | matched Garmin ↔ WHOOP pair | — | `core.session` |
| `core.session` | view | training session (deduplicated) | — | C (RPE prompts), D, F |
| `core.session_rpe` | table | RPE prompt/answer | C bot | `core.session` |
| `core.journal_day` | table | journaled day | C bot | D |
| `core.journal_tag` | table | day × tag | C bot, G tagger | D |
| `core.tag_vocab` | table | allowed tag | you | C, G |
| `analytics.daily` | view | calendar day | — | E, F, G |
| `analytics.flags` | view | day × triggered rule | — | F, G |
| `analytics.question` | table | registered question | you | E |
| `analytics.insight_result` | table | run date × question | E stats job | F, G |
| `analytics.digest` | table | week | G | you |
| `ops.oauth_token` | table | provider | A | A |
| `ops.hr_config` | table | single settings row | you | B, `core.session` |
| `ops.job_run` | table | job execution | worker | H alerts |

### 0.5 Build order

The journal comes first because it is **the only data you can't backfill**. WHOOP and Garmin history can be pulled later; a day you didn't log is gone.

1. **Infra + journal bot** (H, C). Start logging this week.
2. **WHOOP ingestion** (A).
3. **Garmin ingestion** (B).
4. **Day model** (D).
5. **Dashboards** (F).
6. **Stats job** (E). Build it now; expect mostly `insufficient_data` until ~8–12 weeks of journal exist (see E5).
7. **LLM digest** (G).

---

## A) WHOOP: sleep, recovery, strain

### Developer steps

1. Create an app in the WHOOP Developer Dashboard. Request these scopes: `read:recovery read:cycles read:sleep read:workout read:profile read:body_measurement offline`. **`offline` is required to get a refresh token.**
2. **Bootstrap OAuth once, on your laptop.**
   - Authorize URL: `https://api.prod.whoop.com/oauth/oauth2/auth`. Token URL: `https://api.prod.whoop.com/oauth/oauth2/token`. The `state` value must be 8 characters.
   - Register a redirect such as `https://localhost/callback`. After you consent, the browser lands on a dead page. Copy `code` from the address bar and exchange it within a few minutes.
   - Insert the tokens into `ops.oauth_token`. From then on the server owns them.
3. **Refresh safely.** Every refresh returns a *new* refresh token and invalidates the old one, and two concurrent refreshes will break each other.
   - Do the refresh inside a transaction: `SELECT … FROM ops.oauth_token WHERE provider='whoop' FOR UPDATE`.
   - If the token expires within 5 minutes, refresh it, `UPDATE` the row, then `COMMIT`.
   - Only one process ever refreshes.
4. **Client.** Four collection endpoints share the same paging:

   | Kind | Endpoint (`https://api.prod.whoop.com/developer`) | ID | Notes |
   |---|---|---|---|
   | cycle | `GET /v2/cycle` | int64 | Current cycle has no `end`; its strain grows during the day |
   | sleep | `GET /v2/activity/sleep` | UUID | Naps included (`nap: true`) |
   | recovery | `GET /v2/recovery` | none; key = `cycle_id` | Links to the sleep via `sleep_id` |
   | workout | `GET /v2/activity/workout` | UUID | Use `sport_name`, not `sport_id` |

   - Parameters: `start`, `end` (ISO-8601), `limit` (max 25), `nextToken`. Loop until `next_token` is empty.
   - Limits: 100 requests/min and 10,000/day. On `429`, sleep for `X-RateLimit-Reset` seconds.
5. **Backfill.** Page each endpoint from your WHOOP start date. Three years is only ~200 requests.
6. **Incremental sync.**
   - Every 30 min: pull the last 3 days.
   - Nightly: pull the **last 14 days**. WHOOP rescores after the fact, for example `PENDING_SCORE` becoming `SCORED`, or a sleep edit recomputing recovery.
   - Upsert by `(kind, id)` and only overwrite when `updated_at` is newer.
7. **Analyze only clean records.**
   - `score_state = 'SCORED'` only.
   - Drop recoveries with `user_calibrating = true`.
   - Keep naps separate from main sleep.

### Data formats

The raw landing table stores the JSON exactly as received, and typed views sit on top. A schema change is then a `CREATE OR REPLACE VIEW`, with no re-ingestion.

```sql
INSERT INTO raw.whoop_record (kind, id, updated_at, payload) VALUES ($1, $2, $3, $4)
ON CONFLICT (kind, id) DO UPDATE
  SET payload = EXCLUDED.payload, updated_at = EXCLUDED.updated_at, fetched_at = now()
  WHERE raw.whoop_record.updated_at < EXCLUDED.updated_at;   -- stale re-fetches are ignored
```

**Timezone trap.** Postgres reads `AT TIME ZONE '-05:00'` as a POSIX zone with the sign **inverted**. Convert WHOOP's `timezone_offset` to an `interval` and add it instead; `core.tz()` and `core.local_ts()` below do exactly that.

**How the WHOOP pieces link.** A sleep, its recovery and the cycle all share `cycle_id`. Anchor each on the **local date you woke up** (`core.whoop_day`): day D has last night's sleep, this morning's recovery, and D's strain.

<details><summary>WHOOP DDL + views (tested)</summary>

```sql
-- A) WHOOP
CREATE TABLE raw.whoop_record (
  kind text NOT NULL CHECK (kind IN ('cycle','sleep','recovery','workout')),
  id text NOT NULL, updated_at timestamptz NOT NULL, payload jsonb NOT NULL,
  fetched_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (kind, id));

CREATE FUNCTION core.tz(offset_text text) RETURNS interval LANGUAGE sql IMMUTABLE AS
$$ SELECT replace(offset_text, 'Z', '+00:00')::interval $$;
CREATE FUNCTION core.local_ts(ts timestamptz, off interval) RETURNS timestamp LANGUAGE sql IMMUTABLE AS
$$ SELECT (ts AT TIME ZONE 'UTC') + off $$;

CREATE VIEW core.whoop_cycle AS
SELECT (payload->>'id')::bigint AS cycle_id,
       (payload->>'start')::timestamptz AS start_ts,
       (payload->>'end')::timestamptz AS end_ts,
       core.tz(payload->>'timezone_offset') AS tz_offset,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'strain')::numeric AS day_strain,
       (payload->'score'->>'kilojoule')::numeric AS day_kj,
       (payload->>'step_count')::int AS steps
FROM raw.whoop_record WHERE kind = 'cycle';

CREATE VIEW core.whoop_sleep AS
SELECT (r.payload->>'id')::uuid AS sleep_id,
       (r.payload->>'cycle_id')::bigint AS cycle_id,
       (r.payload->>'nap')::boolean AS is_nap,
       r.payload->>'score_state' AS score_state,
       core.local_ts((r.payload->>'start')::timestamptz, core.tz(r.payload->>'timezone_offset')) AS sleep_onset,
       core.local_ts((r.payload->>'end')::timestamptz,   core.tz(r.payload->>'timezone_offset')) AS wake_time,
       (ss->>'total_in_bed_time_milli')::numeric / 60000 AS in_bed_min,
       ((ss->>'total_light_sleep_time_milli')::numeric + (ss->>'total_slow_wave_sleep_time_milli')::numeric
        + (ss->>'total_rem_sleep_time_milli')::numeric) / 60000 AS asleep_min,
       (ss->>'total_slow_wave_sleep_time_milli')::numeric / 60000 AS sws_min,
       (ss->>'total_rem_sleep_time_milli')::numeric / 60000 AS rem_min,
       (ss->>'disturbance_count')::int AS disturbances,
       (sc->>'respiratory_rate')::numeric AS resp_rate,
       (sc->>'sleep_performance_percentage')::numeric AS sleep_perf_pct,
       (sc->>'sleep_efficiency_percentage')::numeric AS sleep_eff_pct,
       ((sn->>'baseline_milli')::numeric + (sn->>'need_from_sleep_debt_milli')::numeric
        + (sn->>'need_from_recent_strain_milli')::numeric + (sn->>'need_from_recent_nap_milli')::numeric) / 60000 AS sleep_need_min
FROM raw.whoop_record r
CROSS JOIN LATERAL (SELECT r.payload->'score' AS sc, r.payload->'score'->'stage_summary' AS ss,
                           r.payload->'score'->'sleep_needed' AS sn) j
WHERE r.kind = 'sleep';

CREATE VIEW core.whoop_recovery AS
SELECT (payload->>'cycle_id')::bigint AS cycle_id,
       (payload->>'sleep_id')::uuid AS sleep_id,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'user_calibrating')::boolean AS calibrating,
       (payload->'score'->>'recovery_score')::numeric AS recovery_pct,
       (payload->'score'->>'resting_heart_rate')::numeric AS rhr,
       (payload->'score'->>'hrv_rmssd_milli')::numeric AS hrv_ms,
       (payload->'score'->>'spo2_percentage')::numeric AS spo2_pct,
       (payload->'score'->>'skin_temp_celsius')::numeric AS skin_temp_c
FROM raw.whoop_record WHERE kind = 'recovery';

CREATE VIEW core.whoop_workout AS
SELECT (payload->>'id')::uuid AS workout_id,
       (payload->>'start')::timestamptz AS start_ts,
       (payload->>'end')::timestamptz AS end_ts,
       core.tz(payload->>'timezone_offset') AS tz_offset,
       payload->>'sport_name' AS sport,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'strain')::numeric AS strain,
       (payload->'score'->>'average_heart_rate')::int AS avg_hr,
       (payload->'score'->>'max_heart_rate')::int AS max_hr
FROM raw.whoop_record WHERE kind = 'workout';

-- one row per wake date: the main sleep that ended that morning + its recovery + that day's cycle
CREATE VIEW core.whoop_day AS
SELECT DISTINCT ON (s.wake_time::date)
       s.wake_time::date AS day, s.sleep_id, s.cycle_id, s.sleep_onset, s.wake_time,
       s.asleep_min, s.in_bed_min, s.sws_min, s.rem_min, s.disturbances, s.resp_rate,
       s.sleep_perf_pct, s.sleep_eff_pct, s.sleep_need_min,
       r.recovery_pct, r.hrv_ms, r.rhr, r.spo2_pct, r.skin_temp_c,
       c.day_strain
FROM core.whoop_sleep s
LEFT JOIN core.whoop_recovery r ON r.sleep_id = s.sleep_id AND r.score_state = 'SCORED' AND NOT r.calibrating
LEFT JOIN core.whoop_cycle c ON c.cycle_id = s.cycle_id AND c.score_state = 'SCORED'
WHERE NOT s.is_nap AND s.score_state = 'SCORED'
ORDER BY s.wake_time::date, (r.sleep_id IS NOT NULL) DESC, s.asleep_min DESC;
```
</details>

### Done when
- On 5 random days, recovery %, HRV, RHR, sleep duration and day strain match the WHOOP app for the same date.
- A day you edit in the app updates in `raw.whoop_record` after the nightly sync.
- Three nights of syncs have run without errors in `ops.job_run`.

---

## B) Garmin: workouts via intervals.icu

### Developer steps

1. **intervals.icu setup.**
   - Connect **Garmin Connect** as the source. Activities that arrive via Strava aren't exposed through the intervals.icu API.
   - Get an API key under Settings → Developer Settings.
   - Auth is HTTP Basic with username `API_KEY` and your key as the password. Athlete id `0` means "me".
2. **Enable HRV logging on the watch** (the data-recording menu; the name varies by model). This makes strap runs carry RR intervals, which are kept in the raw FIT for later DFA-α1 work.
3. **Backfill from the Garmin data export.**
   - The export contains your originally uploaded FIT files (in a nested zip under `DI_CONNECT/DI-Connect-Uploaded-Files`).
   - Load each into `raw.fit_file` with `source='garmin_export'`.
   - Skip files whose `file_id.type` isn't `activity`.
4. **Ongoing sync (every 30 min).**
   - `GET https://intervals.icu/api/v1/athlete/0/activities?oldest=<3 days ago>&newest=<tomorrow>` (the filters use local start date, so `newest=tomorrow` avoids clipping today).
   - For each new activity whose `file_type` is non-empty, `GET /api/v1/activity/{id}/file` to fetch the original file, **gzip-compressed**.
5. **Dedupe on the file's own identity.**
   - `fit_uid = file_id.serial_number + '-' + file_id.time_created`.
   - The same run from the export and from intervals.icu gets the same `fit_uid`, so the second one just sets `icu_activity_id` on the existing row.
6. **Parse with Garmin's official SDK** (`pip install garmin-fit-sdk`).
   - The decoder already applies scale factors (distance in m, training effect 3.5) and converts timestamps to UTC datetimes.
   - It does **not** convert positions (semicircles × 180/2³¹ = degrees).
   - `activity.local_timestamp` comes back as a raw integer; the parser turns it into the timezone offset.
   - Write `core.activity`, `core.activity_sample` and `core.activity_zone`.
   - Parsing is idempotent: delete and re-insert per activity. When you change parser logic, bump `PARSER_VERSION` and re-parse everything from `raw.fit_file`.
7. **HR source flag.**
   - `strap` if a `device_info` message has `antplus_device_type` or `ble_device_type` = `heart_rate`.
   - Otherwise `wrist` if there is HR, else `none`.
   - **Check one strap run and one wrist run by hand before trusting this.**
8. **Training load = Banister TRIMP.**
   - Formula: `Σ Δt(min) × HRr × 0.64·e^(1.92·HRr)`, where `HRr = (HR − HRrest)/(HRmax − HRrest)`. The coefficients 0.64 / 1.92 are Banister's male values; the female values 0.86 / 1.67 go in `ops.hr_config`.
   - Integrate over real time gaps and skip gaps over 10 s (pauses).
   - It's transparent and consistent across your whole history. Garmin's own `training_load_peak` is stored for comparison only.
9. **Match against WHOOP workouts.**
   - Link each Garmin activity to the WHOOP workout that is its mutual best time-overlap, with overlap ≥ 50% of the shorter one (`core.workout_match`).
   - Unmatched WHOOP workouts of 10 min or more become their own sessions (`core.session`, in D), with TRIMP from average HR.
   - Garmin wins for everything measured during the workout.

### Data formats

```
FIT file ──► file_id ────────► fit_uid (primary key everywhere)
         ├─► session[0] ─────► core.activity (one row)
         ├─► activity ───────► tz_offset = local_timestamp − timestamp
         ├─► device_info[] ──► hr_source
         ├─► record[] (1 Hz) ► core.activity_sample (one row per second) ──► trimp, activity_zone
         └─► hrv[] (RR) ─────► stays in raw.fit_file for later
```

Set the watch to record **every second** rather than smart recording. The parser handles both, but 1 Hz makes zones and TRIMP cleaner.

<details><summary>Garmin DDL + matching view (tested)</summary>

```sql
-- B) Garmin
CREATE TABLE raw.fit_file (
  fit_uid text PRIMARY KEY, icu_activity_id text UNIQUE,
  source text NOT NULL CHECK (source IN ('garmin_export','intervals_icu')),
  sha256 text NOT NULL, file_bytes bytea NOT NULL, fetched_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE core.activity (
  activity_id text PRIMARY KEY REFERENCES raw.fit_file(fit_uid) ON DELETE CASCADE,
  sport text NOT NULL, sub_sport text,
  start_ts timestamptz NOT NULL, end_ts timestamptz NOT NULL, tz_offset interval NOT NULL,
  elapsed_s numeric, moving_s numeric, distance_m numeric, ascent_m numeric, descent_m numeric,
  avg_hr smallint, max_hr smallint, aerobic_te numeric, anaerobic_te numeric, garmin_load numeric,
  hr_source text NOT NULL CHECK (hr_source IN ('strap','wrist','none')),
  hr_coverage numeric, trimp numeric,
  start_lat double precision, start_lon double precision,
  parser_version int NOT NULL);

CREATE TABLE core.activity_sample (
  activity_id text REFERENCES core.activity(activity_id) ON DELETE CASCADE,
  ts timestamptz, hr smallint, speed_mps real, altitude_m real, cadence smallint,
  distance_m real, lat double precision, lon double precision,
  PRIMARY KEY (activity_id, ts));

CREATE TABLE core.activity_zone (
  activity_id text REFERENCES core.activity(activity_id) ON DELETE CASCADE,
  zone smallint CHECK (zone BETWEEN 0 AND 5), seconds numeric NOT NULL,
  PRIMARY KEY (activity_id, zone));

CREATE VIEW core.workout_match AS
WITH pairs AS (
  SELECT a.activity_id, w.workout_id,
         extract(epoch FROM least(a.end_ts, w.end_ts) - greatest(a.start_ts, w.start_ts))
         / nullif(extract(epoch FROM least(a.end_ts - a.start_ts, w.end_ts - w.start_ts)), 0) AS overlap
  FROM core.activity a
  JOIN core.whoop_workout w ON w.start_ts < a.end_ts AND a.start_ts < w.end_ts
), ranked AS (
  SELECT *, row_number() OVER (PARTITION BY activity_id ORDER BY overlap DESC) AS ra,
            row_number() OVER (PARTITION BY workout_id  ORDER BY overlap DESC) AS rw
  FROM pairs WHERE overlap >= 0.5)
SELECT activity_id, workout_id, round(overlap, 3) AS overlap FROM ranked WHERE ra = 1 AND rw = 1;
```
</details>

<details><summary>FIT parser (tested on an SDK-encoded strap run; plain and gzipped)</summary>

```python
import gzip, hashlib, math
from datetime import timedelta
from garmin_fit_sdk import Decoder, Stream

SEMI_TO_DEG = 180 / 2**31
FIT_EPOCH_S = 631065600          # seconds between 1970-01-01 and 1989-12-31
PARSER_VERSION = 1

def parse_fit(data: bytes, hr_rest: int, hr_max: int, zone_upper: list[int], a=0.64, b=1.92):
    if data[:2] == b"\x1f\x8b":                                   # intervals.icu /file is gzipped
        data = gzip.decompress(data)
    msgs, errors = Decoder(Stream.from_byte_array(bytearray(data))).read()
    if errors:
        raise ValueError(errors)
    fid = msgs["file_id_mesgs"][0]
    if fid.get("type") != "activity":
        return None                                               # monitoring/settings files: skip
    fit_uid = f"{fid['serial_number']}-{int(fid['time_created'].timestamp())}"
    s = msgs["session_mesgs"][0]                                  # multisport would need a loop
    act = (msgs.get("activity_mesgs") or [{}])[0]
    tz = (timedelta(seconds=act["local_timestamp"] - (act["timestamp"].timestamp() - FIT_EPOCH_S))
          if act.get("local_timestamp") else None)                # None -> fall back to home TZ
    strap = any(d.get("antplus_device_type") == "heart_rate" or d.get("ble_device_type") == "heart_rate"
                for d in msgs.get("device_info_mesgs", []))
    deg = lambda v: v * SEMI_TO_DEG if v is not None else None
    samples = [dict(ts=r["timestamp"], hr=r.get("heart_rate"), speed_mps=r.get("enhanced_speed"),
                    altitude_m=r.get("enhanced_altitude"), cadence=r.get("cadence"), distance_m=r.get("distance"),
                    lat=deg(r.get("position_lat")), lon=deg(r.get("position_long")))
               for r in msgs.get("record_mesgs", []) if "timestamp" in r]

    # TRIMP (Banister) + zone seconds, integrated over real time gaps; gaps > 10 s = paused
    trimp, hr_secs, zones = 0.0, 0.0, [0.0] * 6
    for p, c in zip(samples, samples[1:]):
        dt = (c["ts"] - p["ts"]).total_seconds()
        if p["hr"] is None or not 0 < dt <= 10:
            continue
        hrr = min(max((p["hr"] - hr_rest) / (hr_max - hr_rest), 0.0), 1.0)
        trimp += dt / 60 * hrr * a * math.exp(b * hrr)
        hr_secs += dt
        zones[sum(p["hr"] > u for u in zone_upper)] += dt          # zone_upper = tops of zones 0-4
    has_hr = hr_secs > 0
    activity = dict(
        activity_id=fit_uid, sport=s.get("sport"), sub_sport=s.get("sub_sport"),
        start_ts=s["start_time"], end_ts=s["start_time"] + timedelta(seconds=s["total_elapsed_time"]),
        tz_offset=tz, elapsed_s=s.get("total_elapsed_time"), moving_s=s.get("total_timer_time"),
        distance_m=s.get("total_distance"), ascent_m=s.get("total_ascent"), descent_m=s.get("total_descent"),
        avg_hr=s.get("avg_heart_rate"), max_hr=s.get("max_heart_rate"),
        aerobic_te=s.get("total_training_effect"), anaerobic_te=s.get("total_anaerobic_training_effect"),
        garmin_load=s.get("training_load_peak"),
        hr_source="strap" if strap and has_hr else "wrist" if has_hr else "none",
        hr_coverage=min(hr_secs / s["total_timer_time"], 1.0) if s.get("total_timer_time") else None,
        trimp=trimp if has_hr else None,
        start_lat=deg(s.get("start_position_lat")), start_lon=deg(s.get("start_position_long")),
        parser_version=PARSER_VERSION)
    return dict(fit_uid=fit_uid, sha256=hashlib.sha256(data).hexdigest(), activity=activity,
                samples=samples, zones=zones)
```
</details>

### Done when
- Every activity in a sample month of Garmin Connect exists in `core.activity`, with distance and ascent within 1%.
- Your known strap run shows `hr_source='strap'` and a known wrist run shows `wrist`.
- ≥ 90% of workouts recorded on both devices appear once in `core.session`, not twice.

---

## C) Journal: Telegram bot

### Check-in design (target: under 60 seconds)

The bot sends this at a fixed time each evening (default 21:30). Every button's callback data carries **the date it belongs to**, so answering after midnight still files correctly.

| # | Prompt | Buttons | Stored in `core.journal_day` |
|---|---|---|---|
| 1 | Caffeine today? | `0` `1` `2` `3+` | `caffeine_servings` |
| 1b | (if >0) Last one? | hour grid `≤8` `9` … `18` `19+` | `caffeine_last` (HH:00) |
| 2 | Alcoholic drinks? | `0` … `4` `5+` | `alcohol_drinks` |
| 3 | Daylight outside within ~2 h of waking? | `none` `<10 min` `10–30` `30+` | `am_sunlight` 0–3 |
| 4 | Energy today? | `1`–`5` | `energy` |
| 5 | Stress today? | `1`–`5` | `stress` |
| 6 | Anything notable? (multi-select) | `sick` `travel` `late meal` `bad sleep setup` `Done` | `core.journal_tag` |
| 7 | Note? (optional free text, or `/skip`) | — | `note` |

**RPE prompt, per session.** Every 10 min the bot looks for sessions that ended 20 min–36 h ago and have no prompt yet. It sends one prompt per session, for example: *"Run · 10.2 km · 52 min (ended 19:04): how hard? `1`…`10`"*. The answer goes to `core.session_rpe`, and **session load (sRPE) = RPE × minutes**. That covers lifts where HR-based load is misleading.

### Developer steps

1. Create the bot with @BotFather. Use `python-telegram-bot[job-queue]`: `ConversationHandler` for the check-in flow, `JobQueue` for the schedule.
2. **Allowlist your Telegram user id.** Bots are publicly discoverable; ignore every other sender.
3. **Write progressively.** Upsert `core.journal_day` as each button is tapped, so an abandoned check-in keeps what was answered. Set `completed_at` only at the end.
4. **Missing means unknown.** A skipped question is `NULL`, never `0`. The stats layer depends on this.
5. **Reminders and edits.**
   - If yesterday's entry is incomplete at 09:00, re-send it. Entries stay editable until noon the next day (covers late drinks).
   - Commands: `/checkin` re-opens today; `/edit YYYY-MM-DD` re-opens a past day; `/note <text>` appends a note any time.
6. **Note tagging.** When you send a free-text note, the LLM proposes tags from `core.tag_vocab` (see G). The bot shows them pre-selected, and your existing `Done` tap confirms them.

### Data formats

<details><summary>Journal DDL (tested)</summary>

```sql
-- C) Journal
CREATE TABLE core.tag_vocab (tag text PRIMARY KEY, description text NOT NULL);
INSERT INTO core.tag_vocab VALUES
  ('sick', 'ill or coming down with something'), ('travel', 'travel day or slept away from home'),
  ('late_meal', 'large meal within ~2 h of bed'), ('poor_sleep_env', 'noise, heat, unfamiliar bed');
CREATE TABLE core.journal_day (
  day date PRIMARY KEY,
  caffeine_servings smallint CHECK (caffeine_servings BETWEEN 0 AND 10),
  caffeine_last time,
  alcohol_drinks smallint CHECK (alcohol_drinks BETWEEN 0 AND 20),
  am_sunlight smallint CHECK (am_sunlight BETWEEN 0 AND 3),
  energy smallint CHECK (energy BETWEEN 1 AND 5),
  stress smallint CHECK (stress BETWEEN 1 AND 5),
  note text,
  prompted_at timestamptz, completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (caffeine_servings > 0 OR caffeine_last IS NULL));
CREATE TABLE core.journal_tag (
  day date REFERENCES core.journal_day(day) ON DELETE CASCADE,
  tag text REFERENCES core.tag_vocab(tag),
  source text NOT NULL DEFAULT 'button' CHECK (source IN ('button','llm')),
  PRIMARY KEY (day, tag));
CREATE TABLE core.session_rpe (
  session_id text PRIMARY KEY, prompted_at timestamptz NOT NULL,
  rpe smallint CHECK (rpe BETWEEN 1 AND 10), rated_at timestamptz);
```
</details>

### Done when
- 7 days in a row logged, each in under a minute from first tap to `completed_at`.
- An RPE prompt arrives within 30 min of a synced workout.
- An unanswered check-in triggers the morning reminder.

---

## D) Day model: how everything joins

This is the glue. **Every chart and every statistic reads one view, `analytics.daily`, one row per calendar day.**

### Rules

1. **Day key = local calendar date.**
   - WHOOP values attach to the date you *woke up*.
   - Journal values attach to the day they describe.
   - Sessions attach to the local date they started.
2. **Lags are explicit columns.** Tonight's sleep and tomorrow's recovery are what day D's behaviour affects. Row D therefore carries D's exposures *and* `*_next` outcomes taken from row D+1.

   ```
   row Mon: caffeine_last 15:00 · alcohol 2 · run ended 19:00 · load_trimp 95
            sleep_onset_next Mon 22:31 → h_caffeine_to_sleep 7.5 · h_session_to_sleep 3.5
            recovery_next / hrv_z_next / asleep_min_next = Tue morning's values
   ```
3. **A complete date spine** (`generate_series`). A missing day is a row of `NULL`s rather than an absent row, which keeps rolling windows honest.
4. **Personal baselines.**
   - `hrv_z = (ln RMSSD − mean) / SD` over the **previous 28 days** (4 whole weeks, so every weekday counts equally), and only when that window holds ≥ 14 values.
   - `rhr_z` is computed the same way.
   - HRV is right-skewed, hence the log. The z-score makes "−0.5" mean the same thing in March and in December.
5. **Training context.** `load_7d_prior` and `load_28d_prior` are mean daily TRIMP over the 7 and 28 days *before* D, excluding D so they don't overlap today's load.
6. **Tags are `NULL`, not `false`, when there was no completed check-in.**

### `analytics.daily` column contract

| Group | Columns |
|---|---|
| Identity | `day`, `dow`, `is_weekend` |
| This morning (WHOOP) | `recovery_pct`, `hrv_ms`, `ln_hrv`, `rhr`, `resp_rate`, `skin_temp_c`, `sleep_onset`, `wake_time`, `asleep_min`, `sleep_eff_pct`, `sleep_perf_pct`, `sws_min`, `rem_min`, `disturbances`, `sleep_need_min`, `nap_min` |
| Today's load | `day_strain`, `n_sessions`, `train_min`, `load_trimp`, `load_srpe`, `last_session_end` |
| Baselines | `hrv_z`, `rhr_z`, `hrv_z_7d`, `rhr_z_7d`, `load_7d_prior`, `load_28d_prior` |
| Journal (D) | `journal_complete`, `caffeine_servings`, `caffeine_last`, `alcohol_drinks`, `am_sunlight`, `energy`, `stress`, `note`, `sick`, `travel`, `late_meal`, `poor_sleep_env` |
| Derived exposures (D) | `caffeine_late` (last ≥ 14:00), `h_caffeine_to_sleep`, `alcohol_any`, `sunlight_10min`, `h_session_to_sleep`, `late_session` (< 3 h before sleep) |
| Outcomes (night after D / D+1) | `sleep_onset_next`, `recovery_next`, `hrv_z_next`, `rhr_z_next`, `asleep_min_next`, `sleep_eff_next`, `energy_next` |

`analytics.flags` holds monitoring rules, not inference:

| Flag | Condition |
|---|---|
| `hrv_very_low` | `hrv_z ≤ −2` |
| `rhr_very_high` | `rhr_z ≥ 2` |
| `hrv_low_7d` | 7-day mean of `hrv_z` ≤ −0.5 (sustained suppression) |
| `hrv_down_rhr_up` | `hrv_z ≤ −1` and `rhr_z ≥ 1` together (often shows up before illness or during overreaching) |

<details><summary>Session view + analytics.daily + flags (tested)</summary>

```sql
-- unified sessions: every Garmin activity + WHOOP workouts with no Garmin twin
CREATE VIEW core.session AS
WITH s AS (
  SELECT a.activity_id AS session_id, 'garmin' AS source, a.sport, a.start_ts, a.end_ts, a.tz_offset,
         a.moving_s / 60 AS duration_min, a.avg_hr, a.trimp, a.hr_source,
         m.workout_id AS whoop_workout_id, w.strain AS whoop_strain
  FROM core.activity a
  LEFT JOIN core.workout_match m USING (activity_id)
  LEFT JOIN core.whoop_workout w ON w.workout_id = m.workout_id
  UNION ALL
  SELECT 'whoop:' || w.workout_id, 'whoop_only', w.sport, w.start_ts, w.end_ts, w.tz_offset,
         extract(epoch FROM w.end_ts - w.start_ts) / 60, w.avg_hr,
         -- Banister TRIMP from average HR (no samples available)
         extract(epoch FROM w.end_ts - w.start_ts) / 60 * x.hrr * h.trimp_a * exp(h.trimp_b * x.hrr),
         'whoop', w.workout_id, w.strain
  FROM core.whoop_workout w
  CROSS JOIN ops.hr_config h
  CROSS JOIN LATERAL (SELECT greatest(least((w.avg_hr - h.hr_rest)::numeric / (h.hr_max - h.hr_rest), 1), 0) AS hrr) x
  WHERE w.score_state = 'SCORED'
    AND w.end_ts - w.start_ts >= interval '10 minutes'
    AND NOT EXISTS (SELECT 1 FROM core.workout_match m WHERE m.workout_id = w.workout_id))
SELECT s.*,
       core.local_ts(s.start_ts, s.tz_offset)::date AS local_day,
       core.local_ts(s.end_ts, s.tz_offset) AS local_end,
       r.rpe, r.rpe * s.duration_min AS srpe
FROM s LEFT JOIN core.session_rpe r USING (session_id);
-- D) the daily table everything reads
CREATE VIEW analytics.daily AS
WITH spine AS (
  SELECT d::date AS day
  FROM generate_series((SELECT min(day) FROM core.whoop_day), current_date, interval '1 day') d),
naps AS (
  SELECT wake_time::date AS day, sum(asleep_min) AS nap_min
  FROM core.whoop_sleep WHERE is_nap AND score_state = 'SCORED' GROUP BY 1),
train AS (
  SELECT local_day AS day, count(*) AS n_sessions, sum(duration_min) AS train_min,
         sum(trimp) AS load_trimp, sum(srpe) AS load_srpe, max(local_end) AS last_session_end
  FROM core.session GROUP BY 1),
tags AS (
  SELECT day, bool_or(tag = 'sick') AS sick, bool_or(tag = 'travel') AS travel,
         bool_or(tag = 'late_meal') AS late_meal, bool_or(tag = 'poor_sleep_env') AS poor_sleep_env
  FROM core.journal_tag GROUP BY 1),
base AS (
  SELECT s.day,
         extract(isodow FROM s.day)::int AS dow, extract(isodow FROM s.day) >= 6 AS is_weekend,
         w.recovery_pct, w.hrv_ms, ln(w.hrv_ms) AS ln_hrv, w.rhr, w.resp_rate, w.skin_temp_c,
         w.sleep_onset, w.wake_time, w.asleep_min, w.sleep_eff_pct, w.sleep_perf_pct,
         w.sws_min, w.rem_min, w.disturbances, w.sleep_need_min, w.day_strain,
         CASE WHEN w.day IS NOT NULL THEN coalesce(n.nap_min, 0) END AS nap_min,
         coalesce(t.n_sessions, 0) AS n_sessions, coalesce(t.train_min, 0) AS train_min,
         coalesce(t.load_trimp, 0) AS load_trimp, t.load_srpe, t.last_session_end,
         j.completed_at IS NOT NULL AS journal_complete,
         j.caffeine_servings, j.caffeine_last, j.alcohol_drinks, j.am_sunlight, j.energy, j.stress, j.note,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.sick, false) END AS sick,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.travel, false) END AS travel,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.late_meal, false) END AS late_meal,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.poor_sleep_env, false) END AS poor_sleep_env
  FROM spine s
  LEFT JOIN core.whoop_day w USING (day)
  LEFT JOIN naps n USING (day)
  LEFT JOIN train t USING (day)
  LEFT JOIN core.journal_day j USING (day)
  LEFT JOIN tags g USING (day)),
roll AS (
  SELECT b.*,
         CASE WHEN count(ln_hrv) OVER w28 >= 14
              THEN (ln_hrv - avg(ln_hrv) OVER w28) / nullif(stddev_samp(ln_hrv) OVER w28, 0) END AS hrv_z,
         CASE WHEN count(rhr) OVER w28 >= 14
              THEN (rhr - avg(rhr) OVER w28) / nullif(stddev_samp(rhr) OVER w28, 0) END AS rhr_z,
         avg(load_trimp) OVER (ORDER BY day ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING) AS load_7d_prior,
         avg(load_trimp) OVER (ORDER BY day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING) AS load_28d_prior
  FROM base b
  WINDOW w28 AS (ORDER BY day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING)),
roll2 AS (
  SELECT r.*, avg(hrv_z) OVER w7 AS hrv_z_7d, avg(rhr_z) OVER w7 AS rhr_z_7d
  FROM roll r WINDOW w7 AS (ORDER BY day ROWS 6 PRECEDING))
SELECT d.*,
       -- derived exposures for day D
       CASE WHEN d.caffeine_servings = 0 THEN false
            WHEN d.caffeine_last IS NOT NULL THEN d.caffeine_last >= time '14:00' END AS caffeine_late,
       extract(epoch FROM nx.sleep_onset - (d.day + d.caffeine_last)) / 3600 AS h_caffeine_to_sleep,
       d.alcohol_drinks > 0 AS alcohol_any,
       d.am_sunlight >= 2 AS sunlight_10min,
       extract(epoch FROM nx.sleep_onset - d.last_session_end) / 3600 AS h_session_to_sleep,
       CASE WHEN d.n_sessions = 0 THEN false
            ELSE extract(epoch FROM nx.sleep_onset - d.last_session_end) / 3600 < 3 END AS late_session,
       -- outcomes: the night after D and the next day
       nx.sleep_onset AS sleep_onset_next, nx.recovery_pct AS recovery_next,
       nx.hrv_z AS hrv_z_next, nx.rhr_z AS rhr_z_next, nx.asleep_min AS asleep_min_next,
       nx.sleep_eff_pct AS sleep_eff_next, nx.energy AS energy_next
FROM roll2 d
LEFT JOIN roll2 nx ON nx.day = d.day + 1;

CREATE VIEW analytics.flags AS
SELECT day, flag, round(value::numeric, 2) AS value
FROM analytics.daily
CROSS JOIN LATERAL (VALUES
  ('hrv_very_low',   hrv_z,    hrv_z <= -2),
  ('rhr_very_high',  rhr_z,    rhr_z >= 2),
  ('hrv_low_7d',     hrv_z_7d, hrv_z_7d <= -0.5),
  ('hrv_down_rhr_up', hrv_z,   hrv_z <= -1 AND rhr_z >= 1)) AS f(flag, value, hit)
WHERE hit;
```
</details>

With ~120 days of data the whole view ran in ~45 ms. If dashboards ever feel slow, make it a materialized view refreshed after each sync.

### Done when
- For 3 hand-picked days, every column matches its source, and `recovery_next` equals the next row's `recovery_pct`.
- `hrv_z` is `NULL` for the first 14 days of data and populated after.

---

## E) Statistics: from days to insights

The stats job reads `analytics.daily`, runs every registered question, and writes rows to `analytics.insight_result`. Dashboards and the LLM **only display those rows**; nothing downstream computes its own statistics.

### E1. Outcomes (a deliberately small set)

| Outcome | Column | Unit | Default "worth acting on" threshold |
|---|---|---|---|
| HRV tomorrow vs your baseline | `hrv_z_next` | SD | 0.5 |
| RHR tomorrow vs your baseline | `rhr_z_next` | SD | 0.5 |
| Sleep tonight | `asleep_min_next` | min | 20 |
| WHOOP recovery tomorrow | `recovery_next` | % points | 10 |
| Energy (tomorrow, or today for same-day exposures) | `energy_next` / `energy` | points (1–5) | 0.5 |

The thresholds are your call. They define what "matters" before you see any result.

### E2. Question registry = pre-registration

Only questions registered in `analytics.question` are tested. A new idea means inserting a row, ideally *before* you look at the data for it, which keeps you out of the garden of forking paths. The starter set has 15 questions covering caffeine, alcohol, sunlight, late sessions, training load and stress (SQL below).

### E3. One model for every question

```
y(t) = β·x(t) + γ·y(t−1) + δ₁·load_trimp(t) + δ₂·load_7d_prior(t) + δ₃·weekend(t) + c + ε(t)
```

Fit with **OLS and Newey–West (HAC) standard errors, 7 lags**. The coefficient **β is the effect**: for a binary exposure it's the adjusted difference between exposed and unexposed days; for a continuous one it's the change per `per_unit` (e.g. per 100 TRIMP).

What each term is for:

- **`y(t−1)`** is the carry-over state. It also handles the most common reverse-causation trap: late coffee *because* you slept badly.
- **The load terms** matter because training is the biggest driver of your HRV and RHR. Without them, "alcohol" would absorb the effect of weekend long runs.
- **`weekend`** captures schedule effects.
- **HAC standard errors** because days are autocorrelated; ordinary SEs would be too narrow.

Default exclusions:

- Days tagged `sick` or `travel`, unless that tag is the exposure.
- For journal exposures, only completed check-ins count. A missing entry is unknown, never zero.

### E4. Labels (evaluated in this order)

| Label | Rule | Read as |
|---|---|---|
| `insufficient_data` | < 10 exposed or < 10 unexposed days (binary); < 30 days (continuous) | Keep logging |
| `unstable` | CI excludes 0 but the first-half and second-half estimates disagree in sign | Don't trust it yet |
| `meaningful` | CI excludes 0, \|β\| ≥ threshold, and Benjamini–Hochberg q ≤ 0.10 across all questions | Act on it, or test it (Parked) |
| `negligible` | The whole CI sits inside ±threshold | **A real finding**: this doesn't matter for you |
| `unclear` | Anything else | Needs more data |

Each result also stores `mde = 2.8 × SE`: the smallest effect this question could reliably detect (80% power) with the data so far.

**Synthetic check** (180 days, 15% missed check-ins, known effects planted):

| Question | Planted | Estimated (95% CI) | Label |
|---|---|---|---|
| alcohol → HRV tomorrow | −0.70 SD | −0.59 (−0.90, −0.29) | meaningful |
| load → HRV tomorrow | −0.30 SD / 100 TRIMP | −0.31 (−0.55, −0.06) | meaningful |
| late caffeine → sleep | −30 min | −22 (−38, −7) | meaningful |
| sunlight → HRV | none | −0.09 (−0.41, +0.24) | negligible |
| sunlight → sleep | none | −3 (−22, +15) | unclear |

Note the caffeine row. The true effect was 30 min, but the estimate (−22) only just cleared the 20-min threshold, and the CI still reaches −7. With 148 days, a 30-min effect sits near the edge of what's detectable (this question's `mde` was 22 min). The next table shows why.

### E5. How much data you need

The table shows the smallest effect detectable at 80% power (α = 0.05, statsmodels `TTestIndPower`), in **SD units of the outcome**, by logged days and by how often the exposure happens. It assumes independent days; autocorrelation makes real requirements somewhat larger, so treat these as optimistic.

| Logged days | Exposure 15% of days (~1/wk) | 30% (~2/wk) | 50% |
|---|---|---|---|
| 60 | 1.03 | 0.80 | 0.74 |
| 120 | 0.72 | 0.56 | 0.52 |
| 180 | 0.59 | 0.46 | 0.42 |
| 240 | 0.51 | 0.40 | 0.36 |
| 365 | 0.41 | 0.32 | 0.29 |

**What it means.** To see an effect at your 0.5-SD HRV threshold you need roughly:
- ~130 logged days for a 50/50 exposure;
- ~150 days for a twice-a-week exposure;
- ~250 days for a once-a-week exposure such as drinking.

Within one marathon block, only **large** effects will separate from noise. To use the table for sleep minutes, divide your threshold by your own SD of `asleep_min` to get the effect size in SD units. This is why `negligible` and `mde` are shown: "not enough data yet" is a different answer from "no effect".

### E6. How insights are represented

1. **Forest plot on a threshold-scaled axis** (weekly digest, matplotlib PNG).
   - One row per question. The x-axis is **β ÷ threshold**, so every question shares one axis whatever its units.
   - The band from −1 to +1 is shaded "too small to matter". The whiskers are the 95% CI, and dots are colored by label.
   - On the right: the effect in native units plus n.
   - Reading it: a dot outside the band whose whisker clears 0 is a finding.
2. **Insight card** (text from a template, no LLM). For example:
   > *Late caffeine (≥ 14:00) → sleep tonight: −22 min (95% CI −38 to −7); 66 of 148 days exposed; adjusted for the previous night, training load and weekend. **meaningful***
3. **Estimate history** (Metabase line chart): β and its CI per `run_date`. You watch an estimate converge as data accrues, instead of reacting to week-two noise.
4. **Monitoring** (not inference): 7-day means of `hrv_z` and `rhr_z` with ±1 reference lines, plus `analytics.flags`.

### Developer steps

1. The nightly job (04:00) runs `pd.read_sql("select * from analytics.daily order by day", conn)`, then `run_all()` over the active questions.
2. It inserts rows into `analytics.insight_result` for `run_date = today` and adds a **journal-compliance** figure: the share of days in the analysis window with a completed check-in. Below 70%, the card shows a warning, because skipped days aren't random (chaotic days go unlogged).
3. Keep the synthetic-data test in CI. It plants known effects and asserts the labels.

### Data formats

<details><summary>Registry, results table and starter questions (tested)</summary>

```sql
-- E) statistics
CREATE TABLE analytics.question (
  question_id text PRIMARY KEY,
  exposure text NOT NULL, exposure_type text NOT NULL CHECK (exposure_type IN ('binary','continuous')),
  outcome text NOT NULL, unit text NOT NULL,
  per_unit numeric NOT NULL DEFAULT 1,
  threshold numeric NOT NULL,
  adjust_for text[] NOT NULL DEFAULT '{y_lag1,load_trimp,load_7d_prior,is_weekend}',
  exclude_tags text[] NOT NULL DEFAULT '{sick,travel}',
  active boolean NOT NULL DEFAULT true);
CREATE TABLE analytics.insight_result (
  run_date date, question_id text REFERENCES analytics.question,
  n_total int, n_exposed int, raw_diff numeric, effect numeric, ci_low numeric, ci_high numeric,
  p_value numeric, q_value numeric, mde numeric, half1 numeric, half2 numeric,
  compliance numeric,
  label text CHECK (label IN ('insufficient_data','unstable','meaningful','negligible','unclear')),
  PRIMARY KEY (run_date, question_id));
INSERT INTO analytics.question (question_id, exposure, exposure_type, outcome, unit, per_unit, threshold) VALUES
  ('caffeine_late__sleep',  'caffeine_late',       'binary',     'asleep_min_next', 'min',               1,   20),
  ('caffeine_late__hrv',    'caffeine_late',       'binary',     'hrv_z_next',      'SD',                1,   0.5),
  ('caffeine_gap__sleep',   'h_caffeine_to_sleep', 'continuous', 'asleep_min_next', 'min per hour',      1,   5),
  ('alcohol_any__hrv',      'alcohol_any',         'binary',     'hrv_z_next',      'SD',                1,   0.5),
  ('alcohol_any__rhr',      'alcohol_any',         'binary',     'rhr_z_next',      'SD',                1,   0.5),
  ('alcohol_any__recovery', 'alcohol_any',         'binary',     'recovery_next',   'pts',               1,   10),
  ('alcohol_drinks__hrv',   'alcohol_drinks',      'continuous', 'hrv_z_next',      'SD per drink',      1,   0.2),
  ('sunlight__sleep',       'sunlight_10min',      'binary',     'asleep_min_next', 'min',               1,   20),
  ('sunlight__energy',      'sunlight_10min',      'binary',     'energy',          'pts (1-5)',         1,   0.5),
  ('late_session__sleep',   'late_session',        'binary',     'asleep_min_next', 'min',               1,   20),
  ('late_session__hrv',     'late_session',        'binary',     'hrv_z_next',      'SD',                1,   0.5),
  ('load__hrv',             'load_trimp',          'continuous', 'hrv_z_next',      'SD per 100 TRIMP',  100, 0.3),
  ('load__sleep',           'load_trimp',          'continuous', 'asleep_min_next', 'min per 100 TRIMP', 100, 15),
  ('load__energy',          'load_trimp',          'continuous', 'energy_next',     'pts per 100 TRIMP', 100, 0.3),
  ('stress__hrv',           'stress',              'continuous', 'hrv_z_next',      'SD per point',      1,   0.2);
```
</details>

<details><summary>Stats core (tested)</summary>

```python
import numpy as np, pandas as pd, statsmodels.formula.api as smf
from statsmodels.stats.multitest import multipletests

def run_question(daily: pd.DataFrame, q: dict) -> dict:
    """daily: analytics.daily, one row per calendar day, sorted by day."""
    d = daily.copy()
    d["y"] = d[q["outcome"]].astype(float)
    d["y_lag1"] = d["y"].shift(1)                       # shift BEFORE filtering rows
    d["x"] = d[q["exposure"]].astype(float) / q["per_unit"]
    for tag in q["exclude_tags"]:
        if tag != q["exposure"]:
            d = d[d[tag] != True]                         # NULL (no check-in) stays in
    covars = [c for c in q["adjust_for"] if c != q["exposure"]]
    d = d.dropna(subset=["y", "x", *covars])
    binary = q["exposure_type"] == "binary"
    n_exp = int((d["x"] == 1).sum()) if binary else None
    out = dict(question_id=q["question_id"], n_total=len(d), n_exposed=n_exp)
    if (binary and min(n_exp, len(d) - n_exp) < 10) or (not binary and len(d) < 30):
        return out | dict(label="insufficient_data")

    formula = "y ~ x + " + " + ".join(covars)
    def fit(frame):
        return smf.ols(formula, data=frame).fit(cov_type="HAC", cov_kwds={"maxlags": 7})
    m = fit(d)
    lo, hi = m.conf_int().loc["x"]
    out |= dict(effect=m.params["x"], ci_low=lo, ci_high=hi, p_value=m.pvalues["x"],
                mde=2.8 * m.bse["x"],                     # (1.96 + 0.84) x SE -> 80% power
                raw_diff=(d.loc[d.x == 1, "y"].mean() - d.loc[d.x == 0, "y"].mean()) if binary
                         else np.polyfit(d["x"], d["y"], 1)[0])
    h1, h2 = d.iloc[: len(d) // 2], d.iloc[len(d) // 2 :]  # split-half stability check
    if all(len(h) >= 15 and (not binary or (h.x == 1).sum() >= 5) for h in (h1, h2)):
        out |= dict(half1=fit(h1).params["x"], half2=fit(h2).params["x"])
    return out

def label(r: dict, thr: float, q_value: float) -> str:
    if r.get("label") == "insufficient_data":
        return "insufficient_data"
    excludes_zero = r["ci_low"] > 0 or r["ci_high"] < 0
    if excludes_zero and "half1" in r and np.sign(r["half1"]) != np.sign(r["half2"]):
        return "unstable"                                  # a "finding" the two halves disagree on
    if excludes_zero and abs(r["effect"]) >= thr and q_value <= 0.10:
        return "meaningful"
    if -thr < r["ci_low"] and r["ci_high"] < thr:
        return "negligible"
    return "unclear"

def run_all(daily, questions):
    rows = [run_question(daily, q) for q in questions]
    tested = [r for r in rows if "p_value" in r]
    if tested:
        qv = multipletests([r["p_value"] for r in tested], method="fdr_bh")[1]
        for r, v in zip(tested, qv):
            r["q_value"] = v
    thr = {q["question_id"]: q["threshold"] for q in questions}
    for r in rows:
        r["label"] = label(r, thr[r["question_id"]], r.get("q_value", 1.0))
    return rows
```
</details>

### Done when
- The synthetic test passes: planted effects come out `meaningful` and nulls come out `negligible` or `unclear`.
- Each nightly run writes one row per active question.

---

## F) Dashboards: Metabase

### Developer steps

1. Run Metabase with **its own Postgres application database** (`MB_DB_TYPE=postgres`, `MB_DB_DBNAME=metabase`, …), not the default H2 file.
2. Connect it to the `health` database as a read-only role that can see `core` and `analytics` only:

   ```sql
   CREATE ROLE metabase_ro LOGIN PASSWORD '…';
   GRANT USAGE ON SCHEMA core, analytics TO metabase_ro;
   GRANT SELECT ON ALL TABLES IN SCHEMA core, analytics TO metabase_ro;
   ALTER DEFAULT PRIVILEGES IN SCHEMA core, analytics GRANT SELECT ON TABLES TO metabase_ro;
   ```

   Views still work: they run with their owner's rights, so `raw` stays invisible.
3. Build one dashboard with four tabs from native SQL questions on `analytics.daily`, `core.session`, `core.activity_zone` and `analytics.insight_result`.
4. Back up the `metabase` database along with `health`; your dashboards live there.

### Dashboard spec

| Tab | Card | Chart | Source / detail |
|---|---|---|---|
| **Today** | This morning | Number cards | Latest row: `recovery_pct`, `hrv_z`, `rhr_z`, `asleep_min` |
| | HRV & RHR, 90 days | Line | `hrv_z_7d`, `rhr_z_7d` plus daily `hrv_z` points; reference lines at ±1 |
| | Sleep vs need | Bar + line | `asleep_min` vs `sleep_need_min` |
| | Flags, last 14 days | Table | `analytics.flags` |
| **Training** | Weekly volume by sport | Stacked bar | `core.session`: hours per week × sport |
| | Weekly load | Bar + line | Weekly sum of `load_trimp`; `load_28d_prior` × 7 as the chronic line |
| | Sessions | Table | Date, sport, duration, distance, avg HR, TRIMP, RPE, `hr_source` |
| | Zones (strap only) | Stacked bar | `core.activity_zone` joined to `hr_source='strap'`, minutes per zone per week |
| **Days** | Journal + outcomes | Table | Last 30 rows: journal fields beside `asleep_min_next`, `hrv_z_next`, `energy_next` |
| | Compliance | Bar | % of days with `journal_complete` per week |
| | Exposure frequency | Bar | Share of days with late caffeine / alcohol / sunlight per week |
| **Insights** | Latest results | Table | Latest `run_date`: question, effect, CI, n, q, label (conditional color by label) |
| | Effect ÷ threshold | Bar | Metabase can't draw error bars; the digest's forest plot is the full view |
| | Estimate history | Line | Pick a question: `effect`, `ci_low`, `ci_high` over `run_date` |

### Done when
- You can answer "how did last week go?" from the Today and Training tabs without opening WHOOP or Garmin.

---

## G) LLM: narrator and note tagger, not analyst

### Developer steps

1. **Note tagging** (a small, fast model, e.g. `claude-haiku-4-5-20251001`).
   - Input: the note text plus the rows of `core.tag_vocab`. Output: a JSON array of tags constrained to that vocabulary.
   - Validate the output against the vocabulary. The bot shows the tags for one-tap confirmation, and they're stored with `source='llm'`.
2. **Weekly digest** (Sunday 19:00; a Sonnet-class model, e.g. `claude-sonnet-5`).
   - Input (JSON): this week's `analytics.daily` rows (no GPS), `insight_result` rows whose label or estimate changed, flags, and notes.
   - Prompt rules:
     - Use only numbers that appear in the input.
     - Describe each effect by its label; never upgrade `unclear` into a finding.
     - At most 200 words.
3. **Number check.** Extract every number in the draft and confirm each appears in the input (after rounding).
   - On failure, regenerate once.
   - If it still fails, send it with a warning line and set `numbers_verified = false`.
4. Send the forest-plot PNG and the text via the Telegram Bot API (`sendPhoto`, `sendMessage`).

### Data formats

<details><summary>Digest table (tested)</summary>

```sql
-- G) LLM
CREATE TABLE analytics.digest (
  week_start date PRIMARY KEY, body_md text NOT NULL, model text NOT NULL,
  numbers_verified boolean NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
```
</details>

### Done when
- The digest arrives on Sunday, and on spot-check every number in it traces back to a row.

---

## H) Running it: hosting, jobs, secrets, backups

### Services (Docker Compose, one VPS)

| Service | Runs | Notes |
|---|---|---|
| `db` | `postgres:16`+ | Holds the `health` and `metabase` databases; port **not** exposed |
| `metabase` | `metabase/metabase` | Bound to the Tailscale interface only; Metabase is a JVM app, so budget ~1.5–2 GB RAM for it |
| `bot` | app image: `python -m app.journal.bot` | Long polling, so no inbound ports; check-ins, RPE prompts |
| `worker` | app image: `python -m app.scheduler` | Syncs, parser, stats, digest, backups, alerts (sent via the Bot API) |

### Schedule (local time)

| Job | When | Does |
|---|---|---|
| `sync_recent` | every 30 min | WHOOP (last 3 days) + intervals.icu (last 3 days) → raw → parse → core |
| `sync_trailing` | 03:30 | WHOOP last 14 days (catches rescoring) |
| `stats` | 04:00 | Question registry → `analytics.insight_result` |
| `backup` | 02:30 | `pg_dump -Fc` of both databases → encrypt (`age`) → off-site (`rclone` to any object store) |
| `digest` | Sun 19:00 | Forest plot + LLM narrative → Telegram |
| `checkin` (bot) | 21:30, with a reminder at 09:00 | Journal flow |
| `rpe` (bot) | every 10 min | Prompts for unrated sessions |

### Developer steps

1. Provision the VPS, install Docker and Tailscale, and allow only SSH inbound.
2. Create the database, run the migrations and set `ALTER DATABASE health SET timezone TO 'America/Chicago'`, so that `current_date` and Metabase use your local day.
   - Use plain numbered SQL migrations (`dbmate` or any SQL-file runner). The schema SQL in this plan is migration 001.
3. Put secrets in `.env` (`chmod 600`, never in git): `WHOOP_CLIENT_ID`, `WHOOP_CLIENT_SECRET`, `ICU_API_KEY`, `TELEGRAM_BOT_TOKEN`, `TELEGRAM_ALLOWED_USER_ID`, `ANTHROPIC_API_KEY`, `POSTGRES_PASSWORD`, `METABASE_DB_PASSWORD`.
4. **Monitoring.**
   - Every job writes to `ops.job_run`, and a failure sends you a Telegram alert.
   - A staleness check alerts if no new WHOOP recovery has arrived in 36 h (usually an expired token or a dead strap).
5. **Backups.** The journal is irreplaceable; WHOOP and Garmin data can be re-fetched. **Test a restore once.**
6. **Privacy note.** Bot chats aren't end-to-end encrypted, so journal answers pass through Telegram's servers. Digest inputs go to the Claude API, so keep them aggregated (no GPS).

<details><summary>Schemas, ops tables (tested)</summary>

```sql
CREATE SCHEMA raw; CREATE SCHEMA core; CREATE SCHEMA analytics; CREATE SCHEMA ops;
ALTER DATABASE health SET timezone TO 'America/Chicago';
-- ops
CREATE TABLE ops.oauth_token (
  provider text PRIMARY KEY, access_token text NOT NULL, refresh_token text NOT NULL,
  expires_at timestamptz NOT NULL, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ops.hr_config (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  hr_max smallint NOT NULL, hr_rest smallint NOT NULL, lthr smallint,
  zone_upper_bpm smallint[] NOT NULL,          -- tops of zones 0-4; zone 5 = above the last
  trimp_a numeric NOT NULL DEFAULT 0.64, trimp_b numeric NOT NULL DEFAULT 1.92);
INSERT INTO ops.hr_config (hr_max, hr_rest, lthr, zone_upper_bpm) VALUES (214, 51, 188, '{107,126,148,171,195}');
CREATE TABLE ops.job_run (
  run_id bigserial PRIMARY KEY, job text NOT NULL, started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz, status text NOT NULL DEFAULT 'running' CHECK (status IN ('running','ok','failed')),
  rows_upserted int, error text);
```
</details>

### Repo layout

```
health/
├── docker-compose.yml
├── .env.example
├── migrations/            001_init.sql (everything in this plan), 002_…
├── app/
│   ├── whoop/             oauth.py · client.py · sync.py
│   ├── garmin/            icu_client.py · export_backfill.py · fit_parse.py
│   ├── journal/           bot.py (check-in + RPE flows)
│   ├── stats/             core.py · run.py · plots.py
│   ├── digest/            llm.py (tagging + weekly narrative)
│   └── scheduler.py       worker entrypoint
└── tests/                 test_stats_synthetic.py · test_fit_parse.py · test_daily_view.sql
```

### Done when
- One restore from backup has been tested.
- A deliberately broken job produced a Telegram alert.

---

## Parked (later)

- **"Locked-in" consistency metric.** Deferred per your call.
- **Randomized self-experiments.** Have the bot assign conditions by day, e.g. "no caffeine after noon" by coin flip. This removes confounding and is the fastest way to turn an `unclear` into an answer.
- **DFA-α1 from RR intervals** (aerobic-threshold estimates). The data is already preserved in `raw.fit_file`.
- **WHOOP webhooks** instead of polling (needs a public HTTPS endpoint).
