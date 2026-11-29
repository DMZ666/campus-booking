-- ============================================================
-- Campus Resource Booking System - 01_schema.sql
-- Part 1: schema
--
-- The 9 tables from the relational schema, plus two
-- implementation-layer additions:
--   1. SlotInventory      per-venue per-slot capacity ledger
--   2. Booking.slot_range the [start, end) range of a whole booking
--
-- Usage: psql -U postgres -d <database> -f 01_schema.sql
-- ============================================================

SET client_encoding TO 'UTF8';

BEGIN;

-- ---------- Cleanup ----------
DROP TABLE IF EXISTS
  "BookingSlot", "Waitlist", "NotificationList", "Booking",
  "CourseSchedule", "SlotInventory", "TimeSlot", "Venue",
  "ResourceType", "User"
CASCADE;
DROP TYPE IF EXISTS booking_status, booking_category, approval_status CASCADE;
DROP FUNCTION IF EXISTS booking_fill_slots();
DROP FUNCTION IF EXISTS mk_range(DATE, TIME, TIME);

-- ---------- Enum types ----------
CREATE TYPE booking_category AS ENUM ('INDIVIDUAL', 'GROUP');          -- personal / group
CREATE TYPE booking_status   AS ENUM ('Confirmed', 'Waitlisted', 'Cancelled', 'Completed', 'Promoted');
CREATE TYPE approval_status  AS ENUM ('APPROVED', 'REJECTED');         -- offline approval result for group bookings

-- ---------- 1.1 User ----------
CREATE TABLE "User" (
    user_id   VARCHAR(20) PRIMARY KEY,             -- student ID, read from login session
    name      TEXT         NOT NULL,
    CONSTRAINT user_id_digits CHECK (user_id ~ '^[0-9]+$')   -- student ID must be digits only
);

-- ---------- 1.2 ResourceType ----------
CREATE TABLE "ResourceType" (
    type_id           SMALLSERIAL PRIMARY KEY,
    type_name         TEXT    NOT NULL UNIQUE,
    duration_limited  BOOLEAN NOT NULL,     -- whether limited to 3 hours per booking
    course_conflict   BOOLEAN NOT NULL      -- whether checked against the course schedule
);

-- ---------- 1.3 Venue ----------
CREATE TABLE "Venue" (
    venue_id   SMALLSERIAL PRIMARY KEY,
    type_id    SMALLINT NOT NULL REFERENCES "ResourceType"(type_id),
    venue_name TEXT     NOT NULL,
    capacity   INTEGER  NOT NULL,
    CONSTRAINT venue_capacity_positive CHECK (capacity > 0),
    CONSTRAINT venue_unique_name UNIQUE (type_id, venue_name)
);

-- ---------- 1.4 TimeSlot ----------
-- end_time '00:00' means the slot crosses midnight
CREATE TABLE "TimeSlot" (
    slot_id    SERIAL  PRIMARY KEY,
    slot_date  DATE    NOT NULL,
    start_time TIME    NOT NULL,
    end_time   TIME    NOT NULL,
    bookable   BOOLEAN NOT NULL DEFAULT true,     -- night slots are false
    CONSTRAINT slot_half_hour_aligned
        CHECK (EXTRACT(MINUTE FROM start_time) IN (0, 30) AND EXTRACT(SECOND FROM start_time) = 0),
    CONSTRAINT slot_length_30_min
        CHECK (end_time = (start_time + interval '30 minutes')::time),
    CONSTRAINT slot_unique UNIQUE (slot_date, start_time)
);

-- ---------- 1.5 CourseSchedule ----------
-- Only records busy/free; no course details. Missing rows mean free.
CREATE TABLE "CourseSchedule" (
    venue_id  SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    slot_id   INTEGER  NOT NULL REFERENCES "TimeSlot"(slot_id),
    occupied  BOOLEAN  NOT NULL,
    PRIMARY KEY (venue_id, slot_id)
);

-- ---------- 1.6 Booking ----------
-- One booking = one whole range. Cancellation and waitlisting are per booking, never per slot.
CREATE TABLE "Booking" (
    booking_id      SERIAL          PRIMARY KEY,
    user_id         VARCHAR(20)     NOT NULL REFERENCES "User"(user_id),
    venue_id        SMALLINT        NOT NULL REFERENCES "Venue"(venue_id),
    booking_type    booking_category NOT NULL,
    approval_result approval_status,                 -- NULL for individual bookings
    status          booking_status  NOT NULL DEFAULT 'Confirmed',
    created_at      TIMESTAMP       NOT NULL DEFAULT now(),
    slot_range      TSRANGE         NOT NULL,        -- [start, end), end exclusive
    CONSTRAINT booking_range_valid      CHECK (upper(slot_range) > lower(slot_range)),
    CONSTRAINT booking_range_bounds      CHECK (lower_inc(slot_range) AND NOT upper_inc(slot_range)),
    CONSTRAINT booking_approval_rule
        CHECK ((booking_type = 'GROUP') = (approval_result IS NOT NULL)),
    CONSTRAINT booking_group_3_days_ahead
        CHECK (booking_type = 'INDIVIDUAL' OR lower(slot_range) >= created_at + interval '3 days')
);

CREATE INDEX booking_user_status_idx  ON "Booking"(user_id, status);
CREATE INDEX booking_venue_idx        ON "Booking"(venue_id);

-- A user cannot hold two overlapping active bookings; enforced by the
-- booking_admission() trigger in 02_triggers.sql.

-- ---------- 1.7 BookingSlot ----------
-- Filled automatically by trigger booking_fill_slots() from slot_range; never insert manually.
CREATE TABLE "BookingSlot" (
    booking_id INTEGER NOT NULL REFERENCES "Booking"(booking_id),
    slot_id    INTEGER NOT NULL REFERENCES "TimeSlot"(slot_id),
    PRIMARY KEY (booking_id, slot_id)
);

CREATE INDEX bookingslot_slot_idx ON "BookingSlot"(slot_id);

-- ---------- 1.8 Waitlist ----------
-- One waitlisted booking = one row.
-- A whole-range booking queues on the "first chronologically full slot";
-- position starts at 1 per venue+slot queue.
-- After promotion the row is kept: position becomes NULL, promoted_at is stamped.
CREATE TABLE "Waitlist" (
    waitlist_id SERIAL      PRIMARY KEY,
    booking_id  INTEGER     NOT NULL UNIQUE REFERENCES "Booking"(booking_id),
    venue_id    SMALLINT    NOT NULL REFERENCES "Venue"(venue_id),
    slot_id     INTEGER     NOT NULL REFERENCES "TimeSlot"(slot_id),
    position    INTEGER,                          -- position exists only while queued
    joined_at   TIMESTAMP   NOT NULL DEFAULT now(),
    promoted_at TIMESTAMP,
    CONSTRAINT waitlist_position_positive CHECK (position IS NULL OR position >= 1),
    CONSTRAINT waitlist_promoted_rule
        CHECK ((promoted_at IS NULL) = (position IS NOT NULL)),
    CONSTRAINT waitlist_promoted_not_before_joined
        CHECK (promoted_at IS NULL OR promoted_at >= joined_at),
    CONSTRAINT waitlist_unique_position UNIQUE (venue_id, slot_id, position)
);

CREATE INDEX waitlist_queue_idx ON "Waitlist"(venue_id, slot_id, position);

-- ---------- 1.9 NotificationList ----------
-- Records only; no real push. venue_name is an intentional redundancy kept by design.
CREATE TABLE "NotificationList" (
    notification_id SERIAL      PRIMARY KEY,
    user_id         VARCHAR(20) NOT NULL REFERENCES "User"(user_id),
    venue_id        SMALLINT    NOT NULL REFERENCES "Venue"(venue_id),
    booking_time    TSRANGE     NOT NULL,
    venue_name      TEXT        NOT NULL,
    reason          TEXT        NOT NULL
                   CHECK (reason IN ('GROUP_DISPLACE', 'WAITLIST_PROMOTED', 'WAITLIST_CLEARED')),
    created_at      TIMESTAMP   NOT NULL DEFAULT now()
);

CREATE INDEX notification_user_idx ON "NotificationList"(user_id);

-- ---------- Implementation addition: SlotInventory ----------
-- One row = the ledger of one venue+slot. booked_count must never exceed capacity.
CREATE TABLE "SlotInventory" (
    venue_id     SMALLINT NOT NULL REFERENCES "Venue"(venue_id),
    slot_id      INTEGER  NOT NULL REFERENCES "TimeSlot"(slot_id),
    booked_count INTEGER  NOT NULL DEFAULT 0,
    capacity     INTEGER  NOT NULL,
    PRIMARY KEY (venue_id, slot_id),
    CONSTRAINT inventory_count_not_negative CHECK (booked_count >= 0),
    CONSTRAINT inventory_not_overbooked    CHECK (booked_count <= capacity),
    CONSTRAINT inventory_capacity_positive  CHECK (capacity > 0)
);

-- ---------- Utility: build a TSRANGE from a date and two times ----------
-- Example: mk_range(DATE '2026-12-01', '14:00', '16:00') -> [2026-12-01 14:00, 2026-12-01 16:00)
CREATE OR REPLACE FUNCTION mk_range(d DATE, t1 TIME, t2 TIME) RETURNS TSRANGE
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN t2 = '00:00'::time THEN TSRANGE(d + t1, (d + 1)::timestamp, '[)')
        ELSE TSRANGE(d + t1, d + t2, '[)')
    END
$$;

-- ---------- Trigger: fill BookingSlot automatically from slot_range ----------
-- Also performs three validations: start/end must be hour- or half-hour aligned,
-- must stay within one day, and every covered slot must be bookable.
-- Any violation raises an exception and the whole booking insert fails.
CREATE OR REPLACE FUNCTION booking_fill_slots() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    expected INTEGER;
    actual   INTEGER;
BEGIN
    IF EXTRACT(MINUTE FROM lower(NEW.slot_range)) NOT IN (0, 30)
       OR EXTRACT(SECOND FROM lower(NEW.slot_range)) <> 0
       OR EXTRACT(MINUTE FROM upper(NEW.slot_range)) NOT IN (0, 30)
       OR EXTRACT(SECOND FROM upper(NEW.slot_range)) <> 0 THEN
        RAISE EXCEPTION 'Booking start/end must be hour- or half-hour aligned: % ', NEW.slot_range;
    END IF;

    IF upper(NEW.slot_range)::date <> lower(NEW.slot_range)::date
       AND upper(NEW.slot_range)::time <> '00:00' THEN
        RAISE EXCEPTION 'A booking cannot span two days: % ', NEW.slot_range;
    END IF;

    DELETE FROM "BookingSlot" WHERE booking_id = NEW.booking_id;

    INSERT INTO "BookingSlot" (booking_id, slot_id)
    SELECT NEW.booking_id, s.slot_id
    FROM "TimeSlot" s
    WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
      AND (s.slot_date + s.start_time) <  upper(NEW.slot_range);

    GET DIAGNOSTICS actual = ROW_COUNT;
    expected := (EXTRACT(EPOCH FROM (upper(NEW.slot_range) - lower(NEW.slot_range))) / 1800)::int;

    IF actual <> expected THEN
        RAISE EXCEPTION 'Booking range does not match half-hour slots: expected % slots, found % (check that slots exist for the date)',
            expected, actual;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM "BookingSlot" bs
        JOIN "TimeSlot" s ON s.slot_id = bs.slot_id
        WHERE bs.booking_id = NEW.booking_id AND NOT s.bookable
    ) THEN
        RAISE EXCEPTION 'Booking covers non-bookable time slots: % ', NEW.slot_range;
    END IF;

    RETURN NEW;
END
$$;

-- Must be AFTER: in a BEFORE trigger the Booking row does not exist yet,
-- so BookingSlot's foreign key would fail.
CREATE TRIGGER booking_fill_slots_trg
    AFTER INSERT OR UPDATE OF slot_range ON "Booking"
    FOR EACH ROW EXECUTE FUNCTION booking_fill_slots();

COMMIT;
