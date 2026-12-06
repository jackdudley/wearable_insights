-- F) Metabase "Today" tab. One native question per block; the header is the
-- chart type to pick. Metabase stores presentation, these files stay the source.
-- ponytail: pasted by hand. 7 cards built once isn't worth an API script.
-- ============================================================
-- 1a-1d. "This morning" — chart: Trend  (4 separate questions)
-- Trend wants exactly 2 columns, date + metric, and compares the
-- last row to the one before it. Swap the metric per card.
--
-- Raw units here, not z. A card is glanced at: 63 ms and 6.2 h read
-- instantly, -1.13 SD does not. The z framing lives on card 2 (with
-- the +/-1 reference lines) and the verdict lives in card 4's flags.
-- ponytail: deviates from PLAN.md F, which specced z on these.
-- ============================================================
SELECT day, recovery_pct FROM analytics.daily
WHERE recovery_pct IS NOT NULL ORDER BY day;

SELECT day, round(hrv_ms) AS hrv_ms FROM analytics.daily
WHERE hrv_ms IS NOT NULL ORDER BY day;

SELECT day, round(rhr) AS rhr FROM analytics.daily
WHERE rhr IS NOT NULL ORDER BY day;

SELECT day, round(asleep_min / 60, 1) AS asleep_h FROM analytics.daily
WHERE asleep_min IS NOT NULL ORDER BY day;

-- ============================================================
-- 2. "HRV & RHR, 90 days" — chart: Line
-- Set hrv_z to a dot/line-less series, the two _7d to lines,
-- ref_hi/ref_lo to thin grey lines.
-- ponytail: constant columns instead of Metabase goal lines --
-- a goal line is single-valued and we need both +1 and -1.
-- ============================================================
SELECT day,
       round(hrv_z, 2)    AS hrv_z,
       round(hrv_z_7d, 2) AS hrv_7d,
       round(rhr_z_7d, 2) AS rhr_7d,
       1 AS ref_hi, -1 AS ref_lo
FROM analytics.daily
WHERE day > current_date - 90
ORDER BY day;

-- ============================================================
-- 3. "Sleep vs need, 30 days" — chart: Combo
-- asleep_min as bars, sleep_need_min as a line. The gap is the story.
-- ============================================================
SELECT day,
       round(asleep_min)     AS asleep_min,
       round(sleep_need_min) AS sleep_need_min
FROM analytics.daily
WHERE day > current_date - 30 AND asleep_min IS NOT NULL
ORDER BY day;

-- ============================================================
-- 4. "Flags, last 14 days" — chart: Table
-- Conditional formatting: colour the flag column by value.
-- ============================================================
SELECT day, flag, value
FROM analytics.flags
WHERE day > current_date - 14
ORDER BY day DESC, flag;

-- ============================================================
-- 5. "Drift, 12 months" — chart: Line, rhr_7d on the RIGHT y-axis
-- Card 2 is blind to slow drift: hrv_z is measured against a trailing
-- 28-day mean, so the yardstick sinks with you and a months-long
-- decline reads as ~0. Raw units against a fixed axis is the only way
-- to see it. 7-day averages because daily raw HRV is unreadable.
-- Not in PLAN.md F; added after raw monthly means showed 100 ms (Dec)
-- -> 80 ms (Sep) while avg(hrv_z) stayed at -0.07 every month.
-- ============================================================
SELECT day,
       round(avg(hrv_ms) OVER w) AS hrv_7d_ms,
       round(avg(rhr)    OVER w, 1) AS rhr_7d
FROM analytics.daily
WHERE hrv_ms IS NOT NULL AND day > current_date - 365
WINDOW w AS (ORDER BY day ROWS 6 PRECEDING)
ORDER BY day;

-- ============================================================
-- 6. "Wake time vs baseline, 90 days" — chart: Line
-- wake_h as dots (no line), base_h as a solid line, hi/lo as thin grey.
-- Decimal hours because Metabase won't format minutes-since-midnight
-- as a clock: 7.6 reads as roughly 7:36.
-- Band is +/-90 min, the point where recovery actually drops off.
-- ============================================================
SELECT day,
       round(wake_min / 60, 2)             AS wake_h,
       round(wake_base_min / 60, 2)        AS base_h,
       round((wake_base_min + 90) / 60, 2) AS hi_h,
       round((wake_base_min - 90) / 60, 2) AS lo_h
FROM analytics.wake
WHERE day > current_date - 90 AND wake_base_min IS NOT NULL
ORDER BY day;

-- ============================================================
-- 7. "Wake regularity by week" — chart: Combo
-- avg_wake_h as bars (where you woke), spread_min as a line on the
-- RIGHT axis (how consistent you were). The line is the one to watch:
-- it is the week's own SD, so it answers "was this week ragged?"
-- ============================================================
SELECT date_trunc('week', day)::date AS week,
       count(*)                                AS nights,
       round(avg(wake_min) / 60, 2)            AS avg_wake_h,
       round(stddev_samp(wake_min))            AS spread_min
FROM analytics.wake
WHERE day > current_date - 180
GROUP BY 1 HAVING count(*) >= 4
ORDER BY 1;

-- ============================================================
-- 8. "Recovery by wake deviation" — chart: Bar, y = avg_recovery
-- Show avg_asleep_min alongside: irregular days are also shorter
-- nights, and that confound explains about a third of the gap.
-- Descriptive only. A real estimate with a CI is section E's job.
-- ============================================================
SELECT CASE WHEN abs(w.wake_dev_min) < 30 THEN '1. under 30 min'
            WHEN abs(w.wake_dev_min) < 60 THEN '2. 30-60 min'
            WHEN abs(w.wake_dev_min) < 90 THEN '3. 60-90 min'
            ELSE '4. over 90 min' END AS deviation,
       count(*)                     AS days,
       round(avg(d.recovery_pct))   AS avg_recovery,
       round(avg(d.asleep_min))     AS avg_asleep_min
FROM analytics.wake w
JOIN analytics.daily d USING (day)
WHERE w.wake_dev_min IS NOT NULL AND d.recovery_pct IS NOT NULL
GROUP BY 1 ORDER BY 1;
