-- Q1: Which dates and hours have the highest seat demand?
-- Grain: one observation date x hour (00:00-23:00).
-- Seat utilization = claimed seat half-hours / bookable seat half-hours.

WITH params AS (
    SELECT CURRENT_DATE - 30 AS date_from,
           CURRENT_DATE - 1  AS date_to
),
slot_capacity AS (
    SELECT s.slot_id,
           s.slot_date,
           EXTRACT(HOUR FROM s.start_time)::int AS hour_of_day,
           SUM(v.capacity)::bigint AS seat_half_hours_available
    FROM params p
    CROSS JOIN "TimeSlot" s
    CROSS JOIN "Venue" v
    WHERE s.bookable
      AND s.slot_date BETWEEN p.date_from AND p.date_to
    GROUP BY s.slot_id, s.slot_date, s.start_time
),
slot_demand AS (
    SELECT bs.slot_id,
           b.booking_id,
           CASE WHEN b.booking_type = 'GROUP' THEN v.capacity ELSE 1 END
               AS seat_units
    FROM "Booking" b
    JOIN "BookingSlot" bs ON bs.booking_id = b.booking_id
    JOIN "TimeSlot" s ON s.slot_id = bs.slot_id
    JOIN "Venue" v ON v.venue_id = b.venue_id
    CROSS JOIN params p
    WHERE b.status IN ('Confirmed', 'Promoted', 'Completed')
      AND s.slot_date BETWEEN p.date_from AND p.date_to
)
SELECT sc.slot_date,
       sc.hour_of_day,
       COUNT(DISTINCT sd.booking_id) AS active_bookings,
       SUM(COALESCE(sd.seat_units, 0))::bigint
           AS claimed_seat_half_hours,
       SUM(sc.seat_half_hours_available)::bigint
           AS available_seat_half_hours,
       ROUND(
           100.0 * SUM(COALESCE(sd.seat_units, 0))
           / NULLIF(SUM(sc.seat_half_hours_available), 0),
           2
       ) AS seat_utilization_pct
FROM slot_capacity sc
LEFT JOIN slot_demand sd ON sd.slot_id = sc.slot_id
GROUP BY sc.slot_date, sc.hour_of_day
ORDER BY seat_utilization_pct DESC,
         claimed_seat_half_hours DESC,
         sc.slot_date,
         sc.hour_of_day
LIMIT 50;
