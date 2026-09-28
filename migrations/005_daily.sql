-- 005_daily: core.session + analytics.daily + analytics.flags (PLAN.md section D)

-- ponytail: WHOOP workouts only. The plan's Garmin branch (core.activity UNION,
-- workout_match dedupe) lands with section B; column list is already its shape so
-- that arrives as a UNION ALL plus the NOT EXISTS filter, nothing else changes.
CREATE VIEW core.session AS
WITH s AS (
  SELECT 'whoop:' || w.workout_id AS session_id, 'whoop_only' AS source, w.sport,
         w.start_ts, w.end_ts, w.tz_offset,
         extract(epoch FROM w.end_ts - w.start_ts) / 60 AS duration_min, w.avg_hr,
         -- Banister TRIMP from average HR (no samples available)
         extract(epoch FROM w.end_ts - w.start_ts) / 60 * x.hrr * h.trimp_a * exp(h.trimp_b * x.hrr) AS trimp,
         'whoop' AS hr_source, w.workout_id AS whoop_workout_id, w.strain AS whoop_strain
  FROM core.whoop_workout w
  CROSS JOIN ops.hr_config h
  CROSS JOIN LATERAL (SELECT greatest(least((w.avg_hr - h.hr_rest)::numeric / (h.hr_max - h.hr_rest), 1), 0) AS hrr) x
  WHERE w.score_state = 'SCORED'
    AND w.end_ts - w.start_ts >= interval '10 minutes')
SELECT s.*,
       core.local_ts(s.start_ts, s.tz_offset)::date AS local_day,
       core.local_ts(s.end_ts, s.tz_offset) AS local_end,
       r.rpe, r.rpe * s.duration_min AS srpe
FROM s LEFT JOIN core.session_rpe r USING (session_id);

-- the daily table everything reads: one row per calendar day, D's exposures + D+1's outcomes
CREATE VIEW analytics.daily AS
WITH spine AS (
  SELECT d::date AS day
  FROM generate_series((SELECT min(day) FROM core.whoop_day), current_date, interval '1 day') d),
naps AS (
  SELECT wake_time::date AS day, sum(asleep_min) AS nap_min
  FROM core.whoop_sleep WHERE is_nap AND score_state = 'SCORED' GROUP BY 1),
train AS (
  SELECT local_day AS day, count(*) AS n_sessions, sum(duration_min) AS train_min,
         sum(trimp) AS load_trimp, sum(srpe) AS load_srpe, max(local_end) AS last_session_end
  FROM core.session GROUP BY 1),
tags AS (
  SELECT day, bool_or(tag = 'sick') AS sick, bool_or(tag = 'travel') AS travel,
         bool_or(tag = 'late_meal') AS late_meal, bool_or(tag = 'poor_sleep_env') AS poor_sleep_env
  FROM core.journal_tag GROUP BY 1),
base AS (
  SELECT s.day,
         extract(isodow FROM s.day)::int AS dow, extract(isodow FROM s.day) >= 6 AS is_weekend,
         w.recovery_pct, w.hrv_ms, ln(w.hrv_ms) AS ln_hrv, w.rhr, w.resp_rate, w.skin_temp_c,
         w.sleep_onset, w.wake_time, w.asleep_min, w.sleep_eff_pct, w.sleep_perf_pct,
         w.sws_min, w.rem_min, w.disturbances, w.sleep_need_min, w.day_strain,
         CASE WHEN w.day IS NOT NULL THEN coalesce(n.nap_min, 0) END AS nap_min,
         coalesce(t.n_sessions, 0) AS n_sessions, coalesce(t.train_min, 0) AS train_min,
         coalesce(t.load_trimp, 0) AS load_trimp, t.load_srpe, t.last_session_end,
         j.completed_at IS NOT NULL AS journal_complete,
         j.caffeine_servings, j.caffeine_last, j.alcohol_drinks, j.am_sunlight, j.energy, j.stress, j.note,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.sick, false) END AS sick,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.travel, false) END AS travel,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.late_meal, false) END AS late_meal,
         CASE WHEN j.completed_at IS NOT NULL THEN coalesce(g.poor_sleep_env, false) END AS poor_sleep_env
  FROM spine s
  LEFT JOIN core.whoop_day w USING (day)
  LEFT JOIN naps n USING (day)
  LEFT JOIN train t USING (day)
  LEFT JOIN core.journal_day j USING (day)
  LEFT JOIN tags g USING (day)),
roll AS (
  SELECT b.*,
         CASE WHEN count(ln_hrv) OVER w28 >= 14
              THEN (ln_hrv - avg(ln_hrv) OVER w28) / nullif(stddev_samp(ln_hrv) OVER w28, 0) END AS hrv_z,
         CASE WHEN count(rhr) OVER w28 >= 14
              THEN (rhr - avg(rhr) OVER w28) / nullif(stddev_samp(rhr) OVER w28, 0) END AS rhr_z,
         avg(load_trimp) OVER (ORDER BY day ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING) AS load_7d_prior,
         avg(load_trimp) OVER (ORDER BY day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING) AS load_28d_prior
  FROM base b
  WINDOW w28 AS (ORDER BY day ROWS BETWEEN 28 PRECEDING AND 1 PRECEDING)),
roll2 AS (
  SELECT r.*, avg(hrv_z) OVER w7 AS hrv_z_7d, avg(rhr_z) OVER w7 AS rhr_z_7d
  FROM roll r WINDOW w7 AS (ORDER BY day ROWS 6 PRECEDING))
SELECT d.*,
       -- derived exposures for day D
       CASE WHEN d.caffeine_servings = 0 THEN false
            WHEN d.caffeine_last IS NOT NULL THEN d.caffeine_last >= time '14:00' END AS caffeine_late,
       extract(epoch FROM nx.sleep_onset - (d.day + d.caffeine_last)) / 3600 AS h_caffeine_to_sleep,
       d.alcohol_drinks > 0 AS alcohol_any,
       d.am_sunlight >= 2 AS sunlight_10min,
       extract(epoch FROM nx.sleep_onset - d.last_session_end) / 3600 AS h_session_to_sleep,
       CASE WHEN d.n_sessions = 0 THEN false
            ELSE extract(epoch FROM nx.sleep_onset - d.last_session_end) / 3600 < 3 END AS late_session,
       -- outcomes: the night after D and the next day
       nx.sleep_onset AS sleep_onset_next, nx.recovery_pct AS recovery_next,
       nx.hrv_z AS hrv_z_next, nx.rhr_z AS rhr_z_next, nx.asleep_min AS asleep_min_next,
       nx.sleep_eff_pct AS sleep_eff_next, nx.energy AS energy_next
FROM roll2 d
LEFT JOIN roll2 nx ON nx.day = d.day + 1;

CREATE VIEW analytics.flags AS
SELECT day, flag, round(value::numeric, 2) AS value
FROM analytics.daily
CROSS JOIN LATERAL (VALUES
  ('hrv_very_low',   hrv_z,    hrv_z <= -2),
  ('rhr_very_high',  rhr_z,    rhr_z >= 2),
  ('hrv_low_7d',     hrv_z_7d, hrv_z_7d <= -0.5),
  ('hrv_down_rhr_up', hrv_z,   hrv_z <= -1 AND rhr_z >= 1)) AS f(flag, value, hit)
WHERE hit;
