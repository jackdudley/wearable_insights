-- 004_metabase_ro: read-only role for Metabase (PLAN.md section F)
-- Password is set out of band, never in git:
--   ALTER ROLE metabase_ro PASSWORD '<METABASE_RO_PASSWORD from .env>';
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'metabase_ro') THEN
    CREATE ROLE metabase_ro LOGIN;
  END IF;
END $$;

GRANT USAGE ON SCHEMA core, analytics TO metabase_ro;
GRANT SELECT ON ALL TABLES IN SCHEMA core, analytics TO metabase_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA core, analytics GRANT SELECT ON TABLES TO metabase_ro;
-- raw stays invisible: the core.whoop_* views run with their owner's rights.
