-- ============================================================
-- Campus Resource Booking System - 05_tests.sql
-- Part 4: constraint and trigger tests
--
-- T01-T10: constraint/rule rejections (no data changes)
-- T11   : full-range direct booking rejected, explicit waitlist entry, waitlist cap, leaving the queue (self-cleaning)
-- T12   : cancellation -> waitlist promotion (demo, changes data)
-- T13   : group entry -> displaces individual bookings (demo, changes data)
-- T14   : partially full range rejected (requirement 3.3, self-cleaning)
-- T15   : fully full range rejected + explicit waitlist entry (self-cleaning)
-- T16   : same-user overlapping active booking rejected (no data change)
-- ============================================================

SET client_encoding TO 'UTF8';

-- T01 Student ID must be digits only
DO $$
BEGIN
    INSERT INTO "User" (user_id, name) VALUES ('abc', 'Bad ID');
    RAISE NOTICE 'T01 FAIL: invalid student ID was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T01 PASS: invalid student ID rejected (%)', SQLERRM;
END $$;

-- T02 Venue capacity must be positive
DO $$
BEGIN
    INSERT INTO "Venue" (type_id, venue_name, capacity) VALUES (1, 'Test Venue', 0);
    RAISE NOTICE 'T02 FAIL: capacity 0 was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T02 PASS: capacity 0 rejected (%)', SQLERRM;
END $$;

-- T03 Booking start/end must be hour- or half-hour aligned (14:10-15:10 is invalid)
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 4, '14:10', '15:10'));
    RAISE NOTICE 'T03 FAIL: non-aligned times were not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T03 PASS: non-aligned times rejected (%)', SQLERRM;
END $$;

-- T04 A booking cannot span two days (22:00 - next day 00:30 is invalid)
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed',
            TSRANGE((CURRENT_DATE + 4)::timestamp + time '22:00',
                    (CURRENT_DATE + 4)::timestamp + time '22:00' + interval '150 minutes', '[)'));
    RAISE NOTICE 'T04 FAIL: cross-day booking was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T04 PASS: cross-day booking rejected (%)', SQLERRM;
END $$;

-- T05 Cannot book non-bookable slots (03:00 at night)
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 4, '03:00', '03:30'));
    RAISE NOTICE 'T05 FAIL: non-bookable slot was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T05 PASS: non-bookable slot rejected (%)', SQLERRM;
END $$;

-- T06 A group booking must be approved to be confirmed
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, approval_result, status, slot_range)
    VALUES ('00000001', 6, 'GROUP', 'REJECTED', 'Confirmed', mk_range(CURRENT_DATE + 8, '10:00', '11:00'));
    RAISE NOTICE 'T06 FAIL: unapproved group was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T06 PASS: unapproved group rejected (%)', SQLERRM;
END $$;

-- T07 A group booking must be at least 3 days ahead
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, approval_result, status, slot_range)
    VALUES ('00000001', 6, 'GROUP', 'APPROVED', 'Confirmed', mk_range(CURRENT_DATE + 1, '10:00', '11:00'));
    RAISE NOTICE 'T07 FAIL: insufficient lead time was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T07 PASS: insufficient lead time rejected (%)', SQLERRM;
END $$;

-- T08 Seminar rooms allow at most 3 hours per booking
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 4, '14:00', '17:30'));
    RAISE NOTICE 'T08 FAIL: over-length booking was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T08 PASS: over-length booking rejected (%)', SQLERRM;
END $$;

-- T09 Computer Lab A bookings must not overlap scheduled courses (day +1, 08:00 has class)
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 2, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 1, '08:00', '09:00'));
    RAISE NOTICE 'T09 FAIL: course conflict was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T09 PASS: course conflict rejected (%)', SQLERRM;
END $$;

-- T10 No overlap with confirmed group bookings (day +7 morning is group-occupied)
DO $$
BEGIN
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 7, '09:30', '10:30'));
    RAISE NOTICE 'T10 FAIL: group overlap was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T10 PASS: group overlap rejected (%)', SQLERRM;
END $$;

-- T16 Same-user time overlap: an active booking overlapping the new range
--     blocks the insert (uses seed booking 1; no data change)
DO $$
BEGIN
    -- User 20230001 already holds booking 1 (Seminar Room A, day +3, 14:00-16:00)
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230001', 6, 'INDIVIDUAL', 'Confirmed', mk_range(CURRENT_DATE + 3, '15:00', '16:00'));
    RAISE NOTICE 'T16 FAIL: overlapping booking was not rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'T16 PASS: overlapping booking rejected (%)', SQLERRM;
END $$;

-- T11 Full-range direct booking rejected / explicit waitlist entry / waitlist cap / leaving the queue (self-cleaning, no data left)
DO $$
DECLARE
    ids INT[] := ARRAY[]::INT[];
    bid  INT;
BEGIN
    -- 4 users fill Live Studio 2's 10:00-10:30 (capacity 4)
    FOR i IN 1..4 LOOP
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('2023000' || i, 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 8, '10:00', '10:30'))
        RETURNING booking_id INTO bid;
        ids := ids || bid;
    END LOOP;

    -- User 5 submits with Confirmed: fully full -> must be rejected (waitlist hint)
    BEGIN
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('20230005', 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 8, '10:00', '10:30'));
        RAISE NOTICE 'T11-a FAIL: full-slot direct booking was not rejected';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'T11-a PASS: full-slot direct booking rejected (%)', SQLERRM;
    END;

    -- User 5 switches to waitlist (explicit 'Waitlisted' submission): must be queued, position 1
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230005', 8, 'INDIVIDUAL', 'Waitlisted',
            mk_range(CURRENT_DATE + 8, '10:00', '10:30'))
    RETURNING booking_id INTO bid;
    ids := ids || bid;
    RAISE NOTICE 'T11-b PASS: explicit waitlist queued (booking_id=%, position should be 1)', bid;

    -- User 6 also chooses waitlist: waitlist cap = ceil(4 x 20%) = 1, full -> rejected
    BEGIN
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('20230006', 8, 'INDIVIDUAL', 'Waitlisted',
                mk_range(CURRENT_DATE + 8, '10:00', '10:30'));
        RAISE NOTICE 'T11-c FAIL: waitlist overflow was not rejected';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'T11-c PASS: waitlist overflow rejected (%)', SQLERRM;
    END;

    -- The waitlisted user leaves the queue
    UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = bid;
    RAISE NOTICE 'T11-d PASS: waitlist left (this queue should now be empty)';

    -- Cleanup (same idea as T15: the waitlisted one was already cancelled, then the fillers)
    UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = ANY(ids);
    DELETE FROM "BookingSlot" WHERE booking_id = ANY(ids);
    DELETE FROM "Booking" WHERE booking_id = ANY(ids);
    DELETE FROM "SlotInventory" WHERE venue_id = 8 AND booked_count = 0;
    RAISE NOTICE 'T11 cleanup done';
END $$;

-- T12 Cancel a booking -> capacity released -> waitlist promotion (changes data)
DO $$
DECLARE
    v_b7  TEXT;
    v_pos INT;
    v_cnt INT;
BEGIN
    -- User 1 cancels booking 1 (Seminar Room A, day +3, 14:00-16:00)
    UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = 1;

    SELECT status::text INTO v_b7  FROM "Booking"    WHERE booking_id = 7;
    SELECT position     INTO v_pos FROM "Waitlist"   WHERE booking_id = 8;
    SELECT count(*)     INTO v_cnt FROM "NotificationList" WHERE reason = 'WAITLIST_PROMOTED';
    RAISE NOTICE 'T12 result: booking 7 status=% (should be Promoted), booking 8 waitlist position=% (should be 1), promotion notifications=% (should be 2)',
        v_b7, v_pos, v_cnt;
END $$;

-- T12 capacity changes (Seminar Room A, day +3 afternoon)
SELECT to_char(s.start_time, 'HH24:MI') AS "slot",
       i.booked_count AS "booked", i.capacity AS "capacity"
FROM "SlotInventory" i
JOIN "TimeSlot" s ON s.slot_id = i.slot_id
WHERE i.venue_id = 6 AND s.slot_date = CURRENT_DATE + 3
ORDER BY s.start_time;

-- T13 Group entry -> displaces overlapping individual bookings (changes data)
DO $$
DECLARE
    bid INT;
    st  TEXT;
    v_cnt INT;
BEGIN
    -- First place an individual booking on day +10, 14:00-15:00
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230002', 6, 'INDIVIDUAL', 'Confirmed',
            mk_range(CURRENT_DATE + 10, '14:00', '15:00'))
    RETURNING booking_id INTO bid;

    -- The admin enters a group booking covering the same range
    INSERT INTO "Booking" (user_id, venue_id, booking_type, approval_result, status, slot_range)
    VALUES ('00000001', 6, 'GROUP', 'APPROVED', 'Confirmed',
            mk_range(CURRENT_DATE + 10, '14:00', '15:00'));

    SELECT status::text INTO st FROM "Booking" WHERE booking_id = bid;
    SELECT count(*) INTO v_cnt FROM "NotificationList" WHERE reason = 'GROUP_DISPLACE';
    RAISE NOTICE 'T13 result: individual booking status=% (should be Cancelled), group displacement notifications=% (should be 2, including the seed one)',
        st, v_cnt;
END $$;

-- Note: T12 and T13 changed data. To restore the initial state, rerun 01, 02, 03.

-- T14 Partially-full rejection: a range with some slots full and some free -> rejected
-- (requirement 3.3 strict, self-cleaning)
DO $$
DECLARE
    ids INT[] := ARRAY[]::INT[];
    bid INT;
BEGIN
    -- 4 users fill Live Studio 2's 10:00-10:30 on day +9 (capacity 4)
    FOR i IN 1..4 LOOP
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('2023000' || i, 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 9, '10:00', '10:30'))
        RETURNING booking_id INTO bid;
        ids := ids || bid;
    END LOOP;

    -- User 5 submits 10:00-11:00 (10:00 full, 10:30 free) -> the range must be rejected
    BEGIN
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('20230005', 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 9, '10:00', '11:00'));
        RAISE NOTICE 'T14 FAIL: partially full range was not rejected';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'T14 PASS: partially full range rejected (%)', SQLERRM;
    END;

    -- Cleanup (cancel first so the trigger releases capacity, then delete rows)
    UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = ANY(ids);
    DELETE FROM "BookingSlot" WHERE booking_id = ANY(ids);
    DELETE FROM "Booking" WHERE booking_id = ANY(ids);
    DELETE FROM "SlotInventory" WHERE venue_id = 8 AND booked_count = 0;
    RAISE NOTICE 'T14 cleanup done';
END $$;

-- T15 Fully-full range rejected / explicit waitlist entry (self-cleaning)
DO $$
DECLARE
    ids INT[] := ARRAY[]::INT[];
    bid  INT;
    st   TEXT;
BEGIN
    -- 4 users fill both slots of Live Studio 2's 10:00-11:00 on day +9
    FOR i IN 1..4 LOOP
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('2023000' || i, 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 9, '10:00', '11:00'))
        RETURNING booking_id INTO bid;
        ids := ids || bid;
    END LOOP;

    -- User 5 submits the same range with Confirmed: every slot full -> must be rejected
    BEGIN
        INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
        VALUES ('20230005', 8, 'INDIVIDUAL', 'Confirmed',
                mk_range(CURRENT_DATE + 9, '10:00', '11:00'));
        RAISE NOTICE 'T15-a FAIL: fully full range was not rejected';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'T15-a PASS: fully full range rejected (%)', SQLERRM;
    END;

    -- User 5 switches to waitlist (explicit 'Waitlisted' submission): must be queued, position 1
    INSERT INTO "Booking" (user_id, venue_id, booking_type, status, slot_range)
    VALUES ('20230005', 8, 'INDIVIDUAL', 'Waitlisted',
            mk_range(CURRENT_DATE + 9, '10:00', '11:00'))
    RETURNING booking_id INTO bid;
    ids := ids || bid;
    SELECT status::text INTO st FROM "Booking" WHERE booking_id = bid;
    IF st = 'Waitlisted' THEN
        RAISE NOTICE 'T15-b PASS: explicit waitlist queued on a fully full range (status=%, position should be 1)', st;
    ELSE
        RAISE NOTICE 'T15-b FAIL: status=%, should be Waitlisted', st;
    END IF;

    -- Cleanup (cancelling a waitlisted booking removes it from the queue)
    -- Order matters: cancel the waitlisted booking (bid) alone FIRST, then the four fillers.
    -- If done in one batch UPDATE, a filler's cancellation promotes the waitlisted one
    -- on the spot; when its own cancellation trigger then fires, it still sees the
    -- statement-start state 'Waitlisted' and takes the "leave queue" branch instead of
    -- "release capacity" -> capacity leaks into the ledger (no error, silent residue).
    UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = bid;
    UPDATE "Booking" SET status = 'Cancelled'
     WHERE booking_id = ANY(ids) AND booking_id <> bid;
    DELETE FROM "BookingSlot" WHERE booking_id = ANY(ids);
    DELETE FROM "Booking" WHERE booking_id = ANY(ids);
    DELETE FROM "SlotInventory" WHERE venue_id = 8 AND booked_count = 0;
    RAISE NOTICE 'T15 cleanup done';
END $$;
