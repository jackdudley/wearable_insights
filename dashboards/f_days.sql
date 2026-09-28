-- F) Metabase "Days" tab. Journal behaviour beside what it predicted.
-- Both weekly cards start at your first journalled day: the WHOOP spine
-- reaches back to 2025-10-23 and would otherwise show ~48 empty weeks.

-- ============================================================
-- 1. "Journal + outcomes, last 30 days" — chart: Table
-- Day D's exposures beside D+1's outcomes. Read a row left to right.
-- ============================================================
SELECT day,
       caffeine_servings AS caff, caffeine_last AS caff_last, caffeine_late AS caff_late,
       alcohol_drinks AS drinks, am_sunlight AS sun, energy, stress,
       sick, travel, late_meal, poor_sleep_env,
       round(asleep_min_next) AS asleep_next,
       round(hrv_z_next, 2)   AS hrv_z_next,
       energy_next,
       note
FROM analytics.daily
WHERE journal_complete AND day > current_date - 30
ORDER BY day DESC;

-- ============================================================
-- 2. "Compliance by week" — chart: Bar
-- Goal line at 0.9. Below ~0.8 and the stats job (E) stays starved.
-- ============================================================
SELECT date_trunc('week', day)::date AS week,
       count(*) FILTER (WHERE journal_complete) AS days_logged,
       round(avg(journal_complete::int), 2) AS compliance
FROM analytics.daily
WHERE day >= (SELECT min(day) FROM core.journal_day)
  AND day <= current_date
GROUP BY 1 ORDER BY 1;

-- ============================================================
-- 3. "Exposure frequency by week" — chart: Bar, X=week, series=exposure
-- Denominator is journalled days, not calendar days, so this measures
-- behaviour rather than re-measuring compliance.
-- E5: an exposure needs to land on ~30-50% of days to be detectable.
-- ============================================================
SELECT date_trunc('week', d.day)::date AS week, e.exposure,
       round(avg(e.hit::int), 2) AS share
FROM analytics.daily d
CROSS JOIN LATERAL (VALUES
  ('caffeine_late',  d.caffeine_late),
  ('alcohol',        d.alcohol_any),
  ('am_sunlight',    d.sunlight_10min),
  ('late_session',   d.late_session)) AS e(exposure, hit)
WHERE d.journal_complete AND e.hit IS NOT NULL
GROUP BY 1, 2 ORDER BY 1, 2;
