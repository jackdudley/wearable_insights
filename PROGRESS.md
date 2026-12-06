# Progress

Tracks what's actually built against PLAN.md. Newest first.

## 2026-09-28 — Statistics layer (ANALYTICS_PLAN.md phases 0-3, SQL)

Done:
- `migrations/007_stats.sql` — `analytics.model_day`, `model_var` (materialized), `stat_summary`,
  `stat_corr`, `stat_pcorr`, `stat_dose`, `stat_contrast`, `stat_top`. Applied.
- `dashboards/f_stats.sql` — 13 cards, one per question, "Answers" tab.
- `tests/test_stats.py` — every statistic recomputed in plain Python and compared: Pearson,
  Spearman-on-average-ranks, the effective-n shrink, the Fisher interval, the partial-correlation
  formula, bin membership, the Welch contrast. Passes. `test_daily.py` still passes.

Not the Python/statsmodels engine ANALYTICS_PLAN.md specs. Six generic views over one long-format
table answer every pairwise question at once, and Metabase reads them directly. Deliberately absent:
splines (quintile bins instead), HAC standard errors (lag-1 design effect instead), block bootstrap
(no CI on a plateau), multivariate control sets (one control at a time). The plan's §6-§8 stand for
the work that genuinely needs them — G4's DFA-a1 above all.

**Assumption A1 holds exactly**: `core.whoop_cycle.start_ts` equals that night's sleep onset to the
minute on all 338 rows, so `day_strain` on row D lands *after* recovery D. Every exposure in
`model_day` is therefore lagged to D-1. Row = wake date, the frame ANALYTICS_PLAN 5.4 asks for,
which is the other way round from `analytics.daily` (day D's exposures beside D+1's outcomes).

**`analytics.model_var` is materialized and nothing refreshes it yet.** Every stats view read
`analytics.daily` two or three times, at ~3 s a rebuild, so a card took 10-22 s; as a 9968-row table
it is 40-140 ms. `REFRESH MATERIALIZED VIEW analytics.model_var;` belongs on the same cron line as
`sync.py recent`. Card 13 of `f_stats.sql` shows the staleness until then.

Two fixes worth remembering:
- `ntile(5)` splits a run of equal x values across two bins, so the labels overlapped ("1 - 2" next
  to "2 - 4"). Now `width_bucket` on the quintile edges — uneven bins, honest boundaries.
- Scaling effects by IQR silently zeroed every rare yes/no exposure: `late_session` fires on 16% of
  days, IQR 0, so the largest actionable finding in the data reported as 0.00. `swing` falls back to
  the 5-95 range when the IQR is 0.

What the year of data says, all of it association and none of it randomised:
- Yesterday's strain is the strongest signal on every outcome: recovery 75% after the easiest fifth
  of days, 54% after the hardest (-14.6 points per IQR, CI -17.7 to -11.2, n = 333).
- Sleep plateaus at about 7 h 15 m. Below it, recovery falls ~15 points; above it, nothing.
- Bedtime is flat from 20:23 to 23:54 and 15 points lower after. About a third of that is the sleep
  it costs (r -0.33 raw, -0.21 holding duration fixed), two thirds the timing.
- Q4 has an answer: under 7 h, ragged bedtimes cost ~16 points; over 8 h they cost nothing.
- A session ending within 3 h of bed: -11.9 recovery points (CI -17.8 to -5.8). Confounded with
  bedtime, not yet with it held fixed.
- One hard day costs one day. hrv_z -0.74 the next morning, back above average by day 2-3.
- ACWR reads backwards (higher = better recovery) and is left on the dashboard as a warning: you
  train when you already feel good.

Blocked, unchanged: Q5/Q6 (workout type and time of day) need Garmin, Q8 needs pace/HR samples and
RR intervals. L1-L4 need journal days -- 1 so far, gate is ~45.

## 2026-09-27 — Day model (PLAN.md section D)

Done:
- `migrations/005_daily.sql` — `core.session`, `analytics.daily`, `analytics.flags`. Applied.
  `analytics.daily` is verbatim from PLAN.md. `core.session` is the WHOOP-only half: no
  `core.activity`/`core.workout_match` until section B, so the Garmin arm arrives later as a
  `UNION ALL` plus the `NOT EXISTS` dedupe — column list is already its shape.
- `tests/test_daily.py` — exposures, lag columns, baseline warm-up, spine completeness. Passes.
  Its journal fixture sits on a real date (2026-09-20) inside the WHOOP range on purpose: a
  1999 date would stretch `generate_series` by ~9k rows, since the spine starts at
  `min(core.whoop_day.day)`.

340 rows, 2025-10-23 → 2026-09-27, no gaps. 471 sessions (475 WHOOP workouts minus unscored
and sub-10-minute). `recovery_next` equals the next row's `recovery_pct` for every day — checked
as a join, not by eye. `hrv_z` is NULL for the first 17 days (14 needed in a 28-day window, and
the early data has gaps) and populated for 321 days after. `analytics.flags` fires 159 times:
82 `hrv_low_7d`, 43 `hrv_down_rhr_up`, 18 `rhr_very_high`, 16 `hrv_very_low`.

183 ms for a full scan of the view — slower than the plan's ~45 ms guess at ~120 days, still
far from needing a materialized view. Revisit if a dashboard tab feels slow.

`metabase_ro` reads all three without extra grants; migration 004's default privileges covered
them. Section F's four dashboard tabs are now unblocked.

Deferred: `load_srpe` is NULL everywhere — RPE prompts need section B's sessions. `nap_min`
comes from WHOOP naps only.

## 2026-09-27 — Metabase wiring (PLAN.md section F, partial)

Done:
- `migrations/004_metabase_ro.sql` — `metabase_ro` login, `USAGE` + `SELECT` on `core` and
  `analytics`, default privileges so later tables are covered. Applied. Verified from inside
  the container: reads `core.whoop_day` (338 rows), gets `permission denied for schema raw`.
  The `core.whoop_*` views still work because a view runs with its owner's rights.
- `metabase` database created in `postgres-main` — its own app database, not the H2 default
  file, so dashboards survive a container rebuild.
- `docker_compose.yaml` — `metabase` service: app DB at `db:5432` (container-to-container, so
  the broken host port forward is irrelevant), bound to `127.0.0.1:3000`, `-Xmx1g`.
  App DB reuses `myuser` deliberately: one less secret on a laptop, split it when hosted.
- `METABASE_RO_PASSWORD` generated into `.env`, applied with `ALTER ROLE`. Not in git;
  migration 004 creates the login without a password and says where to get one.

Metabase is up at `http://localhost:3000` — "Initialization COMPLETE", `/api/health` returns
`{"status":"ok"}`. `db` resolves to 192.168.97.2 inside the container, so the compose network
is fine and no IP hardcoding was needed there.

**Root cause of the OrbStack mess: `network_proxy: auto`.** DNS inside the VM was dead for
everything, not just `proxy.orb.internal` — `getent hosts google.com` failed from a container,
which is why nothing could be pulled. Fix: `orbctl config set network_proxy none`, then
`orbctl stop && orbctl start`. Valid values are `auto`/`none`/a URL; `false` is rejected with
`invalid proxy URL`. `orb restart` takes a *machine* name and just prints help for the engine.
WireGuard runs on this laptop and is the usual trigger for this class of fault — if pulls break
again, check `orbctl config get network_proxy` before anything else.

**Same proxy was breaking `localhost:5432`, not OrbStack's port forwarding.** It works now, so
`DATABASE_URL` uses `localhost` again in `.env` and `.env.example`; a recreated container no
longer changes the address the bot and sync depend on.

**Still use `--no-recreate` on `up`.** The running container is `postgres:latest` (18.6) while
the compose file says `postgres:18`.

`tests/test_whoop_views.py` fixtures moved to 1999 dates. They were on 2026-09-20, which the
backfill then filled with a real sleep; `core.whoop_day` is `DISTINCT ON (wake date)`, so the
real row won the tie-break and the fixture silently vanished from the view. Passes again, and
the 1502 real rows are untouched.

Still to do here: the data connection has to be added in the UI by hand (host `db`, db `mydb`,
user `metabase_ro`), and all four dashboard tabs. `analytics.daily` now exists (section D above).

## 2026-09-27 — WHOOP ingestion scaffold (PLAN.md section A)

Done:
- `migrations/003_whoop.sql` — `raw.whoop_record`, `core.tz()`/`core.local_ts()`, views
  `core.whoop_cycle / _sleep / _recovery / _workout / _day`. Verbatim from PLAN.md. Applied.
- `app/whoop/sync.py` — OAuth bootstrap, refresh (`FOR UPDATE`, 5-min margin), paged fetch
  of all four endpoints with 429 back-off, upsert guarded on `updated_at`, `ops.job_run`
  row per run. CLI: `bootstrap` / `recent [days]` / `backfill YYYY-MM-DD`.
  One module, not the plan's three files.
- `tests/test_whoop_views.py` — WHOOP-shaped payloads through the real views: wake-date
  anchoring across the -05:00 offset, naps excluded, calibrating recovery dropped,
  stale re-fetch ignored. Passes.

Live and backfilled. Bootstrap OAuth done (tokens in `ops.oauth_token`), `whoop_backfill`
upserted 1502 rows in one `ok` run: 342 cycles, 338 recoveries, 347 sleeps, 475 workouts.
`core.whoop_day` has 338 days, 2025-10-23 → 2026-09-27 — that's the strap's whole history,
not a truncated pull.

Redirect-URI gotchas during bootstrap: WHOOP rejects `http` unless the host ends in
`localhost`, and rejects any URI not registered on the app verbatim. Registered
`http://localhost:8080/callback`; nothing listens on it, the code just comes from the
address bar.

**In progress: scheduling.** Nothing automated yet — running `sync.py recent` by hand is
fine until this leaves the laptop. Next is the two cron lines (`recent` every 30 min,
`recent 14` at 03:30 for WHOOP's after-the-fact rescoring); `app/scheduler.py` and the 36 h
staleness alert stay with section H.

Spot-checked against the WHOOP app and the numbers match, so section A's "done when" is
met apart from the three consecutive nightly syncs, which need the cron above.

## 2026-09-27 — Telegram journal bot (PLAN.md section C)

Done:
- `migrations/002_journal.sql` — `core.tag_vocab` (4 seeded tags), `core.journal_day`,
  `core.journal_tag`, `core.session_rpe`. Applied.
- `app/journal/bot.py` — the 7-step check-in, one message edited in place. Every
  callback carries its date, so answering after midnight still files correctly.
  Progressive upsert per tap; skipped question stays NULL. `/checkin`, `/edit
  YYYY-MM-DD`, `/note`, `/skip`. JobQueue: 21:30 check-in, 09:00 reminder if
  yesterday has no `completed_at`. Sender allowlisted to one user id.
- `tests/test_journal_flow.py` — walks the flow against the real DB, no Telegram.
- `.venv` (python-telegram-bot 22.5, psycopg 3, python-dotenv), `.env.example`, `.gitignore`.

Bug the test caught: setting caffeine back to 0 violated
`CHECK (caffeine_servings > 0 OR caffeine_last IS NULL)` because the code cleared
`caffeine_last` in a *second* statement. Both now happen in one write.

Live and verified end to end: token added, bot polling, first real check-in
(2026-09-27) wrote a complete row — all six fields, note, `completed_at` — in
69 s. Tag buttons render and toggle correctly (checked separately); that day
just has no tags because none were tapped.

httpx logged the bot token in its request URLs; that logger is now WARNING-only.

Deferred: RPE prompts need `core.session`, which needs Garmin/WHOOP (A, B).
LLM tag suggestions are section G. No "editable until noon next day" window.

**Port forwarding is broken.** `localhost:5432` accepts TCP but the Postgres
handshake times out and the server logs nothing — OrbStack's forward is dead
even after a container restart. `docker exec psql` works, and the container IP
(`192.168.97.2`) works, so `.env` uses the IP. That IP can change if the
container is recreated; re-check with `docker inspect postgres-main`.

## 2026-09-27 — Postgres initialization (PLAN.md section H)

Done:
- `migrations/001_init.sql` — schemas `raw`, `core`, `analytics`, `ops`; tables
  `ops.oauth_token`, `ops.hr_config`, `ops.job_run`; `hr_config` seeded with the
  plan's values (hr_max 214, hr_rest 51, lthr 188).
- Applied to the running `postgres-main` container, db `mydb`.
- `ALTER DATABASE mydb SET timezone TO 'America/Chicago'` (plan says db `health`;
  this compose file uses `mydb`). Run separately — `ALTER DATABASE` can't live in
  a migration that runs inside a transaction.

Verified: 5 schemas present, 3 ops tables present, hr_config has 1 row,
`show timezone` = America/Chicago. Data persists — the volume mounts
`/var/lib/postgresql` and PGDATA is `/var/lib/postgresql/18/docker`, inside it.

Known gaps / to fix before this leaves the laptop:
- Credentials are `myuser`/`mypassword` and the port publishes on `0.0.0.0:5432`.
  Bind `127.0.0.1:5432:5432` and move the password to `.env`.
- No backups, no read-only Metabase user, no migration runner (dbmate) yet.

Not started: all of A–G. Next per PLAN.md 0.5 is the journal bot (C) + rest of H.

Note: `\dt` alone shows nothing because `search_path` is `"$user", public`.
Use `\dt ops.*` or `\dt *.*`. Left unchanged deliberately — app code should
schema-qualify.
