# 01 Entity and Relation List (English)

> Derived from `demand.md` to support the subsequent ER diagram, relational schema, and FD list. This stage covers conceptual and logical design only; no DDL is written here.

## 1. Entities

| Entity | Description | Key Attributes | Candidate Key / Primary Key |
|---|---|---|---|
| User | The booker logged in with the campus account; student ID is read from the login session | user_id (student ID), name | `user_id` |
| ResourceType | The seven bookable resource types; type-level rules such as duration limit and course-conflict flag | type_id, type name, duration-limited flag, course-conflict flag | `type_id` |
| Venue | A specific venue under a type; venue attributes differ by type | venue_id, type, venue name, total capacity | `venue_id` |
| TimeSlot | A half-hour minimum bookable slot; 48 slots per day | slot_id, date, start time, end time, bookable flag | `slot_id` |
| CourseSchedule | Records only whether a venue slot is occupied / free; conflict check applies to multimedia classrooms and computer labs only | venue_id, slot_id, occupied flag | `(venue_id, slot_id)` |
| Booking | One individual or group booking spanning multiple slots; carries the booking status | booking_id, booker, venue, booking type, status, creation time | `booking_id` |
| BookingSlot | The half-hour slots covered by a booking, used for span representation and capacity deduction | booking_id, slot_id | `(booking_id, slot_id)` |
| Waitlist | The queue after a slot is full; FIFO ordered, storing position and promotion information | waitlist_id, related booking, venue, slot, position, join time, promotion time | `waitlist_id` |
| NotificationList | Record-only trail for displaced individuals and promoted waitlist users | notification_id, student ID, booking time, venue, reason, record time | `notification_id` |

## 2. Contents Not Modeled as Separate Entities (Design Decisions)

- **Group**: no separate group entity; represented by `Booking.booking_type = GROUP`, with the approval outcome stored on the booking.
- **Push notification**: no channel entity; the notification list keeps records only, and actual message sending is out of scope.
- **Contact details / member list**: not recorded per requirements.

## 3. Relationships and Cardinality

| Relationship | Entities | Cardinality | Description |
|---|---|---|---|
| Places booking | User — Booking | 1 : N | One user may have many bookings; each booking belongs to one user |
| Type contains venues | ResourceType — Venue | 1 : N | One type has many venues; each venue belongs to one type |
| Venue booked | Venue — Booking | 1 : N | One venue may be booked many times; each booking targets one venue |
| Booking covers slots | Booking — TimeSlot | M : N | Resolved through BookingSlot; one booking spans many slots, one slot is occupied by many bookings on different dates |
| Venue course schedule | Venue — CourseSchedule | 1 : N | One venue has schedule records for many slots |
| Waitlist maps to booking | Booking — Waitlist | 1 : 1 | A waitlisted booking has one waitlist record, retained after promotion |
| User generates notifications | User — NotificationList | 1 : N | One user may have many notification records |
| Venue links notifications | Venue — NotificationList | 1 : N | Each notification record corresponds to one venue |

## 4. Business Rules Mapped to Data Constraints

| Business Rule | Modeling Placement |
|---|---|
| Individual books directly; group approved offline, system records outcome only | `Booking.booking_type` + approval outcome field |
| Group occupies the whole slot and displaces existing individual bookings | After a group booking is entered, individual bookings for that slot are batch-set to "Cancelled" and logged to the notification list |
| Group booking entered ≥3 days in advance | Interval constraint between creation time and usage time (implemented in DDL / application layer) |
| Half-hour minimum unit; whole span must be available | Half-hour granularity in TimeSlot; BookingSlot records all covered slots |
| At most 3 active bookings per user | Constraint counting active booking records per user_id |
| Non-multimedia/study-room bookings ≤3 hours per session | Type-level duration rule + accumulated booking duration constraint |
| Course conflict applies to multimedia classrooms and computer labs only | ResourceType flags course-conflict participation; CourseSchedule checked for relevant venues only |
| Waitlist cap = total capacity × 20%, rounded up | Venue capacity and waitlist-position cap rule |
| FIFO promotion: position 1 auto-promoted, others shift forward | Waitlist.position ordered by join time |
| No-show does not release the slot or trigger promotion | Only cancellation releases; completed status auto-marked after slot ends |
| Completed marked automatically after slot ends | Automatic status transition on Booking.status |

## 5. Status Enumeration (Booking.status)

| Status | Identifier | Meaning |
|---|---|---|
| Confirmed | Confirmed | Booking successful; seat occupied |
| Waitlisted | Waitlisted | In the waitlist queue; current position recorded |
| Cancelled | Cancelled | Cancelled by the user or displaced by a group booking |
| Completed | Completed | Auto-marked by the system after the slot ends |
| Promoted | Promoted | Seat obtained through waitlist promotion |

## 6. Placeholders Left for Downstream Implementation (Not Implemented in Modeling)

- Triggers: automatic waitlist promotion, position shift, capacity deduction.
- Transactions and concurrency: lost-update handling and isolation levels during slot grabbing.
- Indexes and query optimization: slot queries, waitlist queue queries.
