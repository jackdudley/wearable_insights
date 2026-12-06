# Wearable Analytics — Implementation Plan

**Owner:** Jack · **Implementer:** Claude Code · **Status:** ready to start at Phase 0

This plan turns Jack's WHOOP data, daily check-in log, weather, and (soon) Garmin data into honest statistical answers to specific personal questions. Results are written to Postgres tables and viewed in Metabase. Read all of §0–§3 before writing any code.

---

## Status — 2026-09-28: phases 0–3 delivered in SQL (`migrations/007_stats.sql`)

**Phase 0 (recon) is done, against the live database.**

| ID | Result |
|---|---|
| A1 | **Confirmed exactly.** `core.whoop_cycle.start_ts` equals that night's sleep onset to the minute for all 338 rows (median abs diff 0.0 min, max 0.0). So `day_strain` on wake-date row D happens *after* recovery D, and the strain that predicts recovery D is row D−1's. `analytics.model_day` lags every exposure by one day accordingly. |
| A2 | **§1.1 is wrong about this, and no inference is needed.** The bot prompts at 21:30 *the same evening*, and every callback carries its own date, so `core.journal_day.day` is already the day described — see `app/journal/bot.py` (`today()`, `callback_data=f"q|{day}|…"`). `analytics.daily` pairs day D's journal with D+1's outcomes; `model_day` re-lags it to the wake-date frame. The L4 recall-bias worry still applies, but only to entries filled at the 09:00 next-morning reminder, which are the ones answered after seeing that morning's recovery. `completed_at` tells them apart. |
| A3 | v2 payloads, already handled by migration 003. |
| A4 | 341 calendar days, 2025-10-23 → 2026-09-28, **no gaps** (the spine is `generate_series`, so ROWS windows are calendar windows). 335 scored recoveries, 338 nights. Well past the 200-day floor. |
| A5 | Still nothing scheduled — `sync.py recent` is run by hand. `REFRESH MATERIALIZED VIEW analytics.model_var` now needs to ride along with it. 🛑 |
| A6 | Metabase runs at `localhost:3000` with no API credentials in env. Cards stay as SQL files (`dashboards/f_stats.sql`), pasted by hand. |

**Phases 2–3 are built as six generic SQL views instead of the Python engine**, because "any outcome × any exposure" collapses into one long-format table and four queries over it. What that buys, and what it costs:

| Plan spec | What exists instead |
|---|---|
| `analytics.model_run / finding / effect / curve / binned` + writers | `analytics.model_day` (analysis sample, wake-date frame) → `analytics.model_var` (long, materialized) → `stat_summary`, `stat_corr`, `stat_pcorr`, `stat_dose`, `stat_contrast`, `stat_top`. No run history: the views are always current as of the last refresh. |
| statsmodels OLS with `cov_type='HAC'` | `stat_corr`, with n shrunk by the lag-1 design effect `(1+a₁ᵧa₁ₓ)/(1−a₁ᵧa₁ₓ)` before the Fisher interval. Same purpose — day-to-day autocorrelation must not buy fake precision. It widens the CI; it does not move the estimate. |
| `cr(x, df=4)` natural cubic splines + 40-point curve | `stat_dose`: quintile bins (`width_bucket` on the quantile edges, so ties never straddle two bins), mean + 95% CI per bin. Nonparametric, no shape assumed, and it reads directly as a bar chart. |
| Plateau / threshold with block-bootstrap CIs | `stat_dose.at_best` — every bin within 1 SWC of the best. The lowest such bin is the plateau. **No CI on the plateau itself**; read the bin CIs. |
| Multivariate control sets | `stat_pcorr`, one control at a time (`asleep_min`, `bedtime_min`, `strain_prev`, `day_index`). |
| Split-half robustness | `stat_corr.robust` — same sign in both chronological halves *and* the CI clears 0. |
| Deterministic headline templates | `stat_top`, ranked by effect in SWC units. The wording is the reader's job. |

**Answered now** (see `dashboards/f_stats.sql`): Q1 strain → next-day recovery; Q2 bedtime; Q3 minimum sleep; Q4 consistency vs duration (cross-tab, card 5); Q7 workout-to-bed, preliminary and still confounded with bedtime. **Q5 and Q6 need Garmin** — WHOOP's sport labels are not trusted. **Q8 needs Garmin pace/HR samples and RR intervals**; nothing honest is computable from WHOOP alone.

**Reach for the Python engine when** a question needs two controls at once, an interaction term beyond a cross-tab, a CI on a plateau or threshold, or DFA-α1 (G4). Sections 5–8 below stand as written for that work.

**Still open:** weather (§5.1) and `core.checkin_day` (§5.3) are unbuilt — the journal has 1 day, so L1–L4 are starved regardless; they wire themselves up the moment `analytics.daily` carries the columns. Card 12 of `f_stats.sql` tracks the gate.

---

## 0. Goal, non-goals, and working rules

### Goal
Answer Jack's own questions about his sleep, recovery, training and fitness with **real statistics, not vibes**. That means: effect sizes with confidence intervals, curves instead of single correlations, correct time alignment, and explicit "not enough data yet" states. It is exploratory and personal (n = 1). It is not a research paper.

### Jack's original questions (the reason this exists)
1. How does a workout affect my next-day recovery score?
2. Which bedtime correlates with the highest recovery scores?
3. What's the minimum sleep I need to get the highest recovery score?
4. Is it better for me to be consistent on bedtime or to get slightly more sleep? Is there a sleep threshold where this changes?
5. What type of workout causes the biggest dip in recovery?
6. Do morning or afternoon workouts make my sleep better (incl. % deep, % REM)?
7. Is there a workout-to-bedtime cutoff where the workout starts hurting sleep?
8. What is my current aerobic threshold? How does heat affect it? How in shape am I actually?

§7 adds follow-up analyses (lagged effects, training load, HRV stability, illness flags, habits from the check-in log).

### Non-goals
- No black-box ML, no LLM-generated conclusions. Every headline is produced by a deterministic template from model numbers.
- No clinical claims.
- No causal language beyond what the design supports ("on nights when…, your … was … higher").

### Working rules (mandatory)
- **Ask before changing existing code or data you didn't create.** This covers the WHOOP ingest, the Telegram bot, and existing migrations (e.g. `003_whoop`). Add new views in **new** migrations. Never edit an applied migration.
- **Verify, don't assume.** §2 lists assumptions with checks. If a check fails, stop and report to Jack.
- **Stop points** are marked 🛑. At each one, summarize what you found or built and wait for Jack.
- Everything is idempotent and safe to rerun daily.
- No secrets in the repo. Reuse the existing DB connection/config mechanism.
- Use the repo's existing Python tooling (uv/poetry/pip, formatter, test runner). Don't introduce a second one.
- Keep a running log in `analytics/NOTES.md`: verified assumptions, decisions, deviations from this plan.

---

## 1. Context: data sources and current state

| Source | State | Notes |
|---|---|---|
| WHOOP API | ~1 year of history, pulled daily via OAuth into `raw.whoop_record` | Typed views in `core` (migration `003_whoop`, reproduced in Appendix A). |
| Telegram check-in log | **1 day of data** so far (started ~Sep 27, 2026) | Filled in **the next morning, describing the previous day.** Fields in §1.1. |
| Garmin (Forerunner + HRM-Pro Plus strap) | **Not ingested yet** | Will become the **source of truth for workouts** (type, timing, HR, pace). WHOOP workout labels are not trusted. |
| Weather | Not ingested | Pull from Open-Meteo (free, no key). |
| Lab tests (lactate / VO2) | None | Aerobic threshold must be estimated from field data. |
| Location | Mostly Nashville, TN (Vanderbilt area ≈ 36.14, −86.80), tz `America/Chicago` | Some travel. Use per-sleep `timezone_offset` to detect it. |
| Stack | Postgres + Metabase (native SQL questions) + Python | Dashboards must live in **one** Metabase collection. |

### 1.1 Check-in bot fields (from the bot's `STEPS`)
| Field | Coding |
|---|---|
| `caffeine_servings` | 0, 1, 2, 3 (3 = "3+") |
| `caffeine_last` | hour of last caffeine: 8 (= "≤8"), 9…18, 19 (= "19+"); censored at both ends |
| `alcohol_drinks` | 0…5 (5 = "5+") |
| `am_sunlight` | daylight within ~2 h of waking: 0 none, 1 <10 min, 2 10–30 min, 3 30+ min |
| `energy` | 1–5 |
| `stress` | 1–5 |
| `tags` | "Anything notable?" (inspect bot code for format: free text vs keyboard) |
| `note` | free text |

Questions say "today", but the check-in is answered **the next morning**, so each entry describes the **previous day**. Also, `energy` and `stress` are recalled *after* Jack has seen that morning's WHOOP recovery, so they may be contaminated by it. L4 tests for this.

---

## 2. Assumptions to verify in Phase 0

| ID | Assumption | How to check | If it fails |
|---|---|---|---|
| A1 | In `core.whoop_day`, the row for wake date D has `day_strain` = strain of the cycle that **starts at the sleep onset of night D−1→D** and runs through day D. So `day_strain` on row D is strain that happens **after** recovery D. Strain that affects recovery D is `day_strain` on row **D−1**. | Join `core.whoop_day` to `core.whoop_cycle` on `cycle_id`. Compute the median absolute difference between `cycle.start_ts` and the sleep's UTC start (from `raw.whoop_record`). Expect a few minutes. | 🛑 Report the actual alignment and propose the corrected lag. |
| A2 | Each check-in describes the day **before** the most recent wake. | Read the bot code. Does it store an explicit "day described" date or only a submission timestamp? Check the stored row's timestamps. | 🛑 Report what the bot stores and propose the mapping. |
| A3 | WHOOP payloads are API v2 (UUID sleep ids, `timezone_offset` like `-05:00`). | Sample 5 raw rows per kind. | Adapt casts and note in NOTES.md. |
| A4 | `core.whoop_day` has ~1 row per calendar day for the last year with few gaps. | Count rows, gaps, scored recoveries, calibrating days, naps excluded. | Report coverage. Continue unless fewer than 200 scored recovery days. |
| A5 | There is a scheduler that runs the daily WHOOP pull (cron, systemd, launchd, a loop in the bot process…). | Find it. | 🛑 Ask Jack where the daily job should run. |
| A6 | Metabase is reachable via API with credentials in env. | Look for env vars/config. **Do not create anything yet.** | Fall back to SQL files for manual creation (Phase 6). |

---

## 3. Architecture

```
raw.whoop_record ─► core.whoop_* views (existing, 003)
bot check-in table ─► core.checkin_day (new view)            ─┐
Open-Meteo ─► raw.weather_hourly ─► core.weather_day (new)    ├─► analytics.daily_features (table, rebuilt each run by Python)
Garmin (later) ─► raw.garmin_* ─► core.garmin_* (contract §8) ─┘                │
                                                                                ▼
                                             Python stats engine (analytics/stats, analytics/questions)
                                                                                │
                                   analytics.model_run / finding / effect / curve / binned  (+ latest_* views)
                                                                                │
                                                                   Metabase dashboards (one collection)
```

**Division of labor:** SQL for typed views and simple joins. Python for rolling features, all modeling, and writing results. Metabase only reads the `analytics` tables and `latest_*` views. **No statistics inside Metabase SQL.**

### Repo layout (adapt to the existing structure; record deviations in NOTES.md)
```
analytics/
  NOTES.md
  config.py          # location, tz, thresholds, min-n gates, outcome directions, tag vocabulary
  db.py              # reuse existing connection helper if present
  weather.py         # Open-Meteo fetch + upsert
  features.py        # builds analytics.daily_features
  stats/
    core.py          # fit_hac, spline_curve, swc, plateau, threshold, breakeven, block_bootstrap, split_half
    writers.py       # model_run lifecycle + result writers
  questions/
    sleep.py         # S1–S3
    load.py          # T1–T3
    body.py          # H1–H3
    habits.py        # L1–L4
    garmin.py        # G1–G7 (return status='blocked' until Garmin views exist)
  run.py             # CLI: python -m analytics.run [--weather] [--features] [--models] [--all]
  tests/
migrations/
  00N_analytics_*.sql   # next free numbers after the existing ones
metabase/
  cards/<dashboard>/<card>.sql
  README.md
```

### Dependencies
`pandas`, `numpy`, `statsmodels`, `patsy`, `requests`, and the repo's existing Postgres driver. For Garmin later: `fitdecode` or `fitparse` (only if raw FIT files are the source). Optional: `arch` for block bootstrap (or implement it; it's short).

---

## 4. Phase 0 — Recon (no code changes) 🛑

**Inputs:** the repo and the database.
**Do:**
1. Map the repo: WHOOP ingest, Telegram bot, migrations (list numbering), DB connection helper, Python tooling, test runner.
2. Find the check-in storage table(s) and their exact schema. Paste the DDL into NOTES.md.
3. Run the checks for A1–A6.
4. Report WHOOP coverage: first/last day, count of scored recovery days, calibrating days, gaps longer than 2 days, number of distinct `timezone_offset` values on sleeps (travel proxy).

**Output:** `analytics/NOTES.md` with all of the above, and a short summary message to Jack.
**Done when:** Jack confirms or corrects A1, A2 and A5.

---

## 5. Phase 1 — Data layer

### 5.1 Weather (new migration + `analytics/weather.py`)

```sql
CREATE TABLE raw.weather_hourly (
  lat        numeric(5,2) NOT NULL,   -- rounded to 0.1°
  lon        numeric(6,2) NOT NULL,
  ts         timestamptz  NOT NULL,   -- hour, UTC
  temp_c     numeric, dewpoint_c numeric, rh_pct numeric, apparent_c numeric,
  source     text NOT NULL CHECK (source IN ('archive','forecast')),
  fetched_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (lat, lon, ts));
```
- Endpoints (verify parameter names against the current Open-Meteo docs before coding):
  - historical: `https://archive-api.open-meteo.com/v1/archive`
  - last ~7 days (the archive lags a few days): `https://api.open-meteo.com/v1/forecast` with `past_days`
  - hourly vars: `temperature_2m, dew_point_2m, relative_humidity_2m, apparent_temperature`
  - request in GMT/UTC to avoid DST ambiguity.
- Upsert rule: `archive` overwrites `forecast`. `forecast` never overwrites `archive`.
- The fetcher takes `(lat, lon, start_date, end_date)` so Garmin activities can later request weather at their GPS start point.
- Backfill home location (36.1, −86.8) for the full WHOOP history. Daily runs refresh the last 10 days.

`core.weather_day` view (home location, local `America/Chicago` calendar day): `day, tmax_c, tmin_c, dewpoint_max_c, dewpoint_mean_day_c (08:00–20:00 local)`. Add °F equivalents as columns for display.

**Done when:** a full year of hourly rows exists for home with no missing days, and rerunning inserts nothing new.

### 5.2 Sleep timezone view (new migration)
`core.whoop_day` doesn't expose the sleep's timezone offset. Add a view rather than altering 003:
```sql
CREATE VIEW core.whoop_sleep_tz AS
SELECT (payload->>'id')::uuid AS sleep_id,
       core.tz(payload->>'timezone_offset') AS tz_offset,
       (payload->>'start')::timestamptz AS start_utc,
       (payload->>'end')::timestamptz   AS end_utc
FROM raw.whoop_record WHERE kind = 'sleep';
```

### 5.3 Check-in view `core.checkin_day` (new migration; exact SQL depends on Phase 0)
One row per check-in with:
`checkin_id, submitted_at, wake_day (the core.whoop_day.day the check-in attaches to), log_day (= wake_day − 1, the day described), caffeine_servings, caffeine_last, alcohol_drinks, am_sunlight, energy, stress, tags text[], note`.

**Alignment rule** (use whatever A2 confirms; this is the default):
- If the bot stores an explicit described-date, use it: `log_day = that date`, `wake_day = log_day + 1`.
- Otherwise attach each check-in to the `core.whoop_day` row with the **latest `wake_time` ≤ submission time (local)** within the prior 20 h, and set `log_day = wake_day − 1`.
- If several check-ins map to one `wake_day`, keep the latest and log a warning.
- Flag submissions made between 18:00 and 04:00 local in NOTES.md. These are ambiguous.

`tags`: parse into lowercase tokens. `config.TAG_VOCAB` (initially `sick, travel, late_meal, nap`) becomes boolean columns in features. Unknown tokens are kept in `tags` but not modeled.

### 5.4 `analytics.daily_features` (Python, `features.py`)
Build from a **calendar spine** (`generate_series` from the first to the last `core.whoop_day.day`). Compute every lag and rolling window **by calendar date, not by row offset**, so gaps produce NULLs instead of wrong values. Rebuild the whole table each run: TRUNCATE + INSERT in one transaction, with a `built_at` column.

**Row = wake date D.** A row describes the night D−1→D, the recovery on morning D, and the **day before** (D−1) as the exposure window: workouts, check-in, weather.

| Group | Column | Definition |
|---|---|---|
| Keys | `day`, `day_index` | wake date; days since the first row |
| | `is_weekend_night` | night D−1→D starts on Fri or Sat |
| Sleep (night → D) | `sleep_onset_local`, `wake_local` | from `core.whoop_day` |
| | `bedtime_min` | minutes after **18:00 local** of onset, so it wraps midnight: 23:30 → 330, 01:00 → 420 |
| | `wake_min` | minutes after 00:00 local of wake |
| | `midpoint_min` | midpoint of onset and wake on the same 18:00-based scale |
| | `asleep_min, in_bed_min, sws_min, rem_min, disturbances, resp_rate, sleep_eff_pct, sleep_perf_pct, sleep_need_min` | from `core.whoop_day` |
| | `sws_pct, rem_pct, light_pct` | stage minutes / `asleep_min` × 100 |
| Recovery (morning D) | `recovery_pct, hrv_ms, rhr, spo2_pct, skin_temp_c` | from `core.whoop_day` |
| | `ln_hrv` | ln(`hrv_ms`) |
| Load (exposure) | `strain_prev` | `day_strain` of row **D−1** (see A1) |
| | `strain_prev2` | `day_strain` of row D−2 |
| | `strain_acute7` | mean `day_strain` over rows D−7…D−1 (≥5 non-null) |
| | `strain_chronic28` | mean over D−28…D−1 (≥20 non-null) |
| | `acwr` | `strain_acute7 / strain_chronic28` |
| | `strain_after` | `day_strain` of row D itself. **Never use as a predictor of row-D outcomes** (it happens after them). Kept for reference only. |
| Baselines (prior days only: D−28…D−1, ≥14 non-null) | `ln_hrv_base, ln_hrv_sd28, hrv_z` | z = (`ln_hrv` − base) / sd |
| | `rhr_base, rhr_dev, rhr_z` | same pattern |
| | `resp_base, resp_dev, resp_z` | same pattern |
| | `skin_temp_dev, skin_temp_z` | same pattern |
| | `ln_hrv_mean7, ln_hrv_cv7` | rolling D−6…D mean and CV of `ln_hrv` (descriptive) |
| Consistency | `bedtime_med7` | median `bedtime_min` over D−7…D−1 (≥4 non-null) |
| | `bedtime_dev` | abs(`bedtime_min` − `bedtime_med7`) |
| | `midpoint_dev` | same pattern for `midpoint_min` |
| Travel | `tz_offset`, `travel_flag` | true if the sleep's offset ≠ the `America/Chicago` offset on that date, or ≠ the previous night's offset, or the `travel` tag is set |
| Check-in (describes D−1) | `checkin_present, caffeine_servings, caffeine_last, alcohol_drinks, am_sunlight, energy, stress, tag_*` | from `core.checkin_day` where `wake_day = D` |
| | `caffeine_to_bed_h` | onset hour (decimal, +24 if onset < 12:00) − `caffeine_last`; NULL if `caffeine_servings = 0` |
| Weather (day D−1, home) | `tmax_c, dewpoint_max_c` | NULL when `travel_flag` |
| Flags | `anomaly_count` | count of: `resp_z ≥ 2`, `skin_temp_z ≥ 2`, `rhr_z ≥ 2`, `hrv_z ≤ −2` |
| | `exclude_reason` | `'travel'` if `travel_flag`, `'sick'` if `tag_sick`, else NULL |
| Garmin (added in Phase 4) | see §8.2 | |

**Done when:** unit tests in §10 pass. Also spot-check 5 random rows by hand against raw payloads and paste the check into NOTES.md.

---

## 6. Phase 2 — Stats engine and output tables

### 6.1 Output tables (new migration)
```sql
CREATE SCHEMA IF NOT EXISTS analytics;

CREATE TABLE analytics.model_run (
  run_id       bigserial PRIMARY KEY,
  started_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz,
  status       text NOT NULL DEFAULT 'running' CHECK (status IN ('running','ok','failed')),
  code_version text,                 -- git sha
  data_start   date, data_end date,
  error        text);

CREATE TABLE analytics.finding (          -- one plain-English result per question × outcome
  run_id      bigint NOT NULL REFERENCES analytics.model_run ON DELETE CASCADE,
  question_id text NOT NULL, outcome text NOT NULL,
  status      text NOT NULL CHECK (status IN ('ok','insufficient_data','blocked','error')),
  headline    text, n int, robust boolean,
  detail      jsonb NOT NULL DEFAULT '{}',   -- model spec, SWC, gates, caveats, derived quantities
  PRIMARY KEY (run_id, question_id, outcome));

CREATE TABLE analytics.effect (           -- scalar estimates with CIs
  run_id bigint NOT NULL REFERENCES analytics.model_run ON DELETE CASCADE,
  question_id text NOT NULL, outcome text NOT NULL, term text NOT NULL,
  estimate numeric, ci_low numeric, ci_high numeric, p_value numeric,
  unit text, n int, method text,
  PRIMARY KEY (run_id, question_id, outcome, term));

CREATE TABLE analytics.curve (            -- model-predicted curves for line charts
  run_id bigint NOT NULL REFERENCES analytics.model_run ON DELETE CASCADE,
  question_id text NOT NULL, outcome text NOT NULL,
  x_var text NOT NULL, series text NOT NULL DEFAULT 'main',
  x numeric NOT NULL, x_label text,
  yhat numeric, ci_low numeric, ci_high numeric, n_near int,
  PRIMARY KEY (run_id, question_id, outcome, x_var, series, x));

CREATE TABLE analytics.binned (           -- raw-data bin means for bar charts (sanity check next to curves)
  run_id bigint NOT NULL REFERENCES analytics.model_run ON DELETE CASCADE,
  question_id text NOT NULL, outcome text NOT NULL,
  bin_order int NOT NULL, bin_label text NOT NULL,
  mean numeric, ci_low numeric, ci_high numeric, n int,
  PRIMARY KEY (run_id, question_id, outcome, bin_order));

CREATE VIEW analytics.latest_run AS
  SELECT max(run_id) AS run_id FROM analytics.model_run WHERE status = 'ok';
-- plus analytics.latest_finding / latest_effect / latest_curve / latest_binned:
--   SELECT t.* FROM analytics.<t> t JOIN analytics.latest_run USING (run_id);
```
Retention: after a successful run, delete runs older than the newest 30.

### 6.2 Standard methods (`analytics/stats/core.py`) — every question uses these
| Concept | Specification |
|---|---|
| **Model fit** | `statsmodels` OLS via formula, `cov_type='HAC', cov_kwds={'maxlags': 7}` (Newey-West), sorted by date. This handles day-to-day autocorrelation in CIs. |
| **Splines** | `patsy` natural cubic regression splines `cr(x, df=k)`. Default df = 4 if n ≥ 120, else 3. |
| **Trend control** | `cr(day_index, df=4)` in every model. It absorbs seasonal and fitness drift so they don't masquerade as effects. |
| **Standard controls** | `is_weekend_night` + trend. Question-specific controls are listed in §7. |
| **Analysis sample** | Rows with `exclude_reason IS NULL` and non-null outcome and predictors. |
| **Outcomes** | `recovery_pct` (points), `ln_hrv` (report as % change: 100·(e^b − 1); display curves in ms via e^ŷ), `rhr` (bpm), `sws_pct` / `rem_pct` / `sleep_eff_pct` (percentage points), `asleep_min`, `disturbances`. Direction in `config.HIGHER_IS_BETTER` (`rhr` and `disturbances` are lower-is-better). **Always report `ln_hrv` and `rhr` alongside `recovery_pct`**, because recovery is partly computed from sleep and is circular for sleep questions. Put that caveat in `detail`. |
| **SWC** (smallest worthwhile change) | 0.2 × SD of the outcome in the analysis sample. Used for plateaus, thresholds and "meaningful" wording. |
| **Curve** | Predict on a 40-point grid over the **5th–95th percentile** of x, other covariates at reference values (continuous = median, binary = 0, trend = latest `day_index`). CI from `get_prediction(...).summary_frame()`. `n_near` = sample rows within ±5% of the x-range of each grid point. |
| **Plateau** | Smallest grid x where ŷ is within 1 SWC of the best ŷ on the grid (max or min per direction). |
| **Threshold** (drop-off) | Point where ŷ first falls more than 1 SWC below the plateau level, searching in the direction specified by the question. |
| **Uncertainty for derived quantities** (plateau, threshold, break-even) | Moving block bootstrap on the calendar spine: 7-day blocks, B = 500, refit, recompute, 2.5/97.5 percentiles. Fix the seed. |
| **Robustness** | Split the sample chronologically in halves and refit each. `robust = true` if (effects) both halves have the same sign **and** the full-sample 95% CI excludes 0; or (derived quantities) both halves' estimates fall inside the full-sample bootstrap CI. |
| **Gates** | status `insufficient_data` if n < 60, or any categorical level has < 10 rows (merge sparse levels first per question rules), or the predictor's IQR is ~0. Put the gate that failed and the current n in `detail`. |
| **Headlines** | Deterministic templates. Include the estimate, 95% CI, n, and append "(not robust)" when `robust = false`. Associational wording only. No significance adjectives. Example: *"Recovery levels off at about 7 h 25 m of sleep (95% CI 6 h 55 m – 8 h 00 m, n = 318). Below that, each extra 30 min is worth about +4 points."* |

Many questions × outcomes will produce some chance "hits". The `robust` flag and CIs are the guard. Don't add p-value-driven wording.

---

## 7. Phase 3 — Analyses (question catalogue)

Status now: ✅ runnable now · ⏳ built now but gated on check-in n · 🔒 blocked until Garmin.

| ID | Question | Status |
|---|---|---|
| S1 | Minimum sleep for top recovery (Q3) | ✅ |
| S2 | Best bedtime (Q2) | ✅ |
| S3 | Consistency vs. more sleep, and where it flips (Q4) | ✅ |
| T1 | Strain → next-day recovery (Q1, preliminary) | ✅ |
| T2 | Recovery time-course after hard days | ✅ |
| T3 | Acute:chronic load vs. HRV | ✅ |
| H1 | Illness / anomaly flags | ✅ |
| H2 | HRV trend and stability | ✅ |
| H3 | Weekday vs. weekend sleep timing ("social jet lag") | ✅ |
| L1 | Alcohol dose → HRV/RHR/sleep | ⏳ |
| L2 | Caffeine timing → sleep | ⏳ |
| L3 | Morning sunlight → sleep timing/quality | ⏳ |
| L4 | Energy/stress vs. recovery, with recall-bias check | ⏳ |
| G1 | Workout type → next-day recovery (Q1, Q5) | 🔒 |
| G2 | Morning vs. afternoon vs. evening workouts → sleep (Q6) | 🔒 |
| G3 | Workout-to-bed cutoff (Q7) | 🔒 |
| G4 | Aerobic threshold estimate (Q8) | 🔒 |
| G5 | Heat penalty (Q8) | 🔒 |
| G6 | Heat-adjusted fitness trend (Q8) | 🔒 |
| G7 | WHOOP vs. Garmin HR agreement (optional) | 🔒 |

Unless stated otherwise, every model includes the standard controls (`is_weekend_night` + trend).

### S1 — Minimum sleep for top recovery
- **Outcomes:** `recovery_pct, ln_hrv, rhr`
- **Model:** `y ~ cr(asleep_min) + strain_prev + is_weekend_night + cr(day_index, 4)`
- **Outputs:** curve (`x_var='asleep_min'`); binned means (30-min bins, merge tails to n ≥ 10); effect `plateau_min` with bootstrap CI; effect `per_30min_below_plateau` = ŷ(plateau) − ŷ(plateau − 30).
- **Headline:** see the example in §6.2.

### S2 — Best bedtime
- **Outcomes:** `recovery_pct, ln_hrv, rhr, sws_pct, rem_pct`
- **Two models, both stored** (curve `series`):
  - `total`: `y ~ cr(bedtime_min) + strain_prev + controls`. The full effect of going to bed at that time, including the sleep it costs.
  - `direct`: the same `+ cr(asleep_min, 3)`. The effect of timing at equal sleep duration.
- **Outputs:** curves; binned means in 30-min bedtime bins (label as clock times, e.g. "23:00–23:30"); effect `best_window_start` / `best_window_end` = range of bedtime where ŷ is within 1 SWC of the best (bootstrap CI on both ends).
- **Headline:** name the best window and how many points a bedtime 60 min later costs (from the `total` curve).

### S3 — Consistency vs. more sleep
- **Outcomes:** `recovery_pct, ln_hrv, rhr`
- **Model:** `y ~ cr(asleep_min, 3) + bedtime_dev + bedtime_dev:asleep_c + strain_prev + controls`, where `asleep_c` = `asleep_min` − median.
- **Derived — break-even table:** for S ∈ {6.0, 6.5, 7.0, 7.5, 8.0, 8.5} h and dev ∈ {30, 60} min, find the smallest m ∈ [0, 120] (step 5) such that ŷ(S + m, dev) ≥ ŷ(S, 0). NULL means no amount of extra sleep up to 2 h offsets the irregularity. Store as effects `breakeven_S{h}_dev{d}` with bootstrap CIs.
- **Derived — flip point:** the smallest S where `breakeven_S_dev30` is NULL or > 60 min, i.e. where consistency starts beating extra sleep. Bootstrap CI.
- **Sensitivity:** repeat with `midpoint_dev` in place of `bedtime_dev`. Store under `question_id='S3_midpoint'`.
- **Headline:** *"At ~6.5 h of sleep, 15 extra minutes outweighs a 30-min later bedtime. Above ~7 h 45 m, keeping your usual bedtime matters more."* (Fill in from numbers.)

### T1 — Strain → next-day recovery (preliminary until G1)
- **Outcomes:** `recovery_pct, ln_hrv, rhr`
- **Models:**
  - `total`: `y ~ cr(strain_prev, 3) + strain_prev2 + controls`
  - `direct`: the same `+ cr(asleep_min, 3)`. Sleep is a mediator: hard days may change sleep.
- **Outputs:** curves over `strain_prev`; effects for +5 strain from the median (lag 1) and the `strain_prev2` coefficient (lag 2).
- **Caveat in `detail`:** WHOOP strain mixes all activity; workout type comes in G1.

### T2 — Recovery time-course after hard days
- Hard day = `day_strain` ≥ personal 85th percentile. For k = 1…4 days after a hard day, compute mean `hrv_z` and `rhr_dev` on hard-day-plus-k rows vs. all other rows (block-bootstrap CIs).
- **Outputs:** curve with x = k; effect `days_to_baseline` = the first k where the difference is within 1 SWC of 0.

### T3 — Acute:chronic load
- **Outcomes:** `ln_hrv, rhr, recovery_pct`
- **Model:** `y ~ cr(acwr, 3) + controls`
- **Outputs:** curve; effect `acwr_threshold` = the smallest ACWR > 1 where ŷ drops more than 1 SWC below the plateau (bootstrap CI).
- In Phase 4, add a Garmin-load version (`question_id='T3_garmin'`).

### H1 — Anomaly flags (descriptive)
Daily `anomaly_count` from features. A dashboard card lists days with `anomaly_count ≥ 2`. Once the `sick` tag has ≥ 5 occurrences, add an effect: share of sick days preceded by `anomaly_count ≥ 2` within 2 days (with CI). No model before that.

### H2 — HRV trend and stability (descriptive)
Time series of `ln_hrv_mean7` (display in ms) and `ln_hrv_cv7`. Flag stretches where the 7-day mean is falling and CV is rising (both beyond 1 SWC vs. the prior 28 days).

### H3 — Social jet lag
Effect: mean `midpoint_min` on weekend nights minus weekday nights, with block-bootstrap CI, overall and by month (curve with x = month). Also the effect of the Sunday→Monday night's `bedtime_dev` on Monday `recovery_pct`.

### L1 — Alcohol (gated)
- **Gate:** ≥ 45 check-in days and ≥ 8 days with ≥ 1 drink.
- **Predictor:** `C(alcohol_cat)` with 0 / 1 / 2 / 3+ (merge levels until each has ≥ 8 days).
- **Outcomes:** `ln_hrv, rhr, recovery_pct, sws_pct, rem_pct, sleep_eff_pct`
- **Controls:** `strain_prev` + standard.
- **Effects:** per level vs. 0.

### L2 — Caffeine timing (gated)
- **Gate:** ≥ 45 caffeine days and IQR(`caffeine_to_bed_h`) ≥ 2 h.
- **Model:** among caffeine days, `y ~ cr(caffeine_to_bed_h, 3)` (linear if n < 60) `+ caffeine_servings + controls`.
- **Outcomes:** `sleep_eff_pct, sws_pct, asleep_min, disturbances, ln_hrv`
- **Effect:** `caffeine_cutoff_h` via the threshold rule.
- **Caveat:** `caffeine_last` is censored at ≤ 8 and ≥ 19.

### L3 — Morning sunlight (gated)
- **Gate:** ≥ 45 check-in days, each level with ≥ 8 days (merge 0 + 1 if sparse).
- **Model:** `y ~ C(am_sunlight) + controls`
- **Outcomes:** `bedtime_min` (that night), `sleep_eff_pct, asleep_min`

### L4 — Energy / stress and recall bias (gated)
The entry on wake day D describes day D−1. Compute:
- (a) correlation of `energy` with `recovery_pct` of row D−1 (the recovery at the start of the day being described; the intended relationship)
- (b) correlation with `recovery_pct` of row D (the recovery Jack saw just before answering; contamination)

Use block-bootstrap CIs. If (b) > (a) with non-overlapping CIs, the headline says ratings appear influenced by the morning score. Same for `stress`.

### G1–G7 — see §8.

---

## 8. Phase 4 — Garmin (blocked) 🛑

Don't invent a Garmin ingestion format. When Garmin data exists, inspect it, propose a mapping to the contract below, and 🛑 wait for Jack's OK. Until then, `questions/garmin.py` writes `status='blocked'` findings.

### 8.1 Target contract (views in `core`, however the raw data arrives)
- **`core.garmin_activity`**: `activity_id, start_ts, end_ts, tz_offset, sport` (normalized: `run, trail_run, treadmill_run, ride, indoor_ride, hike, walk, strength, other`), `duration_s, moving_s, distance_m, elev_gain_m, avg_hr, max_hr, avg_speed_mps, training_load, aerobic_te, anaerobic_te, hr_source ('wrist'|'strap'|null), start_lat, start_lon, is_indoor, has_samples, has_rr`
- **`core.garmin_sample`** (per second): `activity_id, ts, elapsed_s, hr, speed_mps, distance_m, altitude_m, cadence`
- **`core.garmin_rr`** (beat-to-beat, strap only): `activity_id, ts, rr_ms`

Check whether RR intervals are present in strap-recorded FIT files. If they aren't, tell Jack the watch may need HRV/RR logging enabled (model-dependent) and that G4's DFA method needs it. Wrist optical RR is **not** valid for DFA.

### 8.2 Features added to `daily_features` (exposure window = activities ending between wake of row D−1 and sleep onset of row D)
- `n_sessions, total_duration_min, total_load`
- `main_session_category`: category of the highest-load session, or `rest` if no session ≥ 15 min
- `main_session_start_hour`
- `last_session_end_to_bed_h`: `sleep_onset(D)` − end of the last session
- `last_session_hard`: boolean

**Intensity:** use the Z2 ceiling HR = the G4 AeT estimate once available (fallback: 80% of HRmax, where HRmax = 99th percentile of per-second HR over 12 months). A session is `hard` if ≥ 15 min or ≥ 20% of its duration is above the ceiling. `long` = duration ≥ 90 min.

**Categories:** `run_easy, run_hard, run_long, ride, hike, strength, other, rest`. Print counts. Merge any category with < 10 sessions into `other`. Tunable in config.

### 8.3 Questions
- **G1 — type → next-day recovery.** `y ~ C(main_session_category, ref='rest') + total_load + cr(asleep_min,3) + controls` for `ln_hrv, rhr, recovery_pct`, plus lag-2 version with day-before-yesterday category. Headline names the category with the largest dip. Also redo T2's time-course per category.
- **G2 — time of day → sleep.** Among days with a session: `C(tod)` with morning (< 12:00), afternoon (12–17), evening (≥ 17), reference = morning. Controls: `total_load`, `last_session_hard` + standard. Outcomes: `sleep_eff_pct, sws_pct, rem_pct, asleep_min, bedtime_min, disturbances, ln_hrv, rhr`.
- **G3 — workout-to-bed cutoff.** Among days with a session ending within 12 h of bed: `y ~ cr(last_session_end_to_bed_h, 3) * last_session_hard + total_load + controls` (drop the interaction if either group has n < 30). Effect `cutoff_h` per series (`hard`/`easy`) = the largest hours value below which ŷ falls > 1 SWC under the plateau. Outcomes as in G2.
- **G4 — aerobic threshold.**
  - **Primary, DFA-α1** (strap sessions with RR only): 2-min windows stepped every 5 s. Drop windows with > 5% artifacts (RR outside 300–2000 ms or > 20% change from the previous beat). α1 uses box sizes 4–16 beats. Per session, regress α1 on window-mean HR and take the HR where α1 = 0.75, only if the session's α1 range brackets 0.75. Report the rolling median of the last 5 valid sessions with its range.
  - **Secondary, Pa:HR decoupling** (runs ≥ 60 min, steady, drop first 10 min, outdoor dew point < 15 °C): EF = speed/HR per half, decoupling % = (EF₁ − EF₂)/EF₁ × 100. Bands: < 3.5% below AeT, 3.5–5% ≈ AeT, > 5% above. AeT proxy = the highest avg HR among qualifying runs with decoupling ≤ 5% in the last 60 days.
  - Store both as effects with method labels. The headline states which method it comes from.
- **G5 — heat penalty.** Easy outdoor runs: dew point at the activity's start location (fetch via `weather.py`), interpolated to the activity midpoint. Model `avg_hr ~ avg_speed_mps + elev_gain_per_km + cr(dewpoint_c, 3) + cr(day_index, 4)`. Curve of HR penalty vs. dew point relative to 10 °C (50 °F); effect: bpm per +5 °F dew point above 60 °F. Also model decoupling vs. dew point.
- **G6 — fitness trend ("how in shape am I").** From the G5 model: predicted HR at a reference pace (median easy pace, last 12 months) and reference dew point 10 °C, over time (curve x = date). Effects: change vs. 3, 6 and 12 months ago with CIs. Also chart Garmin's VO2max estimate if the data includes it (a secondary reference, not ground truth).
- **G7 — device agreement (optional).** Match WHOOP and Garmin workouts by ≥ 80% time overlap. Bland–Altman on avg HR (bias and 95% limits of agreement), split by `hr_source`.

**Display units:** pace in min/mi, temperature in °F. Store SI.

---

## 9. Phase 5 — Metabase

One collection, **"Wearables Analytics"**. Every card is a native SQL question over `analytics.latest_*` views or `analytics.daily_features`. Save each card's SQL in `metabase/cards/<dashboard>/<card>.sql`, with a header comment giving chart type, x/y, and series.

If A6 found API credentials, **ask Jack before creating anything via the API**. Otherwise write `metabase/README.md` with manual steps.

| Dashboard | Cards |
|---|---|
| Sleep & Recovery | Headline cards (S1–S3 findings); S1 curve (yhat + CI lines) + binned bars; S2 `total`/`direct` curves + bedtime bins; S3 break-even table |
| Training Load | T1 curves; T2 time-course; T3 ACWR curve; daily strain with 7/28-day averages; G1 (when unblocked) |
| Daily Habits | Check-in progress card ("N / 45 days logged"); L1–L4 findings with status badges; curves when `ok` |
| Fitness & Heat | G4 threshold history; G5 heat curve; G6 fitness trend |
| Body Signals | H2 HRV 7-day mean + CV; RHR vs. baseline; H1 anomaly list; H3 weekday/weekend midpoint |
| Data Quality | Latest run status and time; findings by status; WHOOP/check-in/weather coverage per week; rows excluded by reason |

Each dashboard shows `insufficient_data` and `blocked` findings with their `detail` gate text, so Jack can see what's pending and why.

---

## 10. Phase 6 — Scheduling, tests, acceptance

### Scheduling
Run `python -m analytics.run --all` after the daily WHOOP pull, wherever A5 says jobs live. Order: weather → features → models. The `model_run` row goes `running` → `ok`/`failed` with the error text. A nonzero exit on failure. A failed run never becomes `latest`.

### Unit tests (required)
- `bedtime_min` wrap: 23:30 → 330, 01:00 → 420, 18:00 → 0
- Calendar-based lags: a missing day yields NULL `strain_prev`, not the value from two days back
- Rolling baselines exclude the current day and respect min-count rules
- Check-in alignment: morning submission → correct `wake_day`/`log_day`; duplicate check-ins resolved to the latest
- `plateau` / `threshold` / `breakeven` on hand-built curves with known answers
- Block bootstrap is reproducible with a fixed seed
- DFA-α1 on synthetic series: white noise ≈ 0.5, 1/f noise ≈ 1.0 (±0.1)
- Decoupling on a synthetic run with known drift

### Synthetic recovery test (required)
Generate 365 synthetic days with known structure: recovery plateau at 450 min of sleep, best bedtime 22:45, a −6-point effect of `strain_prev` above 15, AR(1) noise. Run the full pipeline against a temp schema. The estimated plateau and bedtime window must contain the true values within their CIs.

### Acceptance (real data)
- `daily_features` covers the full WHOOP range and matches the NOTES.md spot checks
- One successful run produces `ok` findings for S1–S3, T1–T3 and H1–H3; `insufficient_data` for L1–L4 (with the current n in `detail`); `blocked` for G1–G7
- The headlines read correctly and sensibly to Jack
- Rerunning the same day produces identical numbers (fixed seeds)

🛑 Send Jack the list of headlines from the first real run before building dashboards.

---

## 11. Backlog — ask Jack first (do not implement unprompted)
- Bot tweak: replace free-text tags with a fixed keyboard (`sick, travel, late_meal, nap, …`) and add a "last meal time" step. Meal timing is the biggest missing sleep confounder.
- Bot tweak: ask `energy`/`stress` before Jack opens WHOOP, or move them to an evening prompt, if L4 shows recall bias.
- Garmin daily HR / sleep as a second opinion on WHOOP sleep staging.
- Marathon (Jan 30, 2027) taper/load view once G1/T3_garmin exist.

---

## Appendix A — Existing WHOOP schema (migration `003_whoop`, do not modify)

```sql
-- 003_whoop: raw landing table + typed views (PLAN.md section A)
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
