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

## Repository layout

| Path | Content | Role |
|---|---|---|
| `sql/` | Database implementation: `01_schema.sql`, `02_triggers.sql`, `03_seed_demo.sql`, `04_views.sql`, `05_tests.sql` | ② database implementation |
| `docs/` | Requirement & design docs: `demand.md`, entities & relations, ER diagram, relational schema, functional dependencies, BCNF normalization | ① requirements & design |
| `backend/` | FastAPI backend & transaction layer (parameterized SQL, explicit transaction boundaries, SQL-injection & concurrency demos) | ③ backend & transactions |
| `query_optimization/` | Analytics queries & index tuning | ④ query optimization |
| `frontend/` | Frontend presentation layer | ⑤ frontend |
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

## Team

| Role (per report Contribution Statement) | Member | Student ID | Major | GitHub |
|---|---|---|---|---|
| ① Requirements analysis, ER model, functional dependencies & BCNF decomposition | **Ziang Zhang** | 72640330 | Mathematics and Applied Mathematics | [@ZZA725](https://github.com/ZZA725) |
| ② DDL & integrity constraints, waitlist-promotion triggers, views | **Minzhi Dong** | 72642220 | Information Security | [@DMZ666](https://github.com/DMZ666) |
| ③ Business logic, parameterized queries, transaction boundaries & lost-update resolution | **Wei Ding** | 72642163 | Mathematics and Applied Mathematics | [@alyssa6520](https://github.com/alyssa6520) |
| ④ Analytical queries, indexes & execution-plan analysis | **Yuru Zeng** | 72642034 | Environmental Science | [@Zero-tech-create](https://github.com/Zero-tech-create) |
| ⑤ Demo interface, demo script & presentation flow | **Zengyu Tian** | 72642243 | Information Countermeasure Technology | [@Colleen022](https://github.com/Colleen022) |
| ⑥ Synthetic datasets, parallel benchmarks & report consolidation and proofreading | **Xin Xie** | 72642311 | Statistics | [@apodidae-ani](https://github.com/apodidae-ani) |
