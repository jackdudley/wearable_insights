-- 001_init: schemas + ops tables (PLAN.md section H)
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS analytics;
CREATE SCHEMA IF NOT EXISTS ops;

CREATE TABLE ops.oauth_token (
  provider text PRIMARY KEY, access_token text NOT NULL, refresh_token text NOT NULL,
  expires_at timestamptz NOT NULL, updated_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE ops.hr_config (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  hr_max smallint NOT NULL, hr_rest smallint NOT NULL, lthr smallint,
  zone_upper_bpm smallint[] NOT NULL,          -- tops of zones 0-4; zone 5 = above the last
  trimp_a numeric NOT NULL DEFAULT 0.64, trimp_b numeric NOT NULL DEFAULT 1.92);

INSERT INTO ops.hr_config (hr_max, hr_rest, lthr, zone_upper_bpm) VALUES (214, 51, 188, '{107,126,148,171,195}');

CREATE TABLE ops.job_run (
  run_id bigserial PRIMARY KEY, job text NOT NULL, started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz, status text NOT NULL DEFAULT 'running' CHECK (status IN ('running','ok','failed')),
  rows_upserted int, error text);
