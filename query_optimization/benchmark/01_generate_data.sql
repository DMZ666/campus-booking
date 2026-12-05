\set ON_ERROR_STOP on

-- Deterministic synthetic workload for plan comparison.
-- The fake student name uses ASCII only to keep the artifact portable.

SET search_path TO role4_bench, public;
SET synchronous_commit = off;

TRUNCATE
    "NotificationList", "SlotInventory", "Waitlist", "BookingSlot",
    "CourseSchedule", "Booking", "TimeSlot", "Venue",
    "ResourceType", "User"
RESTART IDENTITY CASCADE;

INSERT INTO "ResourceType"
    (type_id, type_name, duration_limited, course_conflict)
VALUES
    (1, 'Outdoor Space',       true,  false),
    (2, 'Gymnasium',           true,  false),
    (3, 'Computer Classroom',  true,  true),
    (4, 'Multimedia Classroom', false, true),
    (5, 'Study Room',          false, false),
    (6, 'Seminar Room',        true,  false),
    (7, 'Live Studio',         true,  false);

INSERT INTO "Venue" (venue_id, type_id, venue_name, capacity)
SELECT g,
       ((g - 1) % 7 + 1)::smallint,
       'Benchmark Venue ' || lpad(g::text, 3, '0'),
       CASE ((g - 1) % 7 + 1)
           WHEN 1 THEN 20 + (g % 5) * 10
           WHEN 2 THEN 30 + (g % 4) * 20
           WHEN 3 THEN 30 + (g % 3) * 10
           WHEN 4 THEN 80 + (g % 3) * 20
           WHEN 5 THEN 4 + (g % 5)
           WHEN 6 THEN 6 + (g % 4) * 2
           ELSE 4 + (g % 3)
       END
FROM generate_series(1, 45) AS g;

INSERT INTO "User" (user_id, name)
SELECT lpad(g::text, 8, '0'),
       'Benchmark Student ' || g
FROM generate_series(1, 5000) AS g;

INSERT INTO "TimeSlot" (slot_id, slot_date, start_time, end_time, bookable)
SELECT row_number() OVER (ORDER BY d, h)::int,
       d::date,
       (h * interval '30 minutes')::time,
       ((h + 1) * interval '30 minutes')::time,
       (h * interval '30 minutes')::time >= '07:00'
           AND (h * interval '30 minutes')::time < '23:00'
FROM generate_series(CURRENT_DATE - 181::int, CURRENT_DATE + 183::int, interval '1 day') AS d
CROSS JOIN generate_series(0, 47) AS h;

-- Two busy half-hour course rows per course-conflict venue on weekdays.
INSERT INTO "CourseSchedule" (venue_id, slot_id, occupied)
SELECT v.venue_id,
       s.slot_id,
       true
FROM "Venue" v
JOIN "ResourceType" rt ON rt.type_id = v.type_id
JOIN "TimeSlot" s
  ON s.bookable
 AND EXTRACT(ISODOW FROM s.slot_date) BETWEEN 1 AND 5
 AND s.start_time IN ('08:00'::time, '14:00'::time)
WHERE rt.course_conflict;

-- Multi-slot booking generation. Each source row creates one booking plus all
-- of its covered half-hour slots. A bounded random distribution deliberately
-- clusters demand around weekday lunch time and late afternoon.
WITH randomized AS (
    SELECT g,
           hashtextextended('user:' || g::text, 0) AS h_user,
           hashtextextended('venue:' || g::text, 0) AS h_venue,
           hashtextextended('date:' || g::text, 0) AS h_date,
           hashtextextended('time:' || g::text, 0) AS h_time,
           hashtextextended('length:' || g::text, 0) AS h_length,
           hashtextextended('created-day:' || g::text, 0) AS h_created_day,
           hashtextextended('created-hour:' || g::text, 0) AS h_created_hour
    FROM generate_series(1, 88800) AS g
),
source AS (
    SELECT g AS booking_id,
           (mod(h_user, 5000) + 5000) % 5000 + 1 AS user_no,
           (mod(h_venue, 45) + 45) % 45 + 1 AS venue_id,
           CASE
               WHEN g % 100 < 52 THEN 'Confirmed'::booking_status
               WHEN g % 100 < 60 THEN 'Promoted'::booking_status
               WHEN g % 100 < 75 THEN 'Completed'::booking_status
               WHEN g % 100 < 95 THEN 'Cancelled'::booking_status
               ELSE 'Waitlisted'::booking_status
           END AS status,
           (CURRENT_DATE - 180
               + ((mod(h_date, 360) + 360) % 360)::int) AS use_date,
           (14 + (mod(h_time, 32) + 32) % 32)::int AS start_half_slot,
           (1 + (mod(h_length, 4) + 4) % 4)::int AS half_hours,
           now() - (((mod(h_created_day, 180) + 180) % 180) || ' days')::interval
               - (((mod(h_created_hour, 24) + 24) % 24) || ' hours')::interval
               AS created_at
    FROM randomized
)
INSERT INTO "Booking"
    (booking_id, user_id, venue_id, booking_type, approval_result,
     status, created_at, slot_range)
SELECT booking_id,
       lpad(user_no::text, 8, '0'),
       venue_id,
       'INDIVIDUAL',
       NULL,
       status,
       created_at,
       tsrange(
           use_date::timestamp + (start_half_slot * interval '30 minutes'),
           use_date::timestamp + (start_half_slot * interval '30 minutes')
               + (half_hours * interval '30 minutes'),
           '[)'
       )
FROM source
;

INSERT INTO "Booking"
    (booking_id, user_id, venue_id, booking_type, approval_result,
     status, created_at, slot_range)
SELECT 88800 + g,
       '00000001',
       ((g * 43) % 45 + 1),
       'GROUP',
       'APPROVED',
       'Confirmed',
       now() - ((g % 30 + 4) || ' days')::interval,
       tsrange(
           CURRENT_DATE + (g % 60 + 4),
           CURRENT_DATE + (g % 60 + 4) + interval '2 hours',
           '[)'
       )
FROM generate_series(1, 1200) AS g;

SET session_replication_role = replica;

INSERT INTO "BookingSlot" (booking_id, slot_id)
SELECT b.booking_id,
       s.slot_id
FROM "Booking" b
JOIN "TimeSlot" s
  ON s.slot_date = lower(b.slot_range)::date
 AND (s.slot_date + s.start_time) >= lower(b.slot_range)
 AND (s.slot_date + s.start_time) <  upper(b.slot_range);

-- Make 6,000 historical bookings waitlist records. Three quarters have already
-- been promoted; the rest remain queued in their oldest slot.
WITH ranked AS (
    SELECT b.booking_id,
           b.venue_id,
           min(bs.slot_id) AS slot_id,
           b.created_at,
           row_number() OVER (
               ORDER BY hashtextextended(b.booking_id::text, 0),
                        b.booking_id
           ) AS pick_order
    FROM "Booking" b
    JOIN "BookingSlot" bs ON bs.booking_id = b.booking_id
    WHERE b.booking_id <= 88800
    GROUP BY b.booking_id, b.venue_id, b.created_at
),
wait_source AS (
    SELECT booking_id,
           venue_id,
           slot_id,
           created_at,
           row_number() OVER (
               PARTITION BY venue_id, slot_id
               ORDER BY created_at, booking_id
           )::int AS position
    FROM ranked
    WHERE pick_order <= 6000
)
INSERT INTO "Waitlist"
    (waitlist_id, booking_id, venue_id, slot_id, position, joined_at, promoted_at)
SELECT row_number() OVER (ORDER BY booking_id)::int,
       booking_id,
       venue_id,
       slot_id,
       CASE WHEN booking_id % 4 = 0 THEN position ELSE NULL END,
       created_at,
       CASE
           WHEN booking_id % 4 = 0 THEN NULL
           ELSE created_at + ((booking_id % 72 + 1) || ' hours')::interval
       END
FROM wait_source;

SET session_replication_role = origin;
RESET synchronous_commit;

SELECT 'Booking' AS table_name, count(*) AS row_count FROM "Booking"
UNION ALL
SELECT 'BookingSlot', count(*) FROM "BookingSlot"
UNION ALL
SELECT 'TimeSlot', count(*) FROM "TimeSlot"
UNION ALL
SELECT 'Waitlist', count(*) FROM "Waitlist";
