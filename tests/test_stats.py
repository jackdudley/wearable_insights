"""analytics stats views: the arithmetic, recomputed in Python. Run: .venv/bin/python tests/test_stats.py

Reads only, apart from the REFRESH at the top -- which is also the operation the daily job
owes analytics.model_var, so running this proves the refresh works.
"""
import datetime as dt
import math
import os

import psycopg
from dotenv import load_dotenv

load_dotenv()
conn = psycopg.connect(os.environ["DATABASE_URL"], autocommit=True)
q = lambda sql, p=(): conn.execute(sql, p).fetchall()
one = lambda sql, p=(): conn.execute(sql, p).fetchone()
close = lambda a, b, tol=1e-3: abs(float(a) - float(b)) <= tol

conn.execute("REFRESH MATERIALIZED VIEW analytics.model_var")


def pearson(xs, ys):
    n = len(xs)
    mx, my = sum(xs) / n, sum(ys) / n
    sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    sxx = sum((x - mx) ** 2 for x in xs)
    syy = sum((y - my) ** 2 for y in ys)
    return sxy / math.sqrt(sxx * syy)


def series(var):
    return dict(q("SELECT day, value FROM analytics.model_var WHERE var = %s", (var,)))


def paired(a, b):
    sa, sb = series(a), series(b)
    days = sorted(set(sa) & set(sb))
    return [float(sa[d]) for d in days], [float(sb[d]) for d in days]

# ---- model_day: framing and lags -------------------------------------------------------
# every exposure is day D-1's, so strain_prev on row D is analytics.daily's day_strain on D-1
assert one("""SELECT count(*) FROM analytics.model_day m JOIN analytics.daily p ON p.day = m.day - 1
              WHERE m.strain_prev IS DISTINCT FROM p.day_strain""")[0] == 0

# outcomes are row D's own night and morning
assert one("""SELECT count(*) FROM analytics.model_day m JOIN analytics.daily d USING (day)
              WHERE (m.recovery_pct, m.asleep_min) IS DISTINCT FROM (d.recovery_pct, d.asleep_min)""")[0] == 0

# bedtime_min wraps midnight on an 18:00 base: 23:30 -> 330, 01:00 -> 420, never negative
day, onset, bedtime = one("""SELECT day, sleep_onset, bedtime_min FROM analytics.model_day
                             WHERE sleep_onset::time > '00:00' AND sleep_onset::time < '04:00' LIMIT 1""")
assert close(bedtime, (onset - (onset.replace(hour=18, minute=0, second=0, microsecond=0)
                                - dt.timedelta(days=1))).total_seconds() / 60, 1e-6), (day, bedtime)
assert one("SELECT count(*) FROM analytics.model_day WHERE bedtime_min < 0")[0] == 0

# ---- stat_corr: r, the effective-n shrink, and the Fisher interval ----------------------
Y, X = "recovery_pct", "strain_prev"
row = one("""SELECT n, n_eff, r, rho, r_low, r_high, per_swing, robust FROM analytics.stat_corr
             WHERE outcome = %s AND exposure = %s""", (Y, X))
n, n_eff, r, rho, r_low, r_high, per_swing, robust = row
ys, xs = paired(Y, X)
assert n == len(ys), (n, len(ys))
assert close(r, pearson(xs, ys), 5e-4), (r, pearson(xs, ys))

acf = dict(q("SELECT var, acf1 FROM analytics.stat_summary WHERE var IN (%s, %s)", (Y, X)))
p = float(acf[Y]) * float(acf[X])
deff = max(1.0, (1 + p) / (1 - p))
assert n_eff == max(10, int(n / deff)), (n_eff, n, deff)
assert n_eff <= n, "autocorrelation can only cost you sample size"

z, se = math.atanh(float(r)), 1.96 / math.sqrt(n_eff - 3)
assert close(r_low, math.tanh(z - se), 2e-3) and close(r_high, math.tanh(z + se), 2e-3), row

# per_swing is the slope scaled to the exposure's interquartile range
sd_y, sd_x, iqr_x = one("""SELECT (SELECT sd FROM analytics.stat_summary WHERE var = %s),
                                  (SELECT sd FROM analytics.stat_summary WHERE var = %s),
                                  (SELECT iqr FROM analytics.stat_summary WHERE var = %s)""", (Y, X, X))
assert close(per_swing, float(r) * float(sd_y) / float(sd_x) * float(iqr_x), 0.02), per_swing

# a yes/no exposure on 16% of days has IQR 0 -- it must still get a non-zero effect
ls = one("""SELECT swing, per_swing, per_swing_swc FROM analytics.stat_corr
             WHERE outcome = 'recovery_pct' AND exposure = 'late_session'""")
assert float(ls[0]) == 1 and abs(float(ls[1])) > 5, ls

# Spearman is Pearson on the average ranks
sy = dict(q("SELECT day, rk FROM analytics.model_var WHERE var = %s", (Y,)))
sx = dict(q("SELECT day, rk FROM analytics.model_var WHERE var = %s", (X,)))
days = sorted(set(sy) & set(sx))
assert close(rho, pearson([float(sx[d]) for d in days], [float(sy[d]) for d in days]), 5e-4), rho

# ---- stat_pcorr: the partial correlation formula ----------------------------------------
Z = "asleep_min"
pr, pn = one("""SELECT r_partial, n FROM analytics.stat_pcorr
                WHERE outcome = %s AND exposure = %s AND control = %s""", (Y, X, Z))
sy, sx, sz = series(Y), series(X), series(Z)
days = sorted(set(sy) & set(sx) & set(sz))
assert pn == len(days), (pn, len(days))
vy, vx, vz = ([float(s[d]) for d in days] for s in (sy, sx, sz))
ryx, ryz, rxz = pearson(vx, vy), pearson(vz, vy), pearson(vz, vx)
expected = (ryx - ryz * rxz) / math.sqrt((1 - ryz ** 2) * (1 - rxz ** 2))
assert close(pr, expected, 5e-4), (pr, expected)

# ---- stat_dose: bins partition the sample and never overlap -----------------------------
bins = q("""SELECT bin, x_lo, x_hi, n, mean, at_best, n_total FROM analytics.stat_dose
            WHERE outcome = %s AND exposure = %s ORDER BY bin""", ("recovery_pct", "asleep_min"))
assert sum(b[3] for b in bins) == bins[0][6], bins
assert all(bins[i][2] < bins[i + 1][1] for i in range(len(bins) - 1)), "bins must not overlap"
assert any(b[5] for b in bins), "some bin is always within 1 SWC of the best one"
# the bin means are the plain means of their rows
lo, hi, mean = bins[0][1], bins[0][2], bins[0][4]
# x_lo/x_hi are rounded to 2dp for display, so widen by that much to recover the bin
rows = [y for x, y in zip(*paired("asleep_min", "recovery_pct"))
        if float(lo) - 0.01 <= x <= float(hi) + 0.01]
assert close(mean, sum(rows) / len(rows), 0.01), (mean, len(rows))

# ---- stat_contrast: Welch difference, widened by the same design effect ------------------
c = one("""SELECT n1, n0, mean_yes, mean_no, diff, diff_low, diff_high FROM analytics.stat_contrast
           WHERE outcome = %s AND exposure = %s""", ("recovery_pct", "late_session"))
n1, n0, m1, m0, diff, dlo, dhi = c
xs, ys = paired("late_session", "recovery_pct")
g1 = [y for x, y in zip(xs, ys) if x == 1]
g0 = [y for x, y in zip(xs, ys) if x == 0]
assert (n1, n0) == (len(g1), len(g0)), c
assert close(m1, sum(g1) / n1, 0.01) and close(m0, sum(g0) / n0, 0.01), c
assert close(diff, float(m1) - float(m0), 0.01)
assert float(dlo) < float(diff) < float(dhi), c

sd = lambda v: math.sqrt(sum((x - sum(v) / len(v)) ** 2 for x in v) / (len(v) - 1))
acf = dict(q("SELECT var, acf1 FROM analytics.stat_summary WHERE var IN ('recovery_pct','late_session')"))
p = float(acf["recovery_pct"]) * float(acf["late_session"])
se = math.sqrt(max(1.0, (1 + p) / (1 - p)) * (sd(g1) ** 2 / n1 + sd(g0) ** 2 / n0))
assert close(dhi, float(diff) + 1.96 * se, 0.02), (dhi, se)

# ---- gates: nothing with a one-day journal is reported as a finding ----------------------
assert one("""SELECT count(*) FROM analytics.stat_corr
              WHERE exposure IN ('alcohol_drinks','caffeine_servings','energy','stress')
                AND status = 'ok'""")[0] == 0
assert one("SELECT count(*) FROM analytics.stat_top WHERE n < 60")[0] == 0

print("ok")
