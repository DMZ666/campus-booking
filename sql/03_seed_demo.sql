-- ============================================================
-- Campus Resource Booking System - 03_seed_demo.sql
--
-- Scenario overview (Seminar Room A, capacity 6; the 14:00 slot on day +3 gets filled):
--   14:00 ###### 6 people (full)   14:30 ## 2   15:00 # 1   15:30 # 1
--   Bookings 7 and 8 are explicit waitlist submissions (status 'Waitlisted')
--   because 14:00 is full; the trigger queues them automatically.
-- ============================================================

SET client_encoding TO 'UTF8';

BEGIN;

-- ---------- Resource types (the seven types in requirement section 4) ----------
INSERT INTO "ResourceType" (type_id, type_name, duration_limited, course_conflict) VALUES
    (1, 'Outdoor Space',      true,  false),
    (2, 'Gymnasium',          true,  false),
    (3, 'Computer Classroom', true,  true),
    (4, 'Multimedia Classroom', false, true),
    (5, 'Study Room',         false, false),
    (6, 'Seminar Room',       true,  false),
    (7, 'Live Studio',        true,  false);

-- ---------- Venues ----------
INSERT INTO "Venue" (venue_id, type_id, venue_name, capacity) VALUES
    (1, 2, 'Basketball Hall',   20),
    (2, 3, 'Computer Lab A',    40),
    (3, 3, 'Computer Lab B',    40),
    (4, 4, 'Lecture Hall 101', 100),
    (5, 5, 'Study Room 1',      50),
    (6, 6, 'Seminar Room A',     6),
    (7, 7, 'Live Studio 1',      4),
    (8, 7, 'Live Studio 2',      4);

-- ---------- Time slots: 15 days from yesterday, 48 slots per day, 07:00-23:00 bookable ----------
INSERT INTO "TimeSlot" (slot_date, start_time, end_time, bookable)
SELECT d::date,
       (h * interval '30 minutes')::time,
       ((h + 1) * interval '30 minutes')::time,
       (h * interval '30 minutes')::time >= '07:00'
           AND (h * interval '30 minutes')::time < '23:00'
FROM generate_series(CURRENT_DATE - 1, CURRENT_DATE + 14, interval '1 day') AS d
CROSS JOIN generate_series(0, 47) AS h;

-- ---------- Users: 8 students + 1 admin who enters group bookings ----------
INSERT INTO "User" (user_id, name) VALUES
    ('20230001', 'Chen Yi'), ('20230002', 'Li Er'), ('20230003', 'Zhang San'),
    ('20230004', 'Wang Si'), ('20230005', 'Zhao Wu'), ('20230006', 'Sun Liu'),
    ('20230007', 'Zhou Qi'), ('20230008', 'Wu Ba'),
    ('00000001', 'Admin');

-- ---------- Course schedule: insert only "busy" rows ----------
INSERT INTO "CourseSchedule" (venue_id, slot_id, occupied)
SELECT 2, slot_id, true
FROM "TimeSlot"
WHERE slot_date = CURRENT_DATE + 1 AND start_time BETWEEN '08:00' AND '09:30';

INSERT INTO "CourseSchedule" (venue_id, slot_id, occupied)
SELECT 4, slot_id, true
FROM "TimeSlot"
WHERE slot_date = CURRENT_DATE + 2 AND start_time BETWEEN '14:00' AND '15:30';

-- ---------- Bookings ----------
-- Everything is inserted the way a real user would: Confirmed claims capacity
-- (rejected if any slot is full); bookings 7 and 8 are explicit waitlist
-- submissions (status 'Waitlisted'); the group booking displaces booking 14
-- and writes a notification automatically.
INSERT INTO "Booking" (booking_id, user_id, venue_id, booking_type, approval_result, status, slot_range) VALUES
    -- Seminar Room A, day +3: bookings 1-6 fill the 14:00 slot completely
    (1,  '20230001', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '16:00')),
    (2,  '20230002', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '15:00')),
    (3,  '20230003', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    (4,  '20230004', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    (5,  '20230005', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    (6,  '20230006', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    -- Bookings 7, 8: 14:00 is full, the users explicitly chose waitlist
    -- (status 'Waitlisted', the trigger queues them; positions 1 and 2)
    -- (a direct Confirmed booking on a full or partially full range is rejected;
    --  see T14/T15 in 05_tests.sql)
    (7,  '20230007', 6, 'INDIVIDUAL', NULL,      'Waitlisted', mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    (8,  '20230008', 6, 'INDIVIDUAL', NULL,      'Waitlisted', mk_range(CURRENT_DATE + 3, '14:00', '14:30')),
    -- Normal bookings on other venues
    (9,  '20230001', 5, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 3, '09:00', '10:30')),
    (10, '20230002', 1, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 4, '16:00', '17:00')),
    -- Cancelled by the user (holds no capacity)
    (11, '20230003', 6, 'INDIVIDUAL', NULL,      'Cancelled',  mk_range(CURRENT_DATE + 5, '10:00', '10:30')),
    -- Already finished (a no-show does not release capacity; still occupies it)
    (12, '20230004', 4, 'INDIVIDUAL', NULL,      'Completed',  mk_range(CURRENT_DATE - 1, '09:00', '10:30')),
    -- Promoted from the waitlist (holds capacity)
    (13, '20230005', 6, 'INDIVIDUAL', NULL,      'Promoted',   mk_range(CURRENT_DATE + 5, '10:00', '10:30')),
    -- An individual booking placed before the group booking; will be displaced by 15
    (14, '20230006', 6, 'INDIVIDUAL', NULL,      'Confirmed',  mk_range(CURRENT_DATE + 7, '09:30', '10:30')),
    -- Group booking: occupies the whole range of Seminar Room A and displaces booking 14
    (15, '00000001', 6, 'GROUP',      'APPROVED', 'Confirmed',  mk_range(CURRENT_DATE + 7, '09:00', '11:00'));

-- ---------- Waitlist: 7 and 8 were queued automatically by the trigger;
-- ---------- only this historical "already promoted" record is added by hand ----------
INSERT INTO "Waitlist" (waitlist_id, booking_id, venue_id, slot_id, position, joined_at, promoted_at) VALUES
    (3, 13, 6,
        (SELECT slot_id FROM "TimeSlot" WHERE slot_date = CURRENT_DATE + 5 AND start_time = '10:00'),
        NULL, now() - interval '1 day', now() - interval '2 hours');

-- ---------- Notifications: the GROUP_DISPLACE notification for booking 14 was
-- ---------- written by the trigger; add one historical promotion notification ----------
INSERT INTO "NotificationList" (notification_id, user_id, venue_id, booking_time, venue_name, reason) VALUES
    (2, '20230005', 6, mk_range(CURRENT_DATE + 5, '10:00', '10:30'), 'Seminar Room A', 'WAITLIST_PROMOTED');

-- ---------- Let the serial sequences continue after the hand-written ids ----------
SELECT setval(pg_get_serial_sequence('"ResourceType"', 'type_id'),            (SELECT max(type_id)        FROM "ResourceType"));
SELECT setval(pg_get_serial_sequence('"Venue"', 'venue_id'),                  (SELECT max(venue_id)       FROM "Venue"));
SELECT setval(pg_get_serial_sequence('"Booking"', 'booking_id'),              (SELECT max(booking_id)     FROM "Booking"));
SELECT setval(pg_get_serial_sequence('"Waitlist"', 'waitlist_id'),            (SELECT max(waitlist_id)    FROM "Waitlist"));
SELECT setval(pg_get_serial_sequence('"NotificationList"', 'notification_id'), (SELECT max(notification_id) FROM "NotificationList"));

COMMIT;

-- ============================================================
-- Self-checks after loading (not part of the data)
-- ============================================================

-- 1. Capacity of Seminar Room A on the afternoon of day +3 (recorded by the triggers)
SELECT to_char(s.start_time, 'HH24:MI')  AS "slot",
       i.booked_count                     AS "booked",
       i.capacity                         AS "capacity",
       i.capacity - i.booked_count        AS "remaining"
FROM "SlotInventory" i
JOIN "TimeSlot" s ON s.slot_id = i.slot_id
WHERE i.venue_id = 6 AND s.slot_date = CURRENT_DATE + 3
ORDER BY s.start_time;

-- 2. Waitlist queues (bookings 7 and 8 should be queued: positions 1 and 2)
SELECT w.waitlist_id,
       b.user_id                                   AS "user",
       to_char(s.slot_date, 'MM-DD') || ' ' || to_char(s.start_time, 'HH24:MI') AS "queued_slot",
       w.position                                  AS "position",
       w.promoted_at                               AS "promoted_at"
FROM "Waitlist" w
JOIN "Booking"  b ON b.booking_id = w.booking_id
JOIN "TimeSlot" s ON s.slot_id = w.slot_id
ORDER BY w.waitlist_id;

-- 3. Notification list (should contain one GROUP_DISPLACE row, written by the trigger)
SELECT notification_id, user_id, reason, venue_name FROM "NotificationList" ORDER BY notification_id;

-- 4. Ledger vs actual bookings: correct when it returns 0 rows
-- Note: one group booking occupies the full capacity of the range, so the audit
-- counts group bookings as capacity each and individual bookings as 1 each.
SELECT i.venue_id, s.slot_date, to_char(s.start_time, 'HH24:MI') AS start_time,
       i.booked_count,
       count(b.booking_id) FILTER (WHERE b.booking_type = 'INDIVIDUAL')
       + i.capacity * count(b.booking_id) FILTER (WHERE b.booking_type = 'GROUP') AS real_count
FROM "SlotInventory" i
JOIN "TimeSlot" s ON s.slot_id = i.slot_id
LEFT JOIN "BookingSlot" bs ON bs.slot_id = s.slot_id
LEFT JOIN "Booking" b
       ON b.booking_id = bs.booking_id
      AND b.venue_id = i.venue_id
      AND b.status IN ('Confirmed', 'Promoted', 'Completed')
GROUP BY i.venue_id, s.slot_id, s.slot_date, s.start_time, i.booked_count, i.capacity
HAVING i.booked_count <>
       count(b.booking_id) FILTER (WHERE b.booking_type = 'INDIVIDUAL')
       + i.capacity * count(b.booking_id) FILTER (WHERE b.booking_type = 'GROUP');
