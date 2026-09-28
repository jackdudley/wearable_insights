-- 002_journal: journal tables (PLAN.md section C)
CREATE TABLE core.tag_vocab (tag text PRIMARY KEY, description text NOT NULL);
INSERT INTO core.tag_vocab VALUES
  ('sick', 'ill or coming down with something'), ('travel', 'travel day or slept away from home'),
  ('late_meal', 'large meal within ~2 h of bed'), ('poor_sleep_env', 'noise, heat, unfamiliar bed');

CREATE TABLE core.journal_day (
  day date PRIMARY KEY,
  caffeine_servings smallint CHECK (caffeine_servings BETWEEN 0 AND 10),
  caffeine_last time,
  alcohol_drinks smallint CHECK (alcohol_drinks BETWEEN 0 AND 20),
  am_sunlight smallint CHECK (am_sunlight BETWEEN 0 AND 3),
  energy smallint CHECK (energy BETWEEN 1 AND 5),
  stress smallint CHECK (stress BETWEEN 1 AND 5),
  note text,
  prompted_at timestamptz, completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (caffeine_servings > 0 OR caffeine_last IS NULL));

CREATE TABLE core.journal_tag (
  day date REFERENCES core.journal_day(day) ON DELETE CASCADE,
  tag text REFERENCES core.tag_vocab(tag),
  source text NOT NULL DEFAULT 'button' CHECK (source IN ('button','llm')),
  PRIMARY KEY (day, tag));

CREATE TABLE core.session_rpe (
  session_id text PRIMARY KEY, prompted_at timestamptz NOT NULL,
  rpe smallint CHECK (rpe BETWEEN 1 AND 10), rated_at timestamptz);
