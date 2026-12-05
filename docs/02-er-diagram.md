# 02 ER Diagram (English)

## 1. ER Diagram (Mermaid)

> Notation: `||--o{` denotes one-to-many; `PK` primary key, `FK` foreign key. Attributes list core items decided at the modeling stage; types and CHECK constraints are left to the table-creation stage.

```mermaid
erDiagram
    USER ||--o{ BOOKING : "places"
    RESOURCE_TYPE ||--o{ VENUE : "contains"
    VENUE ||--o{ BOOKING : "is booked by"
    BOOKING ||--o{ BOOKING_SLOT : "covers"
    TIME_SLOT ||--o{ BOOKING_SLOT : "belongs to"
    VENUE ||--o{ COURSE_SCHEDULE : "schedules"
    BOOKING ||--o| WAITLIST : "waits in"
    USER ||--o{ NOTIFICATION_LIST : "receives"
    VENUE ||--o{ NOTIFICATION_LIST : "links"

    USER {
        string user_id PK "student ID"
        string name "name"
    }
    RESOURCE_TYPE {
        int type_id PK "type ID"
        string type_name "type name"
        bool duration_limited "limited to 3 hours"
        bool course_conflict "participates in course conflict"
    }
    VENUE {
        int venue_id PK "venue ID"
        int type_id FK "type"
        string venue_name "venue name"
        int capacity "total capacity"
    }
    TIME_SLOT {
        int slot_id PK "slot ID"
        date slot_date "date"
        time start_time "start time"
        time end_time "end time"
        bool bookable "bookable flag"
    }
    COURSE_SCHEDULE {
        int venue_id FK "venue ID"
        int slot_id FK "slot ID"
        bool occupied "course occupied"
    }
    BOOKING {
        int booking_id PK "booking ID"
        string user_id FK "booker student ID"
        int venue_id FK "venue ID"
        string booking_type "individual/group"
        string approval_result "group approval outcome"
        string status "confirmed/waitlisted/cancelled/completed/promoted"
        datetime created_at "creation time"
    }
    BOOKING_SLOT {
        int booking_id FK "booking ID"
        int slot_id FK "slot ID"
    }
    WAITLIST {
        int waitlist_id PK "waitlist ID"
        int booking_id FK "booking ID"
        int venue_id FK "venue ID"
        int slot_id FK "slot"
        int position "waitlist position"
        datetime joined_at "join time"
        datetime promoted_at "promotion time"
    }
    NOTIFICATION_LIST {
        int notification_id PK "notification ID"
        string user_id FK "notifyee student ID"
        int venue_id FK "venue ID"
        datetime booking_time "booking time"
        string venue_name "booking venue"
        string reason "notification reason"
        datetime created_at "record time"
    }
```

## 2. Cardinality and Participation Constraints

| Relationship | Cardinality | Participation | Description |
|---|---|---|---|
| User — Booking | 1 : N | Total participation of Booking | Every booking belongs to one logged-in user |
| ResourceType — Venue | 1 : N | Total participation of Venue | Every venue belongs to one type |
| Venue — Booking | 1 : N | Total participation of Booking | Every booking targets one specific venue |
| Booking — TimeSlot | M : N | Total participation of both | Resolved through BookingSlot; a booking spans many half-hour slots |
| Venue — CourseSchedule | 1 : N | Partial participation of CourseSchedule | Schedule records exist only for venues subject to course conflict |
| Booking — Waitlist | 1 : 1 | Partial participation of Waitlist | Only waitlisted bookings produce a waitlist record |
| User — NotificationList | 1 : N | Partial participation of NotificationList | Records are produced only for notified users |
| Venue — NotificationList | 1 : N | Partial participation of NotificationList | Each notification record links to one venue |

## 3. Key Modeling Decisions

- **One-to-one Booking — Waitlist**: waitlisting is a booking status; the waitlist record depends on the booking and is retained after promotion for traceability, rather than creating a separate booking.
- **BookingSlot as the M:N associative entity**: represents multi-slot bookings and supports per-slot occupancy counting and capacity deduction.
- **Separate CourseSchedule table**: course conflict applies to only some types, avoiding redundant schedule columns on the booking table.
- **Type-level rules pushed to ResourceType**: duration limit and course-conflict flags are type-level rules, not repeated on every venue.
