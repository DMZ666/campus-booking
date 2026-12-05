# sql/ — Database Implementation (Role ②)

Deliverables of the database implementation part: schema, triggers, demo
data, views and a regression test suite. Run order: `01` → `02` → `03` →
`04` → `05` (see [Quick start](../README.md#quick-start-database)).

## Structure

```text
sql/
├── 01_schema.sql       DDL: 9 designed tables + SlotInventory quota ledger
│                       booking_fill_slots trigger (auto-expands slot_range
│                       into detail rows) + mk_range() helper (dates -> TSRANGE)
├── 02_triggers.sql     business rules: 4 triggers + 2 helper functions
│                       (admission + atomic quota claim, waitlist enqueue,
│                        cancellation/promotion, group displacement)
├── 03_seed_demo.sql    demo scenario: full slot + explicit waitlist + group displacement
├── 04_views.sql        3 views: remaining seats / my bookings / waitlist position
└── 05_tests.sql        regression suite T01–T16 (every rule proven to block violations)
```

- **`01_schema.sql`** — creates all 10 tables: the 9 designed in
  `docs/03-relational-schema.md` plus the implementation-level
  `SlotInventory` quota ledger. Also hosts the `booking_fill_slots`
  trigger (expands a booking's `slot_range` into `BookingSlot` detail rows;
  validates alignment / same-day / open hours) and the `mk_range()` helper
  (builds a TSRANGE from a date and two times).
- **`02_triggers.sql`** — the business rules themselves: admission checks
  with atomic quota claiming, waitlist enqueueing, cancellation /
  promotion handling and group displacement (4 triggers plus the
  `try_promote` / `waitlist_renumber` helper functions).
- **`03_seed_demo.sql`** — a self-contained demo scenario: Seminar Room A
  (capacity 6) with a full 14:00 slot, two explicit waitlist submissions
  and a group-displacement case — ready to demo without extra setup.
- **`04_views.sql`** — three views for the application layer:
  `v_slot_remaining` (booking page), `v_user_bookings` (my bookings) and
  `v_waitlist_position` (waitlist page), with example queries printed when
  the file runs.
- **`05_tests.sql`** — regression suite T01–T16: deliberately invalid data
  proving every constraint and trigger actually blocks violations; prints
  a `PASS` NOTICE per case.

## Schema overview (01_schema.sql)

The 9 tables follow [`docs/03-relational-schema.md`](../docs/03-relational-schema.md)
exactly: `User`, `ResourceType`, `Venue`, `TimeSlot`, `CourseSchedule`,
`Booking`, `BookingSlot`, `Waitlist`, `NotificationList`.

One implementation-level addition:

- **`SlotInventory`** — the per-slot capacity ledger (`booked_count` /
  `capacity` per venue half-hour slot). The core of oversell prevention:
  concurrent bookings race on one atomic statement (see Triggers below) and
  the database serializes them via row locking.

Two structural choices worth noting:

- **`Booking.slot_range` (TSRANGE)** stores the whole booking span. "≤ 3
  hours" and "≥ 3 days ahead" are one-line CHECK constraints on it; range
  operators (`&&`) drive every overlap check. Deliberate denormalization —
  the detail rows in `BookingSlot` remain the source of truth.
- **No-overlap is enforced in the trigger, not by an `EXCLUDE` constraint**
  (Rule 2 of `booking_admission`). Keeping the "active bookings only"
  condition and the user-facing error message in one place was preferred
  over a GiST exclusion constraint that would require the `btree_gist`
  extension.

## Triggers

The detail-row generation trigger and its helper live in `01_schema.sql`;
the business-rule triggers and helpers live in `02_triggers.sql`.

**In `01_schema.sql`:**

| Trigger / function | When | What it does |
|---|---|---|
| `booking_fill_slots` | AFTER INSERT OR UPDATE OF slot_range on Booking | Expands `slot_range` into `BookingSlot` detail rows automatically — the row count can never be wrong; rejects non-aligned times, cross-day spans and non-bookable slots |
| `mk_range(d, t1, t2)` | helper function | Builds a TSRANGE from a date and two times (used by seed data and examples) |

**In `02_triggers.sql`:**

| Trigger / function | When | What it does |
|---|---|---|
| `booking_admission` | BEFORE INSERT on Booking | Approval: a group booking may only be Confirmed with `approval_result='APPROVED'`. Rule 1: max 3 active bookings per user (group entries by the admin do not consume a student's quota). Rule 2: no overlap with one's own active bookings. Rule 3: ≤ 3 hours for duration-limited types. Rule 4: course conflict (only for participating types). Rule 5: no overlap with confirmed group bookings. Then capacity handling (below) |
| `booking_enqueue` | AFTER INSERT | Auto-enqueues explicit waitlist entries at the tail of the first fully-booked covered slot's queue; enforces the waitlist cap `ceil(capacity × 20%)` |
| `try_promote(venue, slot)` | called on cancellation | Promotes strictly queue position 1: converts only when the entire span is free, claims quota, renumbers the queue, writes a notification |
| `booking_after_update` | AFTER UPDATE of status | Cancelling a Confirmed booking releases the whole span and attempts promotion on each covered slot; cancelling a waitlist entry dequeues it; **slots already started do not release seats** |
| `waitlist_renumber` | helper | Shifts remaining positions forward after dequeue/promotion |
| `booking_group_displace` | AFTER group entry | Cancels overlapping individual bookings + writes notifications; clears overlapping waitlist entries + notifies; **no promotion is triggered** |

### Capacity handling inside `booking_admission`

- **Group bookings** occupy the whole range (`booked_count = capacity`).
- **Individual bookings** claim every covered slot atomically inside a
  subtransaction — the `INSERT ... ON CONFLICT ... DO UPDATE ... WHERE
  booked_count < capacity` pattern. If any slot cannot be claimed,
  everything rolls back and the booking is rejected with **two distinct
  messages**: fully booked ("submit a waitlist request explicitly") vs.
  partially booked ("book shorter segments"). Whether to waitlist is always
  the user's explicit decision — there is no auto-downgrade, and a waitlist
  entry is accepted only when **every** covered slot is already full.

## Views (04_views.sql)

- `v_slot_remaining` — one row per venue half-hour slot: capacity /
  remaining / `has_course` / `group_occupied`; data source for the booking
  page.
- `v_user_bookings` — all bookings of a user with waitlist position; data
  source for "my bookings".
- `v_waitlist_position` — queue contents and "how many people are ahead of
  me"; data source for the waitlist page.

Example queries for all three views are included and printed when the file
runs.

## Demo dataset (03_seed_demo.sql)

Seminar Room A (capacity 6), day +3: the 14:00 slot is filled by 6 people,
14:30 has 2, 15:00 and 15:30 have 1 each; bookings 7 and 8 are **explicit**
waitlist submissions (`status = 'Waitlisted'`) queued automatically by the
trigger, plus a group-displacement scenario. It gives the frontend and demos
something realistic to show without any setup.

## Interface contract with the application layer

- **Book**: INSERT into `Booking` with `status='Confirmed'` and a correct
  `slot_range`; do not pre-check availability — the trigger decides, and its
  RAISE message tells the client what to display.
- **Join waitlist**: after a "fully booked" rejection, INSERT with
  `status='Waitlisted'` (rejected if the span is not full). Queuing,
  positioning and the cap are automatic.
- **Cancel**: `UPDATE Booking SET status='Cancelled' WHERE ...` — release,
  promotion and dequeue are automatic.
- **Never** flip `Cancelled` back to `Confirmed` manually (quota would not
  be re-deducted); re-book with a fresh INSERT.
- Marking `Completed` / no-show statistics: backend responsibility
  (scheduled task), not this layer.

## Tests (05_tests.sql)

| Tests | Covered rule |
|---|---|
| T01–T10 | read-only rejections: student-ID format, positive capacity, half-hour alignment, no cross-day, open hours, group approval, 3-day lead time, 3-hour cap, course conflict, group overlap |
| T11 | full-range direct booking rejected + explicit waitlist entry + waitlist cap + leaving the queue (self-cleaning) |
| T12 / T13 | cancellation-triggered promotion / group displacement (demo scenarios, mutate data) |
| T14 / T15 | partially-full range rejected / fully-full range rejected + explicit waitlist join (self-cleaning) |
| T16 | same-user overlapping active booking rejected (no data change) |

Every case prints a `PASS` NOTICE when green. T12–T15 mutate data — re-run
`01`–`03` to restore the demo dataset before repeating the suite.
