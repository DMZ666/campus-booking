-- ============================================================
-- Campus Resource Booking System - 02_triggers.sql
-- Part 2: triggers (all business rules live in the DB layer)
--
-- Run 01_schema.sql first, then this file.
-- This file contains:
--   1. booking_admission      booking submission: validations + atomic capacity claim;
--                             rejected if ANY covered slot is full (waitlist is explicit)
--   2. booking_enqueue        waitlist entry: queues on the first full slot, checks the waitlist cap
--   3. booking_status_trg     cancellation: releases capacity for the whole booking + triggers
--                             promotion / leaves the waitlist queue
--   4. booking_group_displace group booking: displaces overlapping individual bookings,
--                             clears waitlists, writes notifications (no promotion)
--   5. try_promote            waitlist promotion (called by the cancel trigger)
--   6. waitlist_renumber      renumbers a whole waitlist queue
-- ============================================================

SET client_encoding TO 'UTF8';

BEGIN;

-- Make the waitlist position unique constraint DEFERRABLE so a whole-queue
-- renumbering does not trip the uniqueness check midway.
ALTER TABLE "Waitlist" DROP CONSTRAINT IF EXISTS waitlist_unique_position;
ALTER TABLE "Waitlist" ADD CONSTRAINT waitlist_unique_position
    UNIQUE (venue_id, slot_id, position) DEFERRABLE INITIALLY IMMEDIATE;

-- ---------- Cleanup (for reruns) ----------
DROP TRIGGER IF EXISTS booking_admission_trg        ON "Booking";
DROP TRIGGER IF EXISTS booking_enqueue_trg          ON "Booking";
DROP TRIGGER IF EXISTS booking_status_trg           ON "Booking";
DROP TRIGGER IF EXISTS booking_group_displace_trg   ON "Booking";
DROP FUNCTION IF EXISTS booking_admission();
DROP FUNCTION IF EXISTS booking_enqueue();
DROP FUNCTION IF EXISTS booking_after_update();
DROP FUNCTION IF EXISTS booking_group_displace();
DROP FUNCTION IF EXISTS try_promote(INT, INT);
DROP FUNCTION IF EXISTS waitlist_renumber();

-- ============================================================
-- 1. Booking submission (BEFORE INSERT)
--    Normal booking: the app inserts with 'Confirmed' and the trigger decides:
--    all slots free -> stays Confirmed; ANY slot full -> RAISE EXCEPTION.
--    (Fully full: "fully booked, you may waitlist"; partially full: "book shorter segments")
--    Waitlist: when the user explicitly chooses waitlist, insert with 'Waitlisted';
--    accepted only when every covered slot is full.
-- ============================================================
CREATE OR REPLACE FUNCTION booking_admission() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_type     RECORD;
    v_count    INT;
    v_free     INT;
    expected   INT;
    claimed    INT;
BEGIN
    -- A group booking must be approved to be Confirmed
    IF NEW.booking_type = 'GROUP'
       AND NEW.approval_result IS DISTINCT FROM 'APPROVED'
       AND NEW.status = 'Confirmed' THEN
        RAISE EXCEPTION 'Group booking without approval cannot be confirmed as Confirmed';
    END IF;

    SELECT rt.duration_limited, rt.course_conflict
      INTO v_type
      FROM "Venue" v JOIN "ResourceType" rt ON rt.type_id = v.type_id
     WHERE v.venue_id = NEW.venue_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Venue does not exist: %', NEW.venue_id;
    END IF;

    -- Rule 1: a user holds at most 3 active bookings (Confirmed/Waitlisted/Promoted)
    -- (group bookings are entered by the admin and do not consume a student's quota)
    IF NEW.booking_type = 'INDIVIDUAL' THEN
        SELECT count(*) INTO v_count
        FROM "Booking"
        WHERE user_id = NEW.user_id
          AND status IN ('Confirmed', 'Waitlisted', 'Promoted')
          AND booking_id <> NEW.booking_id;
        IF v_count >= 3 THEN
            RAISE EXCEPTION 'User % already holds 3 active bookings and cannot book more', NEW.user_id;
        END IF;
    END IF;

    -- Rule 2: a user cannot hold two overlapping active bookings
    IF NEW.booking_type = 'INDIVIDUAL' AND EXISTS (
        SELECT 1 FROM "Booking" b
        WHERE b.user_id = NEW.user_id
          AND b.booking_id <> NEW.booking_id
          AND b.status IN ('Confirmed', 'Waitlisted', 'Promoted')
          AND b.slot_range && NEW.slot_range
    ) THEN
        RAISE EXCEPTION 'Booking rejected: this range overlaps with one of your active bookings; please pick another time and rebook';
    END IF;

    -- Rule 3: for duration-limited types, one booking is at most 3 hours
    IF v_type.duration_limited
       AND (upper(NEW.slot_range) - lower(NEW.slot_range)) > interval '3 hours' THEN
        RAISE EXCEPTION 'This resource type allows at most 3 hours per booking: % ', NEW.slot_range;
    END IF;

    -- Rule 4: course conflict (only for types that participate in the check)
    IF v_type.course_conflict AND EXISTS (
        SELECT 1
        FROM "CourseSchedule" cs
        WHERE cs.venue_id = NEW.venue_id
          AND cs.occupied
          AND cs.slot_id IN (
              SELECT s.slot_id FROM "TimeSlot" s
              WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
                AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
          )
    ) THEN
        RAISE EXCEPTION 'Booking range conflicts with a scheduled course: % ', NEW.slot_range;
    END IF;

    -- Rule 5: no overlap with confirmed group bookings (requirement 6.2)
    IF EXISTS (
        SELECT 1 FROM "Booking" g
        WHERE g.venue_id = NEW.venue_id
          AND g.booking_type = 'GROUP'
          AND g.status IN ('Confirmed', 'Promoted', 'Completed')
          AND g.slot_range && NEW.slot_range
    ) THEN
        RAISE EXCEPTION 'Booking range is occupied by a group booking: % ', NEW.slot_range;
    END IF;

    -- Capacity: a group booking occupies the whole range
    IF NEW.booking_type = 'GROUP' AND NEW.status = 'Confirmed' THEN
        INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
        SELECT NEW.venue_id, s.slot_id, v.capacity, v.capacity
        FROM "Venue" v
        JOIN "TimeSlot" s
          ON (s.slot_date + s.start_time) >= lower(NEW.slot_range)
         AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
        WHERE v.venue_id = NEW.venue_id
        ON CONFLICT (venue_id, slot_id) DO UPDATE
            SET booked_count = EXCLUDED.capacity,
                capacity     = EXCLUDED.capacity;
        RETURN NEW;
    END IF;

    -- Explicit waitlist submission (user chose waitlist, inserted with status='Waitlisted'):
    -- accepted only when EVERY covered slot is full (requirement 8.1); otherwise book directly.
    IF NEW.booking_type = 'INDIVIDUAL' AND NEW.status = 'Waitlisted' THEN
        IF EXISTS (
            SELECT 1
            FROM "TimeSlot" s
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
            WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
              AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
              AND (i.slot_id IS NULL OR i.booked_count < i.capacity)
        ) THEN
            RAISE EXCEPTION 'Selected range still has free slots; no need to waitlist, please book directly';
        END IF;
    END IF;

    -- Capacity: atomic claim for individual bookings.
    -- Key point: the whole claim attempt runs inside a subtransaction; if it cannot
    -- claim every slot, everything rolls back and the booking is REJECTED.
    -- The message differs for fully full vs partially full;
    -- whether to waitlist is the user's explicit decision (no auto-downgrade).
    IF NEW.booking_type = 'INDIVIDUAL'
       AND NEW.status IN ('Confirmed', 'Promoted', 'Completed') THEN
        expected := (EXTRACT(EPOCH FROM (upper(NEW.slot_range) - lower(NEW.slot_range))) / 1800)::int;
        BEGIN
            INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
            SELECT NEW.venue_id, s.slot_id, 1, v.capacity
            FROM "Venue" v
            JOIN "TimeSlot" s
              ON (s.slot_date + s.start_time) >= lower(NEW.slot_range)
             AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
            WHERE v.venue_id = NEW.venue_id
            ON CONFLICT (venue_id, slot_id) DO UPDATE
                SET booked_count = "SlotInventory".booked_count + 1
                WHERE "SlotInventory".booked_count < "SlotInventory".capacity;
            GET DIAGNOSTICS claimed = ROW_COUNT;
            IF claimed <> expected THEN
                RAISE EXCEPTION 'Not enough capacity' USING ERRCODE = 'BK001';
            END IF;
        EXCEPTION WHEN SQLSTATE 'BK001' THEN
            -- Count how many slots in the range still have room (a slot with no ledger row is empty)
            SELECT count(*) INTO v_free
            FROM "TimeSlot" s
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
            WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
              AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
              AND (i.slot_id IS NULL OR i.booked_count < i.capacity);
            IF v_free = 0 THEN
                RAISE EXCEPTION 'Booking rejected: the selected range is fully booked. To waitlist, please submit a waitlist request explicitly';
            ELSE
                RAISE EXCEPTION
                    'Booking rejected: the selected range has % slots, % of them taken. Adjust the range or book shorter segments; you can also waitlist for a fully booked slot individually',
                    expected, expected - v_free;
            END IF;
        END;
    END IF;

    RETURN NEW;
END
$$;

CREATE TRIGGER booking_admission_trg
    BEFORE INSERT ON "Booking"
    FOR EACH ROW EXECUTE FUNCTION booking_admission();

-- ============================================================
-- 2. Waitlist entry (AFTER INSERT)
--    An individual booking with status 'Waitlisted' automatically gets one
--    waitlist row: queued at the tail of the "first chronologically full slot",
--    and the waitlist capacity limit is checked.
-- ============================================================
CREATE OR REPLACE FUNCTION booking_enqueue() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_capacity INT;
    v_wl_cap   INT;
    v_pos      INT;
    v_count    INT;
    v_slot     INT;
BEGIN
    IF NEW.status <> 'Waitlisted' OR NEW.booking_type = 'GROUP' THEN
        RETURN NULL;
    END IF;

    -- Find the "first chronologically full" slot
    -- (falls back to the first slot of the range if none is full; should not happen)
    SELECT s.slot_id INTO v_slot
    FROM "TimeSlot" s
    LEFT JOIN "SlotInventory" i
           ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
    WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
      AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
    ORDER BY COALESCE(i.booked_count >= i.capacity, false) DESC, s.start_time
    LIMIT 1;

    IF v_slot IS NULL THEN
        RAISE EXCEPTION 'No slot found for the waitlist queue (check that time slots exist for the date)';
    END IF;

    -- Waitlist capacity = venue capacity x 20%, rounded up (requirement 8.1)
    SELECT capacity INTO v_capacity FROM "Venue" WHERE venue_id = NEW.venue_id;
    v_wl_cap := ceil(v_capacity * 0.2);

    SELECT count(*) INTO v_count
    FROM "Waitlist"
    WHERE venue_id = NEW.venue_id AND slot_id = v_slot AND position IS NOT NULL;
    IF v_count >= v_wl_cap THEN
        RAISE EXCEPTION 'Waitlist queue is full (limit %); booking rejected', v_wl_cap;
    END IF;

    SELECT COALESCE(max(position), 0) + 1 INTO v_pos
    FROM "Waitlist"
    WHERE venue_id = NEW.venue_id AND slot_id = v_slot AND position IS NOT NULL;

    INSERT INTO "Waitlist" (booking_id, venue_id, slot_id, position)
    VALUES (NEW.booking_id, NEW.venue_id, v_slot, v_pos);

    RETURN NULL;
END
$$;

CREATE TRIGGER booking_enqueue_trg
    AFTER INSERT ON "Booking"
    FOR EACH ROW EXECUTE FUNCTION booking_enqueue();

-- ============================================================
-- 3. Waitlist promotion (called by the cancel trigger)
--    Only the head of the queue, position 1 (requirement 8.2): the whole
--    range must be free to promote; if position 1 does not fit, stop.
-- ============================================================
CREATE OR REPLACE FUNCTION try_promote(p_venue INT, p_slot INT) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    w           RECORD;
    b           RECORD;
    v_eligible  BOOLEAN;
BEGIN
    LOOP
        -- Lock the head of the queue
        SELECT * INTO w
        FROM "Waitlist"
        WHERE venue_id = p_venue AND slot_id = p_slot AND position IS NOT NULL
        ORDER BY position
        LIMIT 1
        FOR UPDATE;
        EXIT WHEN NOT FOUND;

        SELECT * INTO b FROM "Booking" WHERE booking_id = w.booking_id;

        -- Data consistency guard: the waitlist slot must lie within the booking range
        IF NOT EXISTS (
            SELECT 1 FROM "BookingSlot"
            WHERE booking_id = b.booking_id AND slot_id = p_slot
        ) THEN
            RAISE EXCEPTION 'Waitlist record % points to a slot outside the range of booking %; inconsistent data', w.waitlist_id, b.booking_id;
        END IF;

        -- Check whether the whole range is free (a slot with no ledger row counts as free)
        SELECT NOT EXISTS (
            SELECT 1
            FROM "BookingSlot" bs
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = b.venue_id AND i.slot_id = bs.slot_id
            WHERE bs.booking_id = b.booking_id
              AND i.booked_count >= i.capacity
        ) INTO v_eligible;

        IF NOT v_eligible THEN
            EXIT;   -- strictly per requirement 8.2: if the head does not fit, stop
        END IF;

        -- Promote: +1 on every slot of the range (create ledger rows on the fly)
        INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
        SELECT b.venue_id, bs.slot_id, 1, v.capacity
        FROM "BookingSlot" bs
        CROSS JOIN "Venue" v
        WHERE bs.booking_id = b.booking_id AND v.venue_id = b.venue_id
        ON CONFLICT (venue_id, slot_id) DO UPDATE
            SET booked_count = "SlotInventory".booked_count + 1;

        UPDATE "Booking"   SET status = 'Promoted' WHERE booking_id = b.booking_id;
        UPDATE "Waitlist"  SET position = NULL, promoted_at = localtimestamp
         WHERE waitlist_id = w.waitlist_id;
        -- Shift positions forward
        UPDATE "Waitlist" SET position = position - 1
        WHERE venue_id = p_venue AND slot_id = p_slot
          AND position IS NOT NULL AND position > w.position;

        -- Promotion notification (requirement 8.2 / 10)
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        SELECT b.user_id, b.venue_id, b.slot_range, v.venue_name, 'WAITLIST_PROMOTED'
        FROM "Venue" v WHERE v.venue_id = b.venue_id;

        -- The slot may still have room; loop and try the next candidate
    END LOOP;
END
$$;

-- ============================================================
-- 4. Status changes (AFTER UPDATE OF status)
--    * Confirmed/Promoted -> Cancelled: release capacity for the whole booking
--      + try promotion per slot (a slot whose time already started is NOT released,
--      the no-show rule, requirement 8.3)
--    * Waitlisted -> Cancelled: leave the waitlist queue + shift positions forward
--    * Cancellations caused by group displacement (flag on): do nothing, requirement 2.3
-- ============================================================
CREATE OR REPLACE FUNCTION booking_after_update() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    w RECORD;
BEGIN
    -- Cancellation inside the group displacement chain: no release, no promotion
    IF current_setting('app.group_displacing', true) = 'on' THEN
        RETURN NULL;
    END IF;

    -- A confirmed booking is cancelled
    IF OLD.status IN ('Confirmed', 'Promoted') AND NEW.status = 'Cancelled' THEN
        IF localtimestamp < lower(NEW.slot_range) THEN
            -- Release capacity for the whole booking
            -- Note: a group booking sets booked_count = capacity for the whole range
            -- (occupies everything), so cancellation must zero the whole range;
            -- subtracting 1 would leave a "ghost occupation". No other active booking
            -- can exist inside a group range (guaranteed by admission rule 4),
            -- so zeroing is safe.
            UPDATE "SlotInventory" i
               SET booked_count = CASE WHEN OLD.booking_type = 'GROUP' THEN 0
                                       ELSE i.booked_count - 1 END
             WHERE i.venue_id = NEW.venue_id
               AND (OLD.booking_type = 'GROUP' OR i.booked_count > 0)
               AND i.slot_id IN (SELECT slot_id FROM "BookingSlot"
                                  WHERE booking_id = NEW.booking_id);
            -- Try promotion for every released slot
            PERFORM try_promote(NEW.venue_id::int, bs.slot_id)
            FROM (SELECT slot_id FROM "BookingSlot"
                   WHERE booking_id = NEW.booking_id) bs;
        END IF;
        RETURN NULL;
    END IF;

    -- A waitlisted booking is cancelled (leaves the queue)
    IF OLD.status = 'Waitlisted' AND NEW.status = 'Cancelled' THEN
        DELETE FROM "Waitlist"
         WHERE booking_id = NEW.booking_id
         RETURNING venue_id, slot_id, position INTO w;
        IF FOUND AND w.position IS NOT NULL THEN
            UPDATE "Waitlist" SET position = position - 1
             WHERE venue_id = w.venue_id AND slot_id = w.slot_id
               AND position IS NOT NULL AND position > w.position;
        END IF;
        RETURN NULL;
    END IF;

    RETURN NULL;
END
$$;

CREATE TRIGGER booking_status_trg
    AFTER UPDATE OF status ON "Booking"
    FOR EACH ROW EXECUTE FUNCTION booking_after_update();

-- ============================================================
-- 5. Whole-queue renumbering (removes gaps caused by deletions)
-- ============================================================
CREATE OR REPLACE FUNCTION waitlist_renumber() RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    SET CONSTRAINTS waitlist_unique_position DEFERRED;
    WITH renum AS (
        SELECT waitlist_id,
               row_number() OVER (PARTITION BY venue_id, slot_id
                                  ORDER BY joined_at) AS newpos
        FROM "Waitlist"
        WHERE position IS NOT NULL
    )
    UPDATE "Waitlist" w
       SET position = r.newpos
      FROM renum r
     WHERE w.waitlist_id = r.waitlist_id
       AND w.position IS DISTINCT FROM r.newpos;
    RETURN;
END
$$;

-- ============================================================
-- 6. Group booking entry (AFTER INSERT)
--    Once a group booking is entered and confirmed (requirement 2.3):
--    * Overlapping confirmed individual bookings are cancelled as a whole + notified (not waitlisted)
--    * Overlapping waitlist entries are cancelled + dequeued + notified
--    * No promotion (the range is fully occupied by the group; promoting is pointless)
-- ============================================================
CREATE OR REPLACE FUNCTION booking_group_displace() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    victim  RECORD;
    cleared RECORD;
    v_name  TEXT;
BEGIN
    IF NEW.booking_type <> 'GROUP' OR NEW.status <> 'Confirmed' THEN
        RETURN NULL;
    END IF;

    SELECT venue_name INTO v_name FROM "Venue" WHERE venue_id = NEW.venue_id;

    -- Set the flag: these cancellations are "group displacement";
    -- the cancel trigger sees it and releases nothing
    PERFORM set_config('app.group_displacing', 'on', true);

    -- Displace overlapping confirmed individual bookings
    FOR victim IN
        SELECT booking_id, user_id, slot_range
        FROM "Booking"
        WHERE venue_id = NEW.venue_id
          AND booking_type = 'INDIVIDUAL'
          AND status IN ('Confirmed', 'Promoted')
          AND slot_range && NEW.slot_range
    LOOP
        UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = victim.booking_id;
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        VALUES (victim.user_id, NEW.venue_id, victim.slot_range, v_name, 'GROUP_DISPLACE');
    END LOOP;

    -- Clear overlapping waitlist entries
    FOR cleared IN
        SELECT w.waitlist_id, b.booking_id, b.user_id, b.slot_range
        FROM "Waitlist" w
        JOIN "Booking" b ON b.booking_id = w.booking_id
        WHERE w.venue_id = NEW.venue_id
          AND w.position IS NOT NULL
          AND b.slot_range && NEW.slot_range
    LOOP
        DELETE FROM "Waitlist" WHERE waitlist_id = cleared.waitlist_id;
        UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = cleared.booking_id;
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        VALUES (cleared.user_id, NEW.venue_id, cleared.slot_range, v_name, 'WAITLIST_CLEARED');
    END LOOP;

    -- Renumber queues + clear the flag
    PERFORM waitlist_renumber();
    PERFORM set_config('app.group_displacing', 'off', true);

    RETURN NULL;
END
$$;

CREATE TRIGGER booking_group_displace_trg
    AFTER INSERT ON "Booking"
    FOR EACH ROW EXECUTE FUNCTION booking_group_displace();

COMMIT;
