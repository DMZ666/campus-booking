-- ============================================================
-- Campus Resource Booking System - 04_views.sql
-- Part 3: views
--
-- The three views serve: the booking page (remaining capacity),
-- the user center (my bookings), and the waitlist page (my position).
-- ============================================================

SET client_encoding TO 'UTF8';

BEGIN;

-- ---------- View 1: remaining capacity per venue per slot ----------
-- One row = one half-hour slot of one venue. has_course / group_occupied flag "do not pick this slot".
CREATE OR REPLACE VIEW v_slot_remaining AS
SELECT v.venue_id,
       v.venue_name,
       rt.type_name,
       s.slot_id,
       s.slot_date,
       to_char(s.start_time, 'HH24:MI') AS start_time,
       to_char(s.end_time,   'HH24:MI') AS end_time,
       v.capacity,
       v.capacity - COALESCE(i.booked_count, 0)        AS remaining,
       (cs.venue_id IS NOT NULL)                        AS has_course,
       (g.venue_id   IS NOT NULL)                       AS group_occupied
FROM "TimeSlot" s
CROSS JOIN "Venue" v
JOIN "ResourceType" rt ON rt.type_id = v.type_id
LEFT JOIN "SlotInventory" i
       ON i.venue_id = v.venue_id AND i.slot_id = s.slot_id
LEFT JOIN (SELECT DISTINCT venue_id, slot_id
           FROM "CourseSchedule" WHERE occupied) cs
       ON cs.venue_id = v.venue_id AND cs.slot_id = s.slot_id
LEFT JOIN (SELECT DISTINCT venue_id, slot_range
           FROM "Booking"
           WHERE booking_type = 'GROUP' AND status = 'Confirmed') g
       ON g.venue_id = v.venue_id
      AND g.slot_range && mk_range(s.slot_date, s.start_time, s.end_time)
WHERE s.bookable
  AND s.slot_date >= CURRENT_DATE
  AND s.slot_date <= CURRENT_DATE + 14;

-- ---------- View 2: my bookings (with waitlist position) ----------
CREATE OR REPLACE VIEW v_user_bookings AS
SELECT b.booking_id,
       b.user_id,
       u.name,
       v.venue_name,
       rt.type_name,
       b.booking_type,
       b.status,
       b.slot_range,
       b.created_at,
       w.position AS waitlist_position
FROM "Booking" b
JOIN "User" u         ON u.user_id = b.user_id
JOIN "Venue" v        ON v.venue_id = b.venue_id
JOIN "ResourceType" rt ON rt.type_id = v.type_id
LEFT JOIN "Waitlist" w ON w.booking_id = b.booking_id;

-- ---------- View 3: waitlist queues (my position, how many people are ahead) ----------
CREATE OR REPLACE VIEW v_waitlist_position AS
SELECT w.waitlist_id,
       b.user_id,
       u.name,
       v.venue_name,
       to_char(s.slot_date, 'YYYY-MM-DD') AS slot_date,
       to_char(s.start_time, 'HH24:MI')   AS start_time,
       w.position,
       (SELECT count(*)
        FROM "Waitlist" w2
        WHERE w2.venue_id = w.venue_id
          AND w2.slot_id = w.slot_id
          AND w2.position IS NOT NULL
          AND w2.position < w.position)   AS ahead_of_me
FROM "Waitlist" w
JOIN "Booking"  b ON b.booking_id = w.booking_id
JOIN "User"     u ON u.user_id = b.user_id
JOIN "Venue"    v ON v.venue_id = w.venue_id
JOIN "TimeSlot" s ON s.slot_id = w.slot_id
WHERE w.position IS NOT NULL;

COMMIT;

-- ============================================================
-- Examples for the three views (printed when this file runs)
-- ============================================================

-- Example 1: free slots of Seminar Room A in the next 7 days (the booking page uses this)
SELECT venue_name, slot_date, start_time, capacity, remaining
FROM v_slot_remaining
WHERE venue_name = 'Seminar Room A'
  AND remaining > 0
  AND slot_date <= CURRENT_DATE + 7
ORDER BY slot_date, start_time
LIMIT 10;

-- Example 2: bookings of user 20230007 (booking 7 should show as Waitlisted, position 1)
SELECT booking_id, venue_name, status, waitlist_position, slot_range
FROM v_user_bookings
WHERE user_id = '20230007'
ORDER BY booking_id;

-- Example 3: all current waitlist queues
SELECT * FROM v_waitlist_position ORDER BY venue_name, slot_date, start_time, position;
