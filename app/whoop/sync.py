"""WHOOP v2 ingestion: OAuth, paged fetch, upsert into raw.whoop_record (PLAN.md section A).

  python app/whoop/sync.py bootstrap          one-time: consent in browser, store tokens
  python app/whoop/sync.py recent [days=3]    incremental (cron: every 30 min)
  python app/whoop/sync.py backfill 2023-01-01
"""

import datetime as dt
import json
import logging
import os
import secrets
import sys
import time
import urllib.parse

import httpx
import psycopg
from dotenv import load_dotenv

load_dotenv()
CLIENT_ID = os.environ["WHOOP_CLIENT_ID"]
CLIENT_SECRET = os.environ["WHOOP_CLIENT_SECRET"]
DSN = os.environ["DATABASE_URL"]
REDIRECT_URI = os.getenv("WHOOP_REDIRECT_URI", "https://localhost/callback")

API = "https://api.prod.whoop.com/developer"
AUTH_URL = "https://api.prod.whoop.com/oauth/oauth2/auth"
TOKEN_URL = "https://api.prod.whoop.com/oauth/oauth2/token"
SCOPES = ("read:recovery read:cycles read:sleep read:workout read:profile "
          "read:body_measurement offline")

# kind -> (path, function giving the primary key from a record)
KINDS = {
    "cycle": ("/v2/cycle", lambda r: r["id"]),
    "sleep": ("/v2/activity/sleep", lambda r: r["id"]),
    "recovery": ("/v2/recovery", lambda r: r["cycle_id"]),  # recoveries have no id of their own
    "workout": ("/v2/activity/workout", lambda r: r["id"]),
}

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("whoop")


def post_token(data: dict) -> dict:
    r = httpx.post(TOKEN_URL, data={**data, "client_id": CLIENT_ID,
                                   "client_secret": CLIENT_SECRET}, timeout=30)
    r.raise_for_status()
    return r.json()


def store(conn, tok: dict):
    conn.execute(
        "INSERT INTO ops.oauth_token (provider, access_token, refresh_token, expires_at) "
        "VALUES ('whoop', %s, %s, now() + %s * interval '1 second') "
        "ON CONFLICT (provider) DO UPDATE SET access_token = EXCLUDED.access_token, "
        "refresh_token = EXCLUDED.refresh_token, expires_at = EXCLUDED.expires_at, updated_at = now()",
        (tok["access_token"], tok["refresh_token"], tok["expires_in"]))


def bootstrap():
    """Consent once by hand: the redirect lands on a dead page, paste ?code= from the bar."""
    url = AUTH_URL + "?" + urllib.parse.urlencode({
        "client_id": CLIENT_ID, "redirect_uri": REDIRECT_URI, "response_type": "code",
        "scope": SCOPES, "state": secrets.token_hex(4)})  # WHOOP requires state of exactly 8 chars
    print("Open this, consent, then copy the `code` query param from the address bar:\n\n" + url + "\n")
    code = input("code: ").strip()
    tok = post_token({"grant_type": "authorization_code", "code": code,
                      "redirect_uri": REDIRECT_URI})
    with psycopg.connect(DSN) as conn:
        store(conn, tok)
    print("stored in ops.oauth_token")


def access_token() -> str:
    """Refresh if within 5 min of expiry. FOR UPDATE: each refresh invalidates the old
    refresh token, so two concurrent refreshes would lock us out."""
    with psycopg.connect(DSN) as conn:
        row = conn.execute("SELECT access_token, refresh_token, expires_at < now() + interval '5 min' "
                           "FROM ops.oauth_token WHERE provider = 'whoop' FOR UPDATE").fetchone()
        if not row:
            sys.exit("no whoop token — run `sync.py bootstrap` first")
        token, refresh, stale = row
        if not stale:
            return token
        log.info("refreshing access token")
        tok = post_token({"grant_type": "refresh_token", "refresh_token": refresh,
                          "scope": "offline"})
        store(conn, tok)
        return tok["access_token"]


def fetch(kind: str, start: dt.datetime, end: dt.datetime):
    """Yield every record of one kind in the window, following next_token."""
    path, _ = KINDS[kind]
    headers = {"Authorization": "Bearer " + access_token()}
    params = {"start": start.isoformat().replace("+00:00", "Z"),
              "end": end.isoformat().replace("+00:00", "Z"), "limit": 25}
    with httpx.Client(base_url=API, headers=headers, timeout=30) as http:
        while True:
            r = http.get(path, params=params)
            if r.status_code == 429:
                wait = int(r.headers.get("X-RateLimit-Reset", 60))
                log.warning("rate limited, sleeping %ss", wait)
                time.sleep(wait)
                continue
            r.raise_for_status()
            body = r.json()
            yield from body["records"]
            if not body.get("next_token"):
                return
            params["nextToken"] = body["next_token"]


UPSERT = """
INSERT INTO raw.whoop_record (kind, id, updated_at, payload) VALUES (%s, %s, %s, %s)
ON CONFLICT (kind, id) DO UPDATE
  SET payload = EXCLUDED.payload, updated_at = EXCLUDED.updated_at, fetched_at = now()
  WHERE raw.whoop_record.updated_at < EXCLUDED.updated_at"""


def sync(job: str, since: dt.date):
    start = dt.datetime.combine(since, dt.time(), tzinfo=dt.timezone.utc)
    end = dt.datetime.now(dt.timezone.utc)
    with psycopg.connect(DSN, autocommit=True) as conn:
        run_id = conn.execute("INSERT INTO ops.job_run (job) VALUES (%s) RETURNING run_id",
                              (job,)).fetchone()[0]
        try:
            n = 0
            for kind, (_, key) in KINDS.items():
                for rec in fetch(kind, start, end):
                    n += conn.execute(UPSERT, (kind, str(key(rec)), rec["updated_at"],
                                               json.dumps(rec))).rowcount
                log.info("%s done (%d rows upserted so far)", kind, n)
            conn.execute("UPDATE ops.job_run SET status = 'ok', finished_at = now(), "
                         "rows_upserted = %s WHERE run_id = %s", (n, run_id))
            log.info("%s: %d rows upserted since %s", job, n, since)
        except Exception as e:
            conn.execute("UPDATE ops.job_run SET status = 'failed', finished_at = now(), "
                         "error = %s WHERE run_id = %s", (repr(e), run_id))
            raise


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "recent"
    arg = sys.argv[2] if len(sys.argv) > 2 else None
    if cmd == "bootstrap":
        bootstrap()
    elif cmd == "recent":  # 3 days every 30 min; 14 nightly, to catch WHOOP rescoring
        days = int(arg or 3)
        sync(f"whoop_recent_{days}d", dt.date.today() - dt.timedelta(days=days))
    elif cmd == "backfill":
        sync("whoop_backfill", dt.date.fromisoformat(arg))
    else:
        sys.exit(__doc__)
