# Database Schema Reference

This document describes the database structures currently created by the SQL migrations in `migrations/`.

## Database layout

```text
One PostgreSQL database
|
+-- raw        Reserved for original source payloads
+-- core       Clean, application-level data
|   +-- tag_vocab
|   +-- journal_day
|   +-- journal_tag
|   +-- session_rpe
+-- analytics  Reserved for reports and statistical results
+-- ops        Operational data used to run the system
    +-- oauth_token
    +-- hr_config
    +-- job_run
```

The migrations currently create all four PostgreSQL schemas, but only `core` and `ops` currently contain tables. `raw` and `analytics` are placeholders for later migrations described in `PLAN.md`.

## PostgreSQL schemas

### `raw`

Intended for data exactly as received from external systems such as WHOOP or Garmin. Keeping the original payloads here makes it possible to replay ingestion and rebuild cleaned data if parsing rules change.

Current state: schema created, no tables in the current migrations.

### `core`

The main application data layer. Data here is typed and organized around real concepts in the application, such as a journaled day, a tag, or a training session rating.

Current tables:

- `core.tag_vocab`
- `core.journal_day`
- `core.journal_tag`
- `core.session_rpe`

### `analytics`

Intended for daily derived data, rules, statistical results, and weekly digests used by dashboards and reports.

Current state: schema created, no tables in the current migrations.

### `ops`

Operational data needed by workers and integrations. This includes API credentials, configuration, and job execution history.

Current tables:

- `ops.oauth_token`
- `ops.hr_config`
- `ops.job_run`

## Data types used here

| Type | Meaning |
| --- | --- |
| `text` | Variable-length text string |
| `date` | Calendar date without a time, such as `2026-09-27` |
| `time` | Time of day without a date |
| `timestamptz` | Date and time with time-zone handling |
| `smallint` | Small whole number |
| `int` | Whole number |
| `bigserial` | Auto-generated increasing `bigint` value, commonly used for IDs |
| `boolean` | `true` or `false` |
| `numeric` | Exact numeric value, useful for decimal configuration values |
| `smallint[]` | An array of `smallint` values |

## `ops` tables

### `ops.oauth_token`

One row per external provider's OAuth credentials.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `provider` | `text` | No | None | Primary key; identifies the provider, such as `whoop` |
| `access_token` | `text` | No | None | Current access token |
| `refresh_token` | `text` | No | None | Token used to obtain a new access token |
| `expires_at` | `timestamptz` | No | None | When the access token expires |
| `updated_at` | `timestamptz` | No | `now()` | When this token row was last updated |

Primary key: `provider`.

### `ops.hr_config`

The single-row heart-rate configuration used by training calculations.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `id` | `boolean` | No | `true` | Primary key; `CHECK (id)` means it must be `true`, enforcing one logical configuration row |
| `hr_max` | `smallint` | No | None | Maximum heart rate |
| `hr_rest` | `smallint` | No | None | Resting heart rate |
| `lthr` | `smallint` | Yes | None | Lactate threshold heart rate |
| `zone_upper_bpm` | `smallint[]` | No | None | Upper BPM limit for zones 0 through 4; zone 5 is above the final value |
| `trimp_a` | `numeric` | No | `0.64` | TRIMP calculation parameter |
| `trimp_b` | `numeric` | No | `1.92` | TRIMP calculation parameter |

Primary key: `id`.

The migration inserts the initial configuration:

```text
hr_max = 214
hr_rest = 51
lthr = 188
zone_upper_bpm = {107, 126, 148, 171, 195}
```

### `ops.job_run`

One row per execution of a background job.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `run_id` | `bigserial` | No | Auto-generated | Primary key for this execution |
| `job` | `text` | No | None | Name of the job that ran |
| `started_at` | `timestamptz` | No | `now()` | Start time |
| `finished_at` | `timestamptz` | Yes | None | Completion time; empty while still running |
| `status` | `text` | No | `'running'` | Must be `running`, `ok`, or `failed` |
| `rows_upserted` | `int` | Yes | None | Number of rows inserted or updated |
| `error` | `text` | Yes | None | Error details when the job fails |

Primary key: `run_id`.

Constraint:

```sql
CHECK (status IN ('running', 'ok', 'failed'))
```

## `core` tables

### `core.tag_vocab`

The allowed vocabulary of journal tags.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `tag` | `text` | No | None | Primary key; machine-readable tag name |
| `description` | `text` | No | None | Human-readable explanation of the tag |

Initial values include `sick`, `travel`, `late_meal`, and `poor_sleep_env`.

### `core.journal_day`

One row per calendar day that has journal data.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `day` | `date` | No | None | Primary key; the calendar day being recorded |
| `caffeine_servings` | `smallint` | Yes | None | Number of servings; must be from 0 through 10 |
| `caffeine_last` | `time` | Yes | None | Time of the last caffeine serving |
| `alcohol_drinks` | `smallint` | Yes | None | Number of drinks; must be from 0 through 20 |
| `am_sunlight` | `smallint` | Yes | None | Morning sunlight rating; must be from 0 through 3 |
| `energy` | `smallint` | Yes | None | Energy rating; must be from 1 through 5 |
| `stress` | `smallint` | Yes | None | Stress rating; must be from 1 through 5 |
| `note` | `text` | Yes | None | Free-form journal note |
| `prompted_at` | `timestamptz` | Yes | None | When the journal prompt was sent |
| `completed_at` | `timestamptz` | Yes | None | When the journal was completed |
| `updated_at` | `timestamptz` | No | `now()` | Last update time |

Primary key: `day`.

Additional rule:

```sql
CHECK (caffeine_servings > 0 OR caffeine_last IS NULL)
```

This prevents a last-caffeine time from being stored when the number of servings is zero. Most journal fields are nullable because a user may skip a question; an empty value means "not recorded," not automatically zero.

### `core.journal_tag`

A many-to-many link between journal days and the allowed tag vocabulary. One row means that one tag applies to one day.

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `day` | `date` | No | None | Foreign key to `core.journal_day(day)` |
| `tag` | `text` | No | None | Foreign key to `core.tag_vocab(tag)` |
| `source` | `text` | No | `'button'` | Must be `button` or `llm`; records how the tag was added |

Primary key: the pair `(day, tag)`. This prevents the same tag from being added twice to the same day.

Relationships:

```text
core.journal_day 1 ---- many core.journal_tag many ---- 1 core.tag_vocab
```

The day foreign key uses `ON DELETE CASCADE`, so deleting a journal day also deletes its associated tag rows.

### `core.session_rpe`

One row per training session's rating of perceived exertion (RPE).

| Field | Type | Null allowed? | Default | Rules / meaning |
| --- | --- | --- | --- | --- |
| `session_id` | `text` | No | None | Primary key; identifies the training session |
| `prompted_at` | `timestamptz` | No | None | When the RPE prompt was sent |
| `rpe` | `smallint` | Yes | None | Rating from 1 through 10 |
| `rated_at` | `timestamptz` | Yes | None | When the user supplied the rating |

The `rpe` field is nullable because the prompt may have been sent but not answered yet.

## Keys, nullability, and constraints

### Primary key

A primary key uniquely identifies a row. Examples:

```sql
core.journal_day(day)
ops.job_run(run_id)
```

A table can also use multiple fields together as its primary key, as `core.journal_tag` does with `(day, tag)`.

### Foreign key

A foreign key links one table to another and prevents references to nonexistent records. For example:

```sql
tag text REFERENCES core.tag_vocab(tag)
```

A `journal_tag` cannot use a tag unless that tag exists in `core.tag_vocab`.

### `NOT NULL`

`NOT NULL` means the field is required. A field without `NOT NULL` can contain SQL `NULL`, which means no value was recorded.

### `DEFAULT`

A default fills in a value when an insert does not provide one. For example, `updated_at` defaults to the current time.

### `CHECK`

A check constraint rejects values that do not satisfy a rule, such as requiring `energy` to be between 1 and 5.

## How to read a qualified table name

```sql
SELECT * FROM core.journal_day;
```

Read this from right to left:

- `journal_day` is the table.
- `core` is the PostgreSQL schema containing that table.
- Together, `core.journal_day` is the table's fully qualified name.

The schema provides the namespace. The `CREATE TABLE` definition provides the table's structural schema.

## Source migrations

- `migrations/001_init.sql` creates the four PostgreSQL schemas and the `ops` tables.
- `migrations/002_journal.sql` creates the `core` journal tables.
- `migrations/003_whoop.sql` creates `raw.whoop_record` plus the `core.whoop_*` views over it (see PLAN.md section A); this document does not yet describe them field by field.
