# Tested and Rejected Indexes

The pilot run matters as much as the successful indexes. The Q4 covering index
initially looked slower under a noisy parallel plan, but after the benchmark
standardized on a single worker it produced an index-only scan that was faster.
It is therefore retained. The candidates below did not survive re-testing.

## Q3 waitlist indexes

Two candidates were tested:

```sql
CREATE INDEX ix_waitlist_active_queue_cover_role4
    ON "Waitlist" (venue_id, slot_id, joined_at)
    INCLUDE (waitlist_id, booking_id, position)
    WHERE position IS NOT NULL;

CREATE INDEX ix_waitlist_joined_cover_role4
    ON "Waitlist" (joined_at)
    INCLUDE (waitlist_id, booking_id, venue_id, position, promoted_at);
```

Q3 aggregates almost the whole 6,000-row waitlist history. PostgreSQL correctly
chose a sequential scan, and both measurements remained in the same 21-28 ms
range. The difference was noise rather than a reliable improvement. The existing
`waitlist_queue_idx` already covers point queue-head and promotion lookups, so
these two additional indexes were not retained.
