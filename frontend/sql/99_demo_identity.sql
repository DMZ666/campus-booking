-- Part 5 supplement: clean demo identity for the LIVE chain.
--
-- Run AFTER part2's 03_seed_demo.sql:
--   psql -U postgres -d campus_booking -f 99_demo_identity.sql
--
-- Why: the seed users 20230001..20230008 all already hold a booking at
-- Seminar Room A 14:00 on day +3 (confirmed or waitlisted). The trigger treats
-- Waitlisted as an active booking, so any of them retrying that slot gets
-- OVERLAP before FULLY_BOOKED. This identity has no bookings and lets the
-- presentation demonstrate FULLY_BOOKED / WAITLIST_FULL cleanly.
--
-- Safe to run repeatedly.

INSERT INTO "User" (user_id, name)
VALUES ('20230009', 'New Student')
ON CONFLICT (user_id) DO NOTHING;
