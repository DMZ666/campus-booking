-- Q2: Rank venues by capacity utilization and time-slot fill rate.
-- A group booking consumes the venue's full capacity for each covered slot.

WITH params AS (
    SELECT CURRENT_DATE - 90 AS date_from,
           CURRENT_DATE - 1  AS date_to
),
availability AS (
    SELECT v.venue_id,
           v.venue_name,
           rt.type_name,
           v.capacity,
           COUNT(*)::bigint AS bookable_half_hours,
           COUNT(*) * v.capacity::bigint AS seat_half_hours_available
    FROM "Venue" v
    JOIN "ResourceType" rt ON rt.type_id = v.type_id
    CROSS JOIN "TimeSlot" s
    CROSS JOIN params p
    WHERE s.bookable
      AND s.slot_date BETWEEN p.date_from AND p.date_to
    GROUP BY v.venue_id, v.venue_name, rt.type_name, v.capacity
),
demand AS (
    SELECT b.venue_id,
           COUNT(DISTINCT bs.slot_id)::bigint AS occupied_half_hours,
           SUM(
               CASE WHEN b.booking_type = 'GROUP' THEN v.capacity ELSE 1 END
           )::bigint AS seat_half_hours_claimed
    FROM "Booking" b
    JOIN "BookingSlot" bs ON bs.booking_id = b.booking_id
    JOIN "TimeSlot" s ON s.slot_id = bs.slot_id
    JOIN "Venue" v ON v.venue_id = b.venue_id
    CROSS JOIN params p
    WHERE b.status IN ('Confirmed', 'Promoted', 'Completed')
      AND s.slot_date BETWEEN p.date_from AND p.date_to
    GROUP BY b.venue_id
)
SELECT a.venue_name,
       a.type_name,
       a.capacity,
       a.bookable_half_hours,
       COALESCE(d.occupied_half_hours, 0) AS occupied_half_hours,
       COALESCE(d.seat_half_hours_claimed, 0) AS seat_half_hours_claimed,
       ROUND(
           100.0 * COALESCE(d.occupied_half_hours, 0)
           / NULLIF(a.bookable_half_hours, 0),
           2
       ) AS time_fill_rate_pct,
       ROUND(
           100.0 * COALESCE(d.seat_half_hours_claimed, 0)
           / NULLIF(a.seat_half_hours_available, 0),
           2
       ) AS seat_utilization_pct
FROM availability a
LEFT JOIN demand d ON d.venue_id = a.venue_id
ORDER BY seat_utilization_pct DESC NULLS LAST,
         time_fill_rate_pct DESC NULLS LAST,
         a.venue_id;
