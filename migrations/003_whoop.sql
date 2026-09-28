-- 003_whoop: raw landing table + typed views (PLAN.md section A)
CREATE TABLE raw.whoop_record (
  kind text NOT NULL CHECK (kind IN ('cycle','sleep','recovery','workout')),
  id text NOT NULL, updated_at timestamptz NOT NULL, payload jsonb NOT NULL,
  fetched_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (kind, id));

CREATE FUNCTION core.tz(offset_text text) RETURNS interval LANGUAGE sql IMMUTABLE AS
$$ SELECT replace(offset_text, 'Z', '+00:00')::interval $$;
CREATE FUNCTION core.local_ts(ts timestamptz, off interval) RETURNS timestamp LANGUAGE sql IMMUTABLE AS
$$ SELECT (ts AT TIME ZONE 'UTC') + off $$;

CREATE VIEW core.whoop_cycle AS
SELECT (payload->>'id')::bigint AS cycle_id,
       (payload->>'start')::timestamptz AS start_ts,
       (payload->>'end')::timestamptz AS end_ts,
       core.tz(payload->>'timezone_offset') AS tz_offset,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'strain')::numeric AS day_strain,
       (payload->'score'->>'kilojoule')::numeric AS day_kj,
       (payload->>'step_count')::int AS steps
FROM raw.whoop_record WHERE kind = 'cycle';

CREATE VIEW core.whoop_sleep AS
SELECT (r.payload->>'id')::uuid AS sleep_id,
       (r.payload->>'cycle_id')::bigint AS cycle_id,
       (r.payload->>'nap')::boolean AS is_nap,
       r.payload->>'score_state' AS score_state,
       core.local_ts((r.payload->>'start')::timestamptz, core.tz(r.payload->>'timezone_offset')) AS sleep_onset,
       core.local_ts((r.payload->>'end')::timestamptz,   core.tz(r.payload->>'timezone_offset')) AS wake_time,
       (ss->>'total_in_bed_time_milli')::numeric / 60000 AS in_bed_min,
       ((ss->>'total_light_sleep_time_milli')::numeric + (ss->>'total_slow_wave_sleep_time_milli')::numeric
        + (ss->>'total_rem_sleep_time_milli')::numeric) / 60000 AS asleep_min,
       (ss->>'total_slow_wave_sleep_time_milli')::numeric / 60000 AS sws_min,
       (ss->>'total_rem_sleep_time_milli')::numeric / 60000 AS rem_min,
       (ss->>'disturbance_count')::int AS disturbances,
       (sc->>'respiratory_rate')::numeric AS resp_rate,
       (sc->>'sleep_performance_percentage')::numeric AS sleep_perf_pct,
       (sc->>'sleep_efficiency_percentage')::numeric AS sleep_eff_pct,
       ((sn->>'baseline_milli')::numeric + (sn->>'need_from_sleep_debt_milli')::numeric
        + (sn->>'need_from_recent_strain_milli')::numeric + (sn->>'need_from_recent_nap_milli')::numeric) / 60000 AS sleep_need_min
FROM raw.whoop_record r
CROSS JOIN LATERAL (SELECT r.payload->'score' AS sc, r.payload->'score'->'stage_summary' AS ss,
                           r.payload->'score'->'sleep_needed' AS sn) j
WHERE r.kind = 'sleep';

CREATE VIEW core.whoop_recovery AS
SELECT (payload->>'cycle_id')::bigint AS cycle_id,
       (payload->>'sleep_id')::uuid AS sleep_id,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'user_calibrating')::boolean AS calibrating,
       (payload->'score'->>'recovery_score')::numeric AS recovery_pct,
       (payload->'score'->>'resting_heart_rate')::numeric AS rhr,
       (payload->'score'->>'hrv_rmssd_milli')::numeric AS hrv_ms,
       (payload->'score'->>'spo2_percentage')::numeric AS spo2_pct,
       (payload->'score'->>'skin_temp_celsius')::numeric AS skin_temp_c
FROM raw.whoop_record WHERE kind = 'recovery';

CREATE VIEW core.whoop_workout AS
SELECT (payload->>'id')::uuid AS workout_id,
       (payload->>'start')::timestamptz AS start_ts,
       (payload->>'end')::timestamptz AS end_ts,
       core.tz(payload->>'timezone_offset') AS tz_offset,
       payload->>'sport_name' AS sport,
       payload->>'score_state' AS score_state,
       (payload->'score'->>'strain')::numeric AS strain,
       (payload->'score'->>'average_heart_rate')::int AS avg_hr,
       (payload->'score'->>'max_heart_rate')::int AS max_hr
FROM raw.whoop_record WHERE kind = 'workout';

-- one row per wake date: the main sleep that ended that morning + its recovery + that day's cycle
CREATE VIEW core.whoop_day AS
SELECT DISTINCT ON (s.wake_time::date)
       s.wake_time::date AS day, s.sleep_id, s.cycle_id, s.sleep_onset, s.wake_time,
       s.asleep_min, s.in_bed_min, s.sws_min, s.rem_min, s.disturbances, s.resp_rate,
       s.sleep_perf_pct, s.sleep_eff_pct, s.sleep_need_min,
       r.recovery_pct, r.hrv_ms, r.rhr, r.spo2_pct, r.skin_temp_c,
       c.day_strain
FROM core.whoop_sleep s
LEFT JOIN core.whoop_recovery r ON r.sleep_id = s.sleep_id AND r.score_state = 'SCORED' AND NOT r.calibrating
LEFT JOIN core.whoop_cycle c ON c.cycle_id = s.cycle_id AND c.score_state = 'SCORED'
WHERE NOT s.is_nap AND s.score_state = 'SCORED'
ORDER BY s.wake_time::date, (r.sleep_id IS NOT NULL) DESC, s.asleep_min DESC;
