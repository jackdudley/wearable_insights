-- 006_wake: wake-time regularity at the day grain (not in PLAN.md).
-- Motivation: abs(wake_dev_min) vs recovery_pct is r = -0.33 raw, -0.24 after
-- residualising both on asleep_min (n = 324). Days over 90 min off baseline
-- average 53% recovery against 65% for days inside 30 min.
--
-- ponytail: its own view rather than columns bolted onto analytics.daily --
-- daily's final SELECT is `d.*`, so inserting columns means DROP ... CASCADE
-- and re-verifying D. Same day grain, joins on day. Fold it into daily if E
-- ends up registering this as an exposure.
CREATE VIEW analytics.wake AS
WITH w AS (
  SELECT day, wake_time, extract(epoch FROM wake_time - day::timestamp) / 60 AS wake_min
  FROM analytics.daily
  WHERE wake_time IS NOT NULL)
SELECT day, wake_time, wake_min,
       -- 28-day trailing, >=14 observations: same shape as daily's hrv_z
       CASE WHEN count(*) OVER t >= 14 THEN avg(wake_min) OVER t END AS wake_base_min,
       CASE WHEN count(*) OVER t >= 14 THEN wake_min - avg(wake_min) OVER t END AS wake_dev_min
FROM w
-- ponytail: plain mean, matching hrv_z. 6 of 338 nights are fragmented or
-- shifted (e.g. 2026-02-08 slept 06:40-14:17) and each drags its window by
-- ~10 min. Switch to a lateral percentile_cont if that ever misleads you.
WINDOW t AS (ORDER BY day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING);
