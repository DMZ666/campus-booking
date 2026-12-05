\set ON_ERROR_STOP on

SET search_path TO role4_bench, public;

VACUUM (ANALYZE) "User";
VACUUM (ANALYZE) "ResourceType";
VACUUM (ANALYZE) "Venue";
VACUUM (ANALYZE) "TimeSlot";
VACUUM (ANALYZE) "CourseSchedule";
VACUUM (ANALYZE) "Booking";
VACUUM (ANALYZE) "BookingSlot";
VACUUM (ANALYZE) "Waitlist";
VACUUM (ANALYZE) "NotificationList";
VACUUM (ANALYZE) "SlotInventory";
