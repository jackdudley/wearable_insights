-- F) Metabase "Today" tab. One native question per block; the header is the
-- chart type to pick. Metabase stores presentation, these files stay the source.
-- ponytail: pasted by hand. 7 cards built once isn't worth an API script.

-- ============================================================
-- 1a-1d. "This morning" — chart: Trend  (4 separate questions)
-- Trend wants exactly 2 columns, date + metric, and compares the
-- last row to the one before it. Swap the metric per card.
-- ============================================================
SELECT day, recovery_pct FROM analytics.daily
WHERE recovery_pct IS NOT NULL ORDER BY day;

SELECT day, round(hrv_z, 2) AS hrv_z FROM analytics.daily
WHERE hrv_z IS NOT NULL ORDER BY day;

SELECT day, round(rhr_z, 2) AS rhr_z FROM analytics.daily
WHERE rhr_z IS NOT NULL ORDER BY day;

SELECT day, round(asleep_min) AS asleep_min FROM analytics.daily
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
