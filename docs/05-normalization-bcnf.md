# 05 Normalization and BCNF Decomposition (English)

> Path: 1NF → 2NF → 3NF → BCNF. Each relation is checked level by level, followed by lossless-join and dependency-preservation verification.

## 1. Normal Form Criteria

- **1NF**: every attribute is atomic; no repeating groups or multivalued columns.
- **2NF**: eliminate partial dependencies of non-prime attributes on the key (on a composite key, a non-prime attribute must depend on the whole key).
- **3NF**: eliminate transitive dependencies of non-prime attributes (a non-key attribute must not depend on another non-key attribute).
- **BCNF**: for every nontrivial FD `α → β`, the determinant `α` is a superkey.

## 2. Relation-by-Relation Derivation

### 2.1 User (`user_id → name`)
- 1NF: atomic attributes, satisfied.
- 2NF: single-attribute key, no partial dependency, satisfied.
- 3NF: no transitive dependency, satisfied.
- BCNF: determinant `user_id` is a superkey, satisfied.
- **Result: User ∈ BCNF; no decomposition needed.**

### 2.2 ResourceType (`type_id → type_name, duration_limited, course_conflict`)
- 1NF / 2NF / 3NF: satisfied; single-attribute key, no transitive dependency.
- BCNF: determinant `type_id` is a superkey, satisfied.
- **Result: ResourceType ∈ BCNF; no decomposition needed.**

### 2.3 Venue (`venue_id → type_id, venue_name, capacity`)
- 1NF: satisfied.
- 2NF: single-attribute key, satisfied.
- 3NF: type-level attributes such as type name are split into ResourceType; `type_id` in Venue is a foreign key with no non-key transitive `venue_id → X → Y`, satisfied.
- BCNF: determinant `venue_id` is a superkey, satisfied.
- **Result: Venue ∈ BCNF; no decomposition needed.**

### 2.4 TimeSlot (`slot_id → slot_date, start_time, end_time, bookable`)
- All levels satisfied; alternate key `(slot_date, start_time)` is also a superkey.
- **Result: TimeSlot ∈ BCNF; no decomposition needed.**

### 2.5 CourseSchedule (`(venue_id, slot_id) → occupied`)
- 1NF: satisfied.
- 2NF: composite key; the only non-key attribute `occupied` depends on the whole `(venue_id, slot_id)`, not on a single attribute, satisfied.
- 3NF: no transitive dependency, satisfied.
- BCNF: determinant `(venue_id, slot_id)` is a superkey, satisfied.
- **Result: CourseSchedule ∈ BCNF; no decomposition needed.**

### 2.6 Booking (`booking_id → user_id, venue_id, booking_type, approval_result, status, created_at`)
- All levels satisfied; single-attribute key, no partial/transitive dependency.
- BCNF: determinant `booking_id` is a superkey, satisfied.
- **Result: Booking ∈ BCNF; no decomposition needed.**

### 2.7 BookingSlot (`(booking_id, slot_id) → ∅`)
- Pure M:N associative table with no non-key attributes; 1NF–BCNF satisfied.
- **Result: BookingSlot ∈ BCNF; no decomposition needed.**

### 2.8 Waitlist (`waitlist_id → booking_id, venue_id, slot_id, position, joined_at, promoted_at`)
- 1NF / 2NF / 3NF: satisfied; `booking_id` is an alternate superkey.
- BCNF: both candidate keys `waitlist_id` and `booking_id` are superkeys; every FD determinant is a superkey, satisfied.
- **Result: Waitlist ∈ BCNF; no decomposition needed.**

### 2.9 NotificationList (transitive dependency present)
Original schema:
- `notification_id → user_id, venue_id, booking_time, venue_name, reason, created_at`
- Transitive dependency: `notification_id → venue_id`, `venue_id → venue_name`.

**3NF check**: `venue_name` depends transitively on `notification_id` through the foreign key `venue_id`, violating 3NF; decomposition is required.

**Decomposition (normalized version)**:
- `NotificationList(notification_id PK, user_id FK, venue_id FK, booking_time, reason, created_at)`
- Venue name is obtained by joining Venue on `venue_id`; it is not redundantly stored here.

**BCNF check**:
- FD inside NotificationList: `notification_id → user_id, venue_id, booking_time, reason, created_at`; determinant `notification_id` is a superkey.
- The determinant of `venue_name`, namely `venue_id`, resides in Venue, where it is a superkey.
- **Result: both tables ∈ BCNF after decomposition.**

**Denormalized alternative (trail trade-off)**: if historical notifications must retain the venue name as it was at the time (even after renaming), the redundant `venue_name` may be kept as an explicit denormalized design, with its update-anomaly risk documented in the report (renaming a venue requires syncing historical records). The normalized version is adopted by default in this project.

## 3. Decomposition Quality Verification

### 3.1 Lossless Join
- After decomposition, NotificationList and Venue join on the common key `venue_id`:
  - `NotificationList ⨝ Venue` restores the venue name for each notification without information loss.
- Other relations are not decomposed and are inherently lossless.
- **Result: the decomposition is lossless.**

### 3.2 Dependency Preservation
- The original FD `venue_id → venue_name` is retained in Venue;
- Remaining FDs inside NotificationList are determined by its own primary key;
- No FD can only be verified across tables.
- **Result: the decomposition preserves dependencies.**

## 4. Final BCNF Relation Set

| Relation | Primary Key | Foreign Keys | Normal Form |
|---|---|---|---|
| User | user_id | — | BCNF |
| ResourceType | type_id | — | BCNF |
| Venue | venue_id | type_id | BCNF |
| TimeSlot | slot_id | — | BCNF |
| CourseSchedule | (venue_id, slot_id) | venue_id, slot_id | BCNF |
| Booking | booking_id | user_id, venue_id | BCNF |
| BookingSlot | (booking_id, slot_id) | booking_id, slot_id | BCNF |
| Waitlist | waitlist_id | booking_id, venue_id, slot_id | BCNF |
| NotificationList | notification_id | user_id, venue_id | BCNF |

## 5. Constraints Left for Downstream Implementation

- Capacity deduction, waitlist promotion, and position shift are implemented by triggers/transactions.
- Unique indexes (no duplicate active booking for the same user, venue, slot range), duration and booking-count limits are enforced in DDL and the application layer.
- Derived values (remaining seats, waitlist position, accumulated duration) are not persisted and are computed on demand.
