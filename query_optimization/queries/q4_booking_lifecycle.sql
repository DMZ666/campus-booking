-- Q4: Compare booking outcomes, average duration, and booking lead time.
-- Cancelled bookings are included intentionally because the denominator is all
-- bookings created in the observation window.

WITH params AS (
    SELECT CURRENT_DATE - 90 AS date_from,
           CURRENT_DATE      AS date_to
)
SELECT rt.type_name,
       COUNT(*) AS booking_count,
       ROUND(
           AVG(EXTRACT(EPOCH FROM upper(b.slot_range) - lower(b.slot_range)) / 3600.0),
           2
       ) AS avg_duration_hours,
       ROUND(
           AVG(EXTRACT(EPOCH FROM lower(b.slot_range) - b.created_at) / 3600.0),
           2
       ) AS avg_lead_time_hours,
       ROUND(100.0 * COUNT(*) FILTER (WHERE b.status = 'Cancelled') / COUNT(*), 2)
           AS cancellation_rate_pct,
       ROUND(100.0 * COUNT(*) FILTER (WHERE b.status = 'Waitlisted') / COUNT(*), 2)
           AS waitlisted_rate_pct,
       ROUND(100.0 * COUNT(*) FILTER (WHERE b.status = 'Promoted') / COUNT(*), 2)
           AS promotion_rate_pct,
       ROUND(100.0 * COUNT(*) FILTER (WHERE b.status = 'Completed') / COUNT(*), 2)
           AS completed_rate_pct,
       ROUND(100.0 * COUNT(*) FILTER (WHERE b.status = 'Confirmed') / COUNT(*), 2)
           AS confirmed_rate_pct
FROM "Booking" b
JOIN "Venue" v ON v.venue_id = b.venue_id
JOIN "ResourceType" rt ON rt.type_id = v.type_id
CROSS JOIN params p
WHERE b.created_at >= p.date_from
  AND b.created_at <  p.date_to + 1
GROUP BY rt.type_id, rt.type_name
ORDER BY booking_count DESC, rt.type_name;
