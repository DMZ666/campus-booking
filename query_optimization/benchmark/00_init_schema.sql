\set ON_ERROR_STOP on

-- Isolated benchmark schema. Equivalent to the project DDL plus expressions
-- for a large synthetic workload. No views or application triggers are needed.

DROP SCHEMA IF EXISTS role4_bench CASCADE;
CREATE SCHEMA role4_bench;
SET search_path TO role4_bench, public;

CREATE TYPE booking_category AS ENUM ('INDIVIDUAL', 'GROUP');
CREATE TYPE booking_status AS ENUM
    ('Confirmed', 'Waitlisted', 'Cancelled', 'Completed', 'Promoted');
CREATE TYPE approval_status AS ENUM ('APPROVED', 'REJECTED');

CREATE TABLE "User" (
    user_id VARCHAR(20) PRIMARY KEY,
    name TEXT NOT NULL
);

CREATE TABLE "ResourceType" (
    type_id SMALLSERIAL PRIMARY KEY,
    type_name TEXT NOT NULL UNIQUE,
    duration_limited BOOLEAN NOT NULL,
    course_conflict BOOLEAN NOT NULL
);

CREATE TABLE "Venue" (
    venue_id SMALLSERIAL PRIMARY KEY,
    type_id SMALLINT NOT NULL REFERENCES "ResourceType"(type_id),
    venue_name TEXT NOT NULL,
    capacity INTEGER NOT NULL CHECK (capacity > 0),
    CONSTRAINT venue_unique_name UNIQUE (type_id, venue_name)
);

CREATE TABLE "TimeSlot" (
    slot_id SERIAL PRIMARY KEY,
    slot_date DATE NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    bookable BOOLEAN NOT NULL DEFAULT true,
    CONSTRAINT slot_half_hour_aligned
        CHECK (EXTRACT(MINUTE FROM start_time) IN (0, 30)
           AND EXTRACT(SECOND FROM start_time) = 0),
    CONSTRAINT slot_length_30_min
        CHECK (end_time = (start_time + interval '30 minutes')::time),
    CONSTRAINT slot_unique UNIQUE (slot_date, start_time)
);

CREATE TABLE "CourseSchedule" (
    venue_id SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    slot_id INTEGER NOT NULL REFERENCES "TimeSlot"(slot_id),
    occupied BOOLEAN NOT NULL,
    PRIMARY KEY (venue_id, slot_id)
);

CREATE TABLE "Booking" (
    booking_id SERIAL PRIMARY KEY,
    user_id VARCHAR(20) NOT NULL REFERENCES "User"(user_id),
    venue_id SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    booking_type booking_category NOT NULL,
    approval_result approval_status,
    status booking_status NOT NULL DEFAULT 'Confirmed',
    created_at TIMESTAMP NOT NULL DEFAULT now(),
    slot_range TSRANGE NOT NULL,
    CONSTRAINT booking_range_valid CHECK (upper(slot_range) > lower(slot_range)),
    CONSTRAINT booking_range_bounds
        CHECK (lower_inc(slot_range) AND NOT upper_inc(slot_range)),
    CONSTRAINT booking_approval_rule
        CHECK ((booking_type = 'GROUP') = (approval_result IS NOT NULL))
);

CREATE INDEX booking_user_status_idx ON "Booking"(user_id, status);
CREATE INDEX booking_venue_idx ON "Booking"(venue_id);

CREATE TABLE "BookingSlot" (
    booking_id INTEGER NOT NULL REFERENCES "Booking"(booking_id),
    slot_id INTEGER NOT NULL REFERENCES "TimeSlot"(slot_id),
    PRIMARY KEY (booking_id, slot_id)
);

CREATE INDEX bookingslot_slot_idx ON "BookingSlot"(slot_id);

CREATE TABLE "Waitlist" (
    waitlist_id SERIAL PRIMARY KEY,
    booking_id INTEGER NOT NULL UNIQUE REFERENCES "Booking"(booking_id),
    venue_id SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    slot_id INTEGER NOT NULL REFERENCES "TimeSlot"(slot_id),
    position INTEGER,
    joined_at TIMESTAMP NOT NULL DEFAULT now(),
    promoted_at TIMESTAMP,
    CONSTRAINT waitlist_position_positive CHECK (position IS NULL OR position >= 1),
    CONSTRAINT waitlist_promoted_rule
        CHECK ((promoted_at IS NULL) = (position IS NOT NULL)),
    CONSTRAINT waitlist_promoted_not_before_joined
        CHECK (promoted_at IS NULL OR promoted_at >= joined_at)
);

CREATE INDEX waitlist_queue_idx ON "Waitlist"(venue_id, slot_id, position);

CREATE TABLE "NotificationList" (
    notification_id SERIAL PRIMARY KEY,
    user_id VARCHAR(20) NOT NULL REFERENCES "User"(user_id),
    venue_id SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    booking_time TSRANGE NOT NULL,
    venue_name TEXT NOT NULL,
    reason TEXT NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT now()
);

CREATE INDEX notification_user_idx ON "NotificationList"(user_id);

CREATE TABLE "SlotInventory" (
    venue_id SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    slot_id INTEGER NOT NULL REFERENCES "TimeSlot"(slot_id),
    booked_count INTEGER NOT NULL DEFAULT 0,
    capacity INTEGER NOT NULL,
    PRIMARY KEY (venue_id, slot_id),
    CONSTRAINT inventory_count_not_negative CHECK (booked_count >= 0),
    CONSTRAINT inventory_not_overbooked CHECK (booked_count <= capacity),
    CONSTRAINT inventory_capacity_positive CHECK (capacity > 0)
);

ANALYZE;
