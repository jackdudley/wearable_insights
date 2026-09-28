"""Feeds WHOOP-shaped payloads through the real views. Run: .venv/bin/python tests/test_whoop_views.py"""
import datetime as dt
import json
import os
import sys

os.environ.setdefault("WHOOP_CLIENT_ID", "x")
os.environ.setdefault("WHOOP_CLIENT_SECRET", "x")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app", "whoop"))
import psycopg
from dotenv import load_dotenv
load_dotenv()
import sync  # noqa: E402

CYCLE = 8888888888  # sentinel ids, cleaned up at the end
SLEEP = "00000000-0000-4000-8000-000000000001"
NAP = "00000000-0000-4000-8000-000000000002"
WORKOUT = "00000000-0000-4000-8000-000000000003"
OFF = "-05:00"
# 1999 dates on purpose: core.whoop_day is DISTINCT ON (wake date), so a fixture sharing a
# date with real backfilled sleep would lose the tie-break and disappear.

sleep = {"id": SLEEP, "cycle_id": CYCLE, "nap": False, "score_state": "SCORED",
         "updated_at": "1999-01-20T13:00:00.000Z",
         "start": "1999-01-20T04:30:00.000Z", "end": "1999-01-20T12:30:00.000Z",
         "timezone_offset": OFF,
         "score": {"respiratory_rate": 14.2, "sleep_performance_percentage": 88,
                   "sleep_efficiency_percentage": 93.5,
                   "stage_summary": {"total_in_bed_time_milli": 28_800_000,
                                     "total_light_sleep_time_milli": 14_400_000,
                                     "total_slow_wave_sleep_time_milli": 5_400_000,
                                     "total_rem_sleep_time_milli": 6_000_000,
                                     "disturbance_count": 3},
                   "sleep_needed": {"baseline_milli": 28_000_000, "need_from_sleep_debt_milli": 600_000,
                                    "need_from_recent_strain_milli": 300_000,
                                    "need_from_recent_nap_milli": 0}}}
nap = {**sleep, "id": NAP, "nap": True}
recovery = {"cycle_id": CYCLE, "sleep_id": SLEEP, "score_state": "SCORED",
            "updated_at": "1999-01-20T13:00:00.000Z",
            "score": {"user_calibrating": False, "recovery_score": 61, "resting_heart_rate": 52,
                      "hrv_rmssd_milli": 44.8, "spo2_percentage": 96.5, "skin_temp_celsius": 33.4}}
cycle = {"id": CYCLE, "start": "1999-01-20T12:30:00.000Z", "end": None, "timezone_offset": OFF,
         "score_state": "SCORED", "step_count": 9001, "updated_at": "1999-01-20T23:00:00.000Z",
         "score": {"strain": 12.34, "kilojoule": 8200.5}}
workout = {"id": WORKOUT, "start": "1999-01-20T22:00:00.000Z", "end": "1999-01-20T23:00:00.000Z",
           "timezone_offset": OFF, "sport_name": "running", "score_state": "SCORED",
           "updated_at": "1999-01-20T23:30:00.000Z",
           "score": {"strain": 9.5, "average_heart_rate": 148, "max_heart_rate": 178}}

conn = psycopg.connect(os.environ["DATABASE_URL"], autocommit=True)
q = lambda sql, p=(): conn.execute(sql, p).fetchone()


def put(kind, rec):
    return conn.execute(sync.UPSERT, (kind, str(sync.KINDS[kind][1](rec)),
                                      rec["updated_at"], json.dumps(rec))).rowcount


def clean():
    conn.execute("DELETE FROM raw.whoop_record WHERE id = ANY(%s)",
                 ([str(CYCLE), SLEEP, NAP, WORKOUT],))


clean()
for kind, rec in [("sleep", sleep), ("sleep", nap), ("recovery", recovery),
                  ("cycle", cycle), ("workout", workout)]:
    assert put(kind, rec) == 1, kind

# re-posting the same updated_at is a no-op; a newer one wins
assert put("cycle", cycle) == 0
assert put("cycle", {**cycle, "updated_at": "1999-01-21T00:00:00.000Z",
                     "score": {**cycle["score"], "strain": 13.0}}) == 1
assert q("SELECT day_strain FROM core.whoop_cycle WHERE cycle_id = %s", (CYCLE,))[0] == 13

day = q("SELECT day, sleep_onset, wake_time, asleep_min, sws_min, rem_min, disturbances, "
        "sleep_perf_pct, sleep_eff_pct, sleep_need_min, recovery_pct, hrv_ms, rhr, skin_temp_c, "
        "day_strain FROM core.whoop_day WHERE cycle_id = %s", (CYCLE,))
assert day, "no whoop_day row"
d, onset, wake, asleep, sws, rem, dist, perf, eff, need, rec_pct, hrv, rhr, temp, strain = day
# UTC 04:30 / 12:30 at -05:00 is 23:30 the night before / 07:30 local — the wake date is the anchor
assert (onset, wake) == (dt.datetime(1999, 1, 19, 23, 30), dt.datetime(1999, 1, 20, 7, 30)), (onset, wake)
assert d == dt.date(1999, 1, 20), d
assert (asleep, sws, rem, dist) == (430, 90, 100, 3), (asleep, sws, rem, dist)
assert (perf, eff, round(float(need), 1)) == (88, 93.5, 481.7), (perf, eff, need)
assert [float(v) for v in (rec_pct, hrv, rhr, temp, strain)] == [61, 44.8, 52, 33.4, 13], day
assert q("SELECT count(*) FROM core.whoop_day WHERE sleep_id = %s", (NAP,))[0] == 0, "nap leaked in"
assert q("SELECT sport, avg_hr FROM core.whoop_workout WHERE workout_id = %s", (WORKOUT,)) == ("running", 148)

# a calibrating recovery must not attach
conn.execute("DELETE FROM raw.whoop_record WHERE kind='recovery' AND id=%s", (str(CYCLE),))
put("recovery", {**recovery, "score": {**recovery["score"], "user_calibrating": True}})
assert q("SELECT recovery_pct FROM core.whoop_day WHERE cycle_id = %s", (CYCLE,))[0] is None

clean()
print("ok")
