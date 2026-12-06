-- F) Metabase "Answers" tab. Jack's eight questions, from migration 007's stats views.
-- One native question per block; the header is the chart type to pick.
--
-- Read every number here as association, not cause. n = 1, no randomisation, ~340 pairs
-- tested. The guards are `robust` (same sign in both halves of the year + CI clear of 0)
-- and per_iqr_swc (effect in units of the smallest change you could feel).
--
-- Q8 (aerobic threshold, heat, fitness) is absent: it needs Garmin pace/HR samples.
-- WHOOP gives no speed and no RR intervals, so there is nothing honest to compute yet.
--
-- ponytail: pasted by hand, same as f_today.sql.

-- ============================================================
-- 1. "What actually moves" — chart: Table
-- Everything robust and worth at least one SWC, biggest first. `effect` is the change
-- from a typical-low to a typical-high day (the exposure's IQR, or its 5-95 range when
-- it is a yes/no that happens rarely).
-- explained_by_sleep: how much of the raw r disappears once sleep duration is held
-- fixed. Big value => the exposure was mostly a proxy for how long you slept.
-- ============================================================
SELECT outcome, exposure, n, n_eff,
       per_swing AS effect, per_swing_low AS lo, per_swing_high AS hi,
       per_swing_swc AS in_swc_units,
       r, r_given_sleep, explained_by_sleep
FROM analytics.stat_top;

-- ============================================================
-- 2. "How much sleep is enough" (Q3) — chart: Bar, y = mean, error bars ci_low/ci_high
-- at_best marks every bin within 1 SWC of the best one; the lowest such bin is the
-- answer. Currently: everything from ~7h15m up is equivalent, and below that recovery
-- drops ~15 points. Swap the {{outcome}} variable (text, default recovery_pct) for
-- ln_hrv or rhr — recovery_pct is partly computed from sleep, so it is circular here.
-- ============================================================
SELECT bin,
       round(x_lo / 60, 1) || ' - ' || round(x_hi / 60, 1) || ' h' AS asleep,
       n, mean, ci_low, ci_high, at_best, swc_from_best
FROM analytics.stat_dose
WHERE outcome = {{outcome}} AND exposure = 'asleep_min'
ORDER BY bin;

-- ============================================================
-- 3. "Which bedtime" (Q2) — chart: Bar, error bars ci_low/ci_high
-- bedtime_min counts from 18:00, so it wraps midnight without a discontinuity.
-- Currently flat from 20:23 to 23:54 and 15 points lower after that.
-- ============================================================
SELECT bin,
       to_char(time '18:00' + (x_lo || ' min')::interval, 'HH24:MI') || ' - ' ||
       to_char(time '18:00' + (x_hi || ' min')::interval, 'HH24:MI') AS bedtime,
       n, mean, ci_low, ci_high, at_best
FROM analytics.stat_dose
WHERE outcome = {{outcome}} AND exposure = 'bedtime_min'
ORDER BY bin;

-- ============================================================
-- 4. "Is it the bedtime or the sleep it costs?" — chart: Table
-- r is the raw link, r_partial holds sleep duration fixed. For recovery_pct vs
-- bedtime_min that is -0.33 -> -0.21: about a third of the late-bedtime penalty is
-- simply the shorter night, and two thirds is the timing itself.
-- ============================================================
SELECT outcome, exposure, n, r, r_partial, r_partial_low, r_partial_high, attenuation, status
FROM analytics.stat_pcorr
WHERE control = 'asleep_min' AND status = 'ok'
  AND exposure IN ('bedtime_min', 'midpoint_min', 'bedtime_dev', 'wake_dev_abs', 'strain_prev')
ORDER BY outcome, exposure;

-- ============================================================
-- 5. "Consistency or more sleep?" (Q4) — chart: Table, or Bar with sleep as the series
-- The one question the pairwise views cannot answer: it is an interaction, so it gets
-- its own cross-tab. Read down a column. Under 7 h, going ragged costs ~16 points;
-- over 8 h it costs nothing. That crossover IS the answer to "is there a threshold".
-- Cells under ~15 nights are thin — check n before believing one.
-- ============================================================
SELECT CASE WHEN asleep_min < 420 THEN '1. under 7h'
            WHEN asleep_min < 480 THEN '2. 7-8h'
            ELSE '3. over 8h' END AS sleep,
       CASE WHEN bedtime_dev < 30 THEN 'a. regular (<30m)'
            WHEN bedtime_dev < 75 THEN 'b. loose (30-75m)'
            ELSE 'c. ragged (>75m)' END AS bedtime_regularity,
       count(*) AS nights,
       round(avg(recovery_pct)) AS recovery,
       round(avg(hrv_z), 2) AS hrv_z,
       round(avg(rhr), 1) AS rhr
FROM analytics.model_day
WHERE recovery_pct IS NOT NULL AND bedtime_dev IS NOT NULL
GROUP BY 1, 2 ORDER BY 1, 2;

-- ============================================================
-- 6. "What yesterday's training did" (Q1) — chart: Bar, error bars
-- strain_prev is day D-1's WHOOP strain against morning D. Monotone: 75% recovery
-- after the easiest fifth of days, 54% after the hardest. Workout *type* (Q5) needs
-- Garmin — WHOOP's sport labels are not trusted.
-- ============================================================
SELECT bin, x_lo || ' - ' || x_hi AS strain_yesterday, n, mean, ci_low, ci_high, at_best
FROM analytics.stat_dose
WHERE outcome = {{outcome}} AND exposure = 'strain_prev'
ORDER BY bin;

-- ============================================================
-- 7. "How long a hard day costs you" — chart: Line, x = bin_label
-- Days since the last day in your top 15% of strain. The dip is day 1 only
-- (hrv_z -0.74); by day 2-3 you are above your own average again.
-- ============================================================
SELECT bin, bin_label AS days_since_hard_day, n, mean, ci_low, ci_high
FROM analytics.stat_dose
WHERE outcome = 'hrv_z' AND exposure = 'days_since_hard'
ORDER BY bin;

-- ============================================================
-- 8. "Acute vs chronic load" — chart: Bar
-- CAUTION, this one reads backwards: recovery RISES with ACWR (55% in the lowest
-- fifth, 75% in the highest). That is reverse causation — you train more on the days
-- you already feel good, and a 7-day average of strain is mostly "did I train".
-- Leave it on the dashboard as a reminder of what pairwise stats cannot do.
-- ============================================================
SELECT bin, x_lo || ' - ' || x_hi AS acwr, n, mean, ci_low, ci_high, at_best
FROM analytics.stat_dose
WHERE outcome = 'recovery_pct' AND exposure = 'acwr'
ORDER BY bin;

-- ============================================================
-- 9. "Training close to bed" (Q7, preliminary) — chart: Bar, error bars
-- Hours from the end of the last session to sleep onset. Under ~2.5 h: 55% recovery.
-- Over ~4.5 h: 61-65%. The cutoff looks like it sits between 2.5 and 4.5 h, but the
-- confound is obvious — a late workout is also a late bedtime. Card 4's partial
-- correlation says the h_session_to_sleep link survives holding sleep duration fixed;
-- it does NOT yet hold bedtime fixed. Q7 properly answered needs Garmin timing.
-- ============================================================
SELECT bin, x_lo || ' - ' || x_hi AS hours_to_bed, n, mean, ci_low, ci_high, at_best
FROM analytics.stat_dose
WHERE outcome = {{outcome}} AND exposure = 'h_session_to_sleep'
ORDER BY bin;

-- ============================================================
-- 10. "Yes / no exposures" — chart: Table
-- Difference of means, Welch, CI widened for day-to-day autocorrelation.
-- swc_units < 1 means real but not felt. The journal exposures (alcohol, late
-- caffeine, poor sleep env) appear here automatically once each has 10 days.
-- ============================================================
SELECT outcome, exposure, n1 AS days_yes, n0 AS days_no, mean_yes, mean_no,
       diff, diff_low, diff_high, hedges_g, swc_units, ci_excludes_zero
FROM analytics.stat_contrast
WHERE status = 'ok'
ORDER BY abs(swc_units) DESC;

-- ============================================================
-- 11. "Social jet lag by month" — chart: Line, series = night
-- Sleep midpoint, weekday nights vs Fri/Sat. Currently 33 min later at the weekend.
-- ============================================================
SELECT date_trunc('month', day)::date AS month,
       CASE WHEN is_weekend_night THEN 'Fri/Sat' ELSE 'Sun-Thu' END AS night,
       count(*) AS nights,
       round(avg(midpoint_min) / 60, 2) AS midpoint_h_after_18
FROM analytics.model_day
WHERE midpoint_min IS NOT NULL
GROUP BY 1, 2 HAVING count(*) >= 4
ORDER BY 1, 2;

-- ============================================================
-- 12. "What is still starved" — chart: Table
-- Every exposure the stats views know about, with why it is not reporting yet.
-- 'no_variation' and 'insufficient_data' on the journal rows resolve themselves as
-- the check-in log fills; E5's rule of thumb is ~45 days.
-- ============================================================
SELECT s.var AS exposure, s.n AS days_with_data, s.iqr,
       count(*) FILTER (WHERE c.status = 'ok') AS pairs_reporting,
       coalesce(min(c.status), 'no_pairs_yet') AS worst_status
FROM analytics.stat_summary s
LEFT JOIN analytics.stat_corr c ON c.exposure = s.var
WHERE s.role IN ('x', 'yx')
GROUP BY 1, 2, 3 ORDER BY pairs_reporting, s.n;

-- ============================================================
-- 13. "Stats freshness" — chart: Table (or Number on stale_days)
-- analytics.model_var is materialized. If stale_days > 1 the answers above are old:
--   docker exec postgres-main psql -U myuser -d mydb \
--     -c 'REFRESH MATERIALIZED VIEW analytics.model_var'
-- ============================================================
SELECT (SELECT max(day) FROM analytics.model_var WHERE var = 'recovery_pct') AS stats_through,
       (SELECT max(day) FROM analytics.daily WHERE recovery_pct IS NOT NULL) AS data_through,
       (SELECT max(day) FROM analytics.daily WHERE recovery_pct IS NOT NULL)
         - (SELECT max(day) FROM analytics.model_var WHERE var = 'recovery_pct') AS stale_days,
       (SELECT count(*) FROM analytics.model_var) AS observations;
