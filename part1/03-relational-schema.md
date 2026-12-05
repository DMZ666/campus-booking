# 03 Relational Schema (English)

> Converted from the ER diagram. This stage lists table names, attributes, primary keys (PK), foreign keys (FK), and business constraints; data types, NOT NULL, CHECK, and triggers are left to the database implementation stage.

## 1. Schema List

### 1.1 User
| Attribute | Key | Description |
|---|---|---|
| user_id | PK | Student ID, read automatically from login session |
| name | | Name |

### 1.2 ResourceType
| Attribute | Key | Description |
|---|---|---|
| type_id | PK | Type ID |
| type_name | | Outdoor space / sports venue / computer lab / multimedia classroom / study room / discussion room / live streaming room |
| duration_limited | | Whether limited to 3 hours per session (false for multimedia classrooms and study rooms) |
| course_conflict | | Whether subject to course conflict check (true for multimedia classrooms and computer labs) |

### 1.3 Venue
| Attribute | Key | Description |
|---|---|---|
| venue_id | PK | Venue ID |
| type_id | FK → ResourceType.type_id | Resource type |
| venue_name | | Venue name |
| capacity | | Total capacity (basis for the quota cap) |

### 1.4 TimeSlot
| Attribute | Key | Description |
|---|---|---|
| slot_id | PK | Slot ID |
| slot_date | | Booking date |
| start_time | | Start time (hour or half hour) |
| end_time | | End time (hour or half hour) |
| bookable | | Whether the slot is open for booking (false for early morning / late night) |

### 1.5 CourseSchedule
| Attribute | Key | Description |
|---|---|---|
| venue_id | FK → Venue.venue_id | Venue ID |
| slot_id | FK → TimeSlot.slot_id | Slot ID |
| occupied | | Whether a course occupies the slot |
| **PK** | `(venue_id, slot_id)` | One schedule record per venue per slot |

### 1.6 Booking
| Attribute | Key | Description |
|---|---|---|
| booking_id | PK | Booking ID |
| user_id | FK → User.user_id | Booker student ID |
| venue_id | FK → Venue.venue_id | Booked venue |
| booking_type | | Individual / group |
| approval_result | | Group approval outcome (null for individual bookings) |
| status | | Confirmed / Waitlisted / Cancelled / Completed / Promoted |
| created_at | | Booking creation time |

### 1.7 BookingSlot
| Attribute | Key | Description |
|---|---|---|
| booking_id | FK → Booking.booking_id | Booking ID |
| slot_id | FK → TimeSlot.slot_id | Covered slot |
| **PK** | `(booking_id, slot_id)` | One detail row per booking per slot |

### 1.8 Waitlist
| Attribute | Key | Description |
|---|---|---|
| waitlist_id | PK | Waitlist ID |
| booking_id | FK → Booking.booking_id | Related booking |
| venue_id | FK → Venue.venue_id | Waitlisted venue |
| slot_id | FK → TimeSlot.slot_id | Waitlisted slot |
| position | | Current waitlist position (starting from 1) |
| joined_at | | Join time (FIFO ordering basis) |
| promoted_at | | Promotion time (null if not promoted) |

### 1.9 NotificationList
| Attribute | Key | Description |
|---|---|---|
| notification_id | PK | Notification ID |
| user_id | FK → User.user_id | Notifyee student ID |
| venue_id | FK → Venue.venue_id | Related venue |
| booking_time | | Notified booking time |
| venue_name | | Notified booking venue (redundant trail) |
| reason | | Reason such as group displacement / waitlist promotion |
| created_at | | Record creation time |

## 2. Foreign Key Summary

| Child Table | Foreign Key | References Parent Table |
|---|---|---|
| Venue | type_id | ResourceType.type_id |
| CourseSchedule | venue_id, slot_id | Venue.venue_id, TimeSlot.slot_id |
| Booking | user_id, venue_id | User.user_id, Venue.venue_id |
| BookingSlot | booking_id, slot_id | Booking.booking_id, TimeSlot.slot_id |
| Waitlist | booking_id, venue_id, slot_id | Booking.booking_id, Venue.venue_id, TimeSlot.slot_id |
| NotificationList | user_id, venue_id | User.user_id, Venue.venue_id |

## 3. Business Constraints (Defined at Modeling Stage, Implemented Downstream)

1. **Concurrent bookings**: at most 3 active booking records (Confirmed / Waitlisted / Promoted) per user.
2. **Single-session duration**: for types with `duration_limited = true`, accumulated span across slots ≤ 3 hours; other types are unlimited.
3. **Waitlist cap**: waitlist positions for a venue slot ≤ `ceil(capacity × 20%)`.
4. **Course conflict**: only venues with `course_conflict = true` must not overlap schedule records with `occupied = true`.
5. **Group lead time**: group booking `created_at` is at least 3 days before the used slot.
6. **Group occupancy**: after a group booking is entered, existing individual bookings for the same slot are batch-set to Cancelled and logged to the notification list.
7. **Status transition**: only cancellation releases a seat and triggers promotion; slot end auto-marks Completed; waitlist promotion sets Promoted without confirmation.
8. **Unique booking**: no two active bookings by the same user may cover the same venue slot range (exact unique index decided at implementation stage).

## 4. Design Points to Confirm at Implementation Stage

- Whether `approval_result` needs a separate approval entity (currently records the outcome only, no approval-flow table, per requirements).
- Whether group bookings need an occupied-headcount field (currently not recorded, per requirements).
- Whether the redundant `venue_name` in the notification list should be replaced by `venue_id` joined at query time.
