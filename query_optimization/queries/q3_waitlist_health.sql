-- Q3: Measure waitlist pressure and promotion effectiveness by venue.
-- The waitlist cap follows the requirement ceil(venue capacity * 20%).

WITH params AS (
    SELECT (CURRENT_DATE - 180)::timestamp AS joined_from,
           CURRENT_TIMESTAMP               AS joined_before
),
queue_records AS (
    SELECT w.waitlist_id,
           w.booking_id,
           w.venue_id,
           w.position,
           w.joined_at,
           w.promoted_at,
           v.venue_name,
           v.capacity,
           rt.type_name
    FROM "Waitlist" w
    JOIN "Booking" b ON b.booking_id = w.booking_id
    JOIN "Venue" v ON v.venue_id = w.venue_id
    JOIN "ResourceType" rt ON rt.type_id = v.type_id
    CROSS JOIN params p
    WHERE w.joined_at >= p.joined_from
      AND w.joined_at <  p.joined_before
)
SELECT venue_name,
       type_name,
       CEIL(capacity * 0.20)::int AS waitlist_capacity_per_slot,
       COUNT(*) FILTER (WHERE position IS NOT NULL) AS current_queue_length,
       MAX(position) FILTER (WHERE position IS NOT NULL) AS longest_position,
       ROUND(
           AVG(
               EXTRACT(EPOCH FROM (now() - joined_at)) / 3600.0
           ) FILTER (WHERE position IS NOT NULL),
           2
       ) AS avg_current_wait_hours,
       COUNT(*) FILTER (WHERE promoted_at IS NOT NULL) AS promoted_count,
       COUNT(*) AS total_waitlist_records,
       ROUND(
           100.0 * COUNT(*) FILTER (WHERE promoted_at IS NOT NULL)
           / NULLIF(COUNT(*), 0),
           2
       ) AS promotion_rate_pct,
       ROUND(
           AVG(
               EXTRACT(EPOCH FROM (promoted_at - joined_at)) / 3600.0
           ) FILTER (WHERE promoted_at IS NOT NULL),
           2
       ) AS avg_promotion_wait_hours
FROM queue_records
GROUP BY venue_name, type_name, capacity
ORDER BY current_queue_length DESC,
         promotion_rate_pct ASC NULLS LAST,
         venue_name;
