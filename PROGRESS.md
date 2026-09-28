# Progress

Tracks what's actually built against PLAN.md. Newest first.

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
