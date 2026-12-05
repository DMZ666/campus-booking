# Query and Optimization Report

## 1. Scope

This section completes Role 4 of the campus resource reservation project. It
uses the relational schema, triggers, seed data, views, and backend queries from
Parts 1-3. The work has four deliverables:

1. Four read-only analytical queries that answer operational planning questions.
2. Four indexes selected from measured execution plans.
3. A reproducible benchmark with before/after evidence.
4. An explanation of why some candidate indexes were rejected.

The analytical SQL is in `queries/`, the retained indexes are in
`indexes/01_create_indexes.sql`, and the raw plans are in `results/`.

## 2. Analytical Queries

All queries use an explicit `params` CTE so the time window is changed in one
place. They do not use user-supplied string concatenation. If the date bounds
are later exposed through the API, they must be bound with `%s`.

### Q1: Peak demand by date and hour

File: `queries/q1_peak_demand.sql`

Purpose: identify the date/hour combinations with the highest demand and show
how much of the available seat inventory is actually claimed.

Business meaning:

- A normal individual booking claims one seat in each covered half-hour slot.
- A group booking claims the venue's full capacity in each covered half-hour.
- The active statuses are `Confirmed`, `Promoted`, and `Completed`.
- `Cancelled` and `Waitlisted` bookings do not consume seat inventory.

Main measure:

```text
seat utilization
= claimed seat half-hours / bookable seat half-hours
```

The query returns at most 50 date/hour rows, ordered by utilization. This keeps
the output dashboard-ready while retaining the full aggregation internally.

### Q2: Venue utilization ranking

File: `queries/q2_venue_utilization.sql`

Purpose: compare how intensively venues are used over a 90-day window.

Two measures are reported:

```text
time fill rate = occupied half-hours / bookable half-hours
seat utilization = claimed seat half-hours / available seat half-hours
```

The two measures answer different questions. A small study room can have high
seat utilization even when only a few half-hours are occupied, while a large
multimedia classroom can have a high time fill rate but low seat utilization.
Reporting both avoids ranking a large room only by its capacity.

### Q3: Waitlist pressure and promotion conversion

File: `queries/q3_waitlist_health.sql`

Purpose: show queue pressure and promotion effectiveness by venue.

The query reports:

- the requirement-derived waitlist cap, `ceil(capacity * 20%)`;
- the current number of queued records;
- the longest current position;
- average current waiting time;
- promoted count and promotion rate;
- average time from joining to promotion.

The promotion rate is descriptive. It does not claim that the waitlist caused a
particular cancellation; it measures the share of retained waitlist records for
which `promoted_at` is present.

### Q4: Booking lifecycle by resource type

File: `queries/q4_booking_lifecycle.sql`

Purpose: compare booking outcomes, duration, and lead time across resource
types.

The observation unit is each booking created in the 90-day window. The query
reports the booking count, average duration, average lead time, and the
       percentages of confirmed, cancelled, waitlisted, promoted, and completed
       records.

This supports decisions about which resource types need more capacity, tighter
waitlist monitoring, or further investigation of cancellation behavior.

## 3. Index Design

The base schema already has indexes for primary keys, `Booking(user_id,status)`,
`Booking(venue_id)`, `BookingSlot(slot_id)`, and the waitlist queue. Role 4 adds
four indexes only where the plans demonstrated a useful access path.

### 3.1 TimeSlot date covering index

```sql
CREATE INDEX ix_timeslot_date_cover_role4
    ON "TimeSlot" (slot_date, start_time)
    INCLUDE (slot_id, bookable);
```

Q1 and Q2 first restrict rows by `slot_date`. The old unique index supported the
range condition but still required heap access to retrieve `slot_id` and
`bookable`. The covering index permits an index-only scan and removes those heap
fetches.

### 3.2 BookingSlot covering index

```sql
CREATE INDEX ix_bookingslot_slot_cover_role4
    ON "BookingSlot" (slot_id)
    INCLUDE (booking_id);
```

The join direction is `TimeSlot -> BookingSlot -> Booking`. The existing
`bookingslot_slot_idx` contains `slot_id`, but the query also needs
`booking_id`. Adding it as an included column changes the repeated lookup from
an index scan plus heap fetch to an index-only scan.

### 3.3 Active booking covering index

```sql
CREATE INDEX ix_booking_active_venue_cover_role4
    ON "Booking" (venue_id, booking_id)
    INCLUDE (booking_type)
    WHERE status IN ('Confirmed', 'Promoted', 'Completed');
```

Q1 and Q2 never need cancelled or currently waitlisted bookings. The partial
predicate removes them from the index. Venue and booking identifiers support
the join, while the included booking type avoids heap access for the group
capacity calculation.

### 3.4 Booking creation-time covering index

```sql
CREATE INDEX ix_booking_created_cover_role4
    ON "Booking" (created_at)
    INCLUDE (booking_id, venue_id, status, booking_type, slot_range);
```

Q4 filters on `created_at` and reads only a small set of columns. The covering
index supports a bounded index-only scan. Because `slot_range` is a wide value,
the query still benefits only when the date predicate is selective enough; this
was verified rather than assumed.

### 3.5 Indexes tested and rejected

The detailed rejection note is in `indexes/03_rejected_indexes.md`. Two Q3
candidates were tested:

- a partial active-queue covering index;
- a historical `joined_at` covering index.

Q3 aggregates nearly the whole waitlist history. PostgreSQL correctly chose
sequential scans and the recorded plan was unchanged (`shared hit=977` before
and after). The existing `waitlist_queue_idx` already supports operational queue
head and promotion lookups, so the two extra indexes would add write overhead
without helping this analytical query. They were not retained.

## 4. Benchmark Method

### 4.1 Dataset

The benchmark schema is isolated as `role4_bench`. It contains:

- 90,000 bookings: 88,800 individual and 1,200 group;
- 5,000 students;
- 45 venues across all seven resource types;
- 365 days x 48 half-hour time slots;
- 226,280 BookingSlot rows;
- 6,000 retained waitlist records.

The generator uses deterministic PostgreSQL hashes, so repeated runs produce the
same row counts. The isolated benchmark schema omits application triggers because
the experiment measures read plans, not trigger behavior.

### 4.2 Controlled settings

The final comparison uses:

```sql
SET max_parallel_workers_per_gather = 0;
SET jit = off;
```

These settings remove unstable worker launch and JIT effects. Before each run,
`VACUUM (ANALYZE)` refreshes statistics. The harness executes one warm-up, then
nine timed executions per query. PostgreSQL version is 17.12.

### 4.3 Measurements

| Query | Before median | After median | Change | Before p95 | After p95 |
|---|---:|---:|---:|---:|---:|
| Q1 peak demand | 74.74 ms | 86.13 ms | +15.2%* | 100.37 ms | 98.82 ms |
| Q2 venue utilization | 184.01 ms | 140.89 ms | -23.4% | 215.67 ms | 190.74 ms |
| Q3 waitlist health | 24.73 ms | 27.79 ms | +12.3%* | 27.39 ms | 31.47 ms |
| Q4 booking lifecycle | 89.03 ms | 73.64 ms | -17.3% | 92.94 ms | 83.25 ms |

\* Q1 is an I/O optimization whose multi-way aggregate remains CPU-heavy on
this small local dataset; its median moved in the opposite direction in the
final run and is not claimed as a latency win. Q3 has no newly retained index
and its plan is unchanged. Both starred differences are treated as run-to-run
variation unless the buffer counts or plan costs corroborate a change.

Shared-buffer access also decreased:

| Query | Shared blocks before | Shared blocks after |
|---|---:|---:|
| Q1 | 21,751 | 4,652 |
| Q2 | 64,099 | 13,414 |
| Q3 | 977 | 977 |
| Q4 | 932 | 383 |

The Q3 buffer count is the strongest evidence that the waitlist query was not
changed by the retained indexes.

## 5. Execution-Plan Analysis

### 5.1 Q1: replacing heap fetches

Before the indexes, PostgreSQL used:

```text
Bitmap Index Scan on slot_unique
Bitmap Heap Scan on TimeSlot
Seq Scan on Booking (67,800 active rows)
Index Scan using bookingslot_slot_idx (1,440 loops)
```

After the indexes:

```text
Index Only Scan using ix_timeslot_date_cover_role4  (Heap Fetches: 0)
Index Only Scan using ix_booking_active_venue_cover_role4
Index Only Scan using ix_bookingslot_slot_cover_role4 (Heap Fetches: 0)
```

The join shape remains a hash join because the output still aggregates 13,094
booking-slot rows. The gain is from fewer heap reads, not from magic query
reordering. The number of shared blocks falls from 21,751 to 4,652. Q1's median
time is not a reliable win in this small local run because its multi-way
aggregation dominates CPU time. The I/O reduction is substantial and repeatable,
and the same indexes produce a clear latency reduction in Q2.

### 5.2 Q2: avoiding repeated table access

Before the indexes, Q2 performed a sequential scan of `Booking`, then an index
scan of `BookingSlot` that fetched heap pages for each booking identifier. After
the indexes, both high-volume inputs are index-only scans, and the selected
cover indexes contain every column needed by the aggregation and the group
capacity expression.

The query still sorts 40,927 joined rows to group them by venue and distinct
slot. That sort is expected. A separate index cannot remove the aggregate sort
without changing the query semantics, and the measured improvement already
comes from reducing I/O.

### 5.3 Q3: the correct plan is a sequential scan

Q3 scans nearly all waitlist history and joins it to bookings, venues, and
resource types. The estimated selectivity is close to one, so an index scan
would add random access rather than reduce work. The retained plan uses:

```text
Seq Scan on Waitlist
Seq Scan on Booking
Hash Join
HashAggregate
Sort
```

This is a useful conclusion for the report: an index is not automatically good.
The existing queue index remains valuable for the write path and for point
queries such as finding the current queue head, but it should not be forced into
the historical aggregate.

### 5.4 Q4: bounded lifecycle scan

Before the index, Q4 used a sequential scan over `Booking` and discarded 44,029
rows outside the 90-day window. After the index, PostgreSQL used:

```text
Index Only Scan using ix_booking_created_cover_role4
Index Cond: created_at in the last 90 days
Heap Fetches: 0
```

The index scan returns 45,971 in-window rows and reduces shared blocks from 932
to 383. This is the intended use of a covering index: narrow the window, then
read all projected columns from the index.

## 6. Optimization Discussion

The general complexity of the analytical queries is dominated by the number of
relevant booking-slot rows, not by the top-level sort:

```text
full scan:     O(N)
bounded scan:  O(log N + k)
aggregation:   O(k)
```

The indexes reduce the number of visited heap pages and the number of rows that
must enter the join. They do not change the asymptotic cost of the aggregation
itself. This is why Q1 and Q2 still perform hash joins and sorts after
optimization.

The optimization process followed four rules:

1. Start from a query shape that answers a real planning question.
2. Measure the existing plan before adding an index.
3. Add only indexes that support a predicate, join, or projection used by the
   query.
4. Re-run `EXPLAIN (ANALYZE, BUFFERS)` and remove candidates that do not improve
   the chosen plan.

## 7. Reproduction

From the project root:

```bash
$env:PGOPTIONS = '-c search_path=role4_bench,public'   # PowerShell

psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/00_init_schema.sql
psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/01_generate_data.sql
psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/02_analyze.sql

psql -U postgres -d campus_booking -f role4_query_optimization/indexes/02_drop_indexes.sql
python role4_query_optimization/scripts/run_explain.py --label before

psql -U postgres -d campus_booking -f role4_query_optimization/indexes/01_create_indexes.sql
python role4_query_optimization/scripts/run_explain.py --label after
```

`PGOPTIONS` makes the index scripts target `role4_bench`; the Python harness
sets the same `search_path` internally. Reset or unset `PGOPTIONS` before
installing indexes in the production `public` schema. The script writes
`results/before_plans.json`,
`results/before_plans.txt`, `results/after_plans.json`, and
`results/after_plans.txt`.

## 8. Report and Viva Talking Points

- The four queries cover demand, capacity use, waiting lists, and lifecycle
  outcomes; together they support both daily operations and planning.
- The key optimization is not "add many indexes". It is to change the hot joins
  from heap-fetching scans to index-only scans while keeping the aggregation
  logic correct.
- Q2 reports both time fill and seat utilization because one metric alone can
  mislead when venue capacities differ.
- Q3 demonstrates index rejection. The planner correctly prefers sequential
  scans for a low-selectivity historical aggregate.
- Q1 demonstrates a distinction between physical I/O and end-to-end latency:
  heap accesses fall sharply even though the CPU-heavy aggregate does not show
  a stable speedup on this small dataset.
- The before/after evidence includes latency, p95, shared buffers, and actual
  plan nodes. This is stronger than quoting only an estimated cost.
- The measurement environment is a local PostgreSQL 17.12 instance with one
  gather worker disabled and JIT disabled to keep comparisons stable.

## 9. Limitations

- The benchmark is synthetic. It is suitable for comparing access paths, not for
  making policy claims about real student demand.
- Timings vary with CPU scheduling and cache state. The p95 and plan-node
  evidence are reported alongside the median to make this visible.
- The analytical queries currently use constants in the `params` CTE. In an API,
  the same bounds must be passed as bound parameters.
- The Q1 status filter excludes waitlisted bookings from seat occupancy. This is
  correct for physical capacity, but it should not be interpreted as the total
  demand for a slot.
