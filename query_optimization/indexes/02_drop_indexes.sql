-- Drops every Role 4 index ever created by the benchmark, including rejected
-- pilot candidates. Base-schema indexes are untouched.

BEGIN;

DROP INDEX IF EXISTS ix_timeslot_date_cover_role4;
DROP INDEX IF EXISTS ix_bookingslot_slot_cover_role4;
DROP INDEX IF EXISTS ix_booking_active_venue_cover_role4;
DROP INDEX IF EXISTS ix_booking_created_cover_role4;
DROP INDEX IF EXISTS ix_waitlist_active_queue_cover_role4;
DROP INDEX IF EXISTS ix_waitlist_joined_cover_role4;

COMMIT;
