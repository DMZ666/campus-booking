# 04 Functional Dependency (FD) List (English)

> Notation: `α → β` means determinant set `α` functionally determines `β`; **prime attributes** are attributes in a candidate key; only nontrivial dependencies are listed. Candidate key abbreviated CK.

## 1. FDs by Relation

### 1.1 User
- `user_id → name`
- CK: `{user_id}`
- Dependency type: full dependency; no partial or transitive dependency.

### 1.2 ResourceType
- `type_id → type_name, duration_limited, course_conflict`
- CK: `{type_id}`
- Dependency type: full dependency.

### 1.3 Venue
- `venue_id → type_id, venue_name, capacity`
- CK: `{venue_id}`
- Reverse: `type_id ↛ venue_id` (one type contains many venues).
- Cross-table transitive note: `venue_id → type_id`, and `type_id → type_name`, but `type_name` has been split into ResourceType, so no transitive dependency remains inside Venue.

### 1.4 TimeSlot
- `slot_id → slot_date, start_time, end_time, bookable`
- `(slot_date, start_time) → slot_id` (unique per date and start time; alternate candidate key)
- CK: `{slot_id}`, alternate `{(slot_date, start_time)}`
- Dependency type: full dependency.

### 1.5 CourseSchedule
- `(venue_id, slot_id) → occupied`
- CK: `{(venue_id, slot_id)}`
- Dependency type: full dependency on the composite key; `venue_id ↛ occupied` and `slot_id ↛ occupied` (single attributes cannot determine it).

### 1.6 Booking
- `booking_id → user_id, venue_id, booking_type, approval_result, status, created_at`
- CK: `{booking_id}`
- Business uniqueness note: at most one active booking per user per venue slot range; this uniqueness is enforced across BookingSlot and does not form an FD on this table.
- Dependency type: full dependency.

### 1.7 BookingSlot
- `(booking_id, slot_id) → ∅` (associative table, no extra non-key attributes)
- CK: `{(booking_id, slot_id)}`
- Dependency type: pure M:N association; no partial dependency.

### 1.8 Waitlist
- `waitlist_id → booking_id, venue_id, slot_id, position, joined_at, promoted_at`
- `booking_id → waitlist_id` (one-to-one, so `booking_id` is also a candidate key)
- CK: `{waitlist_id}`, alternate `{booking_id}`
- Note: `position` follows the queue order of `(venue_id, slot_id, joined_at)`, which is an ordering rule rather than an FD; `promoted_at` depends on the actual promotion event.

### 1.9 NotificationList
- `notification_id → user_id, venue_id, booking_time, venue_name, reason, created_at`
- CK: `{notification_id}`
- **Transitive dependency note**: `notification_id → venue_id`, and `venue_id → venue_name` (see Venue), so `venue_name` depends transitively on `notification_id` through `venue_id`; this is a normalization item (see 05).

## 2. Summary of Partial and Transitive Dependencies

| Relation | Partial Dependency (Violates 2NF) | Transitive Dependency (Violates 3NF) | Disposition |
|---|---|---|---|
| User | None | None | High normal form |
| ResourceType | None | None | High normal form |
| Venue | None | None (type name split out) | High normal form |
| TimeSlot | None | None | High normal form |
| CourseSchedule | None | None | High normal form |
| Booking | None | None | High normal form |
| BookingSlot | None | None | High normal form |
| Waitlist | None | None | High normal form |
| NotificationList | None | `notification_id → venue_id → venue_name` | Remove redundancy in 05, or retain the trail field with justification |

## 3. Multivalued Dependency (MVD) Check

- All attributes are single-valued and atomic; no repeating groups exist, so **no nontrivial MVD requiring split remains**.
- The many-to-many Booking — TimeSlot relationship is materialized explicitly through BookingSlot, without storing multivalued sets in a single table.

## 4. Derived Attributes and Non-FD Data

- Waitlist position, remaining available seats, accumulated duration, and similar values are **derived/computed**, calculated by queries or triggers rather than stored as functionally determined persistent attributes.
- Status transition outcomes (Promoted / Completed / Cancelled) are triggered by business rules and do not constitute static FDs.
