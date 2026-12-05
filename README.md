# campus-booking

Campus Resource Reservation System — a database course project built around a
PostgreSQL core, with a FastAPI application layer on top.

The system supports **individual and group bookings** for seven categories of
campus resources (outdoor spaces, sports venues, computer labs, multimedia
classrooms, study rooms, seminar rooms and live-streaming rooms), with
capacity management, conflict checking, a FIFO waitlist with automatic
promotion, and a log-only notification list. Its central design decision:
**all business rules are enforced inside the database** (triggers +
constraints + atomic quota updates), so every client — the web app, psql, or
the test suite — shares the exact same rule set.

## Tech stack

- **Database**: PostgreSQL 15+ — relational tables, CHECK constraints,
  triggers and views enforce the core business rules.
- **Backend**: FastAPI (Python) — REST-style endpoints, three-layer
  architecture (routers / services / repository), transaction management and
  parameterized SQL.
- **Frontend**: plain HTML / CSS / vanilla JavaScript, served through a
  lightweight Python proxy (no Node.js dependency).

## Highlights

- **DB-enforced admission rules** — BEFORE INSERT triggers check
  non-bookable time slots, course conflicts, the 3-active-bookings cap,
  duration limits and per-user time overlap; invalid inserts are rejected at
  the source.
- **No overselling under concurrency** — quota deduction is a single atomic
  statement (`ON CONFLICT ... DO UPDATE ... WHERE booked_count < capacity`),
  relying on row locking instead of check-then-write application logic.
- **No overlapping active bookings per user** — enforced by the admission
  trigger (Rule 2), keeping the status condition and the user-facing error
  message in one place; every overlap check rides on TSRANGE operators.
- **Waitlist with FIFO auto-promotion** — capacity
  `ceil(capacity × 20%)`, position 1 is promoted automatically when a seat
  frees up; cancellation of active bookings triggers promotion.
- **Group displacement** — an approved group booking occupies the whole
  venue slot, cancels conflicting individual bookings and writes
  notifications (displaced users are *not* moved to the waitlist).
- **Reporting views + regression tests** — three views (remaining seats,
  user bookings, waitlist positions) and test suite `T01–T16` in
  `sql/05_tests.sql`.

## Directory structure

```
campus-booking/
├── docs/                          # ① requirements & design
│   ├── demand.md                  # requirements specification
│   ├── 01…05 *.md                 # conceptual model, ER diagram, relational
│   │                              #   schema, functional dependencies, BCNF
│   └── ER-Chen-EN.png / .svg      # Chen ER diagram
├── sql/                           # ② database implementation — see sql/README.md
│   ├── 01_schema.sql              # tables, CHECK constraints, atomic quotas
│   ├── 02_triggers.sql            # admission rules, waitlist promotion, displacement
│   ├── 03_seed_demo.sql           # presentation demo dataset
│   ├── 04_views.sql               # reporting views
│   └── 05_tests.sql               # test suite T01–T16
├── backend/                       # ③ FastAPI backend — see backend/README.md
│   ├── app/                       # routers / services / repository layers
│   └── demo/                      # SQL-injection & concurrency demos
├── query_optimization/            # ④ analytics & index tuning
│   ├── queries/                   # Q1–Q4 analytical SQL
│   ├── indexes/                   # create / drop scripts, rejected candidates
│   ├── benchmark/                 # isolated benchmark schema
│   ├── results/                   # saved execution plans (before / after)
│   └── REPORT.md / REPORT_CN.md   # optimization report (EN / 中文)
├── frontend/                      # ⑤ presentation layer — see frontend/README.md
│   ├── server.py                  # static server + API proxy (auto demo / live)
│   ├── start_demo.bat             # one-click demo mode
│   ├── start_live.py              # full-chain launcher (PG + FastAPI + frontend)
│   └── web/                       # single-page app (index.html + assets)
└── report/                        # ⑥ report, datasets & benchmarks
    ├── Final Project Report.md    # final project report
    ├── assets/                    # ER diagram & parallel-latency plot
    ├── datasets/                  # synthetic dataset dumps (small / large)
    ├── scripts/                   # dataset generators & benchmark runner
    └── results/                   # parallel benchmark results (CSV)
```

| Path | Content | Role |
|---|---|---|
| `docs/` | Requirement & design docs: `demand.md`, entities & relations, ER diagram, relational schema, functional dependencies, BCNF normalization | ① requirements & design |
| `sql/` | Database implementation: `01_schema.sql`, `02_triggers.sql`, `03_seed_demo.sql`, `04_views.sql`, `05_tests.sql` | ② database implementation |
| `backend/` | FastAPI backend & transaction layer (parameterized SQL, explicit transaction boundaries, SQL-injection & concurrency demos) | ③ backend & transactions |
| `query_optimization/` | Analytics queries Q1–Q4, index design, isolated benchmark & saved execution plans | ④ query optimization |
| `frontend/` | Single-page presentation layer with demo / live dual-mode server | ⑤ frontend |
| `report/` | Final report, synthetic datasets & parallel benchmarks | ⑥ report, datasets & benchmarks |

## Design documents (①)

- [`docs/demand.md`](docs/demand.md) — requirements specification; the rules
  enforced by `sql/02_triggers.sql` all trace back to it
- [`docs/01-entities-and-relations.md`](docs/01-entities-and-relations.md) &
  [`docs/02-er-diagram.md`](docs/02-er-diagram.md) — conceptual
  model (entities, relations and the Chen ER diagram)
- [`docs/03-relational-schema.md`](docs/03-relational-schema.md) — the
  relational schema that `sql/01_schema.sql` implements
- [`docs/04-functional-dependencies.md`](docs/04-functional-dependencies.md) &
  [`docs/05-normalization-bcnf.md`](docs/05-normalization-bcnf.md) —
  functional dependencies and the BCNF decomposition rationale

## Database (②)

See [`sql/README.md`](sql/README.md) — schema, triggers, demo data, views
and the T01–T16 test suite, with the interface contract for the application
layer.

Prerequisites: PostgreSQL 15+ (range types and trigger-based rule
enforcement).

```bash
createdb campus_booking
psql -d campus_booking -f sql/01_schema.sql
psql -d campus_booking -f sql/02_triggers.sql
psql -d campus_booking -f sql/03_seed_demo.sql
psql -d campus_booking -f sql/04_views.sql
psql -d campus_booking -f sql/05_tests.sql   # T01–T16, all should PASS
```

## Backend (③)

See [`backend/README.md`](backend/README.md) — FastAPI + psycopg2 with
explicit transaction boundaries, plus two teaching demos: SQL injection
(vulnerable vs. parameterized) and concurrent booking (lost update vs.
atomic quota fix).

```bash
cd backend
pip install -r requirements.txt
cp .env.example .env      # set DB_PASSWORD etc.
uvicorn app.main:app --reload --port 8000
```

## Query optimization (④)

See [`query_optimization/README.md`](query_optimization/README.md) — four
read-only analytical queries (Q1–Q4), index design with a before/after
benchmark in an isolated `role4_bench` schema, and the full write-up in
[`REPORT.md`](query_optimization/REPORT.md) (中文版
[`REPORT_CN.md`](query_optimization/REPORT_CN.md)).

```bash
psql -d campus_booking -f query_optimization/queries/q1_peak_demand.sql
psql -d campus_booking -f query_optimization/queries/q2_venue_utilization.sql
psql -d campus_booking -f query_optimization/queries/q3_waitlist_health.sql
psql -d campus_booking -f query_optimization/queries/q4_booking_lifecycle.sql
psql -d campus_booking -f query_optimization/indexes/01_create_indexes.sql
```

Observation windows (30 / 90 / 180 days) are set in a `params` CTE at the top
of each query; the benchmark workflow (drop indexes → capture warm plans →
re-create → capture again) is documented in the folder README, with saved
plan outputs in `query_optimization/results/`.

## Frontend (⑤)

See [`frontend/README.md`](frontend/README.md) — a plain HTML/CSS/JS
single-page app (7 pages) with two launch modes, served by a small Python
server that keeps static files and `/api` on the same origin (no CORS change
needed, no Node dependency).

```bash
cd frontend
python server.py          # auto-detect: LIVE proxy to FastAPI :8000, else DEMO built-in data
python start_live.py      # full chain: PostgreSQL + FastAPI + frontend, opens the browser
```

Windows one-click: `start_demo.bat` — demo mode with built-in data matching
`03_seed_demo.sql`, no database needed.

## Report (⑥)

See [`report/Final Project Report.md`](report/Final%20Project%20Report.md) —
the final written report, with the ER diagram and parallel-latency plot in
`report/assets/`. Synthetic dataset dumps live in `report/datasets/`
(`dataset_small.sql` / `dataset_large.sql` / `dataset_large_improved.sql`),
generated by the scripts in `report/scripts/`; parallel benchmark results
are in `report/results/`.

Load a dataset into a fresh database (the dumps are pg_dump exports):

```bash
createdb campus_booking
psql -d campus_booking -f report/datasets/dataset_small.sql
```

## Team

| Role (per report Contribution Statement) | Member | Student ID | Major | GitHub |
|---|---|---|---|---|
| ① Requirements analysis, ER model, functional dependencies & BCNF decomposition | **Ziang Zhang** | 72640330 | Mathematics and Applied Mathematics | [@ZZA725](https://github.com/ZZA725) |
| ② DDL & integrity constraints, waitlist-promotion triggers, views | **Minzhi Dong** | 72642220 | Information Security | [@DMZ666](https://github.com/DMZ666) |
| ③ Business logic, parameterized queries, transaction boundaries & lost-update resolution | **Wei Ding** | 72642163 | Mathematics and Applied Mathematics | [@alyssa6520](https://github.com/alyssa6520) |
| ④ Analytical queries, indexes & execution-plan analysis | **Yuru Zeng** | 72642034 | Environmental Science | [@Zero-tech-create](https://github.com/Zero-tech-create) |
| ⑤ Demo interface, demo script & presentation flow | **Zengyu Tian** | 72642243 | Information Countermeasure Technology | [@Colleen022](https://github.com/Colleen022) |
| ⑥ Synthetic datasets, parallel benchmarks & report consolidation and proofreading | **Xin Xie** | 72642311 | Statistics | [@apodidae-ani](https://github.com/apodidae-ani) |
