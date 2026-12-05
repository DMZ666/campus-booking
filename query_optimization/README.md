# Role 4: Analytical Queries and Query Optimization

This folder contains the complete query and optimization deliverable for the
campus resource booking system.

## Contents

| Path | Purpose |
|---|---|
| `queries/q1_peak_demand.sql` | Date/hour demand and seat utilization |
| `queries/q2_venue_utilization.sql` | Venue ranking by seat and time utilization |
| `queries/q3_waitlist_health.sql` | Queue pressure, waiting time, and promotion conversion |
| `queries/q4_booking_lifecycle.sql` | Booking outcomes, duration, and lead time by resource type |
| `indexes/01_create_indexes.sql` | Four retained production indexes |
| `indexes/02_drop_indexes.sql` | Reverts every Role 4 index tested in the benchmark |
| `indexes/03_rejected_indexes.md` | Q3 candidates tested and rejected for no benefit |
| `benchmark/00_init_schema.sql` | Creates an isolated benchmark schema |
| `benchmark/01_generate_data.sql` | Generates the deterministic benchmark dataset |
| `benchmark/02_analyze.sql` | Refreshes planner statistics |
| `scripts/run_explain.py` | Captures warm plans and repeated execution timings |
| `results/` | Saved plan outputs and result payloads |
| `REPORT.md` | English report with SQL rationale, plans, and conclusions |
| `REPORT_CN.md` | 中文版查询与优化报告 |

## Run Against PostgreSQL

The scripts assume PostgreSQL 15 or later and the schema from
`part2/sql/01_schema.sql` through `04_views.sql`.

```bash
# 1. Load the normal database
psql -U postgres -d campus_booking -f 01_schema.sql
psql -U postgres -d campus_booking -f 02_triggers.sql
psql -U postgres -d campus_booking -f 03_seed_demo.sql
psql -U postgres -d campus_booking -f 04_views.sql

# 2. Run the four analytical queries
psql -U postgres -d campus_booking -f queries/q1_peak_demand.sql
psql -U postgres -d campus_booking -f queries/q2_venue_utilization.sql
psql -U postgres -d campus_booking -f queries/q3_waitlist_health.sql
psql -U postgres -d campus_booking -f queries/q4_booking_lifecycle.sql

# 3. Install indexes for normal production use
psql -U postgres -d campus_booking -f indexes/01_create_indexes.sql

# 4. Benchmark against the isolated role4_bench schema
export PGOPTIONS='-c search_path=role4_bench,public'  # PowerShell: $env:PGOPTIONS
psql -U postgres -d campus_booking -f indexes/02_drop_indexes.sql
python scripts/run_explain.py --label before
psql -U postgres -d campus_booking -f indexes/01_create_indexes.sql
python scripts/run_explain.py --label after
```

The benchmark database is intentionally separate from the normal demo data.
See `benchmark/README.md` for the isolated setup procedure.

## Query Parameters

The analytical SQL uses a `params` CTE so the observation window can be
changed in one place. The checked-in values are:

- Q1: last 30 days
- Q2: last 90 days
- Q3: waitlist records joined in the last 180 days, including today
- Q4: bookings created in the last 90 days, including today

All four queries are read-only and parameter values are constants, not user
input. If they are exposed through the application later, the date bounds must
be passed as `%s` parameters rather than concatenated into SQL.
