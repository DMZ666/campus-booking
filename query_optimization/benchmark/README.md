# Reproducible Benchmark

The benchmark uses a dedicated schema, `role4_bench`, so it cannot modify the
normal demo schema. It deliberately disables user triggers during bulk loading;
the goal is query-plan measurement, not trigger testing.

## Setup

From the folder containing `01_schema.sql`, set `PGOPTIONS` so the Role 4
scripts target the benchmark schema instead of the normal `public` schema:

```bash
export PGOPTIONS='-c search_path=role4_bench,public'   # PowerShell: $env:PGOPTIONS
psql -U postgres -d campus_booking -f ../benchmark/00_init_schema.sql
psql -U postgres -d campus_booking -f ../benchmark/01_generate_data.sql
psql -U postgres -d campus_booking -f ../benchmark/02_analyze.sql
```

Then run:

```bash
psql -U postgres -d campus_booking -f ../indexes/02_drop_indexes.sql
python ../scripts/run_explain.py --label before
psql -U postgres -d campus_booking -f ../indexes/01_create_indexes.sql
python ../scripts/run_explain.py --label after
```

## Dataset

- 90,000 bookings (88,800 individual + 1,200 group)
- 45 venues across all seven resource types
- 365 days x 48 half-hour slots
- status mix: 52% Confirmed, 8% Promoted, 15% Completed, 20% Cancelled, 5% Waitlisted
- 5,000 students
- approximately 270,000 BookingSlot rows
- 6,000 waitlist records

The generator is deterministic: the same PostgreSQL version and empty schema
produce the same row counts and the same keyset of random values.

## Measurement Notes

For each query, `run_explain.py`:

1. Runs one warm-up execution.
2. Captures `EXPLAIN (ANALYZE, BUFFERS, VERBOSE, FORMAT JSON)`.
3. Runs nine timed executions and reports median and p95 wall-clock times.

Execution-plan timing is PostgreSQL server time. Wall-clock timing includes
client round-trip overhead, so the report uses wall-clock median for the
headline improvement and analyzed plan time as a cross-check.
