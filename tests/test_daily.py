"""analytics.daily: exposures, lags, baselines. Run: .venv/bin/python tests/test_daily.py

Fixture journal rows go on real dates inside the existing WHOOP range (only 2026-09-27 has a
real check-in) so the date spine is untouched -- a 1999 fixture would stretch it by 9k rows.
"""
import datetime as dt
import os

import psycopg
from dotenv import load_dotenv

load_dotenv()
D = "2026-09-20"  # 3 sessions that day, real sleep the following night
conn = psycopg.connect(os.environ["DATABASE_URL"], autocommit=True)
q = lambda sql, p=(): conn.execute(sql, p).fetchone()
clean = lambda: conn.execute("DELETE FROM core.journal_day WHERE day = %s", (D,))  # cascades to tags

clean()
conn.execute(
    "INSERT INTO core.journal_day (day, caffeine_servings, caffeine_last, alcohol_drinks,"
    " am_sunlight, energy, stress, note, completed_at) VALUES"
    " (%s, 2, '15:00', 1, 2, 4, 2, 'fixture', now())", (D,))
conn.execute("INSERT INTO core.journal_tag (day, tag) VALUES (%s, 'sick')", (D,))

row = q("""SELECT journal_complete, caffeine_late, alcohol_any, sunlight_10min, sick, travel,
                  h_caffeine_to_sleep, h_session_to_sleep, late_session,
                  sleep_onset_next, last_session_end, energy
           FROM analytics.daily WHERE day = %s""", (D,))
(complete, caf_late, alc, sun, sick, travel, h_caf, h_sess, late_sess,
 onset_next, last_end, energy) = row
assert (complete, caf_late, alc, sun, energy) == (True, True, True, True, 4), row
assert (sick, travel) == (True, False), "tags must be true/false once the check-in is complete"
# exposures are measured against the NEXT night's onset, not the same evening
caf_ts = dt.datetime.combine(dt.date.fromisoformat(D), dt.time(15, 0))
hours = lambda a, b: (a - b).total_seconds() / 3600
assert abs(float(h_caf) - hours(onset_next, caf_ts)) < 1e-6, h_caf
assert abs(float(h_sess) - hours(onset_next, last_end)) < 1e-6, h_sess
assert late_sess == (float(h_sess) < 3), (late_sess, h_sess)

# a day with no check-in: tags NULL, not false
assert q("SELECT sick, journal_complete FROM analytics.daily WHERE day = %s",
         ("2026-09-19",)) == (None, False)

# outcomes are literally the next row's values
assert q("""SELECT count(*) FROM analytics.daily d JOIN analytics.daily nx ON nx.day = d.day + 1
            WHERE (d.recovery_next, d.asleep_min_next, d.sleep_eff_next) IS DISTINCT FROM
                  (nx.recovery_pct, nx.asleep_min, nx.sleep_eff_pct)""")[0] == 0

# baselines: NULL until the 28-day window holds 14 values, populated after
first14, later = q("""SELECT count(hrv_z) FILTER (WHERE rn <= 14), count(hrv_z) FILTER (WHERE rn > 14)
                      FROM (SELECT hrv_z, row_number() OVER (ORDER BY day) rn FROM analytics.daily) t""")
assert first14 == 0 and later > 100, (first14, later)

# spine is complete: no gaps, every calendar day present
assert q("SELECT count(*) = max(day) - min(day) + 1 FROM analytics.daily")[0]

clean()
print("ok")
