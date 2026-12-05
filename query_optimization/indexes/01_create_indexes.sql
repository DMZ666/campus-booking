-- Role 4 indexes retained after the before/after benchmark.
-- Each retained index maps to Q1, Q2, or Q4 and is used by the chosen plan.
-- Run after the base schema and triggers. Re-running is safe.

BEGIN;

-- Q1/Q2: restrict the observation window before joining workload tables.
CREATE INDEX IF NOT EXISTS ix_timeslot_date_cover_role4
    ON "TimeSlot" (slot_date, start_time)
    INCLUDE (slot_id, bookable);

-- Q1/Q2: slot -> booking is the high-volume join direction.
CREATE INDEX IF NOT EXISTS ix_bookingslot_slot_cover_role4
    ON "BookingSlot" (slot_id)
    INCLUDE (booking_id);

-- Q1/Q2: reduce Booking heap visits after filtering by venue/status.
CREATE INDEX IF NOT EXISTS ix_booking_active_venue_cover_role4
    ON "Booking" (venue_id, booking_id)
    INCLUDE (booking_type)
    WHERE status IN ('Confirmed', 'Promoted', 'Completed');

-- Q4: bounded lifecycle scan; the covering index avoids Booking heap reads.
CREATE INDEX IF NOT EXISTS ix_booking_created_cover_role4
    ON "Booking" (created_at)
    INCLUDE (booking_id, venue_id, status, booking_type, slot_range);

ANALYZE "TimeSlot";
ANALYZE "BookingSlot";
ANALYZE "Booking";

COMMIT;
