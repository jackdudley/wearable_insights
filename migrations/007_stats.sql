-- 007_stats: the statistics layer (ANALYTICS_PLAN.md phases 2-3, SQL instead of Python).
--
-- ponytail: the plan specs a statsmodels engine writing model_run/finding/effect/curve/binned.
-- That is a lot of machinery for n=1. Four generic views over one long-format table answer
-- S1-S3, T1-T3, H2-H3 and every journal question at once, and Metabase reads them directly.
-- What is NOT here, and what it would take:
--   * natural cubic splines      -> the 5-bin dose curve is the honest nonparametric stand-in
--   * Newey-West / HAC SEs       -> replaced by the lag-1 effective-n shrink (see stat_corr)
--   * block bootstrap CIs        -> plateau/threshold come back without a CI; read the bins
--   * multivariate OLS           -> only one control at a time (stat_pcorr)
-- Reach for Python when a question needs two controls at once or a CI on a plateau.
--
-- Every view is pairwise and exploratory: ~340 outcome x exposure pairs means some will look
-- real by chance. `robust` (same sign in both chronological halves + CI clear of 0) is the guard.

-- ============================================================================
-- analytics.model_day -- the analysis sample, one row per WAKE date D.
-- Sleep and recovery are D's own (night D-1 -> D, morning D). Every exposure is
-- lagged to D-1, because analytics.daily puts day D's exposures beside D+1's outcomes.
-- Verified 2026-09-28: core.whoop_cycle.start_ts equals that night's sleep onset to the
-- minute for all 338 rows, so day_strain on row D happens AFTER recovery D (plan A1).
-- ponytail: lag()/ROWS windows, not calendar arithmetic -- analytics.daily is built on
-- generate_series so the spine is gapless by construction (341 rows over 341 days).
-- ============================================================================
CREATE VIEW analytics.model_day AS
WITH base AS (
  SELECT d.*,
         -- minutes after 18:00 the previous evening, so the night wraps midnight cleanly
         extract(epoch FROM d.sleep_onset - ((d.day - 1) + time '18:00')) / 60 AS bedtime_min,
         extract(epoch FROM d.wake_time - d.day::timestamp) / 60              AS wake_min,
         100 * d.sws_min / nullif(d.asleep_min, 0)                            AS sws_pct,
         100 * d.rem_min / nullif(d.asleep_min, 0)                            AS rem_pct,
         d.sleep_need_min - d.asleep_min                                      AS sleep_debt_min,
         abs(w.wake_dev_min)                                                  AS wake_dev_abs
  FROM analytics.daily d
  LEFT JOIN analytics.wake w USING (day)),
lagged AS (
  SELECT b.day, b.sleep_onset, b.wake_time, b.recovery_pct, b.ln_hrv, b.hrv_ms, b.hrv_z, b.rhr, b.rhr_z, b.resp_rate,
         b.asleep_min, b.sleep_eff_pct, b.sws_pct, b.rem_pct, b.disturbances,
         b.sleep_debt_min, b.bedtime_min, b.wake_min, b.wake_dev_abs, b.day_strain,
         (b.day - min(b.day) OVER ())::int                    AS day_index,
         ntile(2) OVER (ORDER BY b.day)                       AS half,
         extract(isodow FROM b.day - 1) >= 5                  AS is_weekend_night,  -- Fri/Sat night
         (b.bedtime_min + b.wake_min + 360) / 2               AS midpoint_min,      -- wake on the 18:00 scale
         percent_rank() OVER (ORDER BY b.day_strain) >= 0.85  AS hard_day,
         -- exposures: day D-1
         lag(b.day_strain)        OVER w AS strain_prev,
         lag(b.day_strain, 2)     OVER w AS strain_prev2,
         lag(b.n_sessions)        OVER w AS n_sessions_prev,
         lag(b.train_min)         OVER w AS train_min_prev,
         lag(b.load_trimp)        OVER w AS load_trimp_prev,
         lag(b.nap_min)           OVER w AS nap_min_prev,
         lag(b.h_session_to_sleep) OVER w AS h_session_to_sleep,
         lag(b.late_session)      OVER w AS late_session,
         lag(b.caffeine_servings) OVER w AS caffeine_servings,
         lag(b.caffeine_late)     OVER w AS caffeine_late,
         lag(b.h_caffeine_to_sleep) OVER w AS h_caffeine_to_sleep,
         lag(b.alcohol_drinks)    OVER w AS alcohol_drinks,
         lag(b.alcohol_any)       OVER w AS alcohol_any,
         lag(b.am_sunlight)       OVER w AS am_sunlight,
         lag(b.sunlight_10min)    OVER w AS sunlight_10min,
         lag(b.energy)            OVER w AS energy,
         lag(b.stress)            OVER w AS stress,
         lag(b.late_meal)         OVER w AS late_meal,
         lag(b.poor_sleep_env)    OVER w AS poor_sleep_env,
         lag(b.sick)              OVER w AS sick,
         lag(b.travel)            OVER w AS travel,
         lag(b.journal_complete)  OVER w AS journal_complete
  FROM base b
  WINDOW w AS (ORDER BY b.day))
SELECT l.*,
       -- training load, prior days only
       CASE WHEN count(l.strain_prev) OVER w7  >= 5  THEN avg(l.strain_prev) OVER w7  END AS strain_acute7,
       CASE WHEN count(l.strain_prev) OVER w28 >= 20 THEN avg(l.strain_prev) OVER w28 END AS strain_chronic28,
       CASE WHEN count(l.strain_prev) OVER w28 >= 20
            THEN avg(l.strain_prev) OVER w7 / nullif(avg(l.strain_prev) OVER w28, 0) END AS acwr,
       l.day - max(CASE WHEN l.hard_day THEN l.day END)
                 OVER (ORDER BY l.day ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS days_since_hard,
       -- bedtime regularity. ponytail: mean, not the plan's median -- percentile_cont is not a
       -- window function and analytics.wake already set the precedent. Same caveat: a couple of
       -- 04:00 nights drag their window by ~10 min.
       CASE WHEN count(l.bedtime_min) OVER w7 >= 4
            THEN abs(l.bedtime_min - avg(l.bedtime_min) OVER w7) END AS bedtime_dev,
       CASE WHEN l.travel THEN 'travel' WHEN l.sick THEN 'sick' END   AS exclude_reason
FROM lagged l
WINDOW w7  AS (ORDER BY l.day ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING),
       w28 AS (ORDER BY l.day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING);

-- ============================================================================
-- analytics.model_var -- model_day in long form: one row per (day, variable).
-- This is what makes the stats views generic: add a variable here and every view below
-- picks it up. role 'y' = outcome, 'x' = exposure, 'yx' = both. rk = average rank (ties
-- share the mean rank), so corr() on rk is Spearman.
--
-- MATERIALIZED, and it is the only thing here that is. analytics.daily costs ~3 s to
-- rebuild (nested windows over the jsonb views), and every stats view below reads this
-- two or three times -- 10 s a card as a plain view, 0.3 s as a table of ~10k rows.
--   REFRESH MATERIALIZED VIEW analytics.model_var;
-- belongs on the same schedule as the WHOOP sync. Until it is, the Data Quality card
-- in dashboards/f_stats.sql shows how stale it is.
-- ============================================================================
CREATE MATERIALIZED VIEW analytics.model_var AS
WITH long AS (
  SELECT m.day, m.half, v.role, v.higher_better, v.var, v.value
  FROM analytics.model_day m
  CROSS JOIN LATERAL (VALUES
    ('y',  true,  'recovery_pct',        m.recovery_pct),
    ('y',  true,  'ln_hrv',              m.ln_hrv),
    ('y',  true,  'hrv_z',               m.hrv_z),
    ('y',  false, 'rhr',                 m.rhr),
    ('y',  false, 'rhr_z',               m.rhr_z),
    ('y',  false, 'resp_rate',           m.resp_rate),
    ('y',  true,  'sleep_eff_pct',       m.sleep_eff_pct),
    ('y',  true,  'sws_pct',             m.sws_pct),
    ('y',  true,  'rem_pct',             m.rem_pct),
    ('y',  false, 'disturbances',        m.disturbances::numeric),
    ('yx', true,  'asleep_min',          m.asleep_min),
    ('x',  NULL,  'bedtime_min',         m.bedtime_min),
    ('x',  NULL,  'bedtime_dev',         m.bedtime_dev),
    ('x',  NULL,  'midpoint_min',        m.midpoint_min),
    ('x',  NULL,  'wake_min',            m.wake_min),
    ('x',  NULL,  'wake_dev_abs',        m.wake_dev_abs),
    ('x',  NULL,  'sleep_debt_min',      m.sleep_debt_min),
    ('x',  NULL,  'strain_prev',         m.strain_prev),
    ('x',  NULL,  'strain_prev2',        m.strain_prev2),
    ('x',  NULL,  'strain_acute7',       m.strain_acute7),
    ('x',  NULL,  'acwr',                m.acwr),
    ('x',  NULL,  'n_sessions_prev',     m.n_sessions_prev::numeric),
    ('x',  NULL,  'train_min_prev',      m.train_min_prev),
    ('x',  NULL,  'load_trimp_prev',     m.load_trimp_prev),
    ('x',  NULL,  'h_session_to_sleep',  m.h_session_to_sleep),
    ('x',  NULL,  'late_session',        m.late_session::int::numeric),
    ('x',  NULL,  'days_since_hard',     m.days_since_hard::numeric),
    ('x',  NULL,  'nap_min_prev',        m.nap_min_prev),
    ('x',  NULL,  'caffeine_servings',   m.caffeine_servings::numeric),
    ('x',  NULL,  'caffeine_late',       m.caffeine_late::int::numeric),
    ('x',  NULL,  'h_caffeine_to_sleep', m.h_caffeine_to_sleep),
    ('x',  NULL,  'alcohol_drinks',      m.alcohol_drinks::numeric),
    ('x',  NULL,  'alcohol_any',         m.alcohol_any::int::numeric),
    ('x',  NULL,  'am_sunlight',         m.am_sunlight::numeric),
    ('x',  NULL,  'sunlight_10min',      m.sunlight_10min::int::numeric),
    ('x',  NULL,  'energy',              m.energy::numeric),
    ('x',  NULL,  'stress',              m.stress::numeric),
    ('x',  NULL,  'late_meal',           m.late_meal::int::numeric),
    ('x',  NULL,  'poor_sleep_env',      m.poor_sleep_env::int::numeric),
    ('x',  NULL,  'is_weekend_night',    m.is_weekend_night::int::numeric),
    ('x',  NULL,  'day_index',           m.day_index::numeric)
  ) v(role, higher_better, var, value)
  WHERE v.value IS NOT NULL
    AND m.exclude_reason IS NULL),   -- sick/travel days are out of every model
ranked AS (
  SELECT long.*, row_number() OVER (PARTITION BY var ORDER BY value) AS rn FROM long)
SELECT day, half, role, higher_better, var, value,
       avg(rn) OVER (PARTITION BY var, value) AS rk
FROM ranked;

-- ============================================================================
-- analytics.stat_summary -- per variable: spread, SWC, and day-to-day stickiness.
-- swc = 0.2 x SD, the smallest worthwhile change: effects below it are noise you cannot feel.
-- acf1 = lag-1 autocorrelation, which drives the effective-n shrink in stat_corr.
-- ============================================================================
CREATE VIEW analytics.stat_summary AS
WITH v AS MATERIALIZED (SELECT * FROM analytics.model_var),
acf AS (
  SELECT var, corr(value, prev) AS acf1
  FROM (SELECT var, value, lag(value) OVER (PARTITION BY var ORDER BY day) AS prev FROM v) t
  GROUP BY var)
SELECT v.var, min(v.role) AS role, bool_or(v.higher_better) AS higher_better,
       count(*) AS n,
       round(avg(v.value), 2) AS mean,
       round(stddev_samp(v.value), 3) AS sd,
       round(0.2 * stddev_samp(v.value), 3) AS swc,
       round(percentile_cont(0.05) WITHIN GROUP (ORDER BY v.value)::numeric, 2) AS p05,
       round(percentile_cont(0.25) WITHIN GROUP (ORDER BY v.value)::numeric, 2) AS p25,
       round(percentile_cont(0.50) WITHIN GROUP (ORDER BY v.value)::numeric, 2) AS p50,
       round(percentile_cont(0.75) WITHIN GROUP (ORDER BY v.value)::numeric, 2) AS p75,
       round(percentile_cont(0.95) WITHIN GROUP (ORDER BY v.value)::numeric, 2) AS p95,
       round((percentile_cont(0.75) WITHIN GROUP (ORDER BY v.value)
            - percentile_cont(0.25) WITHIN GROUP (ORDER BY v.value))::numeric, 2) AS iqr,
       round(coalesce(acf.acf1, 0)::numeric, 3) AS acf1
FROM v LEFT JOIN acf USING (var)
GROUP BY v.var, acf.acf1;

-- ============================================================================
-- analytics.stat_corr -- every outcome x exposure pair with a confidence interval.
-- r          Pearson; rho is Spearman (rank), so a big gap between them means the
--            relationship is monotone but bent -- read stat_dose for that pair.
-- n_eff      n shrunk for autocorrelation: consecutive days are not independent draws.
--            deff = (1 + a1y*a1x) / (1 - a1y*a1x), the standard effective-sample-size
--            factor for the correlation of two AR(1)-ish series. This is what stands in
--            for the plan's Newey-West SEs: it widens the CI, it does not move r.
-- ci         Fisher z-transform on n_eff, back-transformed. Excludes 0 => the sign is real.
-- swing      IQR of the exposure, or its 5-95 range when the IQR is zero. A yes/no
--            exposure that happens on 16% of days has IQR 0, and scaling by it would
--            report every real effect it has as 0.00 -- late_session is exactly that case.
-- per_swing  slope x swing: the outcome change from a typical-low to a typical-high day,
--            in the outcome's own units. This is the number to quote.
-- per_swing_swc  the same in SWC units. Under 1 means "true but too small to feel".
-- robust     same sign in both chronological halves AND the CI clears 0.
-- ============================================================================
CREATE VIEW analytics.stat_corr AS
WITH v AS MATERIALIZED (SELECT * FROM analytics.model_var),
p AS (
  SELECT y.var AS outcome, x.var AS exposure,
         count(*) AS n,
         corr(y.value, x.value) AS r,
         corr(y.rk, x.rk) AS rho,
         corr(y.value, x.value) FILTER (WHERE y.half = 1) AS r_h1,
         corr(y.value, x.value) FILTER (WHERE y.half = 2) AS r_h2
  FROM v y JOIN v x USING (day)
  WHERE y.role IN ('y', 'yx') AND x.role IN ('x', 'yx') AND y.var <> x.var
  GROUP BY 1, 2)
SELECT p.outcome, p.exposure, p.n, e.n_eff,
       round(p.r::numeric, 3) AS r,
       round(p.rho::numeric, 3) AS rho,
       round(g.lo::numeric, 3) AS r_low,
       round(g.hi::numeric, 3) AS r_high,
       sw.swing,
       round((p.r * sy.sd / sx.sd * sw.swing)::numeric, 2) AS per_swing,
       round((g.lo * sy.sd / sx.sd * sw.swing)::numeric, 2) AS per_swing_low,
       round((g.hi * sy.sd / sx.sd * sw.swing)::numeric, 2) AS per_swing_high,
       round((p.r * sy.sd / sx.sd * sw.swing / sy.swc)::numeric, 2) AS per_swing_swc,
       sign(p.r_h1) = sign(p.r_h2) AND g.lo * g.hi > 0 AS robust,
       CASE WHEN sx.sd IS NULL OR sx.sd = 0 THEN 'no_variation'
            WHEN p.n < 60 OR e.n_eff < 30 THEN 'insufficient_data'
            ELSE 'ok' END AS status
FROM p
JOIN analytics.stat_summary sy ON sy.var = p.outcome
JOIN analytics.stat_summary sx ON sx.var = p.exposure
CROSS JOIN LATERAL (SELECT CASE WHEN sx.iqr > 0 THEN sx.iqr ELSE sx.p95 - sx.p05 END AS swing) sw
CROSS JOIN LATERAL (SELECT greatest(1, (1 + sy.acf1 * sx.acf1) / nullif(1 - sy.acf1 * sx.acf1, 0)) AS deff) d
CROSS JOIN LATERAL (SELECT greatest(10, floor(p.n / d.deff))::int AS n_eff) e
CROSS JOIN LATERAL (SELECT atanh(greatest(least(p.r, 0.9999), -0.9999)) AS z,
                           1.96 / sqrt(greatest(e.n_eff - 3, 1)) AS se) f
CROSS JOIN LATERAL (SELECT tanh(f.z - f.se) AS lo, tanh(f.z + f.se) AS hi) g;

-- ============================================================================
-- analytics.stat_pcorr -- the same pairs, holding one confounder fixed.
-- The question this answers: "is the bedtime effect just sleep duration in disguise?"
-- r_partial from the three pairwise correlations on the complete-case sample;
-- attenuation = r - r_partial is how much of the raw link the control explains away.
-- One control at a time -- two at once needs the Python engine.
-- ============================================================================
CREATE VIEW analytics.stat_pcorr AS
WITH v AS MATERIALIZED (SELECT * FROM analytics.model_var),
t AS (
  SELECT y.var AS outcome, x.var AS exposure, z.var AS control, count(*) AS n,
         corr(y.value, x.value) AS ryx, corr(y.value, z.value) AS ryz, corr(x.value, z.value) AS rxz
  FROM v y JOIN v x USING (day) JOIN v z USING (day)
  WHERE y.role IN ('y', 'yx') AND x.role IN ('x', 'yx')
    AND z.var IN ('asleep_min', 'bedtime_min', 'strain_prev', 'day_index')
    AND y.var <> x.var AND z.var <> y.var AND z.var <> x.var
  GROUP BY 1, 2, 3)
SELECT t.outcome, t.exposure, t.control, t.n, e.n_eff,
       round(t.ryx::numeric, 3) AS r,
       round(pc.rp::numeric, 3) AS r_partial,
       round(g.lo::numeric, 3) AS r_partial_low,
       round(g.hi::numeric, 3) AS r_partial_high,
       round((t.ryx - pc.rp)::numeric, 3) AS attenuation,
       CASE WHEN sx.sd IS NULL OR sx.sd = 0 THEN 'no_variation'
            WHEN t.n < 60 OR e.n_eff < 30 THEN 'insufficient_data'
            WHEN abs(t.rxz) > 0.95 THEN 'collinear'
            ELSE 'ok' END AS status
FROM t
JOIN analytics.stat_summary sy ON sy.var = t.outcome
JOIN analytics.stat_summary sx ON sx.var = t.exposure
CROSS JOIN LATERAL (SELECT (t.ryx - t.ryz * t.rxz)
                         / nullif(sqrt(greatest(1 - t.ryz ^ 2, 0) * greatest(1 - t.rxz ^ 2, 0)), 0) AS rp) pc
CROSS JOIN LATERAL (SELECT greatest(1, (1 + sy.acf1 * sx.acf1) / nullif(1 - sy.acf1 * sx.acf1, 0)) AS deff) d
CROSS JOIN LATERAL (SELECT greatest(10, floor(t.n / d.deff))::int AS n_eff) e
CROSS JOIN LATERAL (SELECT atanh(greatest(least(coalesce(pc.rp, 0), 0.9999), -0.9999)) AS z,
                           1.96 / sqrt(greatest(e.n_eff - 4, 1)) AS se) f
CROSS JOIN LATERAL (SELECT tanh(f.z - f.se) AS lo, tanh(f.z + f.se) AS hi) g;

-- ============================================================================
-- analytics.stat_dose -- the dose-response curve, nonparametrically.
-- Quintiles of the exposure (or one bin per level when it takes 6 or fewer values),
-- mean outcome per bin with a 95% CI. This is what answers "how much sleep is enough"
-- and "which bedtime is best" without assuming the shape of the curve.
-- at_best  the bin is within 1 SWC of the best bin => the plateau. The lowest-x bin
--          flagged at_best is the plan's "minimum that still buys you the top".
-- Bins with n < 10 get `enough = false`; they are kept, not dropped, and their CI is wide.
-- ============================================================================
CREATE VIEW analytics.stat_dose AS
WITH v AS MATERIALIZED (SELECT * FROM analytics.model_var),
p AS (
  SELECT y.var AS outcome, x.var AS exposure, y.higher_better, y.value AS yval, x.value AS xval
  FROM v y JOIN v x USING (day)
  WHERE y.role IN ('y', 'yx') AND x.role IN ('x', 'yx') AND y.var <> x.var),
k AS (
  SELECT outcome, exposure, count(DISTINCT xval) AS ndist, count(*) AS n_pair,
         0.2 * stddev_samp(yval) AS swc,
         percentile_cont(ARRAY[0.2, 0.4, 0.6, 0.8]) WITHIN GROUP (ORDER BY xval) AS edges
  FROM p GROUP BY 1, 2),
b AS (
  -- width_bucket on the quintile edges, not ntile: ntile splits a run of equal x values
  -- across two bins, which then overlap ("1 - 2" next to "2 - 4"). Bins come out uneven
  -- instead, which `enough` reports honestly.
  SELECT p.*, k.n_pair, k.swc,
         CASE WHEN k.ndist <= 6 THEN dense_rank() OVER (PARTITION BY p.outcome, p.exposure ORDER BY p.xval)
              ELSE width_bucket(p.xval, k.edges) + 1 END AS bin
  FROM p JOIN k USING (outcome, exposure)),
g AS (
  SELECT outcome, exposure, bin, higher_better, n_pair, swc,
         count(*) AS n,
         round(min(xval), 2) AS x_lo, round(max(xval), 2) AS x_hi,
         round(avg(yval), 2) AS mean,
         round((1.96 * stddev_samp(yval) / sqrt(count(*)))::numeric, 2) AS ci_halfwidth
  FROM b GROUP BY 1, 2, 3, 4, 5, 6)
SELECT outcome, exposure,
       -- renumbered 1..k: width_bucket leaves gaps when ties fill a whole quintile
       dense_rank() OVER (PARTITION BY outcome, exposure ORDER BY bin)::int AS bin,
       CASE WHEN x_lo = x_hi THEN x_lo::text ELSE x_lo || ' - ' || x_hi END AS bin_label,
       x_lo, x_hi, n, mean,
       mean - ci_halfwidth AS ci_low, mean + ci_halfwidth AS ci_high,
       round(best, 2) AS best,
       round((mean - best) / nullif(swc, 0), 2) AS swc_from_best,
       abs(mean - best) <= swc AS at_best,
       n >= 10 AS enough,
       n_pair AS n_total
FROM (SELECT g.*,
             CASE WHEN higher_better THEN max(mean) OVER w ELSE min(mean) OVER w END AS best
      FROM g WINDOW w AS (PARTITION BY outcome, exposure)) s;

-- ============================================================================
-- analytics.stat_contrast -- yes/no exposures as a difference of means.
-- Welch (unequal variance), CI widened by the same autocorrelation design effect as
-- stat_corr. hedges_g is the standardised effect; swc_units says whether it is felt.
-- This is where alcohol, late caffeine, late sessions and weekend nights land once
-- the journal has enough days.
-- ============================================================================
CREATE VIEW analytics.stat_contrast AS
WITH v AS MATERIALIZED (SELECT * FROM analytics.model_var),
bx AS (
  SELECT var FROM v WHERE role IN ('x', 'yx')
  GROUP BY var HAVING min(value) = 0 AND max(value) = 1 AND count(DISTINCT value) = 2),
p AS (
  SELECT y.var AS outcome, x.var AS exposure,
         count(*) FILTER (WHERE x.value = 1) AS n1,
         count(*) FILTER (WHERE x.value = 0) AS n0,
         avg(y.value) FILTER (WHERE x.value = 1) AS m1,
         avg(y.value) FILTER (WHERE x.value = 0) AS m0,
         stddev_samp(y.value) FILTER (WHERE x.value = 1) AS s1,
         stddev_samp(y.value) FILTER (WHERE x.value = 0) AS s0
  FROM v y JOIN v x USING (day)
  WHERE y.role IN ('y', 'yx') AND x.var IN (SELECT var FROM bx) AND y.var <> x.var
  GROUP BY 1, 2)
SELECT p.outcome, p.exposure, p.n1, p.n0,
       round(p.m1, 2) AS mean_yes, round(p.m0, 2) AS mean_no,
       round(p.m1 - p.m0, 2) AS diff,
       round((p.m1 - p.m0 - 1.96 * se.v)::numeric, 2) AS diff_low,
       round((p.m1 - p.m0 + 1.96 * se.v)::numeric, 2) AS diff_high,
       round(((p.m1 - p.m0) / nullif(sp.v, 0))::numeric, 2) AS hedges_g,
       round(((p.m1 - p.m0) / nullif(sy.swc, 0))::numeric, 2) AS swc_units,
       (p.m1 - p.m0 - 1.96 * se.v) * (p.m1 - p.m0 + 1.96 * se.v) > 0 AS ci_excludes_zero,
       CASE WHEN least(p.n1, p.n0) < 10 THEN 'insufficient_data' ELSE 'ok' END AS status
FROM p
JOIN analytics.stat_summary sy ON sy.var = p.outcome
JOIN analytics.stat_summary sx ON sx.var = p.exposure
CROSS JOIN LATERAL (SELECT greatest(1, (1 + sy.acf1 * sx.acf1) / nullif(1 - sy.acf1 * sx.acf1, 0)) AS deff) d
CROSS JOIN LATERAL (SELECT sqrt(greatest(d.deff, 1) * (p.s1 ^ 2 / nullif(p.n1, 0) + p.s0 ^ 2 / nullif(p.n0, 0))) AS v) se
CROSS JOIN LATERAL (SELECT sqrt(((p.n1 - 1) * p.s1 ^ 2 + (p.n0 - 1) * p.s0 ^ 2)
                              / nullif(p.n1 + p.n0 - 2, 0)) AS v) sp;

-- ============================================================================
-- analytics.stat_top -- the headline table: what actually moves, biggest first.
-- Only robust pairs that clear one SWC. day_index (drift) and asleep_min-as-outcome
-- are dropped: the first is not actionable, the second is mechanically tied to the
-- sleep-timing exposures.
-- ============================================================================
CREATE VIEW analytics.stat_top AS
-- ponytail: MATERIALIZED or the planner re-runs the whole three-way pcorr join once per
-- headline row -- 1.9 s against 0.2 s.
WITH p AS MATERIALIZED (SELECT * FROM analytics.stat_pcorr WHERE control = 'asleep_min')
SELECT c.outcome, c.exposure, c.n, c.n_eff, c.r, c.r_low, c.r_high,
       c.per_swing, c.per_swing_low, c.per_swing_high, c.per_swing_swc,
       p.r_partial AS r_given_sleep, p.attenuation AS explained_by_sleep
FROM analytics.stat_corr c
LEFT JOIN p ON (p.outcome, p.exposure) = (c.outcome, c.exposure)
WHERE c.status = 'ok' AND c.robust AND abs(c.per_swing_swc) >= 1
  AND c.exposure <> 'day_index' AND c.outcome <> 'asleep_min'
ORDER BY abs(c.per_swing_swc) DESC;

-- Default privileges cover tables and views but not materialized views.
GRANT SELECT ON analytics.model_var TO metabase_ro;
