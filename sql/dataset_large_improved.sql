--
-- PostgreSQL database dump
--

\restrict WzlxD0StYUqcVLDBBwcvdI9uAM8N5Ois0iJVaaNar3u5SOqqbu82x8EO3UN1iKd

-- Dumped from database version 17.12
-- Dumped by pg_dump version 17.12

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: approval_status; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.approval_status AS ENUM (
    'APPROVED',
    'REJECTED'
);


ALTER TYPE public.approval_status OWNER TO postgres;

--
-- Name: booking_category; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.booking_category AS ENUM (
    'INDIVIDUAL',
    'GROUP'
);


ALTER TYPE public.booking_category OWNER TO postgres;

--
-- Name: booking_status; Type: TYPE; Schema: public; Owner: postgres
--

CREATE TYPE public.booking_status AS ENUM (
    'Confirmed',
    'Waitlisted',
    'Cancelled',
    'Completed',
    'Promoted'
);


ALTER TYPE public.booking_status OWNER TO postgres;

--
-- Name: booking_admission(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.booking_admission() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_type     RECORD;
    v_count    INT;
    v_free     INT;
    expected   INT;
    claimed    INT;
BEGIN
    -- A group booking must be approved to be Confirmed
    IF NEW.booking_type = 'GROUP'
       AND NEW.approval_result IS DISTINCT FROM 'APPROVED'
       AND NEW.status = 'Confirmed' THEN
        RAISE EXCEPTION 'Group booking without approval cannot be confirmed as Confirmed';
    END IF;

    SELECT rt.duration_limited, rt.course_conflict
      INTO v_type
      FROM "Venue" v JOIN "ResourceType" rt ON rt.type_id = v.type_id
     WHERE v.venue_id = NEW.venue_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Venue does not exist: %', NEW.venue_id;
    END IF;

    -- Rule 1: a user holds at most 3 active bookings (Confirmed/Waitlisted/Promoted)
    -- (group bookings are entered by the admin and do not consume a student's quota)
    IF NEW.booking_type = 'INDIVIDUAL' THEN
        SELECT count(*) INTO v_count
        FROM "Booking"
        WHERE user_id = NEW.user_id
          AND status IN ('Confirmed', 'Waitlisted', 'Promoted')
          AND booking_id <> NEW.booking_id;
        IF v_count >= 3 THEN
            RAISE EXCEPTION 'User % already holds 3 active bookings and cannot book more', NEW.user_id;
        END IF;
    END IF;

    -- Rule 2: a user cannot hold two overlapping active bookings
    IF NEW.booking_type = 'INDIVIDUAL' AND EXISTS (
        SELECT 1 FROM "Booking" b
        WHERE b.user_id = NEW.user_id
          AND b.booking_id <> NEW.booking_id
          AND b.status IN ('Confirmed', 'Waitlisted', 'Promoted')
          AND b.slot_range && NEW.slot_range
    ) THEN
        RAISE EXCEPTION 'Booking rejected: this range overlaps with one of your active bookings; please pick another time and rebook';
    END IF;

    -- Rule 3: for duration-limited types, one booking is at most 3 hours
    IF v_type.duration_limited
       AND (upper(NEW.slot_range) - lower(NEW.slot_range)) > interval '3 hours' THEN
        RAISE EXCEPTION 'This resource type allows at most 3 hours per booking: % ', NEW.slot_range;
    END IF;

    -- Rule 4: course conflict (only for types that participate in the check)
    IF v_type.course_conflict AND EXISTS (
        SELECT 1
        FROM "CourseSchedule" cs
        WHERE cs.venue_id = NEW.venue_id
          AND cs.occupied
          AND cs.slot_id IN (
              SELECT s.slot_id FROM "TimeSlot" s
              WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
                AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
          )
    ) THEN
        RAISE EXCEPTION 'Booking range conflicts with a scheduled course: % ', NEW.slot_range;
    END IF;

    -- Rule 5: no overlap with confirmed group bookings (requirement 6.2)
    IF EXISTS (
        SELECT 1 FROM "Booking" g
        WHERE g.venue_id = NEW.venue_id
          AND g.booking_type = 'GROUP'
          AND g.status IN ('Confirmed', 'Promoted', 'Completed')
          AND g.slot_range && NEW.slot_range
    ) THEN
        RAISE EXCEPTION 'Booking range is occupied by a group booking: % ', NEW.slot_range;
    END IF;

    -- Capacity: a group booking occupies the whole range
    IF NEW.booking_type = 'GROUP' AND NEW.status = 'Confirmed' THEN
        INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
        SELECT NEW.venue_id, s.slot_id, v.capacity, v.capacity
        FROM "Venue" v
        JOIN "TimeSlot" s
          ON (s.slot_date + s.start_time) >= lower(NEW.slot_range)
         AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
        WHERE v.venue_id = NEW.venue_id
        ON CONFLICT (venue_id, slot_id) DO UPDATE
            SET booked_count = EXCLUDED.capacity,
                capacity     = EXCLUDED.capacity;
        RETURN NEW;
    END IF;

    -- Explicit waitlist submission (user chose waitlist, inserted with status='Waitlisted'):
    -- accepted only when EVERY covered slot is full (requirement 8.1); otherwise book directly.
    IF NEW.booking_type = 'INDIVIDUAL' AND NEW.status = 'Waitlisted' THEN
        IF EXISTS (
            SELECT 1
            FROM "TimeSlot" s
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
            WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
              AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
              AND (i.slot_id IS NULL OR i.booked_count < i.capacity)
        ) THEN
            RAISE EXCEPTION 'Selected range still has free slots; no need to waitlist, please book directly';
        END IF;
    END IF;

    -- Capacity: atomic claim for individual bookings.
    -- Key point: the whole claim attempt runs inside a subtransaction; if it cannot
    -- claim every slot, everything rolls back and the booking is REJECTED.
    -- The message differs for fully full vs partially full;
    -- whether to waitlist is the user's explicit decision (no auto-downgrade).
    IF NEW.booking_type = 'INDIVIDUAL'
       AND NEW.status IN ('Confirmed', 'Promoted', 'Completed') THEN
        expected := (EXTRACT(EPOCH FROM (upper(NEW.slot_range) - lower(NEW.slot_range))) / 1800)::int;
        BEGIN
            INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
            SELECT NEW.venue_id, s.slot_id, 1, v.capacity
            FROM "Venue" v
            JOIN "TimeSlot" s
              ON (s.slot_date + s.start_time) >= lower(NEW.slot_range)
             AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
            WHERE v.venue_id = NEW.venue_id
            ON CONFLICT (venue_id, slot_id) DO UPDATE
                SET booked_count = "SlotInventory".booked_count + 1
                WHERE "SlotInventory".booked_count < "SlotInventory".capacity;
            GET DIAGNOSTICS claimed = ROW_COUNT;
            IF claimed <> expected THEN
                RAISE EXCEPTION 'Not enough capacity' USING ERRCODE = 'BK001';
            END IF;
        EXCEPTION WHEN SQLSTATE 'BK001' THEN
            -- Count how many slots in the range still have room (a slot with no ledger row is empty)
            SELECT count(*) INTO v_free
            FROM "TimeSlot" s
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
            WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
              AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
              AND (i.slot_id IS NULL OR i.booked_count < i.capacity);
            IF v_free = 0 THEN
                RAISE EXCEPTION 'Booking rejected: the selected range is fully booked. To waitlist, please submit a waitlist request explicitly';
            ELSE
                RAISE EXCEPTION
                    'Booking rejected: the selected range has % slots, % of them taken. Adjust the range or book shorter segments; you can also waitlist for a fully booked slot individually',
                    expected, expected - v_free;
            END IF;
        END;
    END IF;

    RETURN NEW;
END
$$;


ALTER FUNCTION public.booking_admission() OWNER TO postgres;

--
-- Name: booking_after_update(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.booking_after_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    w RECORD;
BEGIN
    -- Cancellation inside the group displacement chain: no release, no promotion
    IF current_setting('app.group_displacing', true) = 'on' THEN
        RETURN NULL;
    END IF;

    -- A confirmed booking is cancelled
    IF OLD.status IN ('Confirmed', 'Promoted') AND NEW.status = 'Cancelled' THEN
        IF localtimestamp < lower(NEW.slot_range) THEN
            -- Release capacity for the whole booking
            -- Note: a group booking sets booked_count = capacity for the whole range
            -- (occupies everything), so cancellation must zero the whole range;
            -- subtracting 1 would leave a "ghost occupation". No other active booking
            -- can exist inside a group range (guaranteed by admission rule 4),
            -- so zeroing is safe.
            UPDATE "SlotInventory" i
               SET booked_count = CASE WHEN OLD.booking_type = 'GROUP' THEN 0
                                       ELSE i.booked_count - 1 END
             WHERE i.venue_id = NEW.venue_id
               AND (OLD.booking_type = 'GROUP' OR i.booked_count > 0)
               AND i.slot_id IN (SELECT slot_id FROM "BookingSlot"
                                  WHERE booking_id = NEW.booking_id);
            -- Try promotion for every released slot
            PERFORM try_promote(NEW.venue_id::int, bs.slot_id)
            FROM (SELECT slot_id FROM "BookingSlot"
                   WHERE booking_id = NEW.booking_id) bs;
        END IF;
        RETURN NULL;
    END IF;

    -- A waitlisted booking is cancelled (leaves the queue)
    IF OLD.status = 'Waitlisted' AND NEW.status = 'Cancelled' THEN
        DELETE FROM "Waitlist"
         WHERE booking_id = NEW.booking_id
         RETURNING venue_id, slot_id, position INTO w;
        IF FOUND AND w.position IS NOT NULL THEN
            UPDATE "Waitlist" SET position = position - 1
             WHERE venue_id = w.venue_id AND slot_id = w.slot_id
               AND position IS NOT NULL AND position > w.position;
        END IF;
        RETURN NULL;
    END IF;

    RETURN NULL;
END
$$;


ALTER FUNCTION public.booking_after_update() OWNER TO postgres;

--
-- Name: booking_enqueue(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.booking_enqueue() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_capacity INT;
    v_wl_cap   INT;
    v_pos      INT;
    v_count    INT;
    v_slot     INT;
BEGIN
    IF NEW.status <> 'Waitlisted' OR NEW.booking_type = 'GROUP' THEN
        RETURN NULL;
    END IF;

    -- Find the "first chronologically full" slot
    -- (falls back to the first slot of the range if none is full; should not happen)
    SELECT s.slot_id INTO v_slot
    FROM "TimeSlot" s
    LEFT JOIN "SlotInventory" i
           ON i.venue_id = NEW.venue_id AND i.slot_id = s.slot_id
    WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
      AND (s.slot_date + s.start_time) <  upper(NEW.slot_range)
    ORDER BY COALESCE(i.booked_count >= i.capacity, false) DESC, s.start_time
    LIMIT 1;

    IF v_slot IS NULL THEN
        RAISE EXCEPTION 'No slot found for the waitlist queue (check that time slots exist for the date)';
    END IF;

    -- Waitlist capacity = venue capacity x 20%, rounded up (requirement 8.1)
    SELECT capacity INTO v_capacity FROM "Venue" WHERE venue_id = NEW.venue_id;
    v_wl_cap := ceil(v_capacity * 0.2);

    SELECT count(*) INTO v_count
    FROM "Waitlist"
    WHERE venue_id = NEW.venue_id AND slot_id = v_slot AND position IS NOT NULL;
    IF v_count >= v_wl_cap THEN
        RAISE EXCEPTION 'Waitlist queue is full (limit %); booking rejected', v_wl_cap;
    END IF;

    SELECT COALESCE(max(position), 0) + 1 INTO v_pos
    FROM "Waitlist"
    WHERE venue_id = NEW.venue_id AND slot_id = v_slot AND position IS NOT NULL;

    INSERT INTO "Waitlist" (booking_id, venue_id, slot_id, position)
    VALUES (NEW.booking_id, NEW.venue_id, v_slot, v_pos);

    RETURN NULL;
END
$$;


ALTER FUNCTION public.booking_enqueue() OWNER TO postgres;

--
-- Name: booking_fill_slots(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.booking_fill_slots() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    expected INTEGER;
    actual   INTEGER;
BEGIN
    IF EXTRACT(MINUTE FROM lower(NEW.slot_range)) NOT IN (0, 30)
       OR EXTRACT(SECOND FROM lower(NEW.slot_range)) <> 0
       OR EXTRACT(MINUTE FROM upper(NEW.slot_range)) NOT IN (0, 30)
       OR EXTRACT(SECOND FROM upper(NEW.slot_range)) <> 0 THEN
        RAISE EXCEPTION 'Booking start/end must be hour- or half-hour aligned: % ', NEW.slot_range;
    END IF;

    IF upper(NEW.slot_range)::date <> lower(NEW.slot_range)::date
       AND upper(NEW.slot_range)::time <> '00:00' THEN
        RAISE EXCEPTION 'A booking cannot span two days: % ', NEW.slot_range;
    END IF;

    DELETE FROM "BookingSlot" WHERE booking_id = NEW.booking_id;

    INSERT INTO "BookingSlot" (booking_id, slot_id)
    SELECT NEW.booking_id, s.slot_id
    FROM "TimeSlot" s
    WHERE (s.slot_date + s.start_time) >= lower(NEW.slot_range)
      AND (s.slot_date + s.start_time) <  upper(NEW.slot_range);

    GET DIAGNOSTICS actual = ROW_COUNT;
    expected := (EXTRACT(EPOCH FROM (upper(NEW.slot_range) - lower(NEW.slot_range))) / 1800)::int;

    IF actual <> expected THEN
        RAISE EXCEPTION 'Booking range does not match half-hour slots: expected % slots, found % (check that slots exist for the date)',
            expected, actual;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM "BookingSlot" bs
        JOIN "TimeSlot" s ON s.slot_id = bs.slot_id
        WHERE bs.booking_id = NEW.booking_id AND NOT s.bookable
    ) THEN
        RAISE EXCEPTION 'Booking covers non-bookable time slots: % ', NEW.slot_range;
    END IF;

    RETURN NEW;
END
$$;


ALTER FUNCTION public.booking_fill_slots() OWNER TO postgres;

--
-- Name: booking_group_displace(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.booking_group_displace() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    victim  RECORD;
    cleared RECORD;
    v_name  TEXT;
BEGIN
    IF NEW.booking_type <> 'GROUP' OR NEW.status <> 'Confirmed' THEN
        RETURN NULL;
    END IF;

    SELECT venue_name INTO v_name FROM "Venue" WHERE venue_id = NEW.venue_id;

    -- Set the flag: these cancellations are "group displacement";
    -- the cancel trigger sees it and releases nothing
    PERFORM set_config('app.group_displacing', 'on', true);

    -- Displace overlapping confirmed individual bookings
    FOR victim IN
        SELECT booking_id, user_id, slot_range
        FROM "Booking"
        WHERE venue_id = NEW.venue_id
          AND booking_type = 'INDIVIDUAL'
          AND status IN ('Confirmed', 'Promoted')
          AND slot_range && NEW.slot_range
    LOOP
        UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = victim.booking_id;
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        VALUES (victim.user_id, NEW.venue_id, victim.slot_range, v_name, 'GROUP_DISPLACE');
    END LOOP;

    -- Clear overlapping waitlist entries
    FOR cleared IN
        SELECT w.waitlist_id, b.booking_id, b.user_id, b.slot_range
        FROM "Waitlist" w
        JOIN "Booking" b ON b.booking_id = w.booking_id
        WHERE w.venue_id = NEW.venue_id
          AND w.position IS NOT NULL
          AND b.slot_range && NEW.slot_range
    LOOP
        DELETE FROM "Waitlist" WHERE waitlist_id = cleared.waitlist_id;
        UPDATE "Booking" SET status = 'Cancelled' WHERE booking_id = cleared.booking_id;
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        VALUES (cleared.user_id, NEW.venue_id, cleared.slot_range, v_name, 'WAITLIST_CLEARED');
    END LOOP;

    -- Renumber queues + clear the flag
    PERFORM waitlist_renumber();
    PERFORM set_config('app.group_displacing', 'off', true);

    RETURN NULL;
END
$$;


ALTER FUNCTION public.booking_group_displace() OWNER TO postgres;

--
-- Name: mk_range(date, time without time zone, time without time zone); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.mk_range(d date, t1 time without time zone, t2 time without time zone) RETURNS tsrange
    LANGUAGE sql IMMUTABLE
    AS $$
    SELECT CASE
        WHEN t2 = '00:00'::time THEN TSRANGE(d + t1, (d + 1)::timestamp, '[)')
        ELSE TSRANGE(d + t1, d + t2, '[)')
    END
$$;


ALTER FUNCTION public.mk_range(d date, t1 time without time zone, t2 time without time zone) OWNER TO postgres;

--
-- Name: try_promote(integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.try_promote(p_venue integer, p_slot integer) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    w           RECORD;
    b           RECORD;
    v_eligible  BOOLEAN;
BEGIN
    LOOP
        -- Lock the head of the queue
        SELECT * INTO w
        FROM "Waitlist"
        WHERE venue_id = p_venue AND slot_id = p_slot AND position IS NOT NULL
        ORDER BY position
        LIMIT 1
        FOR UPDATE;
        EXIT WHEN NOT FOUND;

        SELECT * INTO b FROM "Booking" WHERE booking_id = w.booking_id;

        -- Data consistency guard: the waitlist slot must lie within the booking range
        IF NOT EXISTS (
            SELECT 1 FROM "BookingSlot"
            WHERE booking_id = b.booking_id AND slot_id = p_slot
        ) THEN
            RAISE EXCEPTION 'Waitlist record % points to a slot outside the range of booking %; inconsistent data', w.waitlist_id, b.booking_id;
        END IF;

        -- Check whether the whole range is free (a slot with no ledger row counts as free)
        SELECT NOT EXISTS (
            SELECT 1
            FROM "BookingSlot" bs
            LEFT JOIN "SlotInventory" i
                   ON i.venue_id = b.venue_id AND i.slot_id = bs.slot_id
            WHERE bs.booking_id = b.booking_id
              AND i.booked_count >= i.capacity
        ) INTO v_eligible;

        IF NOT v_eligible THEN
            EXIT;   -- strictly per requirement 8.2: if the head does not fit, stop
        END IF;

        -- Promote: +1 on every slot of the range (create ledger rows on the fly)
        INSERT INTO "SlotInventory" (venue_id, slot_id, booked_count, capacity)
        SELECT b.venue_id, bs.slot_id, 1, v.capacity
        FROM "BookingSlot" bs
        CROSS JOIN "Venue" v
        WHERE bs.booking_id = b.booking_id AND v.venue_id = b.venue_id
        ON CONFLICT (venue_id, slot_id) DO UPDATE
            SET booked_count = "SlotInventory".booked_count + 1;

        UPDATE "Booking"   SET status = 'Promoted' WHERE booking_id = b.booking_id;
        UPDATE "Waitlist"  SET position = NULL, promoted_at = localtimestamp
         WHERE waitlist_id = w.waitlist_id;
        -- Shift positions forward
        UPDATE "Waitlist" SET position = position - 1
        WHERE venue_id = p_venue AND slot_id = p_slot
          AND position IS NOT NULL AND position > w.position;

        -- Promotion notification (requirement 8.2 / 10)
        INSERT INTO "NotificationList" (user_id, venue_id, booking_time, venue_name, reason)
        SELECT b.user_id, b.venue_id, b.slot_range, v.venue_name, 'WAITLIST_PROMOTED'
        FROM "Venue" v WHERE v.venue_id = b.venue_id;

        -- The slot may still have room; loop and try the next candidate
    END LOOP;
END
$$;


ALTER FUNCTION public.try_promote(p_venue integer, p_slot integer) OWNER TO postgres;

--
-- Name: waitlist_renumber(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.waitlist_renumber() RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
    SET CONSTRAINTS waitlist_unique_position DEFERRED;
    WITH renum AS (
        SELECT waitlist_id,
               row_number() OVER (PARTITION BY venue_id, slot_id
                                  ORDER BY joined_at) AS newpos
        FROM "Waitlist"
        WHERE position IS NOT NULL
    )
    UPDATE "Waitlist" w
       SET position = r.newpos
      FROM renum r
     WHERE w.waitlist_id = r.waitlist_id
       AND w.position IS DISTINCT FROM r.newpos;
    RETURN;
END
$$;


ALTER FUNCTION public.waitlist_renumber() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: Booking; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."Booking" (
    booking_id integer NOT NULL,
    user_id character varying(20) NOT NULL,
    venue_id smallint NOT NULL,
    booking_type public.booking_category NOT NULL,
    approval_result public.approval_status,
    status public.booking_status DEFAULT 'Confirmed'::public.booking_status NOT NULL,
    created_at timestamp without time zone DEFAULT now() NOT NULL,
    slot_range tsrange NOT NULL,
    CONSTRAINT booking_approval_rule CHECK (((booking_type = 'GROUP'::public.booking_category) = (approval_result IS NOT NULL))),
    CONSTRAINT booking_group_3_days_ahead CHECK (((booking_type = 'INDIVIDUAL'::public.booking_category) OR (lower(slot_range) >= (created_at + '3 days'::interval)))),
    CONSTRAINT booking_range_bounds CHECK ((lower_inc(slot_range) AND (NOT upper_inc(slot_range)))),
    CONSTRAINT booking_range_valid CHECK ((upper(slot_range) > lower(slot_range)))
);


ALTER TABLE public."Booking" OWNER TO postgres;

--
-- Name: BookingSlot; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."BookingSlot" (
    booking_id integer NOT NULL,
    slot_id integer NOT NULL
);


ALTER TABLE public."BookingSlot" OWNER TO postgres;

--
-- Name: Booking_booking_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."Booking_booking_id_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."Booking_booking_id_seq" OWNER TO postgres;

--
-- Name: Booking_booking_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."Booking_booking_id_seq" OWNED BY public."Booking".booking_id;


--
-- Name: CourseSchedule; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."CourseSchedule" (
    venue_id smallint NOT NULL,
    slot_id integer NOT NULL,
    occupied boolean NOT NULL
);


ALTER TABLE public."CourseSchedule" OWNER TO postgres;

--
-- Name: NotificationList; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."NotificationList" (
    notification_id integer NOT NULL,
    user_id character varying(20) NOT NULL,
    venue_id smallint NOT NULL,
    booking_time tsrange NOT NULL,
    venue_name text NOT NULL,
    reason text NOT NULL,
    created_at timestamp without time zone DEFAULT now() NOT NULL,
    CONSTRAINT "NotificationList_reason_check" CHECK ((reason = ANY (ARRAY['GROUP_DISPLACE'::text, 'WAITLIST_PROMOTED'::text, 'WAITLIST_CLEARED'::text])))
);


ALTER TABLE public."NotificationList" OWNER TO postgres;

--
-- Name: NotificationList_notification_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."NotificationList_notification_id_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."NotificationList_notification_id_seq" OWNER TO postgres;

--
-- Name: NotificationList_notification_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."NotificationList_notification_id_seq" OWNED BY public."NotificationList".notification_id;


--
-- Name: ResourceType; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."ResourceType" (
    type_id smallint NOT NULL,
    type_name text NOT NULL,
    duration_limited boolean NOT NULL,
    course_conflict boolean NOT NULL
);


ALTER TABLE public."ResourceType" OWNER TO postgres;

--
-- Name: ResourceType_type_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."ResourceType_type_id_seq"
    AS smallint
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."ResourceType_type_id_seq" OWNER TO postgres;

--
-- Name: ResourceType_type_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."ResourceType_type_id_seq" OWNED BY public."ResourceType".type_id;


--
-- Name: SlotInventory; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."SlotInventory" (
    venue_id smallint NOT NULL,
    slot_id integer NOT NULL,
    booked_count integer DEFAULT 0 NOT NULL,
    capacity integer NOT NULL,
    CONSTRAINT inventory_capacity_positive CHECK ((capacity > 0)),
    CONSTRAINT inventory_count_not_negative CHECK ((booked_count >= 0)),
    CONSTRAINT inventory_not_overbooked CHECK ((booked_count <= capacity))
);


ALTER TABLE public."SlotInventory" OWNER TO postgres;

--
-- Name: TimeSlot; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."TimeSlot" (
    slot_id integer NOT NULL,
    slot_date date NOT NULL,
    start_time time without time zone NOT NULL,
    end_time time without time zone NOT NULL,
    bookable boolean DEFAULT true NOT NULL,
    CONSTRAINT slot_half_hour_aligned CHECK (((EXTRACT(minute FROM start_time) = ANY (ARRAY[(0)::numeric, (30)::numeric])) AND (EXTRACT(second FROM start_time) = (0)::numeric))),
    CONSTRAINT slot_length_30_min CHECK ((end_time = (start_time + '00:30:00'::interval)))
);


ALTER TABLE public."TimeSlot" OWNER TO postgres;

--
-- Name: TimeSlot_slot_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."TimeSlot_slot_id_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."TimeSlot_slot_id_seq" OWNER TO postgres;

--
-- Name: TimeSlot_slot_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."TimeSlot_slot_id_seq" OWNED BY public."TimeSlot".slot_id;


--
-- Name: User; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."User" (
    user_id character varying(20) NOT NULL,
    name text NOT NULL,
    CONSTRAINT user_id_digits CHECK (((user_id)::text ~ '^[0-9]+$'::text))
);


ALTER TABLE public."User" OWNER TO postgres;

--
-- Name: Venue; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."Venue" (
    venue_id smallint NOT NULL,
    type_id smallint NOT NULL,
    venue_name text NOT NULL,
    capacity integer NOT NULL,
    CONSTRAINT venue_capacity_positive CHECK ((capacity > 0))
);


ALTER TABLE public."Venue" OWNER TO postgres;

--
-- Name: Venue_venue_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."Venue_venue_id_seq"
    AS smallint
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."Venue_venue_id_seq" OWNER TO postgres;

--
-- Name: Venue_venue_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."Venue_venue_id_seq" OWNED BY public."Venue".venue_id;


--
-- Name: Waitlist; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public."Waitlist" (
    waitlist_id integer NOT NULL,
    booking_id integer NOT NULL,
    venue_id smallint NOT NULL,
    slot_id integer NOT NULL,
    "position" integer,
    joined_at timestamp without time zone DEFAULT now() NOT NULL,
    promoted_at timestamp without time zone,
    CONSTRAINT waitlist_position_positive CHECK ((("position" IS NULL) OR ("position" >= 1))),
    CONSTRAINT waitlist_promoted_not_before_joined CHECK (((promoted_at IS NULL) OR (promoted_at >= joined_at))),
    CONSTRAINT waitlist_promoted_rule CHECK (((promoted_at IS NULL) = ("position" IS NOT NULL)))
);


ALTER TABLE public."Waitlist" OWNER TO postgres;

--
-- Name: Waitlist_waitlist_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public."Waitlist_waitlist_id_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public."Waitlist_waitlist_id_seq" OWNER TO postgres;

--
-- Name: Waitlist_waitlist_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public."Waitlist_waitlist_id_seq" OWNED BY public."Waitlist".waitlist_id;


--
-- Name: v_slot_remaining; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_slot_remaining AS
 SELECT v.venue_id,
    v.venue_name,
    rt.type_name,
    s.slot_id,
    s.slot_date,
    to_char((s.start_time)::interval, 'HH24:MI'::text) AS start_time,
    to_char((s.end_time)::interval, 'HH24:MI'::text) AS end_time,
    v.capacity,
    (v.capacity - COALESCE(i.booked_count, 0)) AS remaining,
    (cs.venue_id IS NOT NULL) AS has_course,
    (g.venue_id IS NOT NULL) AS group_occupied
   FROM (((((public."TimeSlot" s
     CROSS JOIN public."Venue" v)
     JOIN public."ResourceType" rt ON ((rt.type_id = v.type_id)))
     LEFT JOIN public."SlotInventory" i ON (((i.venue_id = v.venue_id) AND (i.slot_id = s.slot_id))))
     LEFT JOIN ( SELECT DISTINCT "CourseSchedule".venue_id,
            "CourseSchedule".slot_id
           FROM public."CourseSchedule"
          WHERE "CourseSchedule".occupied) cs ON (((cs.venue_id = v.venue_id) AND (cs.slot_id = s.slot_id))))
     LEFT JOIN ( SELECT DISTINCT "Booking".venue_id,
            "Booking".slot_range
           FROM public."Booking"
          WHERE (("Booking".booking_type = 'GROUP'::public.booking_category) AND ("Booking".status = 'Confirmed'::public.booking_status))) g ON (((g.venue_id = v.venue_id) AND (g.slot_range && public.mk_range(s.slot_date, s.start_time, s.end_time)))))
  WHERE (s.bookable AND (s.slot_date >= CURRENT_DATE) AND (s.slot_date <= (CURRENT_DATE + 14)));


ALTER VIEW public.v_slot_remaining OWNER TO postgres;

--
-- Name: v_user_bookings; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_user_bookings AS
 SELECT b.booking_id,
    b.user_id,
    u.name,
    v.venue_name,
    rt.type_name,
    b.booking_type,
    b.status,
    b.slot_range,
    b.created_at,
    w."position" AS waitlist_position
   FROM ((((public."Booking" b
     JOIN public."User" u ON (((u.user_id)::text = (b.user_id)::text)))
     JOIN public."Venue" v ON ((v.venue_id = b.venue_id)))
     JOIN public."ResourceType" rt ON ((rt.type_id = v.type_id)))
     LEFT JOIN public."Waitlist" w ON ((w.booking_id = b.booking_id)));


ALTER VIEW public.v_user_bookings OWNER TO postgres;

--
-- Name: v_waitlist_position; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_waitlist_position AS
 SELECT w.waitlist_id,
    b.user_id,
    u.name,
    v.venue_name,
    to_char((s.slot_date)::timestamp with time zone, 'YYYY-MM-DD'::text) AS slot_date,
    to_char((s.start_time)::interval, 'HH24:MI'::text) AS start_time,
    w."position",
    ( SELECT count(*) AS count
           FROM public."Waitlist" w2
          WHERE ((w2.venue_id = w.venue_id) AND (w2.slot_id = w.slot_id) AND (w2."position" IS NOT NULL) AND (w2."position" < w."position"))) AS ahead_of_me
   FROM ((((public."Waitlist" w
     JOIN public."Booking" b ON ((b.booking_id = w.booking_id)))
     JOIN public."User" u ON (((u.user_id)::text = (b.user_id)::text)))
     JOIN public."Venue" v ON ((v.venue_id = w.venue_id)))
     JOIN public."TimeSlot" s ON ((s.slot_id = w.slot_id)))
  WHERE (w."position" IS NOT NULL);


ALTER VIEW public.v_waitlist_position OWNER TO postgres;

--
-- Name: Booking booking_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Booking" ALTER COLUMN booking_id SET DEFAULT nextval('public."Booking_booking_id_seq"'::regclass);


--
-- Name: NotificationList notification_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."NotificationList" ALTER COLUMN notification_id SET DEFAULT nextval('public."NotificationList_notification_id_seq"'::regclass);


--
-- Name: ResourceType type_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."ResourceType" ALTER COLUMN type_id SET DEFAULT nextval('public."ResourceType_type_id_seq"'::regclass);


--
-- Name: TimeSlot slot_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."TimeSlot" ALTER COLUMN slot_id SET DEFAULT nextval('public."TimeSlot_slot_id_seq"'::regclass);


--
-- Name: Venue venue_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Venue" ALTER COLUMN venue_id SET DEFAULT nextval('public."Venue_venue_id_seq"'::regclass);


--
-- Name: Waitlist waitlist_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist" ALTER COLUMN waitlist_id SET DEFAULT nextval('public."Waitlist_waitlist_id_seq"'::regclass);


--
-- Data for Name: Booking; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Booking" (booking_id, user_id, venue_id, booking_type, approval_result, status, created_at, slot_range) FROM stdin;
3282	82787412	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.793229	["2026-12-31 13:30:00","2026-12-31 15:00:00")
3283	31010114	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.804183	["2026-12-15 13:00:00","2026-12-15 14:30:00")
3284	96311119	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.80562	["2026-12-19 17:00:00","2026-12-19 18:00:00")
3285	87272420	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.80674	["2026-12-19 12:00:00","2026-12-19 15:00:00")
3286	85820172	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.80835	["2026-12-15 15:30:00","2026-12-15 18:30:00")
3287	87272420	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.80964	["2027-01-02 12:30:00","2027-01-02 14:30:00")
3289	14623334	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.813705	["2026-12-28 10:00:00","2026-12-28 12:00:00")
3290	84854013	107	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.81462	["2027-01-01 08:00:00","2027-01-01 10:00:00")
3291	41761574	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.817358	["2026-12-17 17:00:00","2026-12-17 18:30:00")
3292	15722668	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.818426	["2026-12-18 17:00:00","2026-12-18 18:00:00")
3293	32500073	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.819257	["2026-12-17 13:00:00","2026-12-17 15:00:00")
3294	77964411	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.820082	["2026-12-23 18:30:00","2026-12-23 19:00:00")
3295	59232796	111	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.820885	["2026-12-14 13:00:00","2026-12-14 14:30:00")
3296	39843159	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.82218	["2026-12-08 09:00:00","2026-12-08 09:30:00")
3297	11614519	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.823014	["2026-12-23 10:30:00","2026-12-23 12:30:00")
3298	89758579	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.824014	["2027-01-02 14:30:00","2027-01-02 15:00:00")
3299	22809648	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.824915	["2026-12-13 15:30:00","2026-12-13 16:30:00")
3300	77065428	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.825731	["2026-12-13 14:00:00","2026-12-13 17:00:00")
3301	26551356	103	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.826583	["2026-12-29 13:00:00","2026-12-29 13:30:00")
3302	80874797	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.827576	["2027-01-02 16:00:00","2027-01-02 16:30:00")
3303	29756449	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.828579	["2027-01-04 14:30:00","2027-01-04 17:30:00")
3304	40521194	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.8295	["2026-12-19 16:30:00","2026-12-19 19:30:00")
3305	36143888	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.830515	["2026-12-24 15:30:00","2026-12-24 18:30:00")
3306	61144934	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.831308	["2027-01-01 17:30:00","2027-01-01 19:30:00")
3307	50620065	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.832226	["2026-12-17 09:00:00","2026-12-17 12:00:00")
3308	73834056	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.833207	["2026-12-06 14:30:00","2026-12-06 16:30:00")
3309	24964713	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.834012	["2026-12-28 17:00:00","2026-12-28 19:30:00")
3310	80399009	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.834786	["2026-12-20 14:30:00","2026-12-20 16:00:00")
3311	17091794	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.835879	["2027-01-02 12:00:00","2027-01-02 15:00:00")
3312	89019265	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.836855	["2026-12-13 14:00:00","2026-12-13 17:00:00")
3313	63265728	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.837668	["2026-12-11 14:30:00","2026-12-11 16:00:00")
3314	19465515	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.838729	["2026-12-26 15:30:00","2026-12-26 17:30:00")
3315	60572856	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.839526	["2026-12-19 13:30:00","2026-12-19 14:00:00")
3316	64091975	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.84048	["2026-12-12 16:30:00","2026-12-12 19:30:00")
3317	43668294	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.841594	["2026-12-12 11:00:00","2026-12-12 13:30:00")
3318	17849639	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.842632	["2026-12-08 08:00:00","2026-12-08 09:00:00")
3319	51651442	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.843586	["2026-12-19 09:30:00","2026-12-19 11:30:00")
3320	65302544	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.844457	["2027-01-03 16:30:00","2027-01-03 18:00:00")
3321	11571190	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.845122	["2026-12-26 10:30:00","2026-12-26 13:30:00")
3322	10638136	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.845982	["2026-12-14 12:30:00","2026-12-14 15:30:00")
3323	86004644	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.84678	["2026-12-11 13:00:00","2026-12-11 14:30:00")
3324	88736029	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.847466	["2026-12-21 12:30:00","2026-12-21 13:00:00")
3325	78665124	109	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.848223	["2026-12-07 15:00:00","2026-12-07 16:00:00")
3326	55131404	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.849263	["2026-12-29 08:30:00","2026-12-29 10:30:00")
3327	58566953	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.849905	["2027-01-01 17:00:00","2027-01-01 19:30:00")
3328	14742374	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.850516	["2026-12-21 15:30:00","2026-12-21 16:30:00")
3329	15998562	114	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.851262	["2026-12-16 17:00:00","2026-12-16 19:30:00")
3330	12105930	103	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.852231	["2026-12-30 16:00:00","2026-12-30 16:30:00")
3331	80165558	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.852825	["2026-12-29 11:30:00","2026-12-29 14:30:00")
3332	81683852	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.853465	["2026-12-25 15:00:00","2026-12-25 17:30:00")
3333	11389553	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.854094	["2026-12-28 16:30:00","2026-12-28 19:00:00")
3334	50620065	116	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.854837	["2026-12-09 08:30:00","2026-12-09 10:30:00")
3335	89758579	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.855628	["2026-12-19 10:00:00","2026-12-19 13:00:00")
3336	44411423	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.85628	["2026-12-18 15:30:00","2026-12-18 18:30:00")
3337	34918852	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.85691	["2027-01-04 09:00:00","2027-01-04 10:00:00")
3338	71242319	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.857716	["2026-12-15 12:00:00","2026-12-15 13:30:00")
3339	84515229	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.858537	["2026-12-07 09:00:00","2026-12-07 09:30:00")
3340	66444727	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.859425	["2026-12-06 13:00:00","2026-12-06 14:30:00")
3341	51663667	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.86008	["2026-12-23 16:30:00","2026-12-23 19:30:00")
3342	67976052	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.861414	["2026-12-22 11:00:00","2026-12-22 12:00:00")
3343	42086742	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.862074	["2026-12-26 11:30:00","2026-12-26 13:00:00")
3344	92697333	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.862782	["2027-01-04 16:30:00","2027-01-04 17:30:00")
3345	94879563	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.863424	["2026-12-15 17:00:00","2026-12-15 17:30:00")
3346	56059967	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.864065	["2026-12-16 10:30:00","2026-12-16 11:00:00")
3347	79303488	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.864794	["2026-12-19 16:30:00","2026-12-19 19:00:00")
3349	26361269	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.866109	["2027-01-03 17:30:00","2027-01-03 18:30:00")
3350	92697333	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.866728	["2026-12-08 12:30:00","2026-12-08 13:00:00")
3351	88898080	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.867346	["2026-12-11 14:30:00","2026-12-11 17:30:00")
3352	75903569	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.868385	["2026-12-28 12:30:00","2026-12-28 13:00:00")
3353	48848487	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.869144	["2026-12-14 15:30:00","2026-12-14 17:00:00")
3354	27037658	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.869887	["2026-12-09 17:30:00","2026-12-09 20:00:00")
3355	20158014	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.870659	["2026-12-22 14:30:00","2026-12-22 16:30:00")
3356	56324008	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.871305	["2026-12-25 17:00:00","2026-12-25 18:30:00")
3357	59232796	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.87193	["2026-12-18 18:30:00","2026-12-18 20:00:00")
3358	89871893	107	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.872563	["2026-12-28 15:00:00","2026-12-28 18:00:00")
3360	40521194	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.874474	["2026-12-28 16:30:00","2026-12-28 17:30:00")
3361	58566953	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.875325	["2026-12-13 11:30:00","2026-12-13 13:00:00")
3362	52610941	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.876003	["2026-12-18 12:00:00","2026-12-18 13:30:00")
3363	98289780	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.876622	["2027-01-02 16:00:00","2027-01-02 17:30:00")
3364	40828162	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.877249	["2027-01-04 18:30:00","2027-01-04 19:30:00")
3365	66514019	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.878099	["2026-12-28 15:30:00","2026-12-28 17:00:00")
3366	75630495	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.878852	["2026-12-26 10:00:00","2026-12-26 11:30:00")
3367	32748719	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.879539	["2026-12-25 10:30:00","2026-12-25 11:00:00")
3368	48793508	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.880394	["2026-12-31 14:30:00","2026-12-31 17:00:00")
3369	53884989	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.881152	["2026-12-14 16:30:00","2026-12-14 17:00:00")
3370	50778537	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.881877	["2026-12-10 15:00:00","2026-12-10 16:00:00")
3371	43668294	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.882626	["2026-12-24 18:00:00","2026-12-24 19:00:00")
3372	34576358	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.883374	["2026-12-09 17:00:00","2026-12-09 19:00:00")
3373	33857727	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.884041	["2026-12-15 10:30:00","2026-12-15 12:30:00")
3374	65310591	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.884669	["2026-12-30 17:30:00","2026-12-30 18:30:00")
3375	37405072	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.885889	["2026-12-28 12:00:00","2026-12-28 13:00:00")
3376	69896525	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.886673	["2026-12-18 10:30:00","2026-12-18 11:30:00")
3377	67732310	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.88745	["2026-12-08 16:00:00","2026-12-08 17:30:00")
3378	90400951	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.888375	["2026-12-08 10:00:00","2026-12-08 12:30:00")
3379	57070051	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.889056	["2027-01-03 15:30:00","2027-01-03 18:30:00")
3380	27037658	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.890031	["2026-12-15 12:00:00","2026-12-15 14:30:00")
3381	51948318	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.890836	["2026-12-15 15:00:00","2026-12-15 16:30:00")
3382	34035423	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.891583	["2026-12-31 17:30:00","2026-12-31 18:30:00")
3383	42086742	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.892189	["2027-01-01 18:00:00","2027-01-01 19:00:00")
3384	10116746	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.892784	["2026-12-14 17:00:00","2026-12-14 18:00:00")
3385	42514099	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.893514	["2027-01-03 09:00:00","2027-01-03 12:00:00")
3386	20158014	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.894133	["2027-01-04 18:30:00","2027-01-04 19:00:00")
3387	60652076	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.894719	["2026-12-27 17:00:00","2026-12-27 18:30:00")
3388	33274578	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.895349	["2026-12-13 10:30:00","2026-12-13 13:00:00")
3389	11107442	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.896291	["2026-12-19 13:00:00","2026-12-19 15:00:00")
3390	40977834	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.897025	["2026-12-31 14:30:00","2026-12-31 16:00:00")
3391	16930999	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.897639	["2026-12-07 17:00:00","2026-12-07 19:00:00")
3393	71625488	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.899222	["2026-12-26 18:00:00","2026-12-26 20:00:00")
3394	42086742	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.899844	["2026-12-07 08:00:00","2026-12-07 08:30:00")
3395	79584343	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.900464	["2026-12-12 14:00:00","2026-12-12 14:30:00")
3396	15512806	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.901079	["2026-12-22 08:30:00","2026-12-22 10:30:00")
3397	85978258	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.901695	["2026-12-06 14:30:00","2026-12-06 15:00:00")
3398	74465248	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.902322	["2027-01-02 18:30:00","2027-01-02 19:30:00")
3399	32223683	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.903027	["2026-12-17 08:00:00","2026-12-17 08:30:00")
3400	94879563	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.903621	["2026-12-30 16:30:00","2026-12-30 19:00:00")
3401	71873205	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.904248	["2026-12-07 10:30:00","2026-12-07 11:00:00")
3402	15722668	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.904948	["2027-01-04 10:30:00","2027-01-04 12:00:00")
3403	81683852	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.905754	["2026-12-10 13:30:00","2026-12-10 14:30:00")
3404	87885878	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.906886	["2026-12-16 17:00:00","2026-12-16 20:00:00")
3405	78674811	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.907596	["2026-12-07 09:00:00","2026-12-07 09:30:00")
3406	36427236	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.908365	["2026-12-30 10:00:00","2026-12-30 10:30:00")
3407	10084979	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.909006	["2026-12-10 12:00:00","2026-12-10 12:30:00")
3408	38280694	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.909646	["2026-12-20 11:00:00","2026-12-20 13:00:00")
3409	73709624	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.910292	["2026-12-16 10:00:00","2026-12-16 12:00:00")
3410	60617147	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.910926	["2026-12-18 08:00:00","2026-12-18 10:00:00")
3411	88487203	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.911724	["2026-12-27 16:30:00","2026-12-27 18:00:00")
3412	27523578	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.912347	["2026-12-27 17:30:00","2026-12-27 19:00:00")
3413	51651442	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.913033	["2026-12-23 15:30:00","2026-12-23 16:30:00")
3414	84463702	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.913655	["2026-12-12 15:30:00","2026-12-12 16:30:00")
3415	81786492	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.914543	["2026-12-26 11:00:00","2026-12-26 12:30:00")
3416	13854918	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.915181	["2026-12-31 13:30:00","2026-12-31 16:30:00")
3417	79323243	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.915814	["2026-12-16 10:00:00","2026-12-16 10:30:00")
3418	31498449	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.916461	["2026-12-13 14:30:00","2026-12-13 17:00:00")
3419	75277104	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.917144	["2026-12-27 15:30:00","2026-12-27 18:00:00")
3420	63499151	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.917799	["2026-12-29 11:30:00","2026-12-29 13:30:00")
3421	40200820	103	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.918571	["2026-12-31 17:30:00","2026-12-31 20:00:00")
3422	77803568	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.919409	["2026-12-24 09:00:00","2026-12-24 11:30:00")
3423	87581849	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.920172	["2026-12-08 09:30:00","2026-12-08 11:00:00")
3424	91041504	108	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.920805	["2026-12-22 08:00:00","2026-12-22 08:30:00")
3425	24964713	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.921871	["2026-12-12 09:30:00","2026-12-12 10:00:00")
3426	19956599	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.922632	["2026-12-10 14:00:00","2026-12-10 16:30:00")
3427	41254480	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.923359	["2026-12-23 09:00:00","2026-12-23 10:00:00")
3428	84463702	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.923985	["2026-12-16 14:00:00","2026-12-16 16:00:00")
3429	35826824	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.924632	["2026-12-13 17:30:00","2026-12-13 18:30:00")
3430	90400951	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.925474	["2026-12-10 13:30:00","2026-12-10 14:00:00")
3431	42086742	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.926097	["2027-01-01 11:30:00","2027-01-01 14:30:00")
3432	65736577	108	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.926932	["2026-12-24 10:30:00","2026-12-24 11:30:00")
3433	75903569	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.927668	["2026-12-29 10:00:00","2026-12-29 12:30:00")
3434	69328031	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.928537	["2027-01-01 18:00:00","2027-01-01 18:30:00")
3435	54727753	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.92915	["2026-12-28 16:00:00","2026-12-28 17:00:00")
3436	77964411	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.929937	["2026-12-29 17:00:00","2026-12-29 18:00:00")
3437	26303161	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.930687	["2027-01-03 12:00:00","2027-01-03 14:00:00")
3438	83751381	114	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.931334	["2026-12-30 17:00:00","2026-12-30 19:00:00")
3439	75612737	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.932074	["2026-12-20 09:30:00","2026-12-20 11:00:00")
3440	85986968	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.932717	["2026-12-13 10:00:00","2026-12-13 12:30:00")
3441	61144934	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.933376	["2026-12-23 09:30:00","2026-12-23 10:00:00")
3442	64091975	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.934094	["2026-12-16 09:00:00","2026-12-16 10:00:00")
3443	73066492	102	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.934834	["2027-01-04 10:00:00","2027-01-04 12:30:00")
3444	60572856	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.935776	["2027-01-01 18:00:00","2027-01-01 19:30:00")
3445	55844066	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.936408	["2026-12-19 08:30:00","2026-12-19 09:30:00")
3446	41505983	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.93759	["2026-12-10 10:30:00","2026-12-10 11:30:00")
3447	64703490	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.938523	["2026-12-31 16:30:00","2026-12-31 18:30:00")
3448	76752087	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.939249	["2026-12-12 14:30:00","2026-12-12 16:30:00")
3449	65502441	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.93999	["2026-12-16 11:00:00","2026-12-16 12:30:00")
3450	52637421	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.940759	["2026-12-07 09:30:00","2026-12-07 10:00:00")
3451	60403402	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.94144	["2026-12-08 13:30:00","2026-12-08 14:30:00")
3452	77803568	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.942129	["2026-12-15 10:30:00","2026-12-15 13:00:00")
3453	18409283	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.942787	["2026-12-08 12:00:00","2026-12-08 14:00:00")
3454	81786492	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.943566	["2026-12-26 11:00:00","2026-12-26 13:00:00")
3455	19869313	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.944364	["2026-12-10 14:00:00","2026-12-10 15:30:00")
3456	27237975	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.945539	["2027-01-02 17:00:00","2027-01-02 17:30:00")
3457	98021175	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.946421	["2026-12-30 15:30:00","2026-12-30 16:30:00")
3458	43411631	108	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.947524	["2026-12-28 15:30:00","2026-12-28 16:00:00")
3459	79323243	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.948835	["2026-12-27 18:00:00","2026-12-27 18:30:00")
3460	70892888	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.949571	["2026-12-25 11:30:00","2026-12-25 13:30:00")
3461	73136590	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.950339	["2026-12-12 12:30:00","2026-12-12 14:00:00")
3462	51651442	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.951196	["2026-12-23 14:00:00","2026-12-23 15:30:00")
3463	63349429	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.951853	["2027-01-02 16:00:00","2027-01-02 17:00:00")
3464	68003702	108	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.952521	["2026-12-31 13:30:00","2026-12-31 15:00:00")
3465	77625721	114	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.953413	["2026-12-19 08:30:00","2026-12-19 10:30:00")
3466	66826966	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.954288	["2026-12-30 08:00:00","2026-12-30 09:30:00")
3467	75903569	105	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.954957	["2026-12-27 15:00:00","2026-12-27 16:30:00")
3468	65502441	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.955704	["2026-12-08 09:30:00","2026-12-08 12:30:00")
3469	63265728	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.956794	["2026-12-14 11:30:00","2026-12-14 12:30:00")
3470	63265728	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.957683	["2026-12-13 10:00:00","2026-12-13 12:00:00")
3471	19201687	108	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.958494	["2026-12-21 13:00:00","2026-12-21 14:30:00")
3472	31010114	107	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.959304	["2026-12-26 17:30:00","2026-12-26 19:30:00")
3473	84463702	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.960147	["2026-12-07 14:30:00","2026-12-07 15:00:00")
3474	65892679	120	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.960908	["2026-12-12 13:30:00","2026-12-12 15:30:00")
3475	50778537	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.961669	["2026-12-30 15:30:00","2026-12-30 17:00:00")
3476	56324008	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.96228	["2026-12-27 15:30:00","2026-12-27 16:30:00")
3477	83511583	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.962947	["2026-12-25 13:30:00","2026-12-25 14:00:00")
3478	62127185	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.963542	["2026-12-25 08:00:00","2026-12-25 08:30:00")
3479	84758667	110	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.964181	["2026-12-12 08:00:00","2026-12-12 10:00:00")
3480	82268529	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.965108	["2026-12-23 09:00:00","2026-12-23 11:30:00")
3481	96120220	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.965753	["2026-12-18 08:30:00","2026-12-18 09:30:00")
3482	89871893	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.966477	["2027-01-04 13:30:00","2027-01-04 16:30:00")
3483	37874868	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.967105	["2026-12-16 08:00:00","2026-12-16 09:00:00")
3484	80413075	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.967822	["2026-12-17 10:30:00","2026-12-17 12:00:00")
3485	55188553	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.968587	["2026-12-10 12:30:00","2026-12-10 15:00:00")
3486	26974976	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.969633	["2027-01-04 15:00:00","2027-01-04 15:30:00")
3487	86192975	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.970553	["2027-01-02 11:00:00","2027-01-02 11:30:00")
3488	42086742	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.971206	["2027-01-04 11:30:00","2027-01-04 13:30:00")
3489	90254562	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.971852	["2027-01-02 14:00:00","2027-01-02 14:30:00")
3490	88017621	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.97248	["2026-12-09 12:30:00","2026-12-09 13:00:00")
3491	21529465	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.973106	["2026-12-15 09:00:00","2026-12-15 12:00:00")
3492	94994944	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.973896	["2026-12-15 15:00:00","2026-12-15 15:30:00")
3493	89152120	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.974547	["2026-12-09 15:30:00","2026-12-09 18:00:00")
3494	30253836	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.97531	["2026-12-27 18:30:00","2026-12-27 20:00:00")
3495	42292900	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.976059	["2026-12-26 09:30:00","2026-12-26 11:00:00")
3496	20351677	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.976832	["2026-12-16 17:30:00","2026-12-16 20:00:00")
3497	43401192	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.977489	["2026-12-19 08:30:00","2026-12-19 10:30:00")
3498	66514019	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.978274	["2027-01-02 11:00:00","2027-01-02 12:30:00")
3499	75278811	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.979061	["2026-12-27 10:30:00","2026-12-27 11:30:00")
3500	75278811	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.979855	["2026-12-24 09:30:00","2026-12-24 12:30:00")
3501	86969305	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.98054	["2026-12-22 15:30:00","2026-12-22 16:00:00")
3502	20431173	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.981158	["2026-12-25 14:30:00","2026-12-25 15:30:00")
3503	20996039	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.981773	["2026-12-10 17:00:00","2026-12-10 20:00:00")
3504	75278811	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.982429	["2026-12-17 13:30:00","2026-12-17 14:00:00")
3505	69075156	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.983161	["2027-01-04 18:00:00","2027-01-04 19:30:00")
3506	65738359	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.98376	["2026-12-14 11:00:00","2026-12-14 13:00:00")
3507	11107442	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.984376	["2027-01-01 11:30:00","2027-01-01 14:30:00")
3508	17091794	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.985202	["2026-12-21 14:00:00","2026-12-21 16:30:00")
3509	88078759	102	GROUP	APPROVED	Confirmed	2026-12-04 16:12:46.986186	["2027-01-03 10:00:00","2027-01-03 13:00:00")
3510	11614519	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.987089	["2026-12-31 14:00:00","2026-12-31 14:30:00")
3511	32223683	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.987717	["2026-12-12 09:00:00","2026-12-12 11:00:00")
3512	28123895	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.988443	["2026-12-28 13:30:00","2026-12-28 15:00:00")
3513	50985535	119	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.989105	["2026-12-25 08:00:00","2026-12-25 09:30:00")
3514	89871893	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:46.989857	["2026-12-20 12:30:00","2026-12-20 15:30:00")
3515	11389553	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.990642	["2026-12-18 15:30:00","2026-12-18 17:00:00")
3516	80907597	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.991426	["2026-12-18 16:00:00","2026-12-18 16:30:00")
3517	38787244	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.992305	["2026-12-26 10:30:00","2026-12-26 12:00:00")
3518	98289780	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.993075	["2027-01-02 16:00:00","2027-01-02 16:30:00")
3519	92295886	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.993733	["2026-12-11 09:00:00","2026-12-11 09:30:00")
3520	34959916	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:46.994381	["2026-12-24 17:30:00","2026-12-24 19:30:00")
3521	18279953	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.99516	["2026-12-25 12:00:00","2026-12-25 14:30:00")
3522	76272401	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.996267	["2026-12-19 15:30:00","2026-12-19 16:30:00")
3523	11271762	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.997035	["2026-12-22 17:30:00","2026-12-22 19:00:00")
3524	75277104	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.997666	["2026-12-30 15:30:00","2026-12-30 18:00:00")
3526	27131370	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:46.999016	["2026-12-15 10:00:00","2026-12-15 12:00:00")
3527	42514099	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:46.999664	["2026-12-06 09:30:00","2026-12-06 11:30:00")
3528	30855535	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.000514	["2026-12-09 18:00:00","2026-12-09 20:00:00")
3529	53217312	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.00127	["2027-01-02 10:00:00","2027-01-02 13:00:00")
3530	38269078	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.001923	["2026-12-29 09:30:00","2026-12-29 11:00:00")
3531	12381627	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.002537	["2026-12-28 12:00:00","2026-12-28 15:00:00")
3532	47938338	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.00319	["2026-12-31 17:30:00","2026-12-31 20:00:00")
3533	47938338	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.003826	["2026-12-19 12:30:00","2026-12-19 13:00:00")
3534	34723118	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.00443	["2027-01-03 18:00:00","2027-01-03 18:30:00")
3535	61556267	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.005038	["2026-12-26 13:00:00","2026-12-26 14:30:00")
3536	74792781	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.005659	["2026-12-13 11:30:00","2026-12-13 12:00:00")
3537	83751381	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.006271	["2026-12-20 15:00:00","2026-12-20 16:30:00")
3538	83751381	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.007021	["2026-12-20 18:00:00","2026-12-20 20:00:00")
3539	19465515	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.007668	["2026-12-13 14:30:00","2026-12-13 15:00:00")
3540	69078234	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.008368	["2026-12-11 13:00:00","2026-12-11 16:00:00")
3541	86004644	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.009148	["2026-12-26 08:00:00","2026-12-26 09:30:00")
3542	23020192	113	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.00978	["2027-01-04 13:30:00","2027-01-04 15:30:00")
3543	86192975	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.010673	["2026-12-19 08:00:00","2026-12-19 09:00:00")
3544	59780929	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.011307	["2027-01-01 16:00:00","2027-01-01 18:30:00")
3545	43509532	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.011951	["2026-12-15 14:00:00","2026-12-15 15:00:00")
3546	74465248	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.012678	["2026-12-07 08:00:00","2026-12-07 10:00:00")
3547	69169090	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.013329	["2026-12-28 16:00:00","2026-12-28 17:30:00")
3548	45761123	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.013962	["2026-12-31 08:00:00","2026-12-31 09:30:00")
3550	64232247	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.015246	["2026-12-19 16:00:00","2026-12-19 17:30:00")
3551	55831071	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.015996	["2026-12-24 16:30:00","2026-12-24 17:00:00")
3552	35826824	117	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.016745	["2027-01-04 13:00:00","2027-01-04 16:00:00")
3553	90949081	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.017742	["2026-12-26 15:30:00","2026-12-26 18:00:00")
3554	19328514	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.018941	["2026-12-25 16:00:00","2026-12-25 18:30:00")
3555	26974976	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.019687	["2026-12-16 15:30:00","2026-12-16 17:30:00")
3556	76315234	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.020444	["2026-12-10 08:00:00","2026-12-10 10:30:00")
3557	94994944	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.021192	["2026-12-30 18:00:00","2026-12-30 20:00:00")
3558	74465248	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.021924	["2026-12-09 18:00:00","2026-12-09 19:00:00")
3559	88017621	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.022639	["2026-12-17 16:30:00","2026-12-17 17:30:00")
3560	27237975	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.023368	["2026-12-18 16:30:00","2026-12-18 19:30:00")
3561	51651442	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.024019	["2026-12-19 10:00:00","2026-12-19 12:30:00")
3562	66514019	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.024771	["2026-12-21 12:30:00","2026-12-21 14:00:00")
3563	62384815	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.025501	["2026-12-31 13:00:00","2026-12-31 13:30:00")
3564	84758667	110	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.026195	["2026-12-26 10:00:00","2026-12-26 12:00:00")
3565	34959916	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.027103	["2027-01-04 13:30:00","2027-01-04 14:30:00")
3566	66826966	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.02774	["2026-12-20 09:30:00","2026-12-20 12:30:00")
3567	23767024	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.028554	["2026-12-31 10:30:00","2026-12-31 12:30:00")
3568	80621657	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.02917	["2026-12-28 11:30:00","2026-12-28 14:00:00")
3569	12105930	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.029844	["2026-12-15 14:30:00","2026-12-15 17:00:00")
3570	84423925	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.030593	["2026-12-16 11:30:00","2026-12-16 12:30:00")
3572	31010114	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.031954	["2026-12-20 14:00:00","2026-12-20 15:00:00")
3573	17918547	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.032815	["2026-12-31 08:00:00","2026-12-31 08:30:00")
3574	26974976	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.033419	["2026-12-20 15:30:00","2026-12-20 18:30:00")
3575	73730745	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.034256	["2027-01-03 11:30:00","2027-01-03 14:00:00")
3576	89871893	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.035081	["2026-12-09 16:30:00","2026-12-09 18:00:00")
3578	14544282	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.036464	["2027-01-02 12:00:00","2027-01-02 14:30:00")
3579	90254562	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.037145	["2026-12-07 10:00:00","2026-12-07 11:00:00")
3580	97442313	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.037957	["2026-12-30 14:30:00","2026-12-30 15:00:00")
3581	49022616	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.038715	["2026-12-16 14:00:00","2026-12-16 15:00:00")
3582	51651442	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.039351	["2026-12-14 17:00:00","2026-12-14 19:30:00")
3583	71202260	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.039987	["2026-12-23 16:30:00","2026-12-23 19:30:00")
3584	70552033	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.040735	["2026-12-14 09:30:00","2026-12-14 11:30:00")
3585	76760384	106	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.041349	["2026-12-19 10:00:00","2026-12-19 13:00:00")
3586	18307820	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.042166	["2026-12-16 17:00:00","2026-12-16 19:30:00")
3587	22809648	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.04279	["2026-12-25 10:00:00","2026-12-25 10:30:00")
3588	54037379	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.043483	["2026-12-09 10:00:00","2026-12-09 11:00:00")
3589	55858854	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.04421	["2026-12-15 14:30:00","2026-12-15 16:30:00")
3590	72077880	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.044945	["2026-12-25 13:00:00","2026-12-25 14:30:00")
3591	83511583	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.045657	["2026-12-22 10:00:00","2026-12-22 11:30:00")
3592	42271565	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.046323	["2026-12-10 11:00:00","2026-12-10 13:00:00")
3593	47294479	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.047068	["2026-12-12 16:00:00","2026-12-12 17:00:00")
3594	10638136	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.047812	["2026-12-24 12:30:00","2026-12-24 13:30:00")
3595	65310591	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.048865	["2026-12-23 17:00:00","2026-12-23 19:00:00")
3596	19683342	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.049601	["2026-12-09 10:30:00","2026-12-09 11:00:00")
3597	28758813	107	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.050282	["2026-12-08 10:00:00","2026-12-08 11:00:00")
3598	90215544	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.051136	["2026-12-12 08:00:00","2026-12-12 10:30:00")
3599	28123895	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.051778	["2026-12-27 13:30:00","2026-12-27 16:00:00")
3600	10346769	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.052424	["2026-12-27 18:00:00","2026-12-27 20:00:00")
3601	72873392	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.053043	["2026-12-13 18:00:00","2026-12-13 20:00:00")
3602	51663667	106	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.053682	["2026-12-24 17:30:00","2026-12-24 20:00:00")
3603	15998562	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.054427	["2026-12-11 16:30:00","2026-12-11 18:30:00")
3604	26551356	105	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.055158	["2026-12-17 11:30:00","2026-12-17 13:30:00")
3605	78674811	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.055773	["2026-12-29 11:00:00","2026-12-29 13:00:00")
3606	41761574	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.056538	["2026-12-31 13:30:00","2026-12-31 15:00:00")
3607	26551356	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.057388	["2026-12-30 10:30:00","2026-12-30 12:30:00")
3608	87885878	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.058174	["2026-12-13 15:30:00","2026-12-13 17:30:00")
3609	19328514	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.058943	["2026-12-21 14:30:00","2026-12-21 16:00:00")
3610	14362353	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.059685	["2026-12-10 09:30:00","2026-12-10 11:30:00")
3611	14398185	108	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.060331	["2026-12-20 15:30:00","2026-12-20 16:30:00")
3612	99797771	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.06105	["2026-12-19 11:00:00","2026-12-19 14:00:00")
3613	83726315	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.061941	["2027-01-04 14:00:00","2027-01-04 16:30:00")
3614	31841352	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.062624	["2026-12-21 17:00:00","2026-12-21 17:30:00")
3615	13578681	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.063243	["2027-01-04 08:30:00","2027-01-04 09:00:00")
3616	52755722	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.063831	["2026-12-16 17:30:00","2026-12-16 18:30:00")
3617	65892679	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.064808	["2026-12-31 08:30:00","2026-12-31 09:00:00")
3618	58592862	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.065463	["2026-12-26 10:00:00","2026-12-26 12:30:00")
3619	82787412	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.066098	["2026-12-11 17:30:00","2026-12-11 18:00:00")
3621	51198718	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.067249	["2026-12-12 15:30:00","2026-12-12 18:30:00")
3622	69169090	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.068211	["2026-12-12 12:30:00","2026-12-12 13:00:00")
3623	63349429	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.06902	["2026-12-19 09:30:00","2026-12-19 11:00:00")
3624	88898080	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.069685	["2027-01-04 13:30:00","2027-01-04 16:30:00")
3625	64528020	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.070378	["2026-12-27 12:30:00","2026-12-27 15:00:00")
3626	79303488	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.071306	["2026-12-23 18:00:00","2026-12-23 18:30:00")
3627	16032647	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.072064	["2026-12-20 15:30:00","2026-12-20 18:00:00")
3628	42134144	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.072778	["2027-01-01 13:00:00","2027-01-01 15:30:00")
3629	65167077	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.073438	["2026-12-31 08:00:00","2026-12-31 10:30:00")
3630	67974219	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.074223	["2026-12-19 17:00:00","2026-12-19 19:30:00")
3631	44940154	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.07501	["2026-12-13 08:30:00","2026-12-13 09:30:00")
3632	20351677	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.07563	["2026-12-10 11:30:00","2026-12-10 12:00:00")
3633	64947503	109	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.076241	["2027-01-04 17:30:00","2027-01-04 20:00:00")
3634	87754197	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.077089	["2026-12-18 16:30:00","2026-12-18 19:00:00")
3635	75077804	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.077828	["2026-12-20 12:30:00","2026-12-20 15:30:00")
3636	33300309	117	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.078774	["2027-01-01 10:30:00","2027-01-01 12:00:00")
3637	58718853	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.079575	["2026-12-21 13:30:00","2026-12-21 16:00:00")
3638	91970963	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.080351	["2026-12-19 12:00:00","2026-12-19 14:00:00")
3639	17849639	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.081013	["2026-12-30 08:00:00","2026-12-30 10:00:00")
3640	60403402	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.081642	["2026-12-11 09:30:00","2026-12-11 10:30:00")
3641	13854918	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.082383	["2026-12-16 10:00:00","2026-12-16 12:00:00")
3642	43509532	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.083013	["2027-01-01 14:30:00","2027-01-01 16:30:00")
3643	76760384	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.083748	["2026-12-12 13:30:00","2026-12-12 16:30:00")
3644	70892888	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.084406	["2027-01-03 17:00:00","2027-01-03 19:00:00")
3645	42601425	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.085021	["2026-12-17 09:00:00","2026-12-17 09:30:00")
3646	79303488	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.085634	["2026-12-07 10:30:00","2026-12-07 13:00:00")
3647	30855535	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.086398	["2026-12-13 11:30:00","2026-12-13 13:30:00")
3648	84463702	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.087026	["2026-12-13 18:00:00","2026-12-13 20:00:00")
3649	62065018	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.087663	["2026-12-10 08:00:00","2026-12-10 10:30:00")
3651	63265728	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.089191	["2026-12-31 10:00:00","2026-12-31 11:00:00")
3652	30344935	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.08996	["2026-12-13 12:00:00","2026-12-13 15:00:00")
3653	80165558	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.090792	["2026-12-17 15:30:00","2026-12-17 18:30:00")
3654	73136590	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.091882	["2026-12-11 09:30:00","2026-12-11 11:00:00")
3655	94601483	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.092676	["2026-12-09 15:30:00","2026-12-09 17:00:00")
3656	25838197	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.093748	["2026-12-22 15:30:00","2026-12-22 17:30:00")
3657	17760270	103	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.094418	["2026-12-22 11:30:00","2026-12-22 13:30:00")
3658	51651442	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.095079	["2026-12-23 09:00:00","2026-12-23 11:00:00")
3659	69538053	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.095964	["2027-01-01 16:00:00","2027-01-01 19:00:00")
3660	18674557	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.096715	["2026-12-23 09:30:00","2026-12-23 12:00:00")
3661	84854013	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.097391	["2026-12-07 16:30:00","2026-12-07 18:30:00")
3662	90215544	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.09832	["2026-12-18 11:30:00","2026-12-18 12:00:00")
3663	65295165	105	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.098952	["2026-12-11 12:00:00","2026-12-11 14:30:00")
3664	94879563	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.099585	["2026-12-26 15:30:00","2026-12-26 18:00:00")
3665	22809648	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.100225	["2026-12-09 15:00:00","2026-12-09 15:30:00")
3666	34711766	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.100863	["2026-12-23 08:30:00","2026-12-23 10:00:00")
3667	84515229	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.101492	["2026-12-31 14:00:00","2026-12-31 15:00:00")
3668	84463702	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.10226	["2026-12-28 14:00:00","2026-12-28 15:00:00")
3669	78665124	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.102878	["2026-12-16 11:30:00","2026-12-16 12:30:00")
3671	85986968	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.104108	["2026-12-18 17:30:00","2026-12-18 18:00:00")
3672	58566953	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.104854	["2026-12-27 18:30:00","2026-12-27 20:00:00")
3673	14742374	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.105482	["2026-12-14 10:00:00","2026-12-14 13:00:00")
3674	64703490	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.106131	["2026-12-30 17:30:00","2026-12-30 20:00:00")
3675	40404000	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.106885	["2026-12-23 13:30:00","2026-12-23 14:30:00")
3676	26303161	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.107619	["2027-01-02 15:30:00","2027-01-02 17:00:00")
3677	77065428	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.108431	["2026-12-30 18:00:00","2026-12-30 20:00:00")
3678	23767024	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.109055	["2026-12-30 08:00:00","2026-12-30 10:30:00")
3679	70133365	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.109787	["2026-12-18 13:00:00","2026-12-18 13:30:00")
3680	83511583	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.110409	["2027-01-04 13:00:00","2027-01-04 14:30:00")
3681	10761111	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.111027	["2026-12-08 11:30:00","2026-12-08 12:00:00")
3682	42271565	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.11166	["2027-01-03 15:30:00","2027-01-03 18:30:00")
3683	92596622	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.112682	["2026-12-28 10:30:00","2026-12-28 11:00:00")
3684	71873205	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.113519	["2026-12-15 18:30:00","2026-12-15 19:00:00")
3685	90644950	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.114177	["2026-12-23 08:30:00","2026-12-23 11:00:00")
3686	14544282	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.114812	["2026-12-10 12:30:00","2026-12-10 13:30:00")
3687	35000954	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.115537	["2026-12-14 11:00:00","2026-12-14 11:30:00")
3688	73275582	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.116266	["2026-12-15 10:00:00","2026-12-15 13:00:00")
3689	80874797	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.116956	["2026-12-08 11:00:00","2026-12-08 13:00:00")
3690	22050943	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.117698	["2026-12-15 08:00:00","2026-12-15 10:30:00")
3691	29756449	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.118744	["2026-12-21 09:30:00","2026-12-21 11:30:00")
3692	23767024	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.119383	["2026-12-07 11:30:00","2026-12-07 14:00:00")
3693	23020192	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.120178	["2026-12-28 18:00:00","2026-12-28 20:00:00")
3694	40404000	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.120802	["2026-12-30 18:30:00","2026-12-30 19:30:00")
3695	18674557	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.121523	["2026-12-21 10:00:00","2026-12-21 12:00:00")
3696	80976676	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.12227	["2026-12-12 18:00:00","2026-12-12 20:00:00")
3697	84485697	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.122903	["2026-12-21 17:00:00","2026-12-21 17:30:00")
3698	63922824	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.123611	["2026-12-09 12:30:00","2026-12-09 14:30:00")
3699	98350998	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.124266	["2026-12-22 11:30:00","2026-12-22 14:30:00")
3701	66514019	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.125601	["2027-01-02 18:30:00","2027-01-02 20:00:00")
3702	72077880	113	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.126474	["2026-12-31 17:30:00","2026-12-31 18:00:00")
3703	26303161	114	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.127401	["2026-12-13 10:00:00","2026-12-13 11:00:00")
3704	21529465	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.128362	["2026-12-14 09:30:00","2026-12-14 11:30:00")
3706	72579537	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.129799	["2026-12-07 18:30:00","2026-12-07 20:00:00")
3707	32741554	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.130429	["2026-12-11 13:30:00","2026-12-11 16:00:00")
3708	77625721	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.13108	["2027-01-01 13:30:00","2027-01-01 15:00:00")
3709	63499151	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.131706	["2027-01-04 12:30:00","2027-01-04 15:00:00")
3710	43411631	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.132335	["2027-01-04 13:00:00","2027-01-04 14:30:00")
3711	50778537	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.132935	["2026-12-12 10:00:00","2026-12-12 10:30:00")
3713	96011840	112	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.134155	["2026-12-21 13:00:00","2026-12-21 15:00:00")
3714	21529465	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.134957	["2026-12-21 08:00:00","2026-12-21 11:00:00")
3715	37874868	110	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.135615	["2026-12-12 10:30:00","2026-12-12 11:30:00")
3716	70552033	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.136458	["2026-12-26 08:00:00","2026-12-26 08:30:00")
3717	59392885	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.137051	["2026-12-28 17:30:00","2026-12-28 19:30:00")
3718	85820172	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.137729	["2026-12-14 13:00:00","2026-12-14 16:00:00")
3719	58592862	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.138683	["2027-01-04 13:00:00","2027-01-04 14:00:00")
3720	42429722	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.139315	["2026-12-15 09:30:00","2026-12-15 11:30:00")
3721	75974185	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.139964	["2026-12-22 14:30:00","2026-12-22 15:00:00")
3722	30381216	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.140571	["2026-12-15 15:00:00","2026-12-15 18:00:00")
3723	26640143	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.141324	["2026-12-25 17:00:00","2026-12-25 17:30:00")
3724	21529465	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.141917	["2026-12-13 13:30:00","2026-12-13 16:30:00")
3725	88388173	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.142549	["2026-12-07 09:30:00","2026-12-07 11:30:00")
3726	26303161	117	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.143194	["2026-12-08 15:00:00","2026-12-08 17:00:00")
3727	42086742	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.143955	["2026-12-29 08:00:00","2026-12-29 09:00:00")
3728	64091975	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.14458	["2026-12-19 10:00:00","2026-12-19 12:00:00")
3729	84758667	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.145845	["2026-12-17 14:00:00","2026-12-17 16:00:00")
3730	65310591	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.146543	["2026-12-19 09:30:00","2026-12-19 11:30:00")
3731	60403402	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.147179	["2026-12-10 16:00:00","2026-12-10 18:30:00")
3732	94985490	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.148043	["2026-12-28 13:30:00","2026-12-28 16:00:00")
3733	70133365	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.148785	["2026-12-23 16:00:00","2026-12-23 16:30:00")
3734	10080753	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.149423	["2026-12-17 09:30:00","2026-12-17 11:00:00")
3735	53217312	105	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.150055	["2026-12-17 12:30:00","2026-12-17 13:30:00")
3736	79300704	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.150655	["2026-12-30 08:30:00","2026-12-30 09:30:00")
3737	84854013	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.151363	["2026-12-27 15:30:00","2026-12-27 17:00:00")
3738	85846469	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.15209	["2026-12-27 15:00:00","2026-12-27 17:30:00")
3739	72579537	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.152712	["2026-12-20 13:30:00","2026-12-20 15:00:00")
3740	50620065	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.153324	["2026-12-16 15:30:00","2026-12-16 18:00:00")
3741	97684150	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.153946	["2026-12-12 13:00:00","2026-12-12 14:00:00")
3742	77625721	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.15456	["2026-12-13 11:30:00","2026-12-13 13:00:00")
3743	90989715	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.15517	["2026-12-31 08:00:00","2026-12-31 10:30:00")
3744	34117560	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.155896	["2026-12-23 14:30:00","2026-12-23 16:00:00")
3745	40656218	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.156561	["2026-12-17 12:00:00","2026-12-17 13:30:00")
3746	84485697	116	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.157167	["2026-12-17 15:30:00","2026-12-17 17:00:00")
3747	96311119	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.158151	["2026-12-08 16:00:00","2026-12-08 17:00:00")
3748	34035423	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.15879	["2026-12-23 12:30:00","2026-12-23 13:30:00")
3749	59792244	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.159409	["2026-12-24 15:00:00","2026-12-24 17:30:00")
3750	32223683	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.160143	["2026-12-20 17:30:00","2026-12-20 20:00:00")
3751	39794566	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.161075	["2026-12-16 15:30:00","2026-12-16 17:00:00")
3752	31174280	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.161763	["2026-12-12 18:00:00","2026-12-12 19:30:00")
3753	80874797	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.162558	["2026-12-17 10:00:00","2026-12-17 11:30:00")
3754	59780929	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.163292	["2026-12-14 12:30:00","2026-12-14 13:00:00")
3755	69896525	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.164014	["2026-12-24 08:00:00","2026-12-24 09:00:00")
3756	77625721	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.16474	["2026-12-08 14:00:00","2026-12-08 16:30:00")
3757	67555430	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.165388	["2026-12-20 11:00:00","2026-12-20 12:00:00")
3758	73834056	117	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.166011	["2026-12-31 17:30:00","2026-12-31 18:30:00")
3760	20155943	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.16737	["2026-12-27 16:00:00","2026-12-27 18:30:00")
3761	65295165	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.168182	["2026-12-24 10:30:00","2026-12-24 11:30:00")
3762	61556267	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.16893	["2027-01-03 08:00:00","2027-01-03 10:00:00")
3763	87278501	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.169556	["2026-12-10 11:30:00","2026-12-10 13:00:00")
3764	62127185	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.170306	["2026-12-28 08:30:00","2026-12-28 09:30:00")
3765	40200820	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.170925	["2026-12-27 13:30:00","2026-12-27 15:30:00")
3766	90058520	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.171543	["2027-01-02 09:00:00","2027-01-02 11:30:00")
3767	58566953	120	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.172285	["2026-12-17 10:30:00","2026-12-17 12:00:00")
3768	13854918	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.173085	["2026-12-15 09:00:00","2026-12-15 09:30:00")
3769	89163262	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.173689	["2026-12-14 16:30:00","2026-12-14 18:00:00")
3770	43668294	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.174413	["2026-12-27 09:00:00","2026-12-27 12:00:00")
3771	10408206	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.175042	["2026-12-26 09:00:00","2026-12-26 10:00:00")
3772	71190967	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.175759	["2026-12-11 16:00:00","2026-12-11 19:00:00")
3773	18279953	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.176392	["2026-12-09 14:00:00","2026-12-09 14:30:00")
3775	43411631	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.178068	["2026-12-20 15:00:00","2026-12-20 17:00:00")
3776	91348076	115	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.178733	["2027-01-03 10:00:00","2027-01-03 10:30:00")
3777	73136590	110	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.179475	["2027-01-03 15:30:00","2027-01-03 17:30:00")
3778	91348076	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.180308	["2026-12-24 17:30:00","2026-12-24 18:00:00")
3779	17760270	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.180921	["2027-01-01 08:30:00","2027-01-01 11:00:00")
3780	72379042	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.181656	["2026-12-15 12:00:00","2026-12-15 14:00:00")
3781	86192975	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.182281	["2026-12-30 13:00:00","2026-12-30 14:00:00")
3782	25838197	111	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.182894	["2026-12-18 08:30:00","2026-12-18 09:30:00")
3783	56147817	102	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.18366	["2026-12-13 13:00:00","2026-12-13 16:00:00")
3784	60572856	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.18448	["2027-01-04 18:00:00","2027-01-04 20:00:00")
3785	20255692	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.185109	["2026-12-24 10:30:00","2026-12-24 12:30:00")
3786	88017621	118	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.185737	["2026-12-27 10:30:00","2026-12-27 13:30:00")
3787	13185873	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.18664	["2026-12-11 15:30:00","2026-12-11 17:30:00")
3788	20158014	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.1874	["2026-12-07 17:00:00","2026-12-07 18:30:00")
3789	30855535	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.188177	["2026-12-24 08:00:00","2026-12-24 08:30:00")
3790	23126695	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.188968	["2027-01-03 09:00:00","2027-01-03 11:30:00")
3791	34959916	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.189609	["2026-12-28 14:30:00","2026-12-28 15:00:00")
3792	72579537	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.190316	["2026-12-31 16:00:00","2026-12-31 17:30:00")
3793	30287208	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.190954	["2026-12-31 16:00:00","2026-12-31 16:30:00")
3794	84454037	118	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.191563	["2026-12-13 13:00:00","2026-12-13 15:30:00")
3795	27888176	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.192575	["2026-12-22 08:30:00","2026-12-22 09:00:00")
3796	89758579	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.193377	["2027-01-01 09:30:00","2027-01-01 12:00:00")
3797	85222374	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.194042	["2026-12-17 12:00:00","2026-12-17 13:00:00")
3798	47488474	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.194803	["2026-12-17 10:30:00","2026-12-17 13:30:00")
3799	14544282	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.195607	["2026-12-10 10:30:00","2026-12-10 11:30:00")
3800	80413075	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.196305	["2026-12-26 17:30:00","2026-12-26 19:00:00")
3801	56874875	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.197074	["2027-01-01 13:30:00","2027-01-01 15:00:00")
3802	35645199	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.197721	["2027-01-02 17:00:00","2027-01-02 20:00:00")
3803	18409283	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.198458	["2026-12-09 16:00:00","2026-12-09 18:30:00")
3804	53239553	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.199233	["2026-12-31 10:00:00","2026-12-31 13:00:00")
3805	93099077	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.199895	["2026-12-17 11:00:00","2026-12-17 13:00:00")
3806	60445892	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.200561	["2026-12-06 08:30:00","2026-12-06 09:30:00")
3807	66826966	118	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.201335	["2026-12-19 13:00:00","2026-12-19 13:30:00")
3808	69061528	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.202177	["2026-12-10 17:00:00","2026-12-10 18:00:00")
3809	68441180	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.202841	["2026-12-21 14:00:00","2026-12-21 17:00:00")
3810	20351677	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.203502	["2026-12-28 14:00:00","2026-12-28 17:00:00")
3811	33274578	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.204181	["2027-01-01 15:00:00","2027-01-01 16:00:00")
3812	67700033	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.204818	["2026-12-12 08:30:00","2026-12-12 09:30:00")
3813	83913716	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.205576	["2026-12-16 15:00:00","2026-12-16 16:00:00")
3814	30855535	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.2063	["2026-12-09 08:30:00","2026-12-09 10:30:00")
3815	44411423	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.206961	["2026-12-29 15:00:00","2026-12-29 16:30:00")
3816	22637968	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.207736	["2026-12-13 09:00:00","2026-12-13 09:30:00")
3817	17760270	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.208467	["2026-12-22 12:30:00","2026-12-22 13:30:00")
3818	60403402	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.209214	["2026-12-27 11:30:00","2026-12-27 13:30:00")
3819	41761574	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.209966	["2026-12-23 14:00:00","2026-12-23 17:00:00")
3820	19940551	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.210724	["2026-12-13 13:00:00","2026-12-13 16:00:00")
3821	97442313	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.211384	["2026-12-10 11:30:00","2026-12-10 13:00:00")
3822	42824844	107	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.212098	["2026-12-28 08:00:00","2026-12-28 09:30:00")
3823	84554069	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.213063	["2026-12-20 17:30:00","2026-12-20 20:00:00")
3825	10480323	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.214853	["2027-01-02 17:30:00","2027-01-02 19:00:00")
3826	44940154	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.215521	["2027-01-01 08:30:00","2027-01-01 10:30:00")
3827	88487203	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.216165	["2026-12-31 12:00:00","2026-12-31 13:30:00")
3828	96913267	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.216786	["2026-12-28 09:30:00","2026-12-28 11:00:00")
3829	72379042	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.217425	["2026-12-09 11:00:00","2026-12-09 13:00:00")
3831	84515229	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.218777	["2026-12-21 08:00:00","2026-12-21 08:30:00")
3832	40130368	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.219415	["2027-01-03 17:30:00","2027-01-03 18:30:00")
3833	51948318	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.220022	["2026-12-25 08:30:00","2026-12-25 10:00:00")
3834	61556267	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.220662	["2027-01-03 16:00:00","2027-01-03 17:00:00")
3835	10408206	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.221288	["2026-12-21 16:00:00","2026-12-21 16:30:00")
3836	88898080	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.221904	["2026-12-13 16:30:00","2026-12-13 18:00:00")
3837	47310609	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.222532	["2026-12-13 16:30:00","2026-12-13 19:00:00")
3839	81959270	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.223911	["2026-12-26 14:30:00","2026-12-26 17:30:00")
3840	79944987	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.224984	["2026-12-22 13:00:00","2026-12-22 13:30:00")
3841	50620065	105	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.225748	["2026-12-17 13:30:00","2026-12-17 16:30:00")
3842	64611390	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.226543	["2026-12-22 16:30:00","2026-12-22 19:30:00")
3843	87754197	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.22736	["2026-12-07 16:00:00","2026-12-07 17:00:00")
3844	48848487	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.228356	["2026-12-14 11:00:00","2026-12-14 13:00:00")
3845	59792244	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.229081	["2027-01-01 15:30:00","2027-01-01 18:30:00")
3847	70009060	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.230471	["2026-12-29 13:00:00","2026-12-29 15:30:00")
3848	33857727	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.231314	["2026-12-21 11:00:00","2026-12-21 13:00:00")
3849	73834056	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.232009	["2026-12-27 09:00:00","2026-12-27 10:30:00")
3850	73730745	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.232808	["2026-12-26 18:00:00","2026-12-26 19:30:00")
3851	14544282	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.233594	["2026-12-28 15:00:00","2026-12-28 16:30:00")
3852	80282450	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.234274	["2026-12-10 11:30:00","2026-12-10 14:30:00")
3853	73275582	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.235327	["2026-12-07 10:30:00","2026-12-07 13:30:00")
3854	76315234	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.236105	["2026-12-30 12:30:00","2026-12-30 13:30:00")
3855	30287208	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.236879	["2026-12-27 14:00:00","2026-12-27 17:00:00")
3856	60403402	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.237644	["2026-12-19 09:30:00","2026-12-19 12:30:00")
3857	84758667	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.238503	["2026-12-09 09:30:00","2026-12-09 11:30:00")
3858	60617147	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.239204	["2027-01-04 17:00:00","2027-01-04 20:00:00")
3859	67976052	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.240377	["2026-12-20 16:30:00","2026-12-20 18:00:00")
3860	36143888	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.241071	["2026-12-28 13:00:00","2026-12-28 14:00:00")
3861	70133365	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.241831	["2026-12-15 09:00:00","2026-12-15 11:30:00")
3862	19869313	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.242639	["2026-12-21 12:30:00","2026-12-21 13:00:00")
3863	27037658	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.243268	["2026-12-07 08:30:00","2026-12-07 09:30:00")
3864	80907597	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.243943	["2026-12-22 12:30:00","2026-12-22 14:30:00")
3865	27916877	113	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.244708	["2026-12-14 08:00:00","2026-12-14 09:30:00")
3866	19201687	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.245601	["2026-12-10 13:30:00","2026-12-10 15:00:00")
3868	54037379	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.24718	["2026-12-24 10:30:00","2026-12-24 13:30:00")
3869	32223683	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.248066	["2026-12-20 13:00:00","2026-12-20 15:00:00")
3870	26640143	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.248824	["2026-12-18 12:30:00","2026-12-18 14:30:00")
3871	65502441	120	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.249483	["2026-12-14 15:30:00","2026-12-14 16:30:00")
3872	20155943	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.250283	["2026-12-15 17:30:00","2026-12-15 20:00:00")
3873	69169090	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.250936	["2026-12-18 14:30:00","2026-12-18 15:30:00")
3874	49022616	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.251552	["2026-12-23 12:00:00","2026-12-23 15:00:00")
3875	64703490	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.252268	["2027-01-03 08:30:00","2027-01-03 11:30:00")
3876	34035423	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.253028	["2026-12-20 15:00:00","2026-12-20 17:30:00")
3877	82268529	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.253652	["2026-12-22 08:00:00","2026-12-22 11:00:00")
3878	79303488	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.254309	["2026-12-24 12:30:00","2026-12-24 14:30:00")
3879	33861256	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.255054	["2026-12-30 16:00:00","2026-12-30 17:30:00")
3880	51651442	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.255662	["2026-12-22 14:30:00","2026-12-22 16:00:00")
3881	15722668	104	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.256418	["2026-12-20 10:30:00","2026-12-20 11:00:00")
3882	94879563	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.257443	["2026-12-29 12:00:00","2026-12-29 14:00:00")
3883	32223683	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.258285	["2026-12-22 08:30:00","2026-12-22 11:00:00")
3884	30344935	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.259069	["2026-12-27 13:00:00","2026-12-27 15:30:00")
3885	14398185	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.259703	["2026-12-29 12:00:00","2026-12-29 14:30:00")
3886	27037658	105	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.260449	["2026-12-15 15:00:00","2026-12-15 17:30:00")
3887	90254562	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.261234	["2027-01-03 12:30:00","2027-01-03 15:30:00")
3888	59780929	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.262002	["2026-12-21 17:00:00","2026-12-21 17:30:00")
3889	32741554	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.262662	["2026-12-22 14:00:00","2026-12-22 17:00:00")
3890	96120220	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.263295	["2026-12-20 11:00:00","2026-12-20 13:00:00")
3891	55831071	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.263925	["2026-12-08 11:30:00","2026-12-08 12:00:00")
3892	42429722	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.264523	["2026-12-20 15:30:00","2026-12-20 18:00:00")
3893	10988649	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.265142	["2026-12-28 16:30:00","2026-12-28 17:00:00")
3894	69061528	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.265869	["2026-12-22 18:30:00","2026-12-22 19:30:00")
3895	43401192	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.26647	["2026-12-25 16:00:00","2026-12-25 17:30:00")
3896	73834056	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.267093	["2027-01-02 10:30:00","2027-01-02 13:30:00")
3897	77625721	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.267866	["2026-12-25 17:00:00","2026-12-25 19:30:00")
3898	10988649	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.268759	["2026-12-10 15:30:00","2026-12-10 16:00:00")
3899	20375829	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.269396	["2026-12-26 12:00:00","2026-12-26 12:30:00")
3900	76866838	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.270011	["2026-12-08 14:30:00","2026-12-08 16:30:00")
3901	73136590	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.270648	["2026-12-29 16:30:00","2026-12-29 19:30:00")
3902	59392885	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.271296	["2026-12-07 15:30:00","2026-12-07 17:30:00")
3903	90400951	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.272049	["2027-01-03 18:00:00","2027-01-03 18:30:00")
3904	42271565	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.272729	["2026-12-24 09:00:00","2026-12-24 10:00:00")
3905	99813451	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.273352	["2026-12-09 15:30:00","2026-12-09 17:30:00")
3906	17849639	113	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.273996	["2027-01-03 15:30:00","2027-01-03 17:30:00")
3907	32223683	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.274819	["2026-12-21 15:30:00","2026-12-21 16:00:00")
3909	31570321	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.276057	["2027-01-03 13:00:00","2027-01-03 13:30:00")
3910	11389553	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.27666	["2026-12-24 09:00:00","2026-12-24 10:30:00")
3911	19940551	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.277414	["2026-12-18 11:30:00","2026-12-18 14:30:00")
3913	50985535	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.278979	["2026-12-11 15:00:00","2026-12-11 18:00:00")
3914	15998562	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.279835	["2026-12-31 18:30:00","2026-12-31 19:00:00")
3915	90473611	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.280596	["2026-12-18 18:30:00","2026-12-18 20:00:00")
3916	40404000	110	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.281373	["2026-12-14 10:30:00","2026-12-14 12:00:00")
3917	34103502	103	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.282263	["2026-12-19 10:00:00","2026-12-19 10:30:00")
3918	70508708	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.283071	["2026-12-09 11:30:00","2026-12-09 13:00:00")
3919	42292900	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.283739	["2026-12-09 14:30:00","2026-12-09 16:30:00")
3920	79303488	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.284368	["2026-12-19 10:00:00","2026-12-19 12:00:00")
3921	54739365	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.284986	["2026-12-10 10:30:00","2026-12-10 12:30:00")
3922	84485697	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.285735	["2026-12-20 18:30:00","2026-12-20 20:00:00")
3923	31010114	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.286374	["2026-12-15 17:00:00","2026-12-15 17:30:00")
3924	20431173	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.286975	["2026-12-26 08:30:00","2026-12-26 10:00:00")
3925	71242319	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.287586	["2027-01-01 13:30:00","2027-01-01 16:30:00")
3926	88898080	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.288428	["2026-12-28 08:00:00","2026-12-28 10:00:00")
3927	68169049	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.289084	["2026-12-24 08:00:00","2026-12-24 08:30:00")
3928	18279953	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.289693	["2026-12-12 16:30:00","2026-12-12 19:00:00")
3930	67732310	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.291047	["2026-12-11 15:30:00","2026-12-11 17:30:00")
3931	26974976	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.291685	["2027-01-04 15:30:00","2027-01-04 18:00:00")
3932	38280694	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.292462	["2026-12-31 14:30:00","2026-12-31 17:30:00")
3933	75631224	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.293198	["2026-12-17 12:00:00","2026-12-17 12:30:00")
3934	39669811	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.293914	["2026-12-07 18:30:00","2026-12-07 20:00:00")
3935	56874875	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.294557	["2027-01-01 18:30:00","2027-01-01 19:00:00")
3936	92504828	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.295141	["2026-12-24 10:00:00","2026-12-24 12:00:00")
3937	30344935	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.295919	["2026-12-12 08:00:00","2026-12-12 10:00:00")
3938	45992718	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.29655	["2026-12-26 12:30:00","2026-12-26 14:00:00")
3939	18162401	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.29716	["2026-12-28 11:00:00","2026-12-28 13:00:00")
3940	75077804	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.297782	["2026-12-20 11:00:00","2026-12-20 13:00:00")
3941	63499151	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.298888	["2027-01-02 18:00:00","2027-01-02 19:00:00")
3942	90121117	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.299549	["2026-12-31 17:30:00","2026-12-31 18:30:00")
3943	11571190	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.30017	["2026-12-25 15:00:00","2026-12-25 18:00:00")
3944	70009060	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.300814	["2026-12-08 17:00:00","2026-12-08 19:00:00")
3945	90949081	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.301435	["2026-12-12 15:30:00","2026-12-12 17:30:00")
3946	45706000	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.302076	["2026-12-30 17:00:00","2026-12-30 19:30:00")
3947	87581849	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.30269	["2026-12-27 14:00:00","2026-12-27 17:00:00")
3948	64091975	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.303362	["2026-12-12 15:30:00","2026-12-12 16:30:00")
3949	65167077	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.304114	["2026-12-30 09:30:00","2026-12-30 12:00:00")
3950	50778537	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.304888	["2026-12-15 17:30:00","2026-12-15 18:00:00")
3951	65738359	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.305598	["2026-12-31 10:30:00","2026-12-31 12:00:00")
3952	49022616	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.306335	["2027-01-01 17:30:00","2027-01-01 19:00:00")
3953	34918852	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.307113	["2026-12-11 09:30:00","2026-12-11 11:30:00")
3954	19956599	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.307773	["2026-12-30 09:30:00","2026-12-30 12:30:00")
3955	96753177	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.308567	["2026-12-21 13:30:00","2026-12-21 16:30:00")
3956	89758579	103	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.309333	["2026-12-25 10:00:00","2026-12-25 12:00:00")
3957	64611390	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.309951	["2026-12-23 12:00:00","2026-12-23 14:30:00")
3958	33274578	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.310681	["2026-12-29 12:30:00","2026-12-29 14:00:00")
3959	67974219	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.311307	["2026-12-13 14:30:00","2026-12-13 17:30:00")
3960	44940154	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.311937	["2026-12-22 09:00:00","2026-12-22 12:00:00")
3961	40130368	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.31268	["2026-12-22 18:00:00","2026-12-22 19:00:00")
3962	73136590	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.313411	["2026-12-22 14:30:00","2026-12-22 17:30:00")
3963	62549042	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.314163	["2026-12-07 14:00:00","2026-12-07 16:30:00")
3964	54037379	111	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.314815	["2026-12-10 11:00:00","2026-12-10 11:30:00")
3965	73136590	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.315409	["2026-12-10 13:00:00","2026-12-10 16:00:00")
3966	19465515	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.316057	["2027-01-01 18:30:00","2027-01-01 19:00:00")
3967	53338625	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.316671	["2026-12-26 13:00:00","2026-12-26 16:00:00")
3968	59691550	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.317425	["2026-12-22 09:00:00","2026-12-22 10:30:00")
3969	20155943	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.318236	["2026-12-26 17:00:00","2026-12-26 18:00:00")
3970	41128558	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.318858	["2026-12-19 17:00:00","2026-12-19 19:30:00")
3971	21418709	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.31961	["2026-12-22 15:00:00","2026-12-22 18:00:00")
3972	10408206	121	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.320417	["2027-01-04 08:00:00","2027-01-04 11:00:00")
3973	63265728	114	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.321185	["2026-12-15 15:00:00","2026-12-15 16:30:00")
3974	30287208	113	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.321921	["2026-12-14 08:30:00","2026-12-14 11:00:00")
3975	30344935	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.322797	["2026-12-11 11:00:00","2026-12-11 14:00:00")
3976	67974219	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.323546	["2026-12-08 15:00:00","2026-12-08 16:00:00")
3977	76760384	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.324177	["2027-01-03 15:00:00","2027-01-03 16:30:00")
3978	13491569	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.324912	["2026-12-24 11:00:00","2026-12-24 12:00:00")
3979	38250747	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.325529	["2026-12-19 12:00:00","2026-12-19 15:00:00")
3980	66444727	104	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.326174	["2026-12-09 15:30:00","2026-12-09 16:00:00")
3981	83751381	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.327054	["2027-01-01 10:00:00","2027-01-01 11:00:00")
3982	67974219	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.327654	["2026-12-09 13:30:00","2026-12-09 16:30:00")
3983	12597838	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.328365	["2027-01-02 13:00:00","2027-01-02 14:30:00")
3984	21418709	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.328971	["2026-12-10 10:00:00","2026-12-10 10:30:00")
3985	83842500	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.329634	["2026-12-26 12:30:00","2026-12-26 15:00:00")
3986	81528859	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.330369	["2026-12-08 18:30:00","2026-12-08 20:00:00")
3987	52637421	118	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.331009	["2026-12-09 09:30:00","2026-12-09 11:30:00")
3988	64528020	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.331748	["2026-12-10 10:00:00","2026-12-10 11:00:00")
3989	15512806	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.332371	["2026-12-20 12:30:00","2026-12-20 13:30:00")
3990	19489212	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.332986	["2026-12-18 10:30:00","2026-12-18 13:30:00")
3991	91041504	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.333629	["2026-12-27 08:30:00","2026-12-27 09:30:00")
3992	85846469	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.334348	["2026-12-09 12:30:00","2026-12-09 13:00:00")
3993	38787244	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.334977	["2026-12-29 10:00:00","2026-12-29 11:30:00")
3994	97878818	112	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.335952	["2026-12-20 08:30:00","2026-12-20 09:30:00")
3995	33156155	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.336701	["2026-12-10 17:30:00","2026-12-10 18:00:00")
3996	70133365	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.337313	["2026-12-14 09:30:00","2026-12-14 11:30:00")
3997	11571190	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.338012	["2026-12-15 12:30:00","2026-12-15 13:00:00")
3998	98021175	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.338623	["2027-01-01 08:00:00","2027-01-01 09:30:00")
3999	90644950	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.339246	["2026-12-21 09:00:00","2026-12-21 09:30:00")
4000	28538237	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.33986	["2026-12-10 10:00:00","2026-12-10 12:00:00")
4001	56782311	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.340485	["2026-12-18 15:00:00","2026-12-18 17:00:00")
4002	97147532	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.341401	["2026-12-31 12:30:00","2026-12-31 14:30:00")
4003	65968180	109	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.342186	["2027-01-02 13:30:00","2027-01-02 16:30:00")
4004	40521194	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.343091	["2026-12-22 09:00:00","2026-12-22 11:30:00")
4005	35000954	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.343912	["2026-12-09 14:00:00","2026-12-09 15:30:00")
4006	56874875	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.344886	["2026-12-21 17:30:00","2026-12-21 18:00:00")
4007	38787244	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.345702	["2026-12-20 09:00:00","2026-12-20 09:30:00")
4008	41565695	105	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.346482	["2026-12-12 08:30:00","2026-12-12 09:30:00")
4009	83511583	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.347301	["2026-12-29 08:30:00","2026-12-29 11:00:00")
4010	20375829	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.348105	["2026-12-13 12:30:00","2026-12-13 15:30:00")
4011	69061528	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.348952	["2026-12-11 15:00:00","2026-12-11 17:00:00")
4012	52072208	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.349635	["2026-12-07 12:00:00","2026-12-07 14:00:00")
4013	66826966	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.350446	["2026-12-23 08:00:00","2026-12-23 09:30:00")
4014	26229392	116	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.351112	["2026-12-24 10:30:00","2026-12-24 12:00:00")
4015	65968180	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.352099	["2026-12-29 10:30:00","2026-12-29 13:00:00")
4016	33274578	119	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.352794	["2026-12-27 08:30:00","2026-12-27 09:30:00")
4017	27237975	120	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.353542	["2026-12-16 13:30:00","2026-12-16 14:30:00")
4018	39669811	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.35434	["2026-12-08 14:30:00","2026-12-08 17:30:00")
4019	14608525	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.355203	["2026-12-15 14:00:00","2026-12-15 15:00:00")
4020	99465694	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.355877	["2026-12-27 17:00:00","2026-12-27 20:00:00")
4021	51663667	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.356729	["2026-12-12 18:30:00","2026-12-12 20:00:00")
4022	21325082	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.357387	["2026-12-31 11:00:00","2026-12-31 13:00:00")
4023	77625721	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.358203	["2027-01-02 12:30:00","2027-01-02 15:30:00")
4024	21944526	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.358978	["2027-01-03 14:30:00","2027-01-03 16:00:00")
4025	14544282	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.359619	["2026-12-09 09:30:00","2026-12-09 12:00:00")
4026	18279953	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.360308	["2026-12-12 18:30:00","2026-12-12 20:00:00")
4027	33300309	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.361092	["2026-12-08 16:00:00","2026-12-08 17:30:00")
4028	10408206	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.361763	["2027-01-02 10:30:00","2027-01-02 11:00:00")
4029	76866838	119	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.36257	["2026-12-12 10:00:00","2026-12-12 13:00:00")
4031	74792781	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.364066	["2026-12-30 16:00:00","2026-12-30 17:00:00")
4032	45536145	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.364964	["2026-12-26 09:00:00","2026-12-26 12:00:00")
4033	31841352	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.365668	["2026-12-16 16:00:00","2026-12-16 17:30:00")
4034	15512806	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.366323	["2026-12-14 11:30:00","2026-12-14 12:00:00")
4035	84423925	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.367176	["2027-01-01 11:00:00","2027-01-01 13:30:00")
4036	62065018	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.368273	["2026-12-11 16:00:00","2026-12-11 17:00:00")
4037	80282450	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.369045	["2027-01-03 13:30:00","2027-01-03 14:30:00")
4038	93656920	103	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.369696	["2026-12-14 11:30:00","2026-12-14 12:00:00")
4039	30181761	113	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.370314	["2026-12-22 13:00:00","2026-12-22 16:00:00")
4040	90949081	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.371257	["2026-12-22 13:00:00","2026-12-22 14:00:00")
4041	20351677	105	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.371865	["2026-12-20 08:00:00","2026-12-20 08:30:00")
4042	91348076	106	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.372577	["2026-12-31 08:00:00","2026-12-31 10:30:00")
4043	93099077	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.373321	["2027-01-01 13:00:00","2027-01-01 13:30:00")
4045	68709335	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.374725	["2026-12-06 08:30:00","2026-12-06 09:00:00")
4046	52610941	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.375371	["2026-12-20 12:30:00","2026-12-20 15:30:00")
4047	87974951	115	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.376031	["2026-12-31 16:30:00","2026-12-31 19:30:00")
4048	42601425	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.376678	["2026-12-20 14:00:00","2026-12-20 16:00:00")
4049	33477284	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.377383	["2026-12-26 10:00:00","2026-12-26 12:00:00")
4050	85223009	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.378158	["2026-12-11 11:30:00","2026-12-11 14:30:00")
4051	29226198	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.378835	["2026-12-28 14:30:00","2026-12-28 17:30:00")
4052	30855535	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.37966	["2026-12-19 10:00:00","2026-12-19 10:30:00")
4053	72077880	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.380297	["2026-12-14 12:00:00","2026-12-14 12:30:00")
4054	13071434	116	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.380907	["2026-12-25 09:30:00","2026-12-25 10:00:00")
4056	87885878	119	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.382425	["2026-12-20 15:30:00","2026-12-20 16:30:00")
4057	30287208	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.38317	["2026-12-08 15:00:00","2026-12-08 17:30:00")
4058	65310591	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.383971	["2026-12-29 13:00:00","2026-12-29 13:30:00")
4059	84782135	110	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.384582	["2026-12-15 13:00:00","2026-12-15 14:30:00")
4060	83751381	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.385464	["2026-12-18 12:30:00","2026-12-18 15:00:00")
4061	22050943	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.386404	["2026-12-16 11:00:00","2026-12-16 13:00:00")
4062	14362353	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.387064	["2026-12-11 17:30:00","2026-12-11 19:00:00")
4063	77625721	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.387704	["2026-12-11 18:30:00","2026-12-11 19:00:00")
4064	76866838	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.388449	["2026-12-23 18:00:00","2026-12-23 19:00:00")
4065	66826966	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.389098	["2026-12-11 12:30:00","2026-12-11 15:00:00")
4066	90957169	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.389741	["2026-12-21 13:30:00","2026-12-21 14:00:00")
4067	86004644	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.390481	["2026-12-11 17:00:00","2026-12-11 20:00:00")
4068	40200820	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.391127	["2026-12-12 17:00:00","2026-12-12 18:30:00")
4069	73709624	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.391744	["2027-01-04 11:00:00","2027-01-04 13:30:00")
4070	96540173	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.392385	["2027-01-04 11:00:00","2027-01-04 13:00:00")
4071	13071434	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.393004	["2026-12-13 08:00:00","2026-12-13 10:00:00")
4072	53239553	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.393757	["2026-12-12 14:30:00","2026-12-12 17:30:00")
4073	70133365	107	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.394396	["2026-12-08 13:30:00","2026-12-08 15:00:00")
4074	99465694	117	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.395125	["2026-12-10 10:00:00","2026-12-10 10:30:00")
4078	52755722	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.397718	["2026-12-06 09:30:00","2026-12-06 12:00:00")
4079	85223009	106	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.398573	["2026-12-14 15:30:00","2026-12-14 17:00:00")
4080	91970963	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.399347	["2026-12-17 09:30:00","2026-12-17 10:30:00")
4081	14544282	103	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.400099	["2026-12-15 17:30:00","2026-12-15 18:30:00")
4082	35645199	112	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.400847	["2026-12-19 08:00:00","2026-12-19 09:00:00")
4083	83913716	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.401563	["2026-12-08 13:00:00","2026-12-08 16:00:00")
4084	47938338	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.402212	["2026-12-10 08:30:00","2026-12-10 11:30:00")
4085	38269078	104	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.402848	["2026-12-30 17:00:00","2026-12-30 17:30:00")
4086	23126695	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.403707	["2027-01-03 16:00:00","2027-01-03 17:30:00")
4087	96120220	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.404331	["2026-12-25 15:00:00","2026-12-25 17:00:00")
4089	27237975	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.405797	["2026-12-24 15:30:00","2026-12-24 16:30:00")
4090	42824844	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.406527	["2026-12-20 11:00:00","2026-12-20 14:00:00")
4091	27131370	120	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.407368	["2026-12-18 10:30:00","2026-12-18 13:30:00")
4092	99997296	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.408261	["2026-12-25 16:30:00","2026-12-25 17:30:00")
4093	64703490	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.409042	["2027-01-03 17:30:00","2027-01-03 19:00:00")
4094	72379042	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.409865	["2026-12-30 15:00:00","2026-12-30 15:30:00")
4095	32741554	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.410505	["2027-01-01 14:30:00","2027-01-01 16:00:00")
4096	20351677	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.411145	["2026-12-13 11:00:00","2026-12-13 14:00:00")
4097	67086849	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.411827	["2026-12-28 14:30:00","2026-12-28 16:30:00")
4098	45536145	109	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.412676	["2026-12-21 10:00:00","2026-12-21 12:00:00")
4099	41128558	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.413607	["2026-12-25 18:00:00","2026-12-25 19:30:00")
4100	69169090	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.414391	["2026-12-08 17:00:00","2026-12-08 20:00:00")
4101	62127185	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.415394	["2026-12-19 13:30:00","2026-12-19 14:00:00")
4102	39238132	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.416129	["2026-12-08 17:30:00","2026-12-08 20:00:00")
4103	66444727	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.417008	["2026-12-12 08:30:00","2026-12-12 10:00:00")
4104	27207610	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.417677	["2026-12-25 15:00:00","2026-12-25 16:30:00")
4105	40656218	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.418383	["2026-12-21 08:30:00","2026-12-21 11:30:00")
4106	74792781	118	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.419173	["2027-01-02 08:30:00","2027-01-02 10:00:00")
4107	21325082	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.420108	["2026-12-27 10:30:00","2026-12-27 11:30:00")
4108	55844066	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.420752	["2026-12-19 18:00:00","2026-12-19 20:00:00")
4109	60403402	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.421402	["2026-12-16 17:30:00","2026-12-16 20:00:00")
4110	22637968	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.422093	["2026-12-29 08:30:00","2026-12-29 09:00:00")
4111	15512806	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.422817	["2026-12-24 09:30:00","2026-12-24 10:30:00")
4112	27237975	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.423473	["2026-12-08 12:30:00","2026-12-08 13:30:00")
4113	43415910	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.424111	["2026-12-28 15:00:00","2026-12-28 16:30:00")
4114	42292900	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.424765	["2026-12-25 15:30:00","2026-12-25 16:00:00")
4115	49398868	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.425402	["2026-12-30 13:00:00","2026-12-30 14:00:00")
4116	43401192	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.426176	["2026-12-10 10:00:00","2026-12-10 10:30:00")
4117	86004644	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.426808	["2026-12-07 11:30:00","2026-12-07 13:00:00")
4118	31174280	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.42749	["2026-12-09 10:00:00","2026-12-09 11:30:00")
4119	42134144	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.428301	["2026-12-20 18:00:00","2026-12-20 18:30:00")
4120	92697333	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.428923	["2026-12-25 17:00:00","2026-12-25 18:00:00")
4121	85978258	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.4299	["2026-12-30 11:00:00","2026-12-30 12:30:00")
4122	81959270	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.430668	["2026-12-21 12:00:00","2026-12-21 12:30:00")
4123	43428837	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.431306	["2026-12-16 13:30:00","2026-12-16 15:30:00")
4124	90473611	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.431964	["2026-12-08 09:00:00","2026-12-08 10:30:00")
4125	59232796	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.432593	["2026-12-10 12:00:00","2026-12-10 13:30:00")
4126	65310591	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.433226	["2026-12-17 14:00:00","2026-12-17 15:00:00")
4127	71873205	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.433851	["2027-01-01 18:00:00","2027-01-01 18:30:00")
4128	67976052	112	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.434431	["2026-12-22 09:00:00","2026-12-22 10:00:00")
4129	20255692	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.435031	["2026-12-22 16:00:00","2026-12-22 17:00:00")
4130	87581849	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.435752	["2026-12-24 08:00:00","2026-12-24 09:30:00")
4131	90121117	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.436501	["2026-12-31 13:30:00","2026-12-31 16:00:00")
4132	84554069	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.437147	["2027-01-01 11:30:00","2027-01-01 13:00:00")
4133	33274578	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.437944	["2026-12-12 12:30:00","2026-12-12 14:00:00")
4134	14608525	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.438723	["2026-12-27 14:00:00","2026-12-27 16:00:00")
4135	96753177	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.439365	["2026-12-08 14:00:00","2026-12-08 15:00:00")
4136	82787412	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.439981	["2027-01-01 15:30:00","2027-01-01 17:00:00")
4137	19683342	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.440702	["2026-12-26 11:00:00","2026-12-26 13:30:00")
4138	60403402	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.441704	["2026-12-08 09:30:00","2026-12-08 12:00:00")
4139	76315234	116	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.44247	["2026-12-16 13:30:00","2026-12-16 16:00:00")
4140	65381629	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.443308	["2026-12-21 16:30:00","2026-12-21 18:30:00")
4141	43241364	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.444067	["2026-12-13 09:30:00","2026-12-13 12:30:00")
4142	90328002	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.444728	["2026-12-12 12:00:00","2026-12-12 12:30:00")
4143	68767963	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.445442	["2026-12-19 08:30:00","2026-12-19 10:30:00")
4144	60652076	102	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.446333	["2026-12-26 12:30:00","2026-12-26 14:00:00")
4145	59147524	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.447201	["2026-12-31 08:00:00","2026-12-31 11:00:00")
4146	14608525	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.448617	["2026-12-09 17:00:00","2026-12-09 17:30:00")
4147	71242319	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.449377	["2026-12-12 16:30:00","2026-12-12 17:30:00")
4148	48793508	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.450055	["2026-12-07 10:00:00","2026-12-07 10:30:00")
4149	45536145	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.450717	["2026-12-10 15:00:00","2026-12-10 16:00:00")
4150	11571190	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.451363	["2026-12-20 17:30:00","2026-12-20 18:30:00")
4151	74792781	118	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.452104	["2026-12-31 15:00:00","2026-12-31 16:00:00")
4152	58566953	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.452983	["2026-12-25 14:00:00","2026-12-25 16:30:00")
4153	96011840	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.453758	["2026-12-13 11:00:00","2026-12-13 13:30:00")
4154	55844066	110	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.45445	["2026-12-29 18:00:00","2026-12-29 19:00:00")
4155	59147524	105	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.455196	["2026-12-23 10:30:00","2026-12-23 11:00:00")
4156	43401192	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.455824	["2026-12-14 16:30:00","2026-12-14 19:30:00")
4157	68709335	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.456524	["2026-12-16 13:00:00","2026-12-16 15:30:00")
4158	11571190	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.457366	["2026-12-25 09:30:00","2026-12-25 10:00:00")
4159	80401014	108	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.458092	["2026-12-10 10:30:00","2026-12-10 12:30:00")
4160	62127185	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.458748	["2026-12-11 17:30:00","2026-12-11 18:00:00")
4161	64528020	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.459348	["2026-12-27 09:30:00","2026-12-27 12:30:00")
4162	19579454	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.459996	["2026-12-16 11:00:00","2026-12-16 14:00:00")
4163	88487203	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.460646	["2026-12-19 17:00:00","2026-12-19 19:30:00")
4164	34103502	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.461488	["2026-12-23 18:00:00","2026-12-23 20:00:00")
4165	46716177	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.462329	["2026-12-20 11:00:00","2026-12-20 14:00:00")
4167	65892679	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.463861	["2026-12-08 14:00:00","2026-12-08 14:30:00")
4168	43241364	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.464584	["2026-12-23 13:30:00","2026-12-23 14:00:00")
4169	45536145	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.465244	["2026-12-20 18:30:00","2026-12-20 19:30:00")
4170	18307820	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.465893	["2026-12-08 14:00:00","2026-12-08 14:30:00")
4171	65302544	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.466646	["2026-12-14 12:30:00","2026-12-14 15:30:00")
4172	15365009	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.46734	["2026-12-12 16:00:00","2026-12-12 17:00:00")
4173	56874875	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.468082	["2026-12-22 14:30:00","2026-12-22 15:00:00")
4174	31010114	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.468799	["2026-12-27 15:00:00","2026-12-27 16:00:00")
4175	85986968	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.469449	["2027-01-04 11:30:00","2027-01-04 13:00:00")
4176	51663667	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.470085	["2027-01-02 14:00:00","2027-01-02 16:30:00")
4177	92596622	114	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.470739	["2026-12-12 08:30:00","2026-12-12 10:00:00")
4178	38901873	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.471496	["2026-12-12 16:00:00","2026-12-12 19:00:00")
4179	79960242	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.472185	["2026-12-16 17:30:00","2026-12-16 18:30:00")
4180	74465248	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.472833	["2026-12-31 13:00:00","2026-12-31 15:30:00")
4181	84782135	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.473592	["2026-12-25 14:00:00","2026-12-25 14:30:00")
4182	65167077	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.474233	["2026-12-30 17:30:00","2026-12-30 18:00:00")
4183	73105653	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.474861	["2026-12-29 17:00:00","2026-12-29 17:30:00")
4184	85222374	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.475481	["2026-12-20 12:30:00","2026-12-20 13:30:00")
4185	92697333	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.476114	["2026-12-27 12:00:00","2026-12-27 13:30:00")
4186	36427236	120	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.47693	["2026-12-24 15:30:00","2026-12-24 18:00:00")
4187	93656920	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.477809	["2026-12-24 10:00:00","2026-12-24 12:00:00")
4188	91041504	114	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.478742	["2026-12-18 15:00:00","2026-12-18 16:30:00")
4189	47144852	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.479564	["2026-12-26 12:30:00","2026-12-26 13:00:00")
4190	29281366	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.480188	["2026-12-08 17:00:00","2026-12-08 18:00:00")
4191	69061528	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.48084	["2026-12-20 10:30:00","2026-12-20 12:00:00")
4192	16930999	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.481609	["2026-12-30 13:00:00","2026-12-30 15:00:00")
4193	80282450	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.482258	["2026-12-18 14:30:00","2026-12-18 17:30:00")
4194	84854013	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.482925	["2026-12-13 18:00:00","2026-12-13 19:00:00")
4195	77065428	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.483666	["2026-12-09 08:00:00","2026-12-09 08:30:00")
4196	16394431	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.484417	["2026-12-24 08:00:00","2026-12-24 11:00:00")
4197	56059967	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.485209	["2027-01-01 17:00:00","2027-01-01 17:30:00")
4198	21418709	121	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.48584	["2026-12-22 08:00:00","2026-12-22 08:30:00")
4199	79632427	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.486462	["2026-12-28 16:00:00","2026-12-28 18:00:00")
4200	67976052	104	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.487436	["2026-12-08 16:30:00","2026-12-08 18:00:00")
4201	41128558	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.488303	["2027-01-01 16:30:00","2027-01-01 18:30:00")
4202	12105930	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.488955	["2026-12-16 12:00:00","2026-12-16 13:00:00")
4203	42824844	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.4897	["2026-12-13 13:30:00","2026-12-13 16:30:00")
4204	18674557	113	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.490369	["2026-12-08 17:30:00","2026-12-08 19:00:00")
4205	88487203	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.491121	["2026-12-23 14:30:00","2026-12-23 17:30:00")
4206	92504828	111	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.491794	["2026-12-12 15:00:00","2026-12-12 18:00:00")
4207	14608525	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.492619	["2026-12-21 13:00:00","2026-12-21 16:00:00")
4208	73105653	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.493281	["2027-01-04 18:00:00","2027-01-04 19:00:00")
4209	31042498	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.493937	["2027-01-02 10:30:00","2027-01-02 11:30:00")
4210	80621657	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.494567	["2027-01-04 17:30:00","2027-01-04 18:30:00")
4211	99997296	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.495228	["2026-12-29 16:30:00","2026-12-29 17:30:00")
4212	64611390	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.49589	["2026-12-14 12:30:00","2026-12-14 13:00:00")
4213	33456685	102	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.496534	["2026-12-09 14:00:00","2026-12-09 16:30:00")
4215	89502714	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.498017	["2026-12-29 14:30:00","2026-12-29 15:30:00")
4216	49022616	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.498745	["2026-12-13 10:00:00","2026-12-13 12:30:00")
4217	88388173	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.49943	["2026-12-25 14:00:00","2026-12-25 16:30:00")
4218	16394431	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.500095	["2027-01-01 12:00:00","2027-01-01 12:30:00")
4219	78674811	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.500717	["2027-01-01 15:00:00","2027-01-01 16:00:00")
4220	10988649	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.501669	["2026-12-21 14:00:00","2026-12-21 15:30:00")
4221	40130368	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.50246	["2026-12-12 13:30:00","2026-12-12 14:30:00")
4222	84444914	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.503206	["2026-12-13 17:00:00","2026-12-13 17:30:00")
4223	39909141	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.503828	["2026-12-21 17:00:00","2026-12-21 19:30:00")
4224	14623334	107	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.504506	["2026-12-11 11:30:00","2026-12-11 12:30:00")
4225	75278811	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.505262	["2026-12-12 09:30:00","2026-12-12 12:30:00")
4226	28758813	108	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.506042	["2026-12-16 15:00:00","2026-12-16 17:30:00")
4227	65381629	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.506687	["2027-01-03 15:00:00","2027-01-03 17:00:00")
4228	55858854	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.507342	["2026-12-24 08:00:00","2026-12-24 10:00:00")
4229	33274578	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.508135	["2026-12-17 16:00:00","2026-12-17 19:00:00")
4230	14623334	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.509165	["2026-12-22 11:30:00","2026-12-22 13:30:00")
4231	20996039	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.509853	["2026-12-14 13:30:00","2026-12-14 16:30:00")
4232	63349429	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.510542	["2026-12-30 11:00:00","2026-12-30 13:00:00")
4233	89756467	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.511307	["2027-01-03 17:00:00","2027-01-03 17:30:00")
4234	15536191	104	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.512049	["2026-12-23 13:30:00","2026-12-23 16:30:00")
4235	88898080	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.512863	["2027-01-01 14:30:00","2027-01-01 17:30:00")
4236	17091794	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.513524	["2026-12-29 15:30:00","2026-12-29 18:30:00")
4237	66826966	109	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.51419	["2026-12-17 13:00:00","2026-12-17 13:30:00")
4238	50778537	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.51492	["2026-12-29 12:00:00","2026-12-29 12:30:00")
4239	42514099	109	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.515644	["2026-12-14 09:30:00","2026-12-14 12:30:00")
4240	55927855	106	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.516435	["2026-12-14 13:30:00","2026-12-14 15:00:00")
4241	60652076	119	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.517191	["2026-12-15 14:00:00","2026-12-15 14:30:00")
4242	51651442	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.517861	["2026-12-16 17:30:00","2026-12-16 20:00:00")
4243	88388173	103	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.518689	["2026-12-31 15:00:00","2026-12-31 16:00:00")
4244	35000954	106	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.519346	["2026-12-28 15:30:00","2026-12-28 16:00:00")
4245	71625488	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.519984	["2026-12-31 13:30:00","2026-12-31 16:30:00")
4246	31010114	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.520773	["2026-12-12 18:30:00","2026-12-12 20:00:00")
4247	85846469	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.521428	["2026-12-12 16:00:00","2026-12-12 17:30:00")
4248	43415910	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.522086	["2026-12-19 12:00:00","2026-12-19 13:30:00")
4249	83726315	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.52273	["2026-12-30 12:00:00","2026-12-30 12:30:00")
4250	99813451	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.523343	["2026-12-23 10:30:00","2026-12-23 13:00:00")
4251	37874868	114	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.523989	["2026-12-31 08:00:00","2026-12-31 11:00:00")
4252	79303488	102	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.524733	["2026-12-19 18:30:00","2026-12-19 20:00:00")
4253	59505781	104	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.525378	["2026-12-21 13:30:00","2026-12-21 15:30:00")
4254	21529465	115	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.52626	["2026-12-11 10:00:00","2026-12-11 12:00:00")
4255	89152120	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.52694	["2026-12-12 14:30:00","2026-12-12 15:00:00")
4256	56324008	103	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.527585	["2026-12-09 13:30:00","2026-12-09 15:30:00")
4257	29281366	103	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.52847	["2026-12-23 17:00:00","2026-12-23 17:30:00")
4258	75801528	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.52913	["2026-12-11 10:30:00","2026-12-11 11:00:00")
4259	27237975	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.529779	["2026-12-10 17:00:00","2026-12-10 18:00:00")
4260	26361269	118	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.530413	["2026-12-16 08:30:00","2026-12-16 09:00:00")
4261	31174280	105	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.531162	["2026-12-19 15:30:00","2026-12-19 17:00:00")
4262	60617147	120	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.531975	["2026-12-17 15:30:00","2026-12-17 16:00:00")
4263	84758667	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.532622	["2026-12-25 09:00:00","2026-12-25 10:30:00")
4264	99139164	117	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.533285	["2026-12-29 13:00:00","2026-12-29 14:30:00")
4265	98350998	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.534069	["2026-12-15 08:00:00","2026-12-15 08:30:00")
4266	63349429	110	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.534707	["2026-12-23 13:30:00","2026-12-23 15:30:00")
4267	94879563	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.535581	["2026-12-12 16:30:00","2026-12-12 19:00:00")
4268	52579708	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.536267	["2027-01-03 16:00:00","2027-01-03 18:00:00")
4269	89163262	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.537012	["2026-12-10 16:00:00","2026-12-10 18:30:00")
4270	74792781	110	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.538188	["2026-12-18 16:00:00","2026-12-18 18:30:00")
4271	68709335	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.539161	["2026-12-13 14:30:00","2026-12-13 17:30:00")
4272	15998562	116	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.539862	["2026-12-25 16:00:00","2026-12-25 19:00:00")
4273	33857727	105	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.540627	["2026-12-16 09:00:00","2026-12-16 10:30:00")
4274	66826966	112	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.541283	["2026-12-25 08:30:00","2026-12-25 11:30:00")
4055	68003702	112	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.38151	["2026-12-25 08:30:00","2026-12-25 10:30:00")
4275	28123895	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.543475	["2027-01-02 14:00:00","2027-01-02 16:00:00")
4276	73709624	117	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.54431	["2027-01-03 08:00:00","2027-01-03 09:00:00")
4277	64091975	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.544964	["2027-01-03 09:00:00","2027-01-03 09:30:00")
4278	97147532	111	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.545743	["2026-12-21 11:30:00","2026-12-21 14:30:00")
4279	67974219	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.546462	["2027-01-04 09:30:00","2027-01-04 12:30:00")
4280	97147532	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.547287	["2026-12-16 10:00:00","2026-12-16 12:30:00")
4281	46716177	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.548038	["2026-12-28 14:30:00","2026-12-28 17:00:00")
4282	59232796	119	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.548972	["2026-12-10 15:00:00","2026-12-10 18:00:00")
4283	75278811	118	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.549808	["2026-12-10 09:00:00","2026-12-10 11:30:00")
4284	24964713	120	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.550577	["2026-12-06 15:30:00","2026-12-06 18:30:00")
4285	15998562	106	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.551241	["2026-12-24 15:00:00","2026-12-24 15:30:00")
4286	41397246	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.551848	["2026-12-30 13:00:00","2026-12-30 16:00:00")
4287	66514019	110	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.552509	["2026-12-29 13:30:00","2026-12-29 16:00:00")
4288	52610941	114	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.553248	["2026-12-11 08:00:00","2026-12-11 08:30:00")
4289	77687391	105	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.553872	["2027-01-01 13:00:00","2027-01-01 13:30:00")
4290	28538237	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.554479	["2026-12-17 09:30:00","2026-12-17 12:30:00")
4291	28273500	114	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.55514	["2026-12-27 15:30:00","2026-12-27 17:00:00")
4293	79323243	113	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.556672	["2026-12-19 09:00:00","2026-12-19 11:30:00")
4294	66444727	115	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.557649	["2026-12-30 13:00:00","2026-12-30 15:00:00")
4295	63265728	119	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.558585	["2026-12-14 15:30:00","2026-12-14 18:30:00")
4296	18162401	121	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.559288	["2027-01-01 09:00:00","2027-01-01 10:00:00")
4297	73275582	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.559922	["2026-12-15 08:00:00","2026-12-15 10:30:00")
4298	19201687	116	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.560601	["2026-12-20 08:30:00","2026-12-20 09:30:00")
4299	69075156	112	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.561261	["2026-12-10 12:30:00","2026-12-10 15:30:00")
4300	36879050	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.561933	["2026-12-15 09:30:00","2026-12-15 12:00:00")
4301	43412204	113	GROUP	REJECTED	Cancelled	2026-12-04 16:12:47.56267	["2027-01-03 17:30:00","2027-01-03 18:30:00")
4302	56874875	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.563442	["2027-01-03 10:30:00","2027-01-03 12:00:00")
4304	40964070	117	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.564611	["2026-12-31 09:30:00","2026-12-31 11:00:00")
4306	22050943	108	GROUP	APPROVED	Confirmed	2026-12-04 16:12:47.565718	["2027-01-04 15:00:00","2027-01-04 16:00:00")
4307	44411423	104	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.566484	["2027-01-04 16:30:00","2027-01-04 19:30:00")
4308	35826824	111	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.567255	["2026-12-06 17:00:00","2026-12-06 18:00:00")
4309	26229392	117	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.568013	["2027-01-04 16:00:00","2027-01-04 19:00:00")
4310	41254480	121	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.568826	["2026-12-25 16:30:00","2026-12-25 19:30:00")
4311	44940154	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.569521	["2026-12-22 16:00:00","2026-12-22 17:30:00")
4312	82787412	120	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.570157	["2026-12-27 09:00:00","2026-12-27 10:00:00")
4313	89758579	116	INDIVIDUAL	\N	Confirmed	2026-12-04 16:12:47.570781	["2026-12-24 08:00:00","2026-12-24 09:30:00")
4314	35645199	115	GROUP	APPROVED	Cancelled	2026-12-04 16:12:47.571534	["2026-12-28 12:00:00","2026-12-28 13:30:00")
4315	96011840	108	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.572164	["2026-12-19 18:00:00","2026-12-19 20:00:00")
4316	75612737	107	INDIVIDUAL	\N	Cancelled	2026-12-04 16:12:47.573026	["2026-12-06 09:00:00","2026-12-06 11:00:00")
\.


--
-- Data for Name: BookingSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."BookingSlot" (booking_id, slot_id) FROM stdin;
3282	4588
3282	4589
3282	4590
3283	4203
3283	4204
3283	4205
3284	4307
3284	4308
3285	4297
3285	4298
3285	4299
3285	4300
3285	4301
3285	4302
3286	4208
3286	4209
3286	4210
3286	4211
3286	4212
3286	4213
3287	4634
3287	4635
3287	4636
3287	4637
3289	4509
3289	4510
3289	4511
3289	4512
3290	4601
3290	4602
3290	4603
3290	4604
3291	4259
3291	4260
3291	4261
3292	4283
3292	4284
3293	4251
3293	4252
3293	4253
3293	4254
3294	4406
3295	4179
3295	4180
3295	4181
3296	4027
3297	4390
3297	4391
3297	4392
3297	4393
3298	4638
3299	4160
3299	4161
3300	4157
3300	4158
3300	4159
3300	4160
3300	4161
3300	4162
3301	4539
3302	4641
3303	4686
3303	4687
3303	4688
3303	4689
3303	4690
3303	4691
3304	4306
3304	4307
3304	4308
3304	4309
3304	4310
3304	4311
3305	4424
3305	4425
3305	4426
3305	4427
3305	4428
3305	4429
3306	4620
3306	4621
3306	4622
3306	4623
3307	4243
3307	4244
3307	4245
3307	4246
3307	4247
3307	4248
3308	3990
3308	3991
3308	3992
3308	3993
3309	4523
3309	4524
3309	4525
3309	4526
3309	4527
3310	4326
3310	4327
3310	4328
3311	4633
3311	4634
3311	4635
3311	4636
3311	4637
3311	4638
3312	4157
3312	4158
3312	4159
3312	4160
3312	4161
3312	4162
3313	4110
3313	4111
3313	4112
3314	4472
3314	4473
3314	4474
3314	4475
3315	4300
3316	4138
3316	4139
3316	4140
3316	4141
3316	4142
3316	4143
3317	4127
3317	4128
3317	4129
3317	4130
3317	4131
3318	4025
3318	4026
3319	4292
3319	4293
3319	4294
3319	4295
3320	4666
3320	4667
3320	4668
3321	4462
3321	4463
3321	4464
3321	4465
3321	4466
3321	4467
3322	4178
3322	4179
3322	4180
3322	4181
3322	4182
3322	4183
3323	4107
3323	4108
3323	4109
3324	4346
3325	4015
3325	4016
3326	4530
3326	4531
3326	4532
3326	4533
3327	4619
3327	4620
3327	4621
3327	4622
3327	4623
3328	4352
3328	4353
3329	4235
3329	4236
3329	4237
3329	4238
3329	4239
3330	4569
3331	4536
3331	4537
3331	4538
3331	4539
3331	4540
3331	4541
3332	4447
3332	4448
3332	4449
3332	4450
3332	4451
3333	4522
3333	4523
3333	4524
3333	4525
3333	4526
3334	4050
3334	4051
3334	4052
3334	4053
3335	4293
3335	4294
3335	4295
3335	4296
3335	4297
3335	4298
3336	4280
3336	4281
3336	4282
3336	4283
3336	4284
3336	4285
3337	4675
3337	4676
3338	4201
3338	4202
3338	4203
3339	4003
3340	3987
3340	3988
3340	3989
3341	4402
3341	4403
3341	4404
3341	4405
3341	4406
3341	4407
3342	4367
3342	4368
3343	4464
3343	4465
3343	4466
3344	4690
3344	4691
3345	4211
3346	4222
3347	4306
3347	4307
3347	4308
3347	4309
3347	4310
3349	4668
3349	4669
3350	4034
3351	4110
3351	4111
3351	4112
3351	4113
3351	4114
3351	4115
3352	4514
3353	4184
3353	4185
3353	4186
3354	4068
3354	4069
3354	4070
3354	4071
3354	4072
3355	4374
3355	4375
3355	4376
3355	4377
3356	4451
3356	4452
3356	4453
3357	4286
3357	4287
3357	4288
3358	4519
3358	4520
3358	4521
3358	4522
3358	4523
3358	4524
3360	4522
3360	4523
3361	4152
3361	4153
3361	4154
3362	4273
3362	4274
3362	4275
3363	4641
3363	4642
3363	4643
3364	4694
3364	4695
3365	4520
3365	4521
3365	4522
3366	4461
3366	4462
3366	4463
3367	4438
3368	4590
3368	4591
3368	4592
3368	4593
3368	4594
3369	4186
3370	4087
3370	4088
3371	4429
3371	4430
3372	4067
3372	4068
3372	4069
3372	4070
3373	4198
3373	4199
3373	4200
3373	4201
3374	4572
3374	4573
3375	4513
3375	4514
3376	4270
3376	4271
3377	4041
3377	4042
3377	4043
3378	4029
3378	4030
3378	4031
3378	4032
3378	4033
3379	4664
3379	4665
3379	4666
3379	4667
3379	4668
3379	4669
3380	4201
3380	4202
3380	4203
3380	4204
3380	4205
3381	4207
3381	4208
3381	4209
3382	4596
3382	4597
3383	4621
3383	4622
3384	4187
3384	4188
3385	4651
3385	4652
3385	4653
3385	4654
3385	4655
3385	4656
3386	4694
3387	4499
3387	4500
3387	4501
3388	4150
3388	4151
3388	4152
3388	4153
3388	4154
3389	4299
3389	4300
3389	4301
3389	4302
3390	4590
3390	4591
3390	4592
3391	4019
3391	4020
3391	4021
3391	4022
3393	4477
3393	4478
3393	4479
3393	4480
3394	4001
3395	4133
3396	4362
3396	4363
3396	4364
3396	4365
3397	3990
3398	4646
3398	4647
3399	4241
3400	4570
3400	4571
3400	4572
3400	4573
3400	4574
3401	4006
3402	4678
3402	4679
3402	4680
3403	4084
3403	4085
3404	4235
3404	4236
3404	4237
3404	4238
3404	4239
3404	4240
3405	4003
3406	4557
3407	4081
3408	4319
3408	4320
3408	4321
3408	4322
3409	4221
3409	4222
3409	4223
3409	4224
3410	4265
3410	4266
3410	4267
3410	4268
3411	4498
3411	4499
3411	4500
3412	4500
3412	4501
3412	4502
3413	4400
3413	4401
3414	4136
3414	4137
3415	4463
3415	4464
3415	4465
3416	4588
3416	4589
3416	4590
3416	4591
3416	4592
3416	4593
3417	4221
3418	4158
3418	4159
3418	4160
3418	4161
3418	4162
3419	4496
3419	4497
3419	4498
3419	4499
3419	4500
3420	4536
3420	4537
3420	4538
3420	4539
3421	4596
3421	4597
3421	4598
3421	4599
3421	4600
3422	4411
3422	4412
3422	4413
3422	4414
3422	4415
3423	4028
3423	4029
3423	4030
3424	4361
3425	4124
3426	4085
3426	4086
3426	4087
3426	4088
3426	4089
3427	4387
3427	4388
3428	4229
3428	4230
3428	4231
3428	4232
3429	4164
3429	4165
3430	4084
3431	4608
3431	4609
3431	4610
3431	4611
3431	4612
3431	4613
3432	4414
3432	4415
3433	4533
3433	4534
3433	4535
3433	4536
3433	4537
3434	4621
3435	4521
3435	4522
3436	4547
3436	4548
3437	4657
3437	4658
3437	4659
3437	4660
3438	4571
3438	4572
3438	4573
3438	4574
3439	4316
3439	4317
3439	4318
3440	4149
3440	4150
3440	4151
3440	4152
3440	4153
3441	4388
3442	4219
3442	4220
3443	4677
3443	4678
3443	4679
3443	4680
3443	4681
3444	4621
3444	4622
3444	4623
3445	4290
3445	4291
3446	4078
3446	4079
3447	4594
3447	4595
3447	4596
3447	4597
3448	4134
3448	4135
3448	4136
3448	4137
3449	4223
3449	4224
3449	4225
3450	4004
3451	4036
3451	4037
3452	4198
3452	4199
3452	4200
3452	4201
3452	4202
3453	4033
3453	4034
3453	4035
3453	4036
3454	4463
3454	4464
3454	4465
3454	4466
3455	4085
3455	4086
3455	4087
3456	4643
3457	4568
3457	4569
3458	4520
3459	4501
3460	4440
3460	4441
3460	4442
3460	4443
3461	4130
3461	4131
3461	4132
3462	4397
3462	4398
3462	4399
3463	4641
3463	4642
3464	4588
3464	4589
3464	4590
3465	4290
3465	4291
3465	4292
3465	4293
3466	4553
3466	4554
3466	4555
3467	4495
3467	4496
3467	4497
3468	4028
3468	4029
3468	4030
3468	4031
3468	4032
3468	4033
3469	4176
3469	4177
3470	4149
3470	4150
3470	4151
3470	4152
3471	4347
3471	4348
3471	4349
3472	4476
3472	4477
3472	4478
3472	4479
3473	4014
3474	4132
3474	4133
3474	4134
3474	4135
3475	4568
3475	4569
3475	4570
3476	4496
3476	4497
3477	4444
3478	4433
3479	4121
3479	4122
3479	4123
3479	4124
3480	4387
3480	4388
3480	4389
3480	4390
3480	4391
3481	4266
3481	4267
3482	4684
3482	4685
3482	4686
3482	4687
3482	4688
3482	4689
3483	4217
3483	4218
3484	4246
3484	4247
3484	4248
3485	4082
3485	4083
3485	4084
3485	4085
3485	4086
3486	4687
3487	4631
3488	4680
3488	4681
3488	4682
3488	4683
3489	4637
3490	4058
3491	4195
3491	4196
3491	4197
3491	4198
3491	4199
3491	4200
3492	4207
3493	4064
3493	4065
3493	4066
3493	4067
3493	4068
3494	4502
3494	4503
3494	4504
3495	4460
3495	4461
3495	4462
3496	4236
3496	4237
3496	4238
3496	4239
3496	4240
3497	4290
3497	4291
3497	4292
3497	4293
3498	4631
3498	4632
3498	4633
3499	4486
3499	4487
3500	4412
3500	4413
3500	4414
3500	4415
3500	4416
3500	4417
3501	4376
3502	4446
3502	4447
3503	4091
3503	4092
3503	4093
3503	4094
3503	4095
3503	4096
3504	4252
3505	4693
3505	4694
3505	4695
3506	4175
3506	4176
3506	4177
3506	4178
3507	4608
3507	4609
3507	4610
3507	4611
3507	4612
3507	4613
3508	4349
3508	4350
3508	4351
3508	4352
3508	4353
3509	4653
3509	4654
3509	4655
3509	4656
3509	4657
3509	4658
3510	4589
3511	4123
3511	4124
3511	4125
3511	4126
3512	4516
3512	4517
3512	4518
3513	4433
3513	4434
3513	4435
3514	4322
3514	4323
3514	4324
3514	4325
3514	4326
3514	4327
3515	4280
3515	4281
3515	4282
3516	4281
3517	4462
3517	4463
3517	4464
3518	4641
3519	4099
3520	4428
3520	4429
3520	4430
3520	4431
3521	4441
3521	4442
3521	4443
3521	4444
3521	4445
3522	4304
3522	4305
3523	4380
3523	4381
3523	4382
3524	4568
3524	4569
3524	4570
3524	4571
3524	4572
3526	4197
3526	4198
3526	4199
3526	4200
3527	3980
3527	3981
3527	3982
3527	3983
3528	4069
3528	4070
3528	4071
3528	4072
3529	4629
3529	4630
3529	4631
3529	4632
3529	4633
3529	4634
3530	4532
3530	4533
3530	4534
3531	4513
3531	4514
3531	4515
3531	4516
3531	4517
3531	4518
3532	4596
3532	4597
3532	4598
3532	4599
3532	4600
3533	4298
3534	4669
3535	4467
3535	4468
3535	4469
3536	4152
3537	4327
3537	4328
3537	4329
3538	4333
3538	4334
3538	4335
3538	4336
3539	4158
3540	4107
3540	4108
3540	4109
3540	4110
3540	4111
3540	4112
3541	4457
3541	4458
3541	4459
3542	4684
3542	4685
3542	4686
3542	4687
3543	4289
3543	4290
3544	4617
3544	4618
3544	4619
3544	4620
3544	4621
3545	4205
3545	4206
3546	4001
3546	4002
3546	4003
3546	4004
3547	4521
3547	4522
3547	4523
3548	4577
3548	4578
3548	4579
3550	4305
3550	4306
3550	4307
3551	4426
3552	4683
3552	4684
3552	4685
3552	4686
3552	4687
3552	4688
3553	4472
3553	4473
3553	4474
3553	4475
3553	4476
3554	4449
3554	4450
3554	4451
3554	4452
3554	4453
3555	4232
3555	4233
3555	4234
3555	4235
3556	4073
3556	4074
3556	4075
3556	4076
3556	4077
3557	4573
3557	4574
3557	4575
3557	4576
3558	4069
3558	4070
3559	4258
3559	4259
3560	4282
3560	4283
3560	4284
3560	4285
3560	4286
3560	4287
3561	4293
3561	4294
3561	4295
3561	4296
3561	4297
3562	4346
3562	4347
3562	4348
3563	4587
3564	4461
3564	4462
3564	4463
3564	4464
3565	4684
3565	4685
3566	4316
3566	4317
3566	4318
3566	4319
3566	4320
3566	4321
3567	4582
3567	4583
3567	4584
3567	4585
3568	4512
3568	4513
3568	4514
3568	4515
3568	4516
3569	4206
3569	4207
3569	4208
3569	4209
3569	4210
3570	4224
3570	4225
3572	4325
3572	4326
3573	4577
3574	4328
3574	4329
3574	4330
3574	4331
3574	4332
3574	4333
3575	4656
3575	4657
3575	4658
3575	4659
3575	4660
3576	4066
3576	4067
3576	4068
3578	4633
3578	4634
3578	4635
3578	4636
3578	4637
3579	4005
3579	4006
3580	4566
3581	4229
3581	4230
3582	4187
3582	4188
3582	4189
3582	4190
3582	4191
3583	4402
3583	4403
3583	4404
3583	4405
3583	4406
3583	4407
3584	4172
3584	4173
3584	4174
3584	4175
3585	4293
3585	4294
3585	4295
3585	4296
3585	4297
3585	4298
3586	4235
3586	4236
3586	4237
3586	4238
3586	4239
3587	4437
3588	4053
3588	4054
3589	4206
3589	4207
3589	4208
3589	4209
3590	4443
3590	4444
3590	4445
3591	4365
3591	4366
3591	4367
3592	4079
3592	4080
3592	4081
3592	4082
3593	4137
3593	4138
3594	4418
3594	4419
3595	4403
3595	4404
3595	4405
3595	4406
3596	4054
3597	4029
3597	4030
3598	4121
3598	4122
3598	4123
3598	4124
3598	4125
3599	4492
3599	4493
3599	4494
3599	4495
3599	4496
3600	4501
3600	4502
3600	4503
3600	4504
3601	4165
3601	4166
3601	4167
3601	4168
3602	4428
3602	4429
3602	4430
3602	4431
3602	4432
3603	4114
3603	4115
3603	4116
3603	4117
3604	4248
3604	4249
3604	4250
3604	4251
3605	4535
3605	4536
3605	4537
3605	4538
3606	4588
3606	4589
3606	4590
3607	4558
3607	4559
3607	4560
3607	4561
3608	4160
3608	4161
3608	4162
3608	4163
3609	4350
3609	4351
3609	4352
3610	4076
3610	4077
3610	4078
3610	4079
3611	4328
3611	4329
3612	4295
3612	4296
3612	4297
3612	4298
3612	4299
3612	4300
3613	4685
3613	4686
3613	4687
3613	4688
3613	4689
3614	4355
3615	4674
3616	4236
3616	4237
3617	4578
3618	4461
3618	4462
3618	4463
3618	4464
3618	4465
3619	4116
3621	4136
3621	4137
3621	4138
3621	4139
3621	4140
3621	4141
3622	4130
3623	4292
3623	4293
3623	4294
3624	4684
3624	4685
3624	4686
3624	4687
3624	4688
3624	4689
3625	4490
3625	4491
3625	4492
3625	4493
3625	4494
3626	4405
3627	4328
3627	4329
3627	4330
3627	4331
3627	4332
3628	4611
3628	4612
3628	4613
3628	4614
3628	4615
3629	4577
3629	4578
3629	4579
3629	4580
3629	4581
3630	4307
3630	4308
3630	4309
3630	4310
3630	4311
3631	4146
3631	4147
3632	4080
3633	4692
3633	4693
3633	4694
3633	4695
3633	4696
3634	4282
3634	4283
3634	4284
3634	4285
3634	4286
3635	4322
3635	4323
3635	4324
3635	4325
3635	4326
3635	4327
3636	4606
3636	4607
3636	4608
3637	4348
3637	4349
3637	4350
3637	4351
3637	4352
3638	4297
3638	4298
3638	4299
3638	4300
3639	4553
3639	4554
3639	4555
3639	4556
3640	4100
3640	4101
3641	4221
3641	4222
3641	4223
3641	4224
3642	4614
3642	4615
3642	4616
3642	4617
3643	4132
3643	4133
3643	4134
3643	4135
3643	4136
3643	4137
3644	4667
3644	4668
3644	4669
3644	4670
3645	4243
3646	4006
3646	4007
3646	4008
3646	4009
3646	4010
3647	4152
3647	4153
3647	4154
3647	4155
3648	4165
3648	4166
3648	4167
3648	4168
3649	4073
3649	4074
3649	4075
3649	4076
3649	4077
3651	4581
3651	4582
3652	4153
3652	4154
3652	4155
3652	4156
3652	4157
3652	4158
3653	4256
3653	4257
3653	4258
3653	4259
3653	4260
3653	4261
3654	4100
3654	4101
3654	4102
3655	4064
3655	4065
3655	4066
3656	4376
3656	4377
3656	4378
3656	4379
3657	4368
3657	4369
3657	4370
3657	4371
3658	4387
3658	4388
3658	4389
3658	4390
3659	4617
3659	4618
3659	4619
3659	4620
3659	4621
3659	4622
3660	4388
3660	4389
3660	4390
3660	4391
3660	4392
3661	4018
3661	4019
3661	4020
3661	4021
3662	4272
3663	4105
3663	4106
3663	4107
3663	4108
3663	4109
3664	4472
3664	4473
3664	4474
3664	4475
3664	4476
3665	4063
3666	4386
3666	4387
3666	4388
3667	4589
3667	4590
3668	4517
3668	4518
3669	4224
3669	4225
3671	4284
3672	4502
3672	4503
3672	4504
3673	4173
3673	4174
3673	4175
3673	4176
3673	4177
3673	4178
3674	4572
3674	4573
3674	4574
3674	4575
3674	4576
3675	4396
3675	4397
3676	4640
3676	4641
3676	4642
3677	4573
3677	4574
3677	4575
3677	4576
3678	4553
3678	4554
3678	4555
3678	4556
3678	4557
3679	4275
3680	4683
3680	4684
3680	4685
3681	4032
3682	4664
3682	4665
3682	4666
3682	4667
3682	4668
3682	4669
3683	4510
3684	4214
3685	4386
3685	4387
3685	4388
3685	4389
3685	4390
3686	4082
3686	4083
3687	4175
3688	4197
3688	4198
3688	4199
3688	4200
3688	4201
3688	4202
3689	4031
3689	4032
3689	4033
3689	4034
3690	4193
3690	4194
3690	4195
3690	4196
3690	4197
3691	4340
3691	4341
3691	4342
3691	4343
3692	4008
3692	4009
3692	4010
3692	4011
3692	4012
3693	4525
3693	4526
3693	4527
3693	4528
3694	4574
3694	4575
3695	4341
3695	4342
3695	4343
3695	4344
3696	4141
3696	4142
3696	4143
3696	4144
3697	4355
3698	4058
3698	4059
3698	4060
3698	4061
3699	4368
3699	4369
3699	4370
3699	4371
3699	4372
3699	4373
3701	4646
3701	4647
3701	4648
3702	4596
3703	4149
3703	4150
3704	4172
3704	4173
3704	4174
3704	4175
3706	4022
3706	4023
3706	4024
3707	4108
3707	4109
3707	4110
3707	4111
3707	4112
3708	4612
3708	4613
3708	4614
3709	4682
3709	4683
3709	4684
3709	4685
3709	4686
3710	4683
3710	4684
3710	4685
3711	4125
3713	4347
3713	4348
3713	4349
3713	4350
3714	4337
3714	4338
3714	4339
3714	4340
3714	4341
3714	4342
3715	4126
3715	4127
3716	4457
3717	4524
3717	4525
3717	4526
3717	4527
3718	4179
3718	4180
3718	4181
3718	4182
3718	4183
3718	4184
3719	4683
3719	4684
3720	4196
3720	4197
3720	4198
3720	4199
3721	4374
3722	4207
3722	4208
3722	4209
3722	4210
3722	4211
3722	4212
3723	4451
3724	4156
3724	4157
3724	4158
3724	4159
3724	4160
3724	4161
3725	4004
3725	4005
3725	4006
3725	4007
3726	4039
3726	4040
3726	4041
3726	4042
3727	4529
3727	4530
3728	4293
3728	4294
3728	4295
3728	4296
3729	4253
3729	4254
3729	4255
3729	4256
3730	4292
3730	4293
3730	4294
3730	4295
3731	4089
3731	4090
3731	4091
3731	4092
3731	4093
3732	4516
3732	4517
3732	4518
3732	4519
3732	4520
3733	4401
3734	4244
3734	4245
3734	4246
3735	4250
3735	4251
3736	4554
3736	4555
3737	4496
3737	4497
3737	4498
3738	4495
3738	4496
3738	4497
3738	4498
3738	4499
3739	4324
3739	4325
3739	4326
3740	4232
3740	4233
3740	4234
3740	4235
3740	4236
3741	4131
3741	4132
3742	4152
3742	4153
3742	4154
3743	4577
3743	4578
3743	4579
3743	4580
3743	4581
3744	4398
3744	4399
3744	4400
3745	4249
3745	4250
3745	4251
3746	4256
3746	4257
3746	4258
3747	4041
3747	4042
3748	4394
3748	4395
3749	4423
3749	4424
3749	4425
3749	4426
3749	4427
3750	4332
3750	4333
3750	4334
3750	4335
3750	4336
3751	4232
3751	4233
3751	4234
3752	4141
3752	4142
3752	4143
3753	4245
3753	4246
3753	4247
3754	4178
3755	4409
3755	4410
3756	4037
3756	4038
3756	4039
3756	4040
3756	4041
3757	4319
3757	4320
3758	4596
3758	4597
3760	4497
3760	4498
3760	4499
3760	4500
3760	4501
3761	4414
3761	4415
3762	4649
3762	4650
3762	4651
3762	4652
3763	4080
3763	4081
3763	4082
3764	4506
3764	4507
3765	4492
3765	4493
3765	4494
3765	4495
3766	4627
3766	4628
3766	4629
3766	4630
3766	4631
3767	4246
3767	4247
3767	4248
3768	4195
3769	4186
3769	4187
3769	4188
3770	4483
3770	4484
3770	4485
3770	4486
3770	4487
3770	4488
3771	4459
3771	4460
3772	4113
3772	4114
3772	4115
3772	4116
3772	4117
3772	4118
3773	4061
3775	4327
3775	4328
3775	4329
3775	4330
3776	4653
3777	4664
3777	4665
3777	4666
3777	4667
3778	4428
3779	4602
3779	4603
3779	4604
3779	4605
3779	4606
3780	4201
3780	4202
3780	4203
3780	4204
3781	4563
3781	4564
3782	4266
3782	4267
3783	4155
3783	4156
3783	4157
3783	4158
3783	4159
3783	4160
3784	4693
3784	4694
3784	4695
3784	4696
3785	4414
3785	4415
3785	4416
3785	4417
3786	4486
3786	4487
3786	4488
3786	4489
3786	4490
3786	4491
3787	4112
3787	4113
3787	4114
3787	4115
3788	4019
3788	4020
3788	4021
3789	4409
3790	4651
3790	4652
3790	4653
3790	4654
3790	4655
3791	4518
3792	4593
3792	4594
3792	4595
3793	4593
3794	4155
3794	4156
3794	4157
3794	4158
3794	4159
3795	4362
3796	4604
3796	4605
3796	4606
3796	4607
3796	4608
3797	4249
3797	4250
3798	4246
3798	4247
3798	4248
3798	4249
3798	4250
3798	4251
3799	4078
3799	4079
3800	4476
3800	4477
3800	4478
3801	4612
3801	4613
3801	4614
3802	4643
3802	4644
3802	4645
3802	4646
3802	4647
3802	4648
3803	4065
3803	4066
3803	4067
3803	4068
3803	4069
3804	4581
3804	4582
3804	4583
3804	4584
3804	4585
3804	4586
3805	4247
3805	4248
3805	4249
3805	4250
3806	3978
3806	3979
3807	4299
3808	4091
3808	4092
3809	4349
3809	4350
3809	4351
3809	4352
3809	4353
3809	4354
3810	4517
3810	4518
3810	4519
3810	4520
3810	4521
3810	4522
3811	4615
3811	4616
3812	4122
3812	4123
3813	4231
3813	4232
3814	4050
3814	4051
3814	4052
3814	4053
3815	4543
3815	4544
3815	4545
3816	4147
3817	4370
3817	4371
3818	4488
3818	4489
3818	4490
3818	4491
3819	4397
3819	4398
3819	4399
3819	4400
3819	4401
3819	4402
3820	4155
3820	4156
3820	4157
3820	4158
3820	4159
3820	4160
3821	4080
3821	4081
3821	4082
3822	4505
3822	4506
3822	4507
3823	4332
3823	4333
3823	4334
3823	4335
3823	4336
3825	4644
3825	4645
3825	4646
3826	4602
3826	4603
3826	4604
3826	4605
3827	4585
3827	4586
3827	4587
3828	4508
3828	4509
3828	4510
3829	4055
3829	4056
3829	4057
3829	4058
3831	4337
3832	4668
3832	4669
3833	4434
3833	4435
3833	4436
3834	4665
3834	4666
3835	4353
3836	4162
3836	4163
3836	4164
3837	4162
3837	4163
3837	4164
3837	4165
3837	4166
3839	4470
3839	4471
3839	4472
3839	4473
3839	4474
3839	4475
3840	4371
3841	4252
3841	4253
3841	4254
3841	4255
3841	4256
3841	4257
3842	4378
3842	4379
3842	4380
3842	4381
3842	4382
3842	4383
3843	4017
3843	4018
3844	4175
3844	4176
3844	4177
3844	4178
3845	4616
3845	4617
3845	4618
3845	4619
3845	4620
3845	4621
3847	4539
3847	4540
3847	4541
3847	4542
3847	4543
3848	4343
3848	4344
3848	4345
3848	4346
3849	4483
3849	4484
3849	4485
3850	4477
3850	4478
3850	4479
3851	4519
3851	4520
3851	4521
3852	4080
3852	4081
3852	4082
3852	4083
3852	4084
3852	4085
3853	4006
3853	4007
3853	4008
3853	4009
3853	4010
3853	4011
3854	4562
3854	4563
3855	4493
3855	4494
3855	4495
3855	4496
3855	4497
3855	4498
3856	4292
3856	4293
3856	4294
3856	4295
3856	4296
3856	4297
3857	4052
3857	4053
3857	4054
3857	4055
3858	4691
3858	4692
3858	4693
3858	4694
3858	4695
3858	4696
3859	4330
3859	4331
3859	4332
3860	4515
3860	4516
3861	4195
3861	4196
3861	4197
3861	4198
3861	4199
3862	4346
3863	4002
3863	4003
3864	4370
3864	4371
3864	4372
3864	4373
3865	4169
3865	4170
3865	4171
3866	4084
3866	4085
3866	4086
3868	4414
3868	4415
3868	4416
3868	4417
3868	4418
3868	4419
3869	4323
3869	4324
3869	4325
3869	4326
3870	4274
3870	4275
3870	4276
3870	4277
3871	4184
3871	4185
3872	4212
3872	4213
3872	4214
3872	4215
3872	4216
3873	4278
3873	4279
3874	4393
3874	4394
3874	4395
3874	4396
3874	4397
3874	4398
3875	4650
3875	4651
3875	4652
3875	4653
3875	4654
3875	4655
3876	4327
3876	4328
3876	4329
3876	4330
3876	4331
3877	4361
3877	4362
3877	4363
3877	4364
3877	4365
3877	4366
3878	4418
3878	4419
3878	4420
3878	4421
3879	4569
3879	4570
3879	4571
3880	4374
3880	4375
3880	4376
3881	4318
3882	4537
3882	4538
3882	4539
3882	4540
3883	4362
3883	4363
3883	4364
3883	4365
3883	4366
3884	4491
3884	4492
3884	4493
3884	4494
3884	4495
3885	4537
3885	4538
3885	4539
3885	4540
3885	4541
3886	4207
3886	4208
3886	4209
3886	4210
3886	4211
3887	4658
3887	4659
3887	4660
3887	4661
3887	4662
3887	4663
3888	4355
3889	4373
3889	4374
3889	4375
3889	4376
3889	4377
3889	4378
3890	4319
3890	4320
3890	4321
3890	4322
3891	4032
3892	4328
3892	4329
3892	4330
3892	4331
3892	4332
3893	4522
3894	4382
3894	4383
3895	4449
3895	4450
3895	4451
3896	4630
3896	4631
3896	4632
3896	4633
3896	4634
3896	4635
3897	4451
3897	4452
3897	4453
3897	4454
3897	4455
3898	4088
3899	4465
3900	4038
3900	4039
3900	4040
3900	4041
3901	4546
3901	4547
3901	4548
3901	4549
3901	4550
3901	4551
3902	4016
3902	4017
3902	4018
3902	4019
3903	4669
3904	4411
3904	4412
3905	4064
3905	4065
3905	4066
3905	4067
3906	4664
3906	4665
3906	4666
3906	4667
3907	4352
3909	4659
3910	4411
3910	4412
3910	4413
3911	4272
3911	4273
3911	4274
3911	4275
3911	4276
3911	4277
3913	4111
3913	4112
3913	4113
3913	4114
3913	4115
3913	4116
3914	4598
3915	4286
3915	4287
3915	4288
3916	4174
3916	4175
3916	4176
3917	4293
3918	4056
3918	4057
3918	4058
3919	4062
3919	4063
3919	4064
3919	4065
3920	4293
3920	4294
3920	4295
3920	4296
3921	4078
3921	4079
3921	4080
3921	4081
3922	4334
3922	4335
3922	4336
3923	4211
3924	4458
3924	4459
3924	4460
3925	4612
3925	4613
3925	4614
3925	4615
3925	4616
3925	4617
3926	4505
3926	4506
3926	4507
3926	4508
3927	4409
3928	4138
3928	4139
3928	4140
3928	4141
3928	4142
3930	4112
3930	4113
3930	4114
3930	4115
3931	4688
3931	4689
3931	4690
3931	4691
3931	4692
3932	4590
3932	4591
3932	4592
3932	4593
3932	4594
3932	4595
3933	4249
3934	4022
3934	4023
3934	4024
3935	4622
3936	4413
3936	4414
3936	4415
3936	4416
3937	4121
3937	4122
3937	4123
3937	4124
3938	4466
3938	4467
3938	4468
3939	4511
3939	4512
3939	4513
3939	4514
3940	4319
3940	4320
3940	4321
3940	4322
3941	4645
3941	4646
3942	4596
3942	4597
3943	4447
3943	4448
3943	4449
3943	4450
3943	4451
3943	4452
3944	4043
3944	4044
3944	4045
3944	4046
3945	4136
3945	4137
3945	4138
3945	4139
3946	4571
3946	4572
3946	4573
3946	4574
3946	4575
3947	4493
3947	4494
3947	4495
3947	4496
3947	4497
3947	4498
3948	4136
3948	4137
3949	4556
3949	4557
3949	4558
3949	4559
3949	4560
3950	4212
3951	4582
3951	4583
3951	4584
3952	4620
3952	4621
3952	4622
3953	4100
3953	4101
3953	4102
3953	4103
3954	4556
3954	4557
3954	4558
3954	4559
3954	4560
3954	4561
3955	4348
3955	4349
3955	4350
3955	4351
3955	4352
3955	4353
3956	4437
3956	4438
3956	4439
3956	4440
3957	4393
3957	4394
3957	4395
3957	4396
3957	4397
3958	4538
3958	4539
3958	4540
3959	4158
3959	4159
3959	4160
3959	4161
3959	4162
3959	4163
3960	4363
3960	4364
3960	4365
3960	4366
3960	4367
3960	4368
3961	4381
3961	4382
3962	4374
3962	4375
3962	4376
3962	4377
3962	4378
3962	4379
3963	4013
3963	4014
3963	4015
3963	4016
3963	4017
3964	4079
3965	4083
3965	4084
3965	4085
3965	4086
3965	4087
3965	4088
3966	4622
3967	4467
3967	4468
3967	4469
3967	4470
3967	4471
3967	4472
3968	4363
3968	4364
3968	4365
3969	4475
3969	4476
3970	4307
3970	4308
3970	4309
3970	4310
3970	4311
3971	4375
3971	4376
3971	4377
3971	4378
3971	4379
3971	4380
3972	4673
3972	4674
3972	4675
3972	4676
3972	4677
3972	4678
3973	4207
3973	4208
3973	4209
3974	4170
3974	4171
3974	4172
3974	4173
3974	4174
3975	4103
3975	4104
3975	4105
3975	4106
3975	4107
3975	4108
3976	4039
3976	4040
3977	4663
3977	4664
3977	4665
3978	4415
3978	4416
3979	4297
3979	4298
3979	4299
3979	4300
3979	4301
3979	4302
3980	4064
3981	4605
3981	4606
3982	4060
3982	4061
3982	4062
3982	4063
3982	4064
3982	4065
3983	4635
3983	4636
3983	4637
3984	4077
3985	4466
3985	4467
3985	4468
3985	4469
3985	4470
3986	4046
3986	4047
3986	4048
3987	4052
3987	4053
3987	4054
3987	4055
3988	4077
3988	4078
3989	4322
3989	4323
3990	4270
3990	4271
3990	4272
3990	4273
3990	4274
3990	4275
3991	4482
3991	4483
3992	4058
3993	4533
3993	4534
3993	4535
3994	4314
3994	4315
3995	4092
3996	4172
3996	4173
3996	4174
3996	4175
3997	4202
3998	4601
3998	4602
3998	4603
3999	4339
4000	4077
4000	4078
4000	4079
4000	4080
4001	4279
4001	4280
4001	4281
4001	4282
4002	4586
4002	4587
4002	4588
4002	4589
4003	4636
4003	4637
4003	4638
4003	4639
4003	4640
4003	4641
4004	4363
4004	4364
4004	4365
4004	4366
4004	4367
4005	4061
4005	4062
4005	4063
4006	4356
4007	4315
4008	4122
4008	4123
4009	4530
4009	4531
4009	4532
4009	4533
4009	4534
4010	4154
4010	4155
4010	4156
4010	4157
4010	4158
4010	4159
4011	4111
4011	4112
4011	4113
4011	4114
4012	4009
4012	4010
4012	4011
4012	4012
4013	4385
4013	4386
4013	4387
4014	4414
4014	4415
4014	4416
4015	4534
4015	4535
4015	4536
4015	4537
4015	4538
4016	4482
4016	4483
4017	4228
4017	4229
4018	4038
4018	4039
4018	4040
4018	4041
4018	4042
4018	4043
4019	4205
4019	4206
4020	4499
4020	4500
4020	4501
4020	4502
4020	4503
4020	4504
4021	4142
4021	4143
4021	4144
4022	4583
4022	4584
4022	4585
4022	4586
4023	4634
4023	4635
4023	4636
4023	4637
4023	4638
4023	4639
4024	4662
4024	4663
4024	4664
4025	4052
4025	4053
4025	4054
4025	4055
4025	4056
4026	4142
4026	4143
4026	4144
4027	4041
4027	4042
4027	4043
4028	4630
4029	4125
4029	4126
4029	4127
4029	4128
4029	4129
4029	4130
4031	4569
4031	4570
4032	4459
4032	4460
4032	4461
4032	4462
4032	4463
4032	4464
4033	4233
4033	4234
4033	4235
4034	4176
4035	4607
4035	4608
4035	4609
4035	4610
4035	4611
4036	4113
4036	4114
4037	4660
4037	4661
4038	4176
4039	4371
4039	4372
4039	4373
4039	4374
4039	4375
4039	4376
4040	4371
4040	4372
4041	4313
4042	4577
4042	4578
4042	4579
4042	4580
4042	4581
4043	4611
4045	3978
4046	4322
4046	4323
4046	4324
4046	4325
4046	4326
4046	4327
4047	4594
4047	4595
4047	4596
4047	4597
4047	4598
4047	4599
4048	4325
4048	4326
4048	4327
4048	4328
4049	4461
4049	4462
4049	4463
4049	4464
4050	4104
4050	4105
4050	4106
4050	4107
4050	4108
4050	4109
4051	4518
4051	4519
4051	4520
4051	4521
4051	4522
4051	4523
4052	4293
4053	4177
4054	4436
4055	4434
4055	4435
4055	4436
4055	4437
4056	4328
4056	4329
4057	4039
4057	4040
4057	4041
4057	4042
4057	4043
4058	4539
4059	4203
4059	4204
4059	4205
4060	4274
4060	4275
4060	4276
4060	4277
4060	4278
4061	4223
4061	4224
4061	4225
4061	4226
4062	4116
4062	4117
4062	4118
4063	4118
4064	4405
4064	4406
4065	4106
4065	4107
4065	4108
4065	4109
4065	4110
4066	4348
4067	4115
4067	4116
4067	4117
4067	4118
4067	4119
4067	4120
4068	4139
4068	4140
4068	4141
4069	4679
4069	4680
4069	4681
4069	4682
4069	4683
4070	4679
4070	4680
4070	4681
4070	4682
4071	4145
4071	4146
4071	4147
4071	4148
4072	4134
4072	4135
4072	4136
4072	4137
4072	4138
4072	4139
4073	4036
4073	4037
4073	4038
4074	4077
4078	3980
4078	3981
4078	3982
4078	3983
4078	3984
4079	4184
4079	4185
4079	4186
4080	4244
4080	4245
4081	4212
4081	4213
4082	4289
4082	4290
4083	4035
4083	4036
4083	4037
4083	4038
4083	4039
4083	4040
4084	4074
4084	4075
4084	4076
4084	4077
4084	4078
4084	4079
4085	4571
4086	4665
4086	4666
4086	4667
4087	4447
4087	4448
4087	4449
4087	4450
4089	4424
4089	4425
4090	4319
4090	4320
4090	4321
4090	4322
4090	4323
4090	4324
4091	4270
4091	4271
4091	4272
4091	4273
4091	4274
4091	4275
4092	4450
4092	4451
4093	4668
4093	4669
4093	4670
4094	4567
4095	4614
4095	4615
4095	4616
4096	4151
4096	4152
4096	4153
4096	4154
4096	4155
4096	4156
4097	4518
4097	4519
4097	4520
4097	4521
4098	4341
4098	4342
4098	4343
4098	4344
4099	4453
4099	4454
4099	4455
4100	4043
4100	4044
4100	4045
4100	4046
4100	4047
4100	4048
4101	4300
4102	4044
4102	4045
4102	4046
4102	4047
4102	4048
4103	4122
4103	4123
4103	4124
4104	4447
4104	4448
4104	4449
4105	4338
4105	4339
4105	4340
4105	4341
4105	4342
4105	4343
4106	4626
4106	4627
4106	4628
4107	4486
4107	4487
4108	4309
4108	4310
4108	4311
4108	4312
4109	4236
4109	4237
4109	4238
4109	4239
4109	4240
4110	4530
4111	4412
4111	4413
4112	4034
4112	4035
4113	4519
4113	4520
4113	4521
4114	4448
4115	4563
4115	4564
4116	4077
4117	4008
4117	4009
4117	4010
4118	4053
4118	4054
4118	4055
4119	4333
4120	4451
4120	4452
4121	4559
4121	4560
4121	4561
4122	4345
4123	4228
4123	4229
4123	4230
4123	4231
4124	4027
4124	4028
4124	4029
4125	4081
4125	4082
4125	4083
4126	4253
4126	4254
4127	4621
4128	4363
4128	4364
4129	4377
4129	4378
4130	4409
4130	4410
4130	4411
4131	4588
4131	4589
4131	4590
4131	4591
4131	4592
4132	4608
4132	4609
4132	4610
4133	4130
4133	4131
4133	4132
4134	4493
4134	4494
4134	4495
4134	4496
4135	4037
4135	4038
4136	4616
4136	4617
4136	4618
4137	4463
4137	4464
4137	4465
4137	4466
4137	4467
4138	4028
4138	4029
4138	4030
4138	4031
4138	4032
4139	4228
4139	4229
4139	4230
4139	4231
4139	4232
4140	4354
4140	4355
4140	4356
4140	4357
4141	4148
4141	4149
4141	4150
4141	4151
4141	4152
4141	4153
4142	4129
4143	4290
4143	4291
4143	4292
4143	4293
4144	4466
4144	4467
4144	4468
4145	4577
4145	4578
4145	4579
4145	4580
4145	4581
4145	4582
4146	4067
4147	4138
4147	4139
4148	4005
4149	4087
4149	4088
4150	4332
4150	4333
4151	4591
4151	4592
4152	4445
4152	4446
4152	4447
4152	4448
4152	4449
4153	4151
4153	4152
4153	4153
4153	4154
4153	4155
4154	4549
4154	4550
4155	4390
4156	4186
4156	4187
4156	4188
4156	4189
4156	4190
4156	4191
4157	4227
4157	4228
4157	4229
4157	4230
4157	4231
4158	4436
4159	4078
4159	4079
4159	4080
4159	4081
4160	4116
4161	4484
4161	4485
4161	4486
4161	4487
4161	4488
4161	4489
4162	4223
4162	4224
4162	4225
4162	4226
4162	4227
4162	4228
4163	4307
4163	4308
4163	4309
4163	4310
4163	4311
4164	4405
4164	4406
4164	4407
4164	4408
4165	4319
4165	4320
4165	4321
4165	4322
4165	4323
4165	4324
4167	4037
4168	4396
4169	4334
4169	4335
4170	4037
4171	4178
4171	4179
4171	4180
4171	4181
4171	4182
4171	4183
4172	4137
4172	4138
4173	4374
4174	4495
4174	4496
4175	4680
4175	4681
4175	4682
4176	4637
4176	4638
4176	4639
4176	4640
4176	4641
4177	4122
4177	4123
4177	4124
4178	4137
4178	4138
4178	4139
4178	4140
4178	4141
4178	4142
4179	4236
4179	4237
4180	4587
4180	4588
4180	4589
4180	4590
4180	4591
4181	4445
4182	4572
4183	4547
4184	4322
4184	4323
4185	4489
4185	4490
4185	4491
4186	4424
4186	4425
4186	4426
4186	4427
4186	4428
4187	4413
4187	4414
4187	4415
4187	4416
4188	4279
4188	4280
4188	4281
4189	4466
4190	4043
4190	4044
4191	4318
4191	4319
4191	4320
4192	4563
4192	4564
4192	4565
4192	4566
4193	4278
4193	4279
4193	4280
4193	4281
4193	4282
4193	4283
4194	4165
4194	4166
4195	4049
4196	4409
4196	4410
4196	4411
4196	4412
4196	4413
4196	4414
4197	4619
4198	4361
4199	4521
4199	4522
4199	4523
4199	4524
4200	4042
4200	4043
4200	4044
4201	4618
4201	4619
4201	4620
4201	4621
4202	4225
4202	4226
4203	4156
4203	4157
4203	4158
4203	4159
4203	4160
4203	4161
4204	4044
4204	4045
4204	4046
4205	4398
4205	4399
4205	4400
4205	4401
4205	4402
4205	4403
4206	4135
4206	4136
4206	4137
4206	4138
4206	4139
4206	4140
4207	4347
4207	4348
4207	4349
4207	4350
4207	4351
4207	4352
4208	4693
4208	4694
4209	4630
4209	4631
4210	4692
4210	4693
4211	4546
4211	4547
4212	4178
4213	4061
4213	4062
4213	4063
4213	4064
4213	4065
4215	4542
4215	4543
4216	4149
4216	4150
4216	4151
4216	4152
4216	4153
4217	4445
4217	4446
4217	4447
4217	4448
4217	4449
4218	4609
4219	4615
4219	4616
4220	4349
4220	4350
4220	4351
4221	4132
4221	4133
4222	4163
4223	4355
4223	4356
4223	4357
4223	4358
4223	4359
4224	4104
4224	4105
4225	4124
4225	4125
4225	4126
4225	4127
4225	4128
4225	4129
4226	4231
4226	4232
4226	4233
4226	4234
4226	4235
4227	4663
4227	4664
4227	4665
4227	4666
4228	4409
4228	4410
4228	4411
4228	4412
4229	4257
4229	4258
4229	4259
4229	4260
4229	4261
4229	4262
4230	4368
4230	4369
4230	4370
4230	4371
4231	4180
4231	4181
4231	4182
4231	4183
4231	4184
4231	4185
4232	4559
4232	4560
4232	4561
4232	4562
4233	4667
4234	4396
4234	4397
4234	4398
4234	4399
4234	4400
4234	4401
4235	4614
4235	4615
4235	4616
4235	4617
4235	4618
4235	4619
4236	4544
4236	4545
4236	4546
4236	4547
4236	4548
4236	4549
4237	4251
4238	4537
4239	4172
4239	4173
4239	4174
4239	4175
4239	4176
4239	4177
4240	4180
4240	4181
4240	4182
4241	4205
4242	4236
4242	4237
4242	4238
4242	4239
4242	4240
4243	4591
4243	4592
4244	4520
4245	4588
4245	4589
4245	4590
4245	4591
4245	4592
4245	4593
4246	4142
4246	4143
4246	4144
4247	4137
4247	4138
4247	4139
4248	4297
4248	4298
4248	4299
4249	4561
4250	4390
4250	4391
4250	4392
4250	4393
4250	4394
4251	4577
4251	4578
4251	4579
4251	4580
4251	4581
4251	4582
4252	4310
4252	4311
4252	4312
4253	4348
4253	4349
4253	4350
4253	4351
4254	4101
4254	4102
4254	4103
4254	4104
4255	4134
4256	4060
4256	4061
4256	4062
4256	4063
4257	4403
4258	4102
4259	4091
4259	4092
4260	4218
4261	4304
4261	4305
4261	4306
4262	4256
4263	4435
4263	4436
4263	4437
4264	4539
4264	4540
4264	4541
4265	4193
4266	4396
4266	4397
4266	4398
4266	4399
4267	4138
4267	4139
4267	4140
4267	4141
4267	4142
4268	4665
4268	4666
4268	4667
4268	4668
4269	4089
4269	4090
4269	4091
4269	4092
4269	4093
4270	4281
4270	4282
4270	4283
4270	4284
4270	4285
4271	4158
4271	4159
4271	4160
4271	4161
4271	4162
4271	4163
4272	4449
4272	4450
4272	4451
4272	4452
4272	4453
4272	4454
4273	4219
4273	4220
4273	4221
4274	4434
4274	4435
4274	4436
4274	4437
4274	4438
4274	4439
4275	4637
4275	4638
4275	4639
4275	4640
4276	4649
4276	4650
4277	4651
4278	4344
4278	4345
4278	4346
4278	4347
4278	4348
4278	4349
4279	4676
4279	4677
4279	4678
4279	4679
4279	4680
4279	4681
4280	4221
4280	4222
4280	4223
4280	4224
4280	4225
4281	4518
4281	4519
4281	4520
4281	4521
4281	4522
4282	4087
4282	4088
4282	4089
4282	4090
4282	4091
4282	4092
4283	4075
4283	4076
4283	4077
4283	4078
4283	4079
4284	3992
4284	3993
4284	3994
4284	3995
4284	3996
4284	3997
4285	4423
4286	4563
4286	4564
4286	4565
4286	4566
4286	4567
4286	4568
4287	4540
4287	4541
4287	4542
4287	4543
4287	4544
4288	4097
4289	4611
4290	4244
4290	4245
4290	4246
4290	4247
4290	4248
4290	4249
4291	4496
4291	4497
4291	4498
4293	4291
4293	4292
4293	4293
4293	4294
4293	4295
4294	4563
4294	4564
4294	4565
4294	4566
4295	4184
4295	4185
4295	4186
4295	4187
4295	4188
4295	4189
4296	4603
4296	4604
4297	4193
4297	4194
4297	4195
4297	4196
4297	4197
4298	4314
4298	4315
4299	4082
4299	4083
4299	4084
4299	4085
4299	4086
4299	4087
4300	4196
4300	4197
4300	4198
4300	4199
4300	4200
4301	4668
4301	4669
4302	4654
4302	4655
4302	4656
4304	4580
4304	4581
4304	4582
4306	4687
4306	4688
4307	4690
4307	4691
4307	4692
4307	4693
4307	4694
4307	4695
4308	3995
4308	3996
4309	4689
4309	4690
4309	4691
4309	4692
4309	4693
4309	4694
4310	4450
4310	4451
4310	4452
4310	4453
4310	4454
4310	4455
4311	4377
4311	4378
4311	4379
4312	4483
4312	4484
4313	4409
4313	4410
4313	4411
4314	4513
4314	4514
4314	4515
4315	4309
4315	4310
4315	4311
4315	4312
4316	3979
4316	3980
4316	3981
4316	3982
\.


--
-- Data for Name: CourseSchedule; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."CourseSchedule" (venue_id, slot_id, occupied) FROM stdin;
102	4185	f
102	4078	f
102	4666	f
102	4075	f
102	4301	f
102	4128	f
102	4430	f
102	4640	f
103	4463	f
103	4240	f
103	4428	f
103	4025	f
103	4118	f
103	4404	f
103	4620	f
103	4486	f
104	4547	f
104	4560	f
104	4662	f
104	4320	f
104	4463	f
104	3988	f
104	4344	f
104	4392	f
105	4299	f
105	4287	f
105	4513	f
105	4462	f
105	4119	f
105	4280	f
105	4637	f
105	4573	f
106	4191	f
106	4308	f
106	4457	f
106	4632	f
106	4461	f
106	4696	f
106	4126	f
106	4096	f
107	4665	f
107	4058	f
107	4217	f
107	4584	f
107	4398	f
107	4012	f
107	4037	f
107	4640	f
108	4482	f
108	4511	f
108	4677	f
108	4020	f
108	4675	f
108	4669	f
108	4429	f
108	4688	f
109	4245	f
109	4111	f
109	4591	f
109	4212	f
109	4283	f
109	4300	f
109	4277	f
109	4622	f
110	4265	f
110	3978	f
110	4507	f
110	4284	f
110	4347	f
110	4228	f
110	4308	f
110	4625	f
111	4193	f
111	4671	f
111	4694	f
111	4180	f
111	4689	f
111	4257	f
111	4646	f
111	4334	f
112	4155	f
112	4682	f
112	4432	f
112	4003	f
112	4374	f
112	4406	f
112	4288	f
112	4313	f
113	4342	f
113	4095	f
113	4682	f
113	3990	f
113	4013	f
113	4500	f
113	3985	f
113	4006	f
114	4444	f
114	4556	f
114	4008	f
114	4557	f
114	4032	f
114	4407	f
114	4210	f
114	4493	f
115	4029	f
115	4569	f
115	4134	f
115	4025	f
115	4165	f
115	4161	f
115	4627	f
115	4476	f
116	4489	f
116	4381	f
116	4040	f
116	4344	f
116	4221	f
116	4267	f
116	4559	f
116	4458	f
117	4582	f
117	4473	f
117	4157	f
117	4127	f
117	4223	f
117	4438	f
117	4288	f
117	4049	f
118	4144	f
118	4607	f
118	4591	f
118	4187	f
118	4213	f
118	4167	f
118	4453	f
118	4209	f
119	4449	f
119	4688	f
119	4268	f
119	4435	f
119	4059	f
119	4679	f
119	4477	f
119	4046	f
120	4533	f
120	4401	f
120	4459	f
120	4429	f
120	4527	f
120	4036	f
120	4142	f
120	4635	f
121	4549	f
121	4158	f
121	4119	f
121	4118	f
121	4215	f
121	4176	f
121	4027	f
121	4424	f
\.


--
-- Data for Name: NotificationList; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."NotificationList" (notification_id, user_id, venue_id, booking_time, venue_name, reason, created_at) FROM stdin;
5	68003702	112	["2026-12-25 08:30:00","2026-12-25 10:30:00")	Venue_can	GROUP_DISPLACE	2026-12-04 16:12:47.541283
\.


--
-- Data for Name: ResourceType; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."ResourceType" (type_id, type_name, duration_limited, course_conflict) FROM stdin;
56	general	f	f
57	sing	f	t
58	so	f	f
59	medical	t	f
60	executive	f	f
61	both	t	f
62	analysis	f	f
63	upon	f	f
\.


--
-- Data for Name: SlotInventory; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."SlotInventory" (venue_id, slot_id, booked_count, capacity) FROM stdin;
102	3977	0	19
102	3978	0	19
102	3979	0	19
102	3980	0	19
102	3981	0	19
102	3982	0	19
102	3983	0	19
102	3984	0	19
102	3985	0	19
102	3986	0	19
102	3987	0	19
102	3988	0	19
102	3989	0	19
102	3990	0	19
102	3991	0	19
102	3992	0	19
102	3993	0	19
102	3994	0	19
102	3995	0	19
102	3996	0	19
102	3997	0	19
102	3998	0	19
102	3999	0	19
102	4000	0	19
102	4001	0	19
102	4002	0	19
102	4003	0	19
102	4004	0	19
102	4005	0	19
102	4006	0	19
102	4007	0	19
102	4008	0	19
102	4009	0	19
102	4010	0	19
102	4011	0	19
102	4012	0	19
102	4013	0	19
102	4014	0	19
102	4015	0	19
102	4016	0	19
102	4017	0	19
102	4018	0	19
102	4019	0	19
102	4020	0	19
102	4021	0	19
102	4022	0	19
102	4023	0	19
102	4024	0	19
102	4025	0	19
102	4026	0	19
102	4027	0	19
102	4028	0	19
102	4029	0	19
102	4030	0	19
102	4031	0	19
102	4032	0	19
102	4033	0	19
102	4034	0	19
102	4035	0	19
102	4036	0	19
102	4037	0	19
102	4038	0	19
102	4039	0	19
102	4040	0	19
102	4041	0	19
102	4042	0	19
102	4043	0	19
102	4044	0	19
102	4045	0	19
102	4046	0	19
102	4047	0	19
102	4048	0	19
102	4049	0	19
102	4050	0	19
102	4051	0	19
102	4052	0	19
102	4053	0	19
102	4054	0	19
102	4055	0	19
102	4056	0	19
102	4057	0	19
102	4058	0	19
102	4059	0	19
102	4060	0	19
102	4061	0	19
102	4062	0	19
102	4063	0	19
102	4064	0	19
102	4065	0	19
102	4066	0	19
102	4067	0	19
102	4068	0	19
102	4069	0	19
102	4070	0	19
102	4071	0	19
102	4072	0	19
102	4073	0	19
102	4074	0	19
102	4075	0	19
102	4076	0	19
102	4077	0	19
102	4078	0	19
102	4079	0	19
102	4080	0	19
102	4081	0	19
102	4082	0	19
102	4083	0	19
102	4084	0	19
102	4085	0	19
102	4086	0	19
102	4087	0	19
102	4088	0	19
102	4089	0	19
102	4090	0	19
102	4091	0	19
102	4092	0	19
102	4093	0	19
102	4094	0	19
102	4095	0	19
102	4096	0	19
102	4097	0	19
102	4098	0	19
102	4099	0	19
102	4100	0	19
102	4101	0	19
102	4102	0	19
102	4103	0	19
102	4104	0	19
102	4105	0	19
102	4106	0	19
102	4107	0	19
102	4108	0	19
102	4109	0	19
102	4110	0	19
102	4111	0	19
102	4112	0	19
102	4113	0	19
102	4114	0	19
102	4115	0	19
102	4116	0	19
102	4117	0	19
102	4118	0	19
102	4119	0	19
102	4120	0	19
102	4121	0	19
102	4122	0	19
102	4123	0	19
102	4124	0	19
102	4125	0	19
102	4126	0	19
102	4127	0	19
102	4128	0	19
102	4129	0	19
102	4130	0	19
102	4131	0	19
102	4132	0	19
102	4133	0	19
102	4134	0	19
102	4135	0	19
102	4136	0	19
102	4137	0	19
102	4138	0	19
102	4139	0	19
102	4140	0	19
102	4141	0	19
102	4142	0	19
102	4143	0	19
102	4144	0	19
102	4145	0	19
102	4146	0	19
102	4147	0	19
102	4148	0	19
102	4149	0	19
102	4150	0	19
102	4151	0	19
102	4152	0	19
102	4153	0	19
102	4154	0	19
102	4161	0	19
102	4162	0	19
102	4163	0	19
102	4164	0	19
102	4165	0	19
102	4166	0	19
102	4167	0	19
102	4168	0	19
102	4169	0	19
102	4170	0	19
102	4171	0	19
102	4172	0	19
102	4173	0	19
102	4174	0	19
102	4175	0	19
102	4176	0	19
102	4177	0	19
102	4178	0	19
102	4179	0	19
102	4180	0	19
102	4181	0	19
102	4182	0	19
102	4183	0	19
102	4184	0	19
102	4185	0	19
102	4186	0	19
102	4187	0	19
102	4188	0	19
102	4189	0	19
102	4190	0	19
102	4191	0	19
102	4192	0	19
102	4193	0	19
102	4194	0	19
102	4195	0	19
102	4196	0	19
102	4197	0	19
102	4198	0	19
102	4199	0	19
102	4200	0	19
102	4201	0	19
102	4202	0	19
102	4203	0	19
102	4204	0	19
102	4205	0	19
102	4206	0	19
102	4207	0	19
102	4208	0	19
102	4209	0	19
102	4210	0	19
102	4211	0	19
102	4212	0	19
102	4213	0	19
102	4214	0	19
102	4215	0	19
102	4216	0	19
102	4217	0	19
102	4218	0	19
102	4219	0	19
102	4220	0	19
102	4221	0	19
102	4222	0	19
102	4223	0	19
102	4224	0	19
102	4225	0	19
102	4226	0	19
102	4227	0	19
102	4228	0	19
102	4229	0	19
102	4230	0	19
102	4231	0	19
102	4232	0	19
102	4233	0	19
102	4234	0	19
102	4235	0	19
102	4236	0	19
102	4237	0	19
102	4238	0	19
102	4239	0	19
102	4240	0	19
102	4241	0	19
102	4242	0	19
102	4243	0	19
102	4244	0	19
102	4245	0	19
102	4246	0	19
102	4247	0	19
102	4248	0	19
102	4249	0	19
102	4250	0	19
102	4251	0	19
102	4252	0	19
102	4253	0	19
102	4254	0	19
102	4255	0	19
102	4256	0	19
102	4257	0	19
102	4258	0	19
102	4259	0	19
102	4260	0	19
102	4261	0	19
102	4262	0	19
102	4263	0	19
102	4264	0	19
102	4265	0	19
102	4266	0	19
102	4267	0	19
102	4268	0	19
102	4269	0	19
102	4270	0	19
102	4271	0	19
102	4272	0	19
102	4273	0	19
102	4274	0	19
102	4275	0	19
102	4276	0	19
102	4277	0	19
102	4278	0	19
102	4279	0	19
102	4280	0	19
102	4281	0	19
102	4282	0	19
102	4283	0	19
102	4284	0	19
102	4285	0	19
102	4286	0	19
102	4287	0	19
102	4288	0	19
102	4289	0	19
102	4290	0	19
102	4291	0	19
102	4292	0	19
102	4293	0	19
102	4294	0	19
102	4295	0	19
102	4296	0	19
102	4297	0	19
102	4298	0	19
102	4299	0	19
102	4300	0	19
102	4301	0	19
102	4302	0	19
102	4303	0	19
102	4304	0	19
102	4305	0	19
102	4306	0	19
102	4307	0	19
102	4308	0	19
102	4309	0	19
102	4310	0	19
102	4311	0	19
102	4312	0	19
102	4313	0	19
102	4314	0	19
102	4315	0	19
102	4316	0	19
102	4317	0	19
102	4318	0	19
102	4319	0	19
102	4320	0	19
102	4321	0	19
102	4322	0	19
102	4323	0	19
102	4324	0	19
102	4325	0	19
102	4326	0	19
102	4327	0	19
102	4328	0	19
102	4329	0	19
102	4330	0	19
102	4331	0	19
102	4332	0	19
102	4333	0	19
102	4334	0	19
102	4335	0	19
102	4336	0	19
102	4337	0	19
102	4338	0	19
102	4339	0	19
102	4340	0	19
102	4341	0	19
102	4342	0	19
102	4343	0	19
102	4344	0	19
102	4345	0	19
102	4346	0	19
102	4347	0	19
102	4348	0	19
102	4349	0	19
102	4350	0	19
102	4351	0	19
102	4352	0	19
102	4353	0	19
102	4354	0	19
102	4355	0	19
102	4356	0	19
102	4357	0	19
102	4358	0	19
102	4359	0	19
102	4360	0	19
102	4361	0	19
102	4362	0	19
102	4363	0	19
102	4364	0	19
102	4365	0	19
102	4366	0	19
102	4367	0	19
102	4368	0	19
102	4369	0	19
102	4370	0	19
102	4371	0	19
102	4372	0	19
102	4373	0	19
102	4374	0	19
102	4375	0	19
102	4376	0	19
102	4377	0	19
102	4378	0	19
102	4379	0	19
102	4380	0	19
102	4381	0	19
102	4382	0	19
102	4383	0	19
102	4384	0	19
102	4385	0	19
102	4386	0	19
102	4387	0	19
102	4388	0	19
102	4389	0	19
102	4390	0	19
102	4391	0	19
102	4392	0	19
102	4393	0	19
102	4394	0	19
102	4395	0	19
102	4396	0	19
102	4397	0	19
102	4398	0	19
102	4399	0	19
102	4400	0	19
102	4401	0	19
102	4402	0	19
102	4403	0	19
102	4404	0	19
102	4405	0	19
102	4406	0	19
102	4407	0	19
102	4408	0	19
102	4409	0	19
102	4410	0	19
102	4411	0	19
102	4412	0	19
102	4413	0	19
102	4414	0	19
102	4415	0	19
102	4416	0	19
102	4417	0	19
102	4418	0	19
102	4419	0	19
102	4420	0	19
102	4421	0	19
102	4422	0	19
102	4423	0	19
102	4424	0	19
102	4425	0	19
102	4426	0	19
102	4427	0	19
102	4428	0	19
102	4429	0	19
102	4430	0	19
102	4431	0	19
102	4432	0	19
102	4433	0	19
102	4434	0	19
102	4435	0	19
102	4436	0	19
102	4437	0	19
102	4438	0	19
102	4439	0	19
102	4440	0	19
102	4441	0	19
102	4442	0	19
102	4443	0	19
102	4444	0	19
102	4445	0	19
102	4446	0	19
102	4447	0	19
102	4448	0	19
102	4449	0	19
102	4450	0	19
102	4451	0	19
102	4452	0	19
102	4453	0	19
102	4454	0	19
102	4455	0	19
102	4456	0	19
102	4457	0	19
102	4458	0	19
102	4459	0	19
102	4460	0	19
102	4461	0	19
102	4462	0	19
102	4463	0	19
102	4464	0	19
102	4465	0	19
102	4466	0	19
102	4467	0	19
102	4468	0	19
102	4469	0	19
102	4470	0	19
102	4471	0	19
102	4472	0	19
102	4473	0	19
102	4474	0	19
102	4475	0	19
102	4476	0	19
102	4477	0	19
102	4478	0	19
102	4479	0	19
102	4480	0	19
102	4481	0	19
102	4482	0	19
102	4483	0	19
102	4484	0	19
102	4485	0	19
102	4486	0	19
102	4487	0	19
102	4488	0	19
102	4489	0	19
102	4490	0	19
102	4491	0	19
102	4492	0	19
102	4493	0	19
102	4494	0	19
102	4495	0	19
102	4496	0	19
102	4497	0	19
102	4498	0	19
102	4499	0	19
102	4500	0	19
102	4501	0	19
102	4502	0	19
102	4503	0	19
102	4504	0	19
102	4505	0	19
102	4506	0	19
102	4507	0	19
102	4508	0	19
102	4509	0	19
102	4510	0	19
102	4511	0	19
102	4512	0	19
102	4513	0	19
102	4514	0	19
102	4515	0	19
102	4516	0	19
102	4517	0	19
102	4518	0	19
102	4519	0	19
102	4520	0	19
102	4521	0	19
102	4522	0	19
102	4523	0	19
102	4524	0	19
102	4525	0	19
102	4526	0	19
102	4527	0	19
102	4528	0	19
102	4529	0	19
102	4530	0	19
102	4531	0	19
102	4532	0	19
102	4533	0	19
102	4534	0	19
102	4535	0	19
102	4536	0	19
102	4537	0	19
102	4538	0	19
102	4539	0	19
102	4540	0	19
102	4541	0	19
102	4542	0	19
102	4543	0	19
102	4544	0	19
102	4545	0	19
102	4546	0	19
102	4547	0	19
102	4548	0	19
102	4549	0	19
102	4550	0	19
102	4551	0	19
102	4552	0	19
102	4553	0	19
102	4554	0	19
102	4555	0	19
102	4556	0	19
102	4557	0	19
102	4558	0	19
102	4559	0	19
102	4560	0	19
102	4561	0	19
102	4562	0	19
102	4563	0	19
102	4564	0	19
102	4565	0	19
102	4566	0	19
102	4567	0	19
102	4568	0	19
102	4569	0	19
102	4570	0	19
102	4571	0	19
102	4572	0	19
102	4573	0	19
102	4574	0	19
102	4575	0	19
102	4576	0	19
102	4577	0	19
102	4578	0	19
102	4579	0	19
102	4580	0	19
102	4581	0	19
102	4582	0	19
102	4583	0	19
102	4584	0	19
102	4585	0	19
102	4586	0	19
102	4587	0	19
102	4588	0	19
102	4589	0	19
102	4590	0	19
102	4591	0	19
102	4592	0	19
102	4593	0	19
102	4594	0	19
102	4595	0	19
102	4596	0	19
102	4597	0	19
102	4598	0	19
102	4599	0	19
102	4600	0	19
102	4601	0	19
102	4602	0	19
102	4603	0	19
102	4604	0	19
102	4605	0	19
102	4606	0	19
102	4607	0	19
102	4608	0	19
102	4609	0	19
102	4610	0	19
102	4611	0	19
102	4612	0	19
102	4613	0	19
102	4614	0	19
102	4615	0	19
102	4616	0	19
102	4617	0	19
102	4618	0	19
102	4619	0	19
102	4620	0	19
102	4621	0	19
102	4622	0	19
102	4623	0	19
102	4624	0	19
102	4625	0	19
102	4626	0	19
102	4627	0	19
102	4628	0	19
102	4629	0	19
102	4630	0	19
102	4631	0	19
102	4632	0	19
102	4633	0	19
102	4634	0	19
102	4635	0	19
102	4636	0	19
102	4637	0	19
102	4638	0	19
102	4639	0	19
102	4640	0	19
102	4641	0	19
102	4642	0	19
102	4643	0	19
102	4644	0	19
102	4645	0	19
102	4646	0	19
102	4647	0	19
102	4648	0	19
102	4649	0	19
102	4650	0	19
102	4651	0	19
102	4652	0	19
102	4659	0	19
102	4660	0	19
102	4661	0	19
102	4662	0	19
102	4663	0	19
102	4664	0	19
102	4665	0	19
102	4666	0	19
102	4667	0	19
102	4668	0	19
102	4669	0	19
102	4670	0	19
102	4671	0	19
102	4672	0	19
102	4673	0	19
102	4674	0	19
102	4675	0	19
102	4676	0	19
102	4682	0	19
102	4683	0	19
102	4684	0	19
102	4685	0	19
102	4686	0	19
102	4687	0	19
102	4688	0	19
102	4689	0	19
102	4690	0	19
102	4691	0	19
102	4692	0	19
102	4693	0	19
102	4694	0	19
102	4695	0	19
102	4696	0	19
103	3977	0	8
103	3978	0	8
103	3979	0	8
103	3980	0	8
103	3981	0	8
103	3982	0	8
103	3983	0	8
103	3984	0	8
103	3985	0	8
103	3986	0	8
103	3987	0	8
103	3988	0	8
103	3989	0	8
103	3990	0	8
103	3991	0	8
103	3992	0	8
103	3993	0	8
103	3994	0	8
103	3995	0	8
103	3996	0	8
102	4653	19	19
102	4654	19	19
102	4655	19	19
102	4656	19	19
102	4657	19	19
103	3997	0	8
103	3998	0	8
103	3999	0	8
103	4000	0	8
103	4001	0	8
103	4002	0	8
103	4003	0	8
103	4004	0	8
103	4005	0	8
103	4006	0	8
103	4007	0	8
103	4008	0	8
103	4009	0	8
103	4010	0	8
103	4011	0	8
103	4012	0	8
103	4013	0	8
103	4014	0	8
103	4015	0	8
103	4016	0	8
103	4017	0	8
103	4018	0	8
103	4019	0	8
103	4020	0	8
103	4021	0	8
103	4022	0	8
103	4023	0	8
103	4024	0	8
103	4025	0	8
103	4026	0	8
103	4027	0	8
103	4028	0	8
103	4029	0	8
103	4030	0	8
103	4031	0	8
103	4032	0	8
103	4033	0	8
103	4034	0	8
103	4035	0	8
103	4036	0	8
103	4037	0	8
103	4038	0	8
103	4039	0	8
103	4040	0	8
103	4041	0	8
103	4042	0	8
103	4043	0	8
103	4044	0	8
103	4045	0	8
103	4046	0	8
103	4047	0	8
103	4048	0	8
103	4049	0	8
103	4050	0	8
103	4051	0	8
103	4052	0	8
103	4053	0	8
103	4054	0	8
103	4055	0	8
103	4056	0	8
103	4057	0	8
103	4058	0	8
103	4059	0	8
103	4064	0	8
103	4065	0	8
103	4066	0	8
103	4067	0	8
103	4068	0	8
103	4069	0	8
103	4070	0	8
103	4071	0	8
103	4072	0	8
103	4073	0	8
103	4074	0	8
103	4075	0	8
103	4076	0	8
103	4077	0	8
103	4078	0	8
103	4079	0	8
103	4080	0	8
103	4081	0	8
103	4082	0	8
103	4083	0	8
103	4084	0	8
103	4085	0	8
103	4086	0	8
103	4087	0	8
103	4088	0	8
103	4089	0	8
103	4090	0	8
103	4091	0	8
103	4092	0	8
103	4093	0	8
103	4094	0	8
103	4095	0	8
103	4096	0	8
103	4097	0	8
103	4098	0	8
103	4099	0	8
103	4100	0	8
103	4101	0	8
103	4102	0	8
103	4103	0	8
103	4104	0	8
103	4105	0	8
103	4106	0	8
103	4107	0	8
103	4108	0	8
103	4109	0	8
103	4110	0	8
103	4111	0	8
103	4112	0	8
103	4113	0	8
103	4114	0	8
103	4115	0	8
103	4116	0	8
103	4117	0	8
103	4118	0	8
103	4119	0	8
103	4120	0	8
103	4121	0	8
103	4122	0	8
103	4123	0	8
103	4124	0	8
103	4125	0	8
103	4126	0	8
103	4127	0	8
103	4128	0	8
103	4129	0	8
103	4130	0	8
103	4131	0	8
103	4132	0	8
103	4133	0	8
103	4134	0	8
103	4135	0	8
103	4136	0	8
103	4137	0	8
103	4138	0	8
103	4139	0	8
103	4140	0	8
103	4141	0	8
103	4142	0	8
103	4143	0	8
103	4144	0	8
103	4145	0	8
103	4146	0	8
103	4147	0	8
103	4148	0	8
103	4149	0	8
103	4150	0	8
103	4151	0	8
103	4152	0	8
103	4153	0	8
103	4154	0	8
103	4155	0	8
103	4156	0	8
103	4157	0	8
103	4158	0	8
103	4159	0	8
103	4160	0	8
103	4161	0	8
103	4162	0	8
103	4163	0	8
103	4164	0	8
103	4165	0	8
103	4166	0	8
103	4167	0	8
103	4168	0	8
103	4169	0	8
103	4170	0	8
103	4171	0	8
103	4172	0	8
103	4173	0	8
103	4174	0	8
103	4175	0	8
103	4176	0	8
103	4177	0	8
103	4178	0	8
103	4179	0	8
103	4180	0	8
103	4181	0	8
103	4182	0	8
103	4183	0	8
103	4184	0	8
103	4185	0	8
103	4186	0	8
103	4187	0	8
103	4188	0	8
103	4189	0	8
103	4190	0	8
103	4191	0	8
103	4192	0	8
103	4193	0	8
103	4194	0	8
103	4195	0	8
103	4196	0	8
103	4197	0	8
103	4198	0	8
103	4199	0	8
103	4200	0	8
103	4201	0	8
103	4202	0	8
103	4203	0	8
103	4204	0	8
103	4205	0	8
103	4206	0	8
103	4207	0	8
103	4208	0	8
103	4209	0	8
103	4210	0	8
103	4211	0	8
103	4214	0	8
103	4215	0	8
103	4216	0	8
103	4217	0	8
103	4218	0	8
103	4219	0	8
103	4220	0	8
103	4221	0	8
103	4222	0	8
103	4223	0	8
103	4224	0	8
103	4225	0	8
103	4226	0	8
103	4227	0	8
103	4228	0	8
103	4229	0	8
103	4230	0	8
103	4231	0	8
103	4232	0	8
103	4233	0	8
103	4234	0	8
103	4235	0	8
103	4236	0	8
103	4237	0	8
103	4238	0	8
103	4239	0	8
103	4240	0	8
103	4241	0	8
103	4242	0	8
103	4243	0	8
103	4244	0	8
103	4245	0	8
103	4246	0	8
103	4247	0	8
103	4248	0	8
103	4249	0	8
103	4250	0	8
103	4251	0	8
103	4252	0	8
103	4253	0	8
103	4254	0	8
103	4255	0	8
103	4256	0	8
103	4257	0	8
103	4258	0	8
103	4259	0	8
103	4260	0	8
103	4261	0	8
103	4262	0	8
103	4263	0	8
103	4264	0	8
103	4265	0	8
103	4266	0	8
103	4267	0	8
103	4268	0	8
103	4269	0	8
103	4270	0	8
103	4271	0	8
103	4272	0	8
103	4273	0	8
103	4274	0	8
103	4275	0	8
103	4276	0	8
103	4277	0	8
103	4278	0	8
103	4279	0	8
103	4280	0	8
103	4281	0	8
103	4282	0	8
103	4283	0	8
103	4284	0	8
103	4285	0	8
103	4286	0	8
103	4287	0	8
103	4288	0	8
103	4289	0	8
103	4290	0	8
103	4291	0	8
103	4292	0	8
103	4294	0	8
103	4295	0	8
103	4296	0	8
103	4297	0	8
103	4298	0	8
103	4299	0	8
103	4300	0	8
103	4301	0	8
103	4302	0	8
103	4303	0	8
103	4304	0	8
103	4305	0	8
103	4306	0	8
103	4307	0	8
103	4308	0	8
103	4309	0	8
103	4310	0	8
103	4311	0	8
103	4312	0	8
103	4313	0	8
103	4314	0	8
103	4315	0	8
103	4316	0	8
103	4317	0	8
103	4318	0	8
103	4319	0	8
103	4320	0	8
103	4321	0	8
103	4322	0	8
103	4323	0	8
103	4324	0	8
103	4325	0	8
103	4326	0	8
103	4327	0	8
103	4328	0	8
103	4329	0	8
103	4330	0	8
103	4331	0	8
103	4332	0	8
103	4333	0	8
103	4334	0	8
103	4335	0	8
103	4336	0	8
103	4337	0	8
103	4338	0	8
103	4339	0	8
103	4340	0	8
103	4341	0	8
103	4342	0	8
103	4343	0	8
103	4344	0	8
103	4345	0	8
103	4346	0	8
103	4347	0	8
103	4348	0	8
103	4349	0	8
103	4350	0	8
103	4351	0	8
103	4352	0	8
103	4353	0	8
103	4354	0	8
103	4355	0	8
103	4356	0	8
103	4357	0	8
103	4358	0	8
103	4359	0	8
103	4360	0	8
103	4361	0	8
103	4362	0	8
103	4363	0	8
103	4364	0	8
103	4365	0	8
103	4366	0	8
103	4212	1	8
103	4367	0	8
103	4368	0	8
103	4369	0	8
103	4370	0	8
103	4371	0	8
103	4372	0	8
103	4373	0	8
103	4374	0	8
103	4375	0	8
103	4376	0	8
103	4377	0	8
103	4378	0	8
103	4379	0	8
103	4380	0	8
103	4381	0	8
103	4382	0	8
103	4383	0	8
103	4384	0	8
103	4385	0	8
103	4386	0	8
103	4387	0	8
103	4388	0	8
103	4389	0	8
103	4390	0	8
103	4391	0	8
103	4392	0	8
103	4393	0	8
103	4394	0	8
103	4395	0	8
103	4396	0	8
103	4397	0	8
103	4398	0	8
103	4399	0	8
103	4400	0	8
103	4401	0	8
103	4402	0	8
103	4403	0	8
103	4404	0	8
103	4405	0	8
103	4406	0	8
103	4407	0	8
103	4408	0	8
103	4409	0	8
103	4410	0	8
103	4411	0	8
103	4412	0	8
103	4413	0	8
103	4414	0	8
103	4415	0	8
103	4416	0	8
103	4417	0	8
103	4418	0	8
103	4419	0	8
103	4420	0	8
103	4421	0	8
103	4422	0	8
103	4423	0	8
103	4424	0	8
103	4425	0	8
103	4426	0	8
103	4427	0	8
103	4428	0	8
103	4429	0	8
103	4430	0	8
103	4431	0	8
103	4432	0	8
103	4433	0	8
103	4434	0	8
103	4435	0	8
103	4436	0	8
103	4437	0	8
103	4438	0	8
103	4439	0	8
103	4440	0	8
103	4441	0	8
103	4442	0	8
103	4443	0	8
103	4444	0	8
103	4445	0	8
103	4446	0	8
103	4447	0	8
103	4448	0	8
103	4449	0	8
103	4450	0	8
103	4451	0	8
103	4452	0	8
103	4453	0	8
103	4454	0	8
103	4455	0	8
103	4456	0	8
103	4457	0	8
103	4458	0	8
103	4459	0	8
103	4460	0	8
103	4461	0	8
103	4462	0	8
103	4463	0	8
103	4464	0	8
103	4465	0	8
103	4466	0	8
103	4467	0	8
103	4468	0	8
103	4469	0	8
103	4470	0	8
103	4471	0	8
103	4472	0	8
103	4473	0	8
103	4474	0	8
103	4475	0	8
103	4476	0	8
103	4477	0	8
103	4478	0	8
103	4479	0	8
103	4480	0	8
103	4481	0	8
103	4482	0	8
103	4483	0	8
103	4484	0	8
103	4485	0	8
103	4486	0	8
103	4487	0	8
103	4488	0	8
103	4489	0	8
103	4490	0	8
103	4491	0	8
103	4492	0	8
103	4493	0	8
103	4494	0	8
103	4495	0	8
103	4496	0	8
103	4497	0	8
103	4498	0	8
103	4499	0	8
103	4500	0	8
103	4501	0	8
103	4502	0	8
103	4503	0	8
103	4504	0	8
103	4505	0	8
103	4506	0	8
103	4507	0	8
103	4508	0	8
103	4509	0	8
103	4510	0	8
103	4511	0	8
103	4512	0	8
103	4513	0	8
103	4514	0	8
103	4515	0	8
103	4516	0	8
103	4517	0	8
103	4518	0	8
103	4519	0	8
103	4520	0	8
103	4521	0	8
103	4522	0	8
103	4523	0	8
103	4524	0	8
103	4525	0	8
103	4526	0	8
103	4527	0	8
103	4528	0	8
103	4529	0	8
103	4530	0	8
103	4531	0	8
103	4532	0	8
103	4533	0	8
103	4534	0	8
103	4535	0	8
103	4536	0	8
103	4537	0	8
103	4538	0	8
103	4539	0	8
103	4540	0	8
103	4541	0	8
103	4542	0	8
103	4543	0	8
103	4544	0	8
103	4545	0	8
103	4546	0	8
103	4547	0	8
103	4548	0	8
103	4549	0	8
103	4550	0	8
103	4551	0	8
103	4552	0	8
103	4553	0	8
103	4554	0	8
103	4555	0	8
103	4556	0	8
103	4557	0	8
103	4558	0	8
103	4559	0	8
103	4560	0	8
103	4561	0	8
103	4562	0	8
103	4563	0	8
103	4564	0	8
103	4565	0	8
103	4566	0	8
103	4567	0	8
103	4568	0	8
103	4569	0	8
103	4570	0	8
103	4571	0	8
103	4572	0	8
103	4573	0	8
103	4574	0	8
103	4575	0	8
103	4576	0	8
103	4577	0	8
103	4578	0	8
103	4579	0	8
103	4580	0	8
103	4581	0	8
103	4582	0	8
103	4583	0	8
103	4584	0	8
103	4585	0	8
103	4586	0	8
103	4587	0	8
103	4588	0	8
103	4589	0	8
103	4590	0	8
103	4591	0	8
103	4592	0	8
103	4593	0	8
103	4594	0	8
103	4595	0	8
103	4601	0	8
103	4602	0	8
103	4603	0	8
103	4604	0	8
103	4605	0	8
103	4606	0	8
103	4607	0	8
103	4608	0	8
103	4609	0	8
103	4610	0	8
103	4611	0	8
103	4612	0	8
103	4613	0	8
103	4614	0	8
103	4615	0	8
103	4616	0	8
103	4617	0	8
103	4618	0	8
103	4619	0	8
103	4620	0	8
103	4621	0	8
103	4622	0	8
103	4623	0	8
103	4624	0	8
103	4625	0	8
103	4626	0	8
103	4627	0	8
103	4628	0	8
103	4629	0	8
103	4630	0	8
103	4631	0	8
103	4632	0	8
103	4633	0	8
103	4634	0	8
103	4635	0	8
103	4636	0	8
103	4637	0	8
103	4638	0	8
103	4639	0	8
103	4640	0	8
103	4641	0	8
103	4642	0	8
103	4643	0	8
103	4644	0	8
103	4645	0	8
103	4646	0	8
103	4647	0	8
103	4648	0	8
103	4649	0	8
103	4650	0	8
103	4651	0	8
103	4652	0	8
103	4653	0	8
103	4654	0	8
103	4655	0	8
103	4656	0	8
103	4657	0	8
103	4658	0	8
103	4659	0	8
103	4660	0	8
103	4661	0	8
103	4662	0	8
103	4663	0	8
103	4664	0	8
103	4665	0	8
103	4666	0	8
103	4667	0	8
103	4668	0	8
103	4669	0	8
103	4670	0	8
103	4671	0	8
103	4672	0	8
103	4673	0	8
103	4674	0	8
103	4675	0	8
103	4676	0	8
103	4677	0	8
103	4678	0	8
103	4679	0	8
103	4680	0	8
103	4681	0	8
103	4682	0	8
103	4683	0	8
103	4684	0	8
103	4685	0	8
103	4686	0	8
103	4687	0	8
103	4688	0	8
103	4689	0	8
103	4690	0	8
103	4691	0	8
103	4692	0	8
103	4693	0	8
103	4694	0	8
103	4695	0	8
103	4696	0	8
104	3977	0	5
104	3978	0	5
104	3979	0	5
104	3980	0	5
104	3981	0	5
104	3982	0	5
104	3983	0	5
104	3984	0	5
104	3985	0	5
104	3986	0	5
104	3987	0	5
104	3988	0	5
104	3989	0	5
104	3990	0	5
104	3991	0	5
104	3992	0	5
104	3993	0	5
104	3994	0	5
104	3995	0	5
104	3996	0	5
104	3997	0	5
104	3998	0	5
104	3999	0	5
104	4000	0	5
104	4001	0	5
104	4002	0	5
104	4003	0	5
104	4004	0	5
104	4005	0	5
104	4006	0	5
104	4007	0	5
104	4008	0	5
104	4009	0	5
104	4010	0	5
104	4011	0	5
104	4012	0	5
104	4013	0	5
104	4014	0	5
104	4015	0	5
104	4016	0	5
104	4017	0	5
104	4018	0	5
104	4019	0	5
104	4020	0	5
104	4021	0	5
104	4022	0	5
104	4023	0	5
104	4024	0	5
104	4025	0	5
104	4026	0	5
104	4027	0	5
104	4028	0	5
104	4029	0	5
104	4030	0	5
104	4031	0	5
104	4032	0	5
104	4033	0	5
104	4034	0	5
104	4035	0	5
104	4036	0	5
104	4037	0	5
104	4038	0	5
104	4039	0	5
104	4040	0	5
104	4041	0	5
104	4042	0	5
104	4043	0	5
104	4044	0	5
104	4045	0	5
104	4046	0	5
104	4047	0	5
104	4048	0	5
104	4049	0	5
104	4050	0	5
104	4051	0	5
104	4052	0	5
104	4053	0	5
104	4054	0	5
104	4055	0	5
104	4056	0	5
104	4057	0	5
104	4058	0	5
104	4059	0	5
104	4060	0	5
104	4061	0	5
104	4062	0	5
104	4063	0	5
104	4065	0	5
104	4066	0	5
104	4067	0	5
104	4068	0	5
104	4069	0	5
104	4070	0	5
104	4071	0	5
104	4072	0	5
104	4073	0	5
104	4074	0	5
104	4075	0	5
104	4076	0	5
104	4077	0	5
104	4078	0	5
104	4079	0	5
104	4080	0	5
104	4081	0	5
104	4082	0	5
104	4083	0	5
104	4084	0	5
104	4085	0	5
104	4086	0	5
104	4087	0	5
104	4088	0	5
104	4089	0	5
104	4090	0	5
104	4091	0	5
104	4092	0	5
104	4093	0	5
104	4094	0	5
104	4095	0	5
104	4096	0	5
104	4097	0	5
104	4098	0	5
104	4099	0	5
104	4100	0	5
104	4101	0	5
104	4102	0	5
104	4103	0	5
104	4104	0	5
104	4105	0	5
104	4106	0	5
104	4107	0	5
104	4108	0	5
104	4109	0	5
104	4110	0	5
104	4111	0	5
104	4112	0	5
104	4113	0	5
104	4114	0	5
104	4115	0	5
104	4116	0	5
104	4117	0	5
104	4118	0	5
104	4119	0	5
104	4120	0	5
104	4121	0	5
104	4122	0	5
104	4123	0	5
104	4124	0	5
104	4125	0	5
104	4126	0	5
104	4127	0	5
104	4128	0	5
104	4129	0	5
104	4130	0	5
104	4131	0	5
104	4132	0	5
104	4133	0	5
104	4134	0	5
104	4135	0	5
104	4136	0	5
104	4137	0	5
104	4138	0	5
104	4139	0	5
104	4140	0	5
104	4141	0	5
104	4142	0	5
104	4143	0	5
104	4144	0	5
104	4145	0	5
104	4146	0	5
104	4147	0	5
104	4148	0	5
104	4149	0	5
104	4155	0	5
104	4156	0	5
104	4157	0	5
104	4158	0	5
104	4159	0	5
104	4160	0	5
104	4161	0	5
104	4162	0	5
104	4163	0	5
104	4166	0	5
104	4167	0	5
104	4168	0	5
104	4169	0	5
104	4170	0	5
104	4171	0	5
104	4172	0	5
104	4173	0	5
104	4174	0	5
104	4175	0	5
104	4176	0	5
104	4177	0	5
104	4178	0	5
104	4179	0	5
104	4180	0	5
104	4181	0	5
104	4182	0	5
104	4183	0	5
104	4184	0	5
104	4185	0	5
104	4186	0	5
104	4187	0	5
104	4188	0	5
104	4189	0	5
104	4190	0	5
104	4191	0	5
104	4192	0	5
104	4193	0	5
104	4194	0	5
104	4195	0	5
104	4196	0	5
104	4197	0	5
104	4198	0	5
104	4199	0	5
104	4200	0	5
104	4201	0	5
104	4164	1	5
104	4165	1	5
104	4064	5	5
104	4202	0	5
104	4203	0	5
104	4204	0	5
104	4205	0	5
104	4206	0	5
104	4207	0	5
104	4208	0	5
104	4209	0	5
104	4210	0	5
104	4211	0	5
104	4212	0	5
104	4213	0	5
104	4214	0	5
104	4215	0	5
104	4216	0	5
104	4217	0	5
104	4218	0	5
104	4219	0	5
104	4220	0	5
104	4221	0	5
104	4222	0	5
104	4223	0	5
104	4224	0	5
104	4225	0	5
104	4226	0	5
104	4227	0	5
104	4228	0	5
104	4229	0	5
104	4230	0	5
104	4231	0	5
104	4232	0	5
104	4233	0	5
104	4234	0	5
104	4235	0	5
104	4236	0	5
104	4237	0	5
104	4238	0	5
104	4239	0	5
104	4240	0	5
104	4241	0	5
104	4242	0	5
104	4243	0	5
104	4244	0	5
104	4245	0	5
104	4246	0	5
104	4247	0	5
104	4248	0	5
104	4249	0	5
104	4250	0	5
104	4251	0	5
104	4252	0	5
104	4253	0	5
104	4254	0	5
104	4255	0	5
104	4256	0	5
104	4257	0	5
104	4258	0	5
104	4259	0	5
104	4260	0	5
104	4261	0	5
104	4262	0	5
104	4263	0	5
104	4264	0	5
104	4265	0	5
104	4266	0	5
104	4267	0	5
104	4268	0	5
104	4269	0	5
104	4270	0	5
104	4271	0	5
104	4272	0	5
104	4273	0	5
104	4274	0	5
104	4275	0	5
104	4276	0	5
104	4277	0	5
104	4278	0	5
104	4279	0	5
104	4280	0	5
104	4281	0	5
104	4282	0	5
104	4283	0	5
104	4284	0	5
104	4285	0	5
104	4286	0	5
104	4287	0	5
104	4288	0	5
104	4289	0	5
104	4290	0	5
104	4291	0	5
104	4292	0	5
104	4293	0	5
104	4294	0	5
104	4295	0	5
104	4296	0	5
104	4297	0	5
104	4298	0	5
104	4299	0	5
104	4300	0	5
104	4301	0	5
104	4302	0	5
104	4303	0	5
104	4304	0	5
104	4305	0	5
104	4306	0	5
104	4307	0	5
104	4308	0	5
104	4309	0	5
104	4310	0	5
104	4311	0	5
104	4312	0	5
104	4313	0	5
104	4314	0	5
104	4315	0	5
104	4316	0	5
104	4317	0	5
104	4319	0	5
104	4320	0	5
104	4321	0	5
104	4322	0	5
104	4323	0	5
104	4324	0	5
104	4325	0	5
104	4326	0	5
104	4327	0	5
104	4328	0	5
104	4329	0	5
104	4330	0	5
104	4331	0	5
104	4332	0	5
104	4333	0	5
104	4334	0	5
104	4335	0	5
104	4336	0	5
104	4337	0	5
104	4338	0	5
104	4339	0	5
104	4340	0	5
104	4341	0	5
104	4342	0	5
104	4343	0	5
104	4344	0	5
104	4345	0	5
104	4346	0	5
104	4347	0	5
104	4352	0	5
104	4353	0	5
104	4354	0	5
104	4355	0	5
104	4356	0	5
104	4357	0	5
104	4358	0	5
104	4359	0	5
104	4360	0	5
104	4361	0	5
104	4362	0	5
104	4363	0	5
104	4364	0	5
104	4365	0	5
104	4366	0	5
104	4367	0	5
104	4368	0	5
104	4369	0	5
104	4370	0	5
104	4371	0	5
104	4372	0	5
104	4373	0	5
104	4374	0	5
104	4375	0	5
104	4376	0	5
104	4377	0	5
104	4378	0	5
104	4379	0	5
104	4380	0	5
104	4381	0	5
104	4382	0	5
104	4383	0	5
104	4384	0	5
104	4385	0	5
104	4386	0	5
104	4348	1	5
104	4387	0	5
104	4388	0	5
104	4389	0	5
104	4390	0	5
104	4391	0	5
104	4392	0	5
104	4393	0	5
104	4394	0	5
104	4395	0	5
104	4396	0	5
104	4397	0	5
104	4398	0	5
104	4399	0	5
104	4400	0	5
104	4401	0	5
104	4402	0	5
104	4403	0	5
104	4404	0	5
104	4405	0	5
104	4406	0	5
104	4407	0	5
104	4408	0	5
104	4409	0	5
104	4410	0	5
104	4411	0	5
104	4412	0	5
104	4413	0	5
104	4414	0	5
104	4415	0	5
104	4416	0	5
104	4417	0	5
104	4418	0	5
104	4419	0	5
104	4420	0	5
104	4421	0	5
104	4422	0	5
104	4423	0	5
104	4424	0	5
104	4425	0	5
104	4426	0	5
104	4427	0	5
104	4428	0	5
104	4429	0	5
104	4430	0	5
104	4431	0	5
104	4432	0	5
104	4433	0	5
104	4434	0	5
104	4435	0	5
104	4436	0	5
104	4437	0	5
104	4439	0	5
104	4440	0	5
104	4441	0	5
104	4442	0	5
104	4443	0	5
104	4444	0	5
104	4445	0	5
104	4446	0	5
104	4447	0	5
104	4448	0	5
104	4449	0	5
104	4450	0	5
104	4451	0	5
104	4452	0	5
104	4453	0	5
104	4454	0	5
104	4455	0	5
104	4456	0	5
104	4457	0	5
104	4458	0	5
104	4459	0	5
104	4460	0	5
104	4461	0	5
104	4462	0	5
104	4463	0	5
104	4464	0	5
104	4465	0	5
104	4466	0	5
104	4467	0	5
104	4468	0	5
104	4469	0	5
104	4470	0	5
104	4471	0	5
104	4472	0	5
104	4473	0	5
104	4474	0	5
104	4475	0	5
104	4476	0	5
104	4477	0	5
104	4478	0	5
104	4479	0	5
104	4480	0	5
104	4481	0	5
104	4482	0	5
104	4483	0	5
104	4484	0	5
104	4485	0	5
104	4486	0	5
104	4487	0	5
104	4488	0	5
104	4489	0	5
104	4490	0	5
104	4491	0	5
104	4492	0	5
104	4493	0	5
104	4494	0	5
104	4495	0	5
104	4496	0	5
104	4497	0	5
104	4498	0	5
104	4499	0	5
104	4500	0	5
104	4501	0	5
104	4502	0	5
104	4503	0	5
104	4504	0	5
104	4505	0	5
104	4506	0	5
104	4507	0	5
104	4508	0	5
104	4509	0	5
104	4510	0	5
104	4511	0	5
104	4512	0	5
104	4513	0	5
104	4514	0	5
104	4515	0	5
104	4516	0	5
104	4517	0	5
104	4518	0	5
104	4519	0	5
104	4520	0	5
104	4521	0	5
104	4522	0	5
104	4523	0	5
104	4524	0	5
104	4525	0	5
104	4526	0	5
104	4527	0	5
104	4528	0	5
104	4529	0	5
104	4530	0	5
104	4531	0	5
104	4532	0	5
104	4536	0	5
104	4537	0	5
104	4538	0	5
104	4539	0	5
104	4540	0	5
104	4541	0	5
104	4542	0	5
104	4543	0	5
104	4544	0	5
104	4545	0	5
104	4546	0	5
104	4547	0	5
104	4548	0	5
104	4549	0	5
104	4550	0	5
104	4551	0	5
104	4552	0	5
104	4553	0	5
104	4554	0	5
104	4555	0	5
104	4556	0	5
104	4557	0	5
104	4558	0	5
104	4559	0	5
104	4560	0	5
104	4561	0	5
104	4562	0	5
104	4563	0	5
104	4564	0	5
104	4565	0	5
104	4566	0	5
104	4567	0	5
104	4568	0	5
104	4569	0	5
104	4570	0	5
104	4533	1	5
104	4571	5	5
104	4572	0	5
104	4573	0	5
104	4574	0	5
104	4575	0	5
104	4576	0	5
104	4583	0	5
104	4584	0	5
104	4585	0	5
104	4586	0	5
104	4587	0	5
104	4588	0	5
104	4589	0	5
104	4590	0	5
104	4591	0	5
104	4592	0	5
104	4593	0	5
104	4594	0	5
104	4595	0	5
104	4596	0	5
104	4597	0	5
104	4598	0	5
104	4599	0	5
104	4600	0	5
104	4601	0	5
104	4602	0	5
104	4603	0	5
104	4604	0	5
104	4605	0	5
104	4606	0	5
104	4607	0	5
104	4608	0	5
104	4609	0	5
104	4610	0	5
104	4611	0	5
104	4612	0	5
104	4613	0	5
104	4614	0	5
104	4615	0	5
104	4616	0	5
104	4617	0	5
104	4618	0	5
104	4619	0	5
104	4620	0	5
104	4621	0	5
104	4622	0	5
104	4623	0	5
104	4624	0	5
104	4625	0	5
104	4626	0	5
104	4627	0	5
104	4628	0	5
104	4629	0	5
104	4630	0	5
104	4631	0	5
104	4632	0	5
104	4633	0	5
104	4634	0	5
104	4635	0	5
104	4636	0	5
104	4637	0	5
104	4638	0	5
104	4639	0	5
104	4640	0	5
104	4641	0	5
104	4642	0	5
104	4643	0	5
104	4644	0	5
104	4645	0	5
104	4646	0	5
104	4647	0	5
104	4648	0	5
104	4649	0	5
104	4650	0	5
104	4651	0	5
104	4652	0	5
104	4653	0	5
104	4654	0	5
104	4655	0	5
104	4656	0	5
104	4657	0	5
104	4658	0	5
104	4659	0	5
104	4660	0	5
104	4661	0	5
104	4662	0	5
104	4663	0	5
104	4664	0	5
104	4665	0	5
104	4666	0	5
104	4667	0	5
104	4668	0	5
104	4669	0	5
104	4670	0	5
104	4671	0	5
104	4672	0	5
104	4673	0	5
104	4674	0	5
104	4675	0	5
104	4676	0	5
104	4677	0	5
104	4678	0	5
104	4679	0	5
104	4680	0	5
104	4681	0	5
104	4682	0	5
104	4683	0	5
104	4684	0	5
104	4685	0	5
104	4686	0	5
104	4687	0	5
104	4688	0	5
104	4689	0	5
104	4690	0	5
104	4691	0	5
104	4692	0	5
104	4693	0	5
104	4694	0	5
104	4695	0	5
104	4696	0	5
105	3977	0	20
105	3978	0	20
105	3979	0	20
105	3980	0	20
105	3981	0	20
105	3982	0	20
105	3983	0	20
105	3984	0	20
105	3985	0	20
105	3986	0	20
105	3987	0	20
105	3988	0	20
105	3989	0	20
105	3990	0	20
105	3991	0	20
105	3992	0	20
105	3993	0	20
105	3994	0	20
105	3995	0	20
105	3996	0	20
105	3997	0	20
105	3998	0	20
105	3999	0	20
105	4000	0	20
105	4001	0	20
105	4002	0	20
105	4003	0	20
105	4004	0	20
105	4005	0	20
105	4006	0	20
105	4007	0	20
105	4008	0	20
105	4009	0	20
105	4010	0	20
105	4011	0	20
105	4012	0	20
105	4013	0	20
105	4014	0	20
105	4015	0	20
105	4016	0	20
105	4017	0	20
105	4018	0	20
105	4019	0	20
105	4020	0	20
105	4021	0	20
105	4022	0	20
105	4023	0	20
105	4024	0	20
105	4025	0	20
105	4026	0	20
105	4027	0	20
105	4028	0	20
105	4029	0	20
105	4030	0	20
105	4031	0	20
105	4032	0	20
105	4033	0	20
105	4034	0	20
105	4035	0	20
105	4036	0	20
105	4037	0	20
105	4038	0	20
105	4039	0	20
105	4040	0	20
105	4041	0	20
105	4042	0	20
105	4043	0	20
105	4044	0	20
105	4045	0	20
105	4046	0	20
105	4047	0	20
105	4048	0	20
105	4049	0	20
105	4050	0	20
105	4051	0	20
105	4052	0	20
105	4053	0	20
105	4054	0	20
105	4055	0	20
105	4056	0	20
105	4057	0	20
105	4058	0	20
105	4059	0	20
105	4060	0	20
105	4061	0	20
105	4062	0	20
105	4063	0	20
105	4064	0	20
105	4065	0	20
105	4066	0	20
105	4067	0	20
105	4068	0	20
105	4069	0	20
105	4070	0	20
105	4071	0	20
105	4072	0	20
105	4073	0	20
105	4074	0	20
105	4075	0	20
105	4076	0	20
105	4077	0	20
105	4078	0	20
105	4079	0	20
105	4080	0	20
105	4081	0	20
105	4082	0	20
105	4083	0	20
105	4084	0	20
105	4085	0	20
105	4086	0	20
105	4087	0	20
105	4088	0	20
105	4089	0	20
105	4090	0	20
105	4091	0	20
105	4092	0	20
105	4093	0	20
105	4094	0	20
105	4095	0	20
105	4096	0	20
105	4097	0	20
105	4098	0	20
105	4099	0	20
105	4100	0	20
105	4101	0	20
105	4102	0	20
105	4103	0	20
105	4104	0	20
105	4105	0	20
105	4106	0	20
105	4107	0	20
105	4108	0	20
105	4109	0	20
105	4110	0	20
105	4111	0	20
105	4112	0	20
105	4113	0	20
105	4114	0	20
105	4115	0	20
105	4116	0	20
105	4117	0	20
105	4118	0	20
105	4119	0	20
105	4120	0	20
105	4121	0	20
105	4124	0	20
105	4125	0	20
105	4126	0	20
105	4127	0	20
105	4128	0	20
105	4129	0	20
105	4130	0	20
105	4131	0	20
105	4132	0	20
105	4133	0	20
105	4134	0	20
105	4135	0	20
105	4136	0	20
105	4137	0	20
105	4138	0	20
105	4139	0	20
105	4140	0	20
105	4141	0	20
105	4142	0	20
105	4143	0	20
105	4144	0	20
105	4145	0	20
105	4146	0	20
105	4147	0	20
105	4148	0	20
105	4149	0	20
105	4150	0	20
105	4151	0	20
105	4152	0	20
105	4153	0	20
105	4154	0	20
105	4155	0	20
105	4156	0	20
105	4157	0	20
105	4158	0	20
105	4159	0	20
105	4160	0	20
105	4161	0	20
105	4162	0	20
105	4163	0	20
105	4164	0	20
105	4165	0	20
105	4166	0	20
105	4167	0	20
105	4168	0	20
105	4169	0	20
105	4170	0	20
105	4171	0	20
105	4172	0	20
105	4173	0	20
105	4174	0	20
105	4175	0	20
105	4176	0	20
105	4177	0	20
105	4178	0	20
105	4179	0	20
105	4180	0	20
105	4181	0	20
105	4182	0	20
105	4183	0	20
105	4184	0	20
105	4185	0	20
105	4186	0	20
105	4187	0	20
105	4188	0	20
105	4189	0	20
105	4190	0	20
105	4191	0	20
105	4192	0	20
105	4193	0	20
105	4194	0	20
105	4195	0	20
105	4196	0	20
105	4197	0	20
105	4198	0	20
105	4199	0	20
105	4200	0	20
105	4201	0	20
105	4202	0	20
105	4203	0	20
105	4204	0	20
105	4205	0	20
105	4206	0	20
105	4212	0	20
105	4213	0	20
105	4214	0	20
105	4215	0	20
105	4216	0	20
105	4217	0	20
105	4218	0	20
105	4219	0	20
105	4220	0	20
105	4221	0	20
105	4122	1	20
105	4123	1	20
105	4222	0	20
105	4223	0	20
105	4224	0	20
105	4225	0	20
105	4226	0	20
105	4227	0	20
105	4228	0	20
105	4229	0	20
105	4230	0	20
105	4231	0	20
105	4232	0	20
105	4233	0	20
105	4234	0	20
105	4235	0	20
105	4236	0	20
105	4237	0	20
105	4238	0	20
105	4239	0	20
105	4240	0	20
105	4241	0	20
105	4242	0	20
105	4243	0	20
105	4244	0	20
105	4245	0	20
105	4246	0	20
105	4247	0	20
105	4248	0	20
105	4249	0	20
105	4250	0	20
105	4251	0	20
105	4258	0	20
105	4259	0	20
105	4260	0	20
105	4261	0	20
105	4262	0	20
105	4263	0	20
105	4264	0	20
105	4265	0	20
105	4266	0	20
105	4267	0	20
105	4268	0	20
105	4269	0	20
105	4270	0	20
105	4271	0	20
105	4272	0	20
105	4273	0	20
105	4274	0	20
105	4275	0	20
105	4276	0	20
105	4277	0	20
105	4278	0	20
105	4279	0	20
105	4280	0	20
105	4281	0	20
105	4282	0	20
105	4283	0	20
105	4284	0	20
105	4285	0	20
105	4286	0	20
105	4287	0	20
105	4288	0	20
105	4289	0	20
105	4290	0	20
105	4291	0	20
105	4292	0	20
105	4293	0	20
105	4294	0	20
105	4295	0	20
105	4296	0	20
105	4297	0	20
105	4298	0	20
105	4299	0	20
105	4300	0	20
105	4301	0	20
105	4302	0	20
105	4303	0	20
105	4307	0	20
105	4308	0	20
105	4309	0	20
105	4310	0	20
105	4311	0	20
105	4312	0	20
105	4314	0	20
105	4315	0	20
105	4316	0	20
105	4317	0	20
105	4318	0	20
105	4319	0	20
105	4320	0	20
105	4321	0	20
105	4322	0	20
105	4323	0	20
105	4324	0	20
105	4325	0	20
105	4326	0	20
105	4327	0	20
105	4328	0	20
105	4329	0	20
105	4330	0	20
105	4331	0	20
105	4332	0	20
105	4333	0	20
105	4334	0	20
105	4335	0	20
105	4336	0	20
105	4337	0	20
105	4338	0	20
105	4339	0	20
105	4340	0	20
105	4341	0	20
105	4342	0	20
105	4343	0	20
105	4344	0	20
105	4345	0	20
105	4346	0	20
105	4347	0	20
105	4348	0	20
105	4349	0	20
105	4350	0	20
105	4351	0	20
105	4352	0	20
105	4353	0	20
105	4354	0	20
105	4355	0	20
105	4356	0	20
105	4357	0	20
105	4358	0	20
105	4359	0	20
105	4360	0	20
105	4361	0	20
105	4362	0	20
105	4363	0	20
105	4364	0	20
105	4365	0	20
105	4366	0	20
105	4367	0	20
105	4368	0	20
105	4369	0	20
105	4370	0	20
105	4371	0	20
105	4372	0	20
105	4373	0	20
105	4374	0	20
105	4375	0	20
105	4376	0	20
105	4377	0	20
105	4378	0	20
105	4379	0	20
105	4380	0	20
105	4381	0	20
105	4382	0	20
105	4383	0	20
105	4384	0	20
105	4385	0	20
105	4386	0	20
105	4387	0	20
105	4388	0	20
105	4389	0	20
105	4390	0	20
105	4391	0	20
105	4392	0	20
105	4393	0	20
105	4394	0	20
105	4395	0	20
105	4396	0	20
105	4397	0	20
105	4398	0	20
105	4399	0	20
105	4400	0	20
105	4401	0	20
105	4402	0	20
105	4403	0	20
105	4404	0	20
105	4405	0	20
105	4406	0	20
105	4313	1	20
105	4304	20	20
105	4305	20	20
105	4306	20	20
105	4407	0	20
105	4408	0	20
105	4409	0	20
105	4410	0	20
105	4411	0	20
105	4412	0	20
105	4413	0	20
105	4414	0	20
105	4415	0	20
105	4416	0	20
105	4417	0	20
105	4418	0	20
105	4419	0	20
105	4420	0	20
105	4421	0	20
105	4422	0	20
105	4423	0	20
105	4424	0	20
105	4425	0	20
105	4426	0	20
105	4427	0	20
105	4428	0	20
105	4429	0	20
105	4430	0	20
105	4431	0	20
105	4432	0	20
105	4433	0	20
105	4434	0	20
105	4435	0	20
105	4436	0	20
105	4437	0	20
105	4438	0	20
105	4439	0	20
105	4440	0	20
105	4441	0	20
105	4442	0	20
105	4443	0	20
105	4444	0	20
105	4445	0	20
105	4446	0	20
105	4447	0	20
105	4448	0	20
105	4449	0	20
105	4450	0	20
105	4451	0	20
105	4452	0	20
105	4453	0	20
105	4454	0	20
105	4455	0	20
105	4456	0	20
105	4457	0	20
105	4458	0	20
105	4459	0	20
105	4460	0	20
105	4461	0	20
105	4462	0	20
105	4463	0	20
105	4464	0	20
105	4465	0	20
105	4466	0	20
105	4467	0	20
105	4468	0	20
105	4469	0	20
105	4470	0	20
105	4471	0	20
105	4472	0	20
105	4473	0	20
105	4474	0	20
105	4475	0	20
105	4476	0	20
105	4477	0	20
105	4478	0	20
105	4479	0	20
105	4480	0	20
105	4481	0	20
105	4482	0	20
105	4483	0	20
105	4484	0	20
105	4485	0	20
105	4486	0	20
105	4487	0	20
105	4488	0	20
105	4489	0	20
105	4490	0	20
105	4491	0	20
105	4492	0	20
105	4493	0	20
105	4494	0	20
105	4498	0	20
105	4499	0	20
105	4500	0	20
105	4501	0	20
105	4502	0	20
105	4503	0	20
105	4504	0	20
105	4505	0	20
105	4506	0	20
105	4507	0	20
105	4508	0	20
105	4509	0	20
105	4510	0	20
105	4511	0	20
105	4512	0	20
105	4513	0	20
105	4514	0	20
105	4515	0	20
105	4516	0	20
105	4517	0	20
105	4518	0	20
105	4519	0	20
105	4520	0	20
105	4521	0	20
105	4522	0	20
105	4523	0	20
105	4524	0	20
105	4525	0	20
105	4526	0	20
105	4527	0	20
105	4528	0	20
105	4529	0	20
105	4530	0	20
105	4531	0	20
105	4532	0	20
105	4533	0	20
105	4534	0	20
105	4535	0	20
105	4536	0	20
105	4537	0	20
105	4538	0	20
105	4539	0	20
105	4540	0	20
105	4541	0	20
105	4542	0	20
105	4543	0	20
105	4544	0	20
105	4545	0	20
105	4546	0	20
105	4547	0	20
105	4548	0	20
105	4549	0	20
105	4550	0	20
105	4551	0	20
105	4552	0	20
105	4553	0	20
105	4554	0	20
105	4555	0	20
105	4556	0	20
105	4557	0	20
105	4558	0	20
105	4559	0	20
105	4560	0	20
105	4561	0	20
105	4562	0	20
105	4563	0	20
105	4564	0	20
105	4565	0	20
105	4566	0	20
105	4567	0	20
105	4568	0	20
105	4569	0	20
105	4570	0	20
105	4571	0	20
105	4572	0	20
105	4573	0	20
105	4574	0	20
105	4575	0	20
105	4576	0	20
105	4577	0	20
105	4578	0	20
105	4579	0	20
105	4580	0	20
105	4581	0	20
105	4582	0	20
105	4583	0	20
105	4584	0	20
105	4585	0	20
105	4586	0	20
105	4587	0	20
105	4588	0	20
105	4589	0	20
105	4590	0	20
105	4591	0	20
105	4592	0	20
105	4593	0	20
105	4594	0	20
105	4595	0	20
105	4596	0	20
105	4597	0	20
105	4598	0	20
105	4599	0	20
105	4600	0	20
105	4601	0	20
105	4602	0	20
105	4603	0	20
105	4604	0	20
105	4605	0	20
105	4606	0	20
105	4607	0	20
105	4608	0	20
105	4609	0	20
105	4610	0	20
105	4611	0	20
105	4612	0	20
105	4613	0	20
105	4614	0	20
105	4615	0	20
105	4616	0	20
105	4617	0	20
105	4618	0	20
105	4619	0	20
105	4620	0	20
105	4621	0	20
105	4622	0	20
105	4623	0	20
105	4624	0	20
105	4625	0	20
105	4626	0	20
105	4627	0	20
105	4628	0	20
105	4629	0	20
105	4630	0	20
105	4631	0	20
105	4632	0	20
105	4633	0	20
105	4634	0	20
105	4635	0	20
105	4636	0	20
105	4637	0	20
105	4638	0	20
105	4639	0	20
105	4640	0	20
105	4641	0	20
105	4642	0	20
105	4643	0	20
105	4644	0	20
105	4645	0	20
105	4646	0	20
105	4647	0	20
105	4648	0	20
105	4649	0	20
105	4650	0	20
105	4651	0	20
105	4652	0	20
105	4653	0	20
105	4654	0	20
105	4655	0	20
105	4656	0	20
105	4657	0	20
105	4658	0	20
105	4659	0	20
105	4660	0	20
105	4661	0	20
105	4662	0	20
105	4663	0	20
105	4664	0	20
105	4665	0	20
105	4666	0	20
105	4667	0	20
105	4668	0	20
105	4669	0	20
105	4670	0	20
105	4671	0	20
105	4672	0	20
105	4673	0	20
105	4674	0	20
105	4675	0	20
105	4676	0	20
105	4677	0	20
105	4678	0	20
105	4679	0	20
105	4680	0	20
105	4681	0	20
105	4682	0	20
105	4683	0	20
105	4684	0	20
105	4685	0	20
105	4686	0	20
105	4687	0	20
105	4688	0	20
105	4689	0	20
105	4690	0	20
105	4691	0	20
105	4692	0	20
105	4693	0	20
105	4694	0	20
105	4695	0	20
105	4696	0	20
106	3977	0	13
106	3978	0	13
106	3979	0	13
106	3980	0	13
106	3981	0	13
106	3982	0	13
106	3983	0	13
106	3984	0	13
106	3985	0	13
106	3986	0	13
106	3987	0	13
106	3988	0	13
106	3989	0	13
106	3990	0	13
106	3991	0	13
106	3992	0	13
106	3993	0	13
106	3994	0	13
106	3995	0	13
106	3996	0	13
106	3997	0	13
106	3998	0	13
106	3999	0	13
106	4000	0	13
106	4001	0	13
106	4002	0	13
106	4003	0	13
106	4004	0	13
106	4005	0	13
106	4006	0	13
106	4007	0	13
106	4008	0	13
106	4009	0	13
106	4010	0	13
106	4011	0	13
106	4012	0	13
106	4013	0	13
106	4014	0	13
106	4015	0	13
106	4016	0	13
106	4017	0	13
106	4018	0	13
106	4019	0	13
106	4020	0	13
106	4021	0	13
106	4022	0	13
106	4023	0	13
106	4024	0	13
106	4025	0	13
106	4026	0	13
106	4027	0	13
106	4028	0	13
106	4029	0	13
106	4030	0	13
106	4031	0	13
106	4032	0	13
106	4033	0	13
106	4034	0	13
106	4035	0	13
106	4036	0	13
106	4037	0	13
106	4038	0	13
106	4039	0	13
106	4040	0	13
106	4041	0	13
106	4042	0	13
106	4043	0	13
106	4044	0	13
106	4045	0	13
106	4046	0	13
106	4047	0	13
106	4048	0	13
106	4049	0	13
106	4050	0	13
106	4051	0	13
106	4052	0	13
106	4053	0	13
106	4054	0	13
106	4055	0	13
106	4056	0	13
106	4057	0	13
106	4058	0	13
106	4059	0	13
106	4060	0	13
106	4061	0	13
106	4062	0	13
106	4063	0	13
106	4064	0	13
106	4065	0	13
106	4066	0	13
106	4067	0	13
106	4068	0	13
106	4069	0	13
106	4070	0	13
106	4071	0	13
106	4072	0	13
106	4073	0	13
106	4074	0	13
106	4075	0	13
106	4076	0	13
106	4077	0	13
106	4078	0	13
106	4079	0	13
106	4080	0	13
106	4081	0	13
106	4082	0	13
106	4083	0	13
106	4084	0	13
106	4085	0	13
106	4086	0	13
106	4087	0	13
106	4088	0	13
106	4089	0	13
106	4090	0	13
106	4091	0	13
106	4092	0	13
106	4093	0	13
106	4094	0	13
106	4095	0	13
106	4096	0	13
106	4097	0	13
106	4098	0	13
106	4099	0	13
106	4100	0	13
106	4101	0	13
106	4102	0	13
106	4103	0	13
106	4104	0	13
106	4105	0	13
106	4106	0	13
106	4107	0	13
106	4108	0	13
106	4109	0	13
106	4110	0	13
106	4111	0	13
106	4112	0	13
106	4113	0	13
106	4114	0	13
106	4115	0	13
106	4116	0	13
106	4117	0	13
106	4118	0	13
106	4119	0	13
106	4120	0	13
106	4121	0	13
106	4122	0	13
106	4123	0	13
106	4124	0	13
106	4125	0	13
106	4126	0	13
106	4127	0	13
106	4128	0	13
106	4129	0	13
106	4130	0	13
106	4131	0	13
106	4132	0	13
106	4133	0	13
106	4134	0	13
106	4135	0	13
106	4136	0	13
106	4137	0	13
106	4138	0	13
106	4139	0	13
106	4140	0	13
106	4141	0	13
106	4142	0	13
106	4143	0	13
106	4144	0	13
106	4145	0	13
106	4146	0	13
106	4147	0	13
106	4148	0	13
106	4149	0	13
106	4150	0	13
106	4151	0	13
106	4152	0	13
106	4153	0	13
106	4154	0	13
106	4155	0	13
106	4156	0	13
106	4157	0	13
106	4158	0	13
106	4159	0	13
106	4160	0	13
106	4161	0	13
106	4162	0	13
106	4163	0	13
106	4164	0	13
106	4165	0	13
106	4166	0	13
106	4167	0	13
106	4168	0	13
106	4169	0	13
106	4170	0	13
106	4171	0	13
106	4172	0	13
106	4173	0	13
106	4174	0	13
106	4175	0	13
106	4176	0	13
106	4177	0	13
106	4178	0	13
106	4179	0	13
106	4180	0	13
106	4181	0	13
106	4182	0	13
106	4183	0	13
106	4187	0	13
106	4188	0	13
106	4189	0	13
106	4190	0	13
106	4191	0	13
106	4192	0	13
106	4193	0	13
106	4194	0	13
106	4195	0	13
106	4196	0	13
106	4197	0	13
106	4198	0	13
106	4199	0	13
106	4200	0	13
106	4201	0	13
106	4202	0	13
106	4203	0	13
106	4204	0	13
106	4205	0	13
106	4206	0	13
106	4207	0	13
106	4208	0	13
106	4209	0	13
106	4210	0	13
106	4211	0	13
106	4212	0	13
106	4213	0	13
106	4214	0	13
106	4215	0	13
106	4216	0	13
106	4217	0	13
106	4218	0	13
106	4219	0	13
106	4220	0	13
106	4221	0	13
106	4222	0	13
106	4223	0	13
106	4224	0	13
106	4225	0	13
106	4226	0	13
106	4227	0	13
106	4228	0	13
106	4229	0	13
106	4230	0	13
106	4231	0	13
106	4232	0	13
106	4233	0	13
106	4234	0	13
106	4235	0	13
106	4236	0	13
106	4237	0	13
106	4238	0	13
106	4239	0	13
106	4240	0	13
106	4241	0	13
106	4242	0	13
106	4243	0	13
106	4244	0	13
106	4245	0	13
106	4246	0	13
106	4247	0	13
106	4248	0	13
106	4249	0	13
106	4250	0	13
106	4251	0	13
106	4252	0	13
106	4253	0	13
106	4254	0	13
106	4255	0	13
106	4256	0	13
106	4257	0	13
106	4258	0	13
106	4259	0	13
106	4260	0	13
106	4261	0	13
106	4262	0	13
106	4263	0	13
106	4264	0	13
106	4265	0	13
106	4266	0	13
106	4267	0	13
106	4268	0	13
106	4269	0	13
106	4270	0	13
106	4271	0	13
106	4272	0	13
106	4273	0	13
106	4274	0	13
106	4275	0	13
106	4276	0	13
106	4277	0	13
106	4278	0	13
106	4279	0	13
106	4280	0	13
106	4281	0	13
106	4282	0	13
106	4283	0	13
106	4284	0	13
106	4285	0	13
106	4286	0	13
106	4287	0	13
106	4288	0	13
106	4289	0	13
106	4290	0	13
106	4291	0	13
106	4292	0	13
106	4299	0	13
106	4300	0	13
106	4301	0	13
106	4302	0	13
106	4303	0	13
106	4304	0	13
106	4305	0	13
106	4306	0	13
106	4307	0	13
106	4308	0	13
106	4309	0	13
106	4310	0	13
106	4311	0	13
106	4312	0	13
106	4313	0	13
106	4314	0	13
106	4315	0	13
106	4316	0	13
106	4317	0	13
106	4318	0	13
106	4319	0	13
106	4320	0	13
106	4321	0	13
106	4322	0	13
106	4323	0	13
106	4324	0	13
106	4325	0	13
106	4326	0	13
106	4327	0	13
106	4328	0	13
106	4329	0	13
106	4330	0	13
106	4331	0	13
106	4332	0	13
106	4333	0	13
106	4334	0	13
106	4335	0	13
106	4336	0	13
106	4337	0	13
106	4338	0	13
106	4339	0	13
106	4340	0	13
106	4341	0	13
106	4342	0	13
106	4343	0	13
106	4344	0	13
106	4345	0	13
106	4346	0	13
106	4347	0	13
106	4348	0	13
106	4349	0	13
106	4350	0	13
106	4351	0	13
106	4352	0	13
106	4353	0	13
106	4354	0	13
106	4355	0	13
106	4356	0	13
106	4357	0	13
106	4358	0	13
106	4359	0	13
106	4360	0	13
106	4361	0	13
106	4362	0	13
106	4363	0	13
106	4364	0	13
106	4365	0	13
106	4366	0	13
106	4367	0	13
106	4368	0	13
106	4369	0	13
106	4370	0	13
106	4371	0	13
106	4372	0	13
106	4373	0	13
106	4374	0	13
106	4375	0	13
106	4376	0	13
106	4377	0	13
106	4378	0	13
106	4379	0	13
106	4380	0	13
106	4381	0	13
106	4382	0	13
106	4383	0	13
106	4384	0	13
106	4385	0	13
106	4386	0	13
106	4387	0	13
106	4388	0	13
106	4389	0	13
106	4390	0	13
106	4391	0	13
106	4392	0	13
106	4393	0	13
106	4394	0	13
106	4395	0	13
106	4396	0	13
106	4397	0	13
106	4398	0	13
106	4399	0	13
106	4400	0	13
106	4401	0	13
106	4402	0	13
106	4403	0	13
106	4404	0	13
106	4405	0	13
106	4406	0	13
106	4407	0	13
106	4408	0	13
106	4409	0	13
106	4410	0	13
106	4411	0	13
106	4412	0	13
106	4413	0	13
106	4414	0	13
106	4415	0	13
106	4416	0	13
106	4417	0	13
106	4418	0	13
106	4419	0	13
106	4420	0	13
106	4421	0	13
106	4422	0	13
106	4423	0	13
106	4424	0	13
106	4425	0	13
106	4426	0	13
106	4427	0	13
106	4433	0	13
106	4434	0	13
106	4435	0	13
106	4436	0	13
106	4437	0	13
106	4438	0	13
106	4439	0	13
106	4440	0	13
106	4441	0	13
106	4442	0	13
106	4443	0	13
106	4444	0	13
106	4445	0	13
106	4446	0	13
106	4447	0	13
106	4448	0	13
106	4449	0	13
106	4450	0	13
106	4451	0	13
106	4452	0	13
106	4453	0	13
106	4454	0	13
106	4455	0	13
106	4456	0	13
106	4457	0	13
106	4458	0	13
106	4459	0	13
106	4460	0	13
106	4461	0	13
106	4462	0	13
106	4463	0	13
106	4464	0	13
106	4465	0	13
106	4466	0	13
106	4467	0	13
106	4468	0	13
106	4469	0	13
106	4470	0	13
106	4471	0	13
106	4472	0	13
106	4473	0	13
106	4474	0	13
106	4475	0	13
106	4476	0	13
106	4477	0	13
106	4478	0	13
106	4479	0	13
106	4480	0	13
106	4481	0	13
106	4482	0	13
106	4483	0	13
106	4484	0	13
106	4485	0	13
106	4486	0	13
106	4487	0	13
106	4488	0	13
106	4489	0	13
106	4490	0	13
106	4491	0	13
106	4492	0	13
106	4493	0	13
106	4494	0	13
106	4495	0	13
106	4496	0	13
106	4497	0	13
106	4498	0	13
106	4499	0	13
106	4500	0	13
106	4501	0	13
106	4502	0	13
106	4503	0	13
106	4504	0	13
106	4505	0	13
106	4506	0	13
106	4507	0	13
106	4508	0	13
106	4509	0	13
106	4510	0	13
106	4511	0	13
106	4512	0	13
106	4513	0	13
106	4514	0	13
106	4515	0	13
106	4516	0	13
106	4517	0	13
106	4518	0	13
106	4519	0	13
106	4520	0	13
106	4521	0	13
106	4522	0	13
106	4523	0	13
106	4524	0	13
106	4525	0	13
106	4526	0	13
106	4527	0	13
106	4528	0	13
106	4529	0	13
106	4530	0	13
106	4531	0	13
106	4532	0	13
106	4533	0	13
106	4534	0	13
106	4535	0	13
106	4536	0	13
106	4537	0	13
106	4538	0	13
106	4539	0	13
106	4540	0	13
106	4541	0	13
106	4542	0	13
106	4543	0	13
106	4544	0	13
106	4545	0	13
106	4546	0	13
106	4547	0	13
106	4548	0	13
106	4549	0	13
106	4550	0	13
106	4551	0	13
106	4552	0	13
106	4553	0	13
106	4554	0	13
106	4555	0	13
106	4556	0	13
106	4557	0	13
106	4558	0	13
106	4559	0	13
106	4560	0	13
106	4561	0	13
106	4562	0	13
106	4563	0	13
106	4564	0	13
106	4565	0	13
106	4566	0	13
106	4567	0	13
106	4568	0	13
106	4569	0	13
106	4570	0	13
106	4571	0	13
106	4572	0	13
106	4573	0	13
106	4574	0	13
106	4575	0	13
106	4576	0	13
106	4582	0	13
106	4583	0	13
106	4584	0	13
106	4585	0	13
106	4586	0	13
106	4587	0	13
106	4588	0	13
106	4589	0	13
106	4590	0	13
106	4591	0	13
106	4592	0	13
106	4593	0	13
106	4594	0	13
106	4595	0	13
106	4596	0	13
106	4597	0	13
106	4598	0	13
106	4599	0	13
106	4600	0	13
106	4601	0	13
106	4602	0	13
106	4603	0	13
106	4604	0	13
106	4605	0	13
106	4606	0	13
106	4607	0	13
106	4608	0	13
106	4609	0	13
106	4610	0	13
106	4611	0	13
106	4577	1	13
106	4578	1	13
106	4579	1	13
106	4580	1	13
106	4581	1	13
106	4612	0	13
106	4613	0	13
106	4614	0	13
106	4615	0	13
106	4616	0	13
106	4617	0	13
106	4618	0	13
106	4619	0	13
106	4620	0	13
106	4621	0	13
106	4622	0	13
106	4623	0	13
106	4624	0	13
106	4625	0	13
106	4626	0	13
106	4627	0	13
106	4628	0	13
106	4629	0	13
106	4630	0	13
106	4631	0	13
106	4632	0	13
106	4633	0	13
106	4634	0	13
106	4635	0	13
106	4636	0	13
106	4637	0	13
106	4638	0	13
106	4639	0	13
106	4640	0	13
106	4641	0	13
106	4642	0	13
106	4643	0	13
106	4644	0	13
106	4645	0	13
106	4646	0	13
106	4647	0	13
106	4648	0	13
106	4649	0	13
106	4650	0	13
106	4651	0	13
106	4652	0	13
106	4653	0	13
106	4654	0	13
106	4655	0	13
106	4656	0	13
106	4657	0	13
106	4658	0	13
106	4659	0	13
106	4660	0	13
106	4661	0	13
106	4662	0	13
106	4663	0	13
106	4664	0	13
106	4665	0	13
106	4666	0	13
106	4667	0	13
106	4668	0	13
106	4669	0	13
106	4670	0	13
106	4671	0	13
106	4672	0	13
106	4673	0	13
106	4674	0	13
106	4675	0	13
106	4676	0	13
106	4677	0	13
106	4678	0	13
106	4679	0	13
106	4680	0	13
106	4681	0	13
106	4682	0	13
106	4683	0	13
106	4684	0	13
106	4685	0	13
106	4686	0	13
106	4687	0	13
106	4688	0	13
106	4689	0	13
106	4690	0	13
106	4691	0	13
106	4692	0	13
106	4693	0	13
106	4694	0	13
106	4695	0	13
106	4696	0	13
107	3977	0	15
107	3978	0	15
107	3979	0	15
107	3980	0	15
107	3981	0	15
107	3982	0	15
107	3983	0	15
107	3984	0	15
107	3985	0	15
107	3986	0	15
107	3987	0	15
107	3988	0	15
107	3989	0	15
107	3990	0	15
107	3991	0	15
107	3992	0	15
107	3993	0	15
107	3994	0	15
107	3995	0	15
107	3996	0	15
107	3997	0	15
107	3998	0	15
107	3999	0	15
107	4000	0	15
107	4001	0	15
107	4002	0	15
107	4003	0	15
107	4004	0	15
107	4005	0	15
107	4006	0	15
107	4007	0	15
107	4008	0	15
107	4009	0	15
107	4010	0	15
107	4011	0	15
107	4012	0	15
107	4013	0	15
107	4014	0	15
107	4015	0	15
107	4016	0	15
107	4017	0	15
107	4018	0	15
107	4019	0	15
107	4020	0	15
107	4021	0	15
107	4022	0	15
107	4023	0	15
107	4024	0	15
107	4025	0	15
107	4026	0	15
107	4027	0	15
107	4028	0	15
107	4031	0	15
107	4032	0	15
107	4033	0	15
107	4034	0	15
107	4035	0	15
107	4036	0	15
107	4037	0	15
107	4038	0	15
107	4039	0	15
107	4040	0	15
107	4041	0	15
107	4042	0	15
107	4043	0	15
107	4044	0	15
107	4045	0	15
107	4046	0	15
107	4047	0	15
107	4048	0	15
107	4049	0	15
107	4050	0	15
107	4051	0	15
107	4052	0	15
107	4053	0	15
107	4054	0	15
107	4055	0	15
107	4056	0	15
107	4057	0	15
107	4058	0	15
107	4059	0	15
107	4060	0	15
107	4061	0	15
107	4062	0	15
107	4063	0	15
107	4064	0	15
107	4065	0	15
107	4066	0	15
107	4067	0	15
107	4068	0	15
107	4069	0	15
107	4070	0	15
107	4071	0	15
107	4072	0	15
107	4073	0	15
107	4074	0	15
107	4075	0	15
107	4076	0	15
107	4077	0	15
107	4078	0	15
107	4079	0	15
107	4080	0	15
107	4081	0	15
107	4082	0	15
107	4083	0	15
107	4084	0	15
107	4085	0	15
107	4086	0	15
107	4087	0	15
107	4088	0	15
107	4089	0	15
107	4090	0	15
107	4091	0	15
107	4092	0	15
107	4093	0	15
107	4094	0	15
107	4095	0	15
107	4096	0	15
107	4097	0	15
107	4098	0	15
107	4099	0	15
107	4100	0	15
107	4101	0	15
107	4102	0	15
107	4103	0	15
107	4104	0	15
107	4105	0	15
107	4106	0	15
107	4107	0	15
107	4108	0	15
107	4109	0	15
107	4110	0	15
107	4111	0	15
107	4112	0	15
107	4113	0	15
107	4114	0	15
107	4115	0	15
107	4116	0	15
107	4117	0	15
107	4118	0	15
107	4119	0	15
107	4120	0	15
107	4121	0	15
107	4122	0	15
107	4123	0	15
107	4124	0	15
107	4125	0	15
107	4126	0	15
107	4127	0	15
107	4128	0	15
107	4129	0	15
107	4130	0	15
107	4131	0	15
107	4132	0	15
107	4133	0	15
107	4134	0	15
107	4135	0	15
107	4136	0	15
107	4137	0	15
107	4138	0	15
107	4139	0	15
107	4140	0	15
107	4141	0	15
107	4142	0	15
107	4143	0	15
107	4144	0	15
107	4145	0	15
107	4146	0	15
107	4147	0	15
107	4148	0	15
107	4149	0	15
107	4150	0	15
107	4151	0	15
107	4152	0	15
107	4153	0	15
107	4154	0	15
107	4155	0	15
107	4156	0	15
107	4157	0	15
107	4158	0	15
107	4159	0	15
107	4160	0	15
107	4161	0	15
107	4162	0	15
107	4163	0	15
107	4164	0	15
107	4165	0	15
107	4166	0	15
107	4167	0	15
107	4168	0	15
107	4169	0	15
107	4170	0	15
107	4171	0	15
107	4172	0	15
107	4173	0	15
107	4174	0	15
107	4175	0	15
107	4176	0	15
107	4177	0	15
107	4178	0	15
107	4179	0	15
107	4180	0	15
107	4181	0	15
107	4182	0	15
107	4183	0	15
107	4184	0	15
107	4185	0	15
107	4186	0	15
107	4187	0	15
107	4188	0	15
107	4189	0	15
107	4190	0	15
107	4191	0	15
107	4192	0	15
107	4193	0	15
107	4194	0	15
107	4195	0	15
107	4196	0	15
107	4197	0	15
107	4198	0	15
107	4199	0	15
107	4200	0	15
107	4201	0	15
107	4202	0	15
107	4203	0	15
107	4204	0	15
107	4205	0	15
107	4206	0	15
107	4207	0	15
107	4208	0	15
107	4209	0	15
107	4210	0	15
107	4211	0	15
107	4212	0	15
107	4213	0	15
107	4214	0	15
107	4215	0	15
107	4216	0	15
107	4217	0	15
107	4218	0	15
107	4219	0	15
107	4220	0	15
107	4221	0	15
107	4222	0	15
107	4223	0	15
107	4224	0	15
107	4225	0	15
107	4226	0	15
107	4227	0	15
107	4228	0	15
107	4229	0	15
107	4230	0	15
107	4231	0	15
107	4232	0	15
107	4233	0	15
107	4234	0	15
107	4235	0	15
107	4236	0	15
107	4237	0	15
107	4238	0	15
107	4239	0	15
107	4240	0	15
107	4241	0	15
107	4242	0	15
107	4243	0	15
107	4244	0	15
107	4245	0	15
107	4246	0	15
107	4247	0	15
107	4248	0	15
107	4249	0	15
107	4250	0	15
107	4251	0	15
107	4252	0	15
107	4253	0	15
107	4254	0	15
107	4255	0	15
107	4256	0	15
107	4257	0	15
107	4258	0	15
107	4259	0	15
107	4260	0	15
107	4261	0	15
107	4262	0	15
107	4263	0	15
107	4264	0	15
107	4265	0	15
107	4266	0	15
107	4267	0	15
107	4268	0	15
107	4269	0	15
107	4270	0	15
107	4271	0	15
107	4272	0	15
107	4273	0	15
107	4274	0	15
107	4275	0	15
107	4276	0	15
107	4277	0	15
107	4278	0	15
107	4279	0	15
107	4280	0	15
107	4281	0	15
107	4282	0	15
107	4283	0	15
107	4284	0	15
107	4285	0	15
107	4286	0	15
107	4287	0	15
107	4288	0	15
107	4289	0	15
107	4290	0	15
107	4291	0	15
107	4292	0	15
107	4293	0	15
107	4294	0	15
107	4295	0	15
107	4296	0	15
107	4297	0	15
107	4298	0	15
107	4299	0	15
107	4300	0	15
107	4301	0	15
107	4302	0	15
107	4303	0	15
107	4304	0	15
107	4305	0	15
107	4306	0	15
107	4307	0	15
107	4308	0	15
107	4309	0	15
107	4310	0	15
107	4311	0	15
107	4312	0	15
107	4313	0	15
107	4314	0	15
107	4315	0	15
107	4316	0	15
107	4317	0	15
107	4318	0	15
107	4319	0	15
107	4320	0	15
107	4321	0	15
107	4322	0	15
107	4323	0	15
107	4324	0	15
107	4325	0	15
107	4326	0	15
107	4327	0	15
107	4328	0	15
107	4329	0	15
107	4330	0	15
107	4331	0	15
107	4332	0	15
107	4333	0	15
107	4334	0	15
107	4335	0	15
107	4336	0	15
107	4337	0	15
107	4338	0	15
107	4339	0	15
107	4340	0	15
107	4341	0	15
107	4342	0	15
107	4343	0	15
107	4344	0	15
107	4345	0	15
107	4346	0	15
107	4347	0	15
107	4348	0	15
107	4349	0	15
107	4350	0	15
107	4351	0	15
107	4352	0	15
107	4353	0	15
107	4354	0	15
107	4355	0	15
107	4356	0	15
107	4357	0	15
107	4358	0	15
107	4359	0	15
107	4360	0	15
107	4361	0	15
107	4362	0	15
107	4363	0	15
107	4364	0	15
107	4365	0	15
107	4366	0	15
107	4367	0	15
107	4368	0	15
107	4369	0	15
107	4370	0	15
107	4371	0	15
107	4372	0	15
107	4373	0	15
107	4374	0	15
107	4375	0	15
107	4376	0	15
107	4377	0	15
107	4378	0	15
107	4379	0	15
107	4380	0	15
107	4381	0	15
107	4382	0	15
107	4383	0	15
107	4384	0	15
107	4385	0	15
107	4386	0	15
107	4387	0	15
107	4388	0	15
107	4389	0	15
107	4390	0	15
107	4391	0	15
107	4392	0	15
107	4393	0	15
107	4394	0	15
107	4395	0	15
107	4396	0	15
107	4397	0	15
107	4398	0	15
107	4399	0	15
107	4400	0	15
107	4401	0	15
107	4402	0	15
107	4403	0	15
107	4404	0	15
107	4405	0	15
107	4406	0	15
107	4407	0	15
107	4408	0	15
107	4409	0	15
107	4410	0	15
107	4411	0	15
107	4412	0	15
107	4413	0	15
107	4414	0	15
107	4415	0	15
107	4416	0	15
107	4417	0	15
107	4418	0	15
107	4419	0	15
107	4420	0	15
107	4421	0	15
107	4422	0	15
107	4423	0	15
107	4424	0	15
107	4425	0	15
107	4426	0	15
107	4427	0	15
107	4428	0	15
107	4429	0	15
107	4430	0	15
107	4431	0	15
107	4432	0	15
107	4433	0	15
107	4434	0	15
107	4435	0	15
107	4436	0	15
107	4437	0	15
107	4438	0	15
107	4439	0	15
107	4440	0	15
107	4441	0	15
107	4442	0	15
107	4443	0	15
107	4444	0	15
107	4445	0	15
107	4446	0	15
107	4447	0	15
107	4448	0	15
107	4449	0	15
107	4450	0	15
107	4451	0	15
107	4452	0	15
107	4453	0	15
107	4454	0	15
107	4455	0	15
107	4456	0	15
107	4457	0	15
107	4458	0	15
107	4459	0	15
107	4460	0	15
107	4461	0	15
107	4462	0	15
107	4463	0	15
107	4464	0	15
107	4465	0	15
107	4466	0	15
107	4467	0	15
107	4468	0	15
107	4469	0	15
107	4470	0	15
107	4471	0	15
107	4472	0	15
107	4473	0	15
107	4474	0	15
107	4475	0	15
107	4480	0	15
107	4481	0	15
107	4482	0	15
107	4483	0	15
107	4484	0	15
107	4485	0	15
107	4486	0	15
107	4487	0	15
107	4488	0	15
107	4489	0	15
107	4490	0	15
107	4491	0	15
107	4492	0	15
107	4493	0	15
107	4494	0	15
107	4495	0	15
107	4496	0	15
107	4497	0	15
107	4498	0	15
107	4499	0	15
107	4500	0	15
107	4501	0	15
107	4502	0	15
107	4503	0	15
107	4504	0	15
107	4508	0	15
107	4509	0	15
107	4510	0	15
107	4511	0	15
107	4512	0	15
107	4513	0	15
107	4514	0	15
107	4515	0	15
107	4516	0	15
107	4517	0	15
107	4518	0	15
107	4525	0	15
107	4526	0	15
107	4527	0	15
107	4528	0	15
107	4529	0	15
107	4530	0	15
107	4531	0	15
107	4532	0	15
107	4533	0	15
107	4534	0	15
107	4535	0	15
107	4536	0	15
107	4537	0	15
107	4538	0	15
107	4539	0	15
107	4540	0	15
107	4541	0	15
107	4542	0	15
107	4543	0	15
107	4544	0	15
107	4545	0	15
107	4546	0	15
107	4547	0	15
107	4548	0	15
107	4549	0	15
107	4550	0	15
107	4551	0	15
107	4552	0	15
107	4553	0	15
107	4554	0	15
107	4555	0	15
107	4556	0	15
107	4557	0	15
107	4558	0	15
107	4559	0	15
107	4560	0	15
107	4561	0	15
107	4562	0	15
107	4563	0	15
107	4564	0	15
107	4565	0	15
107	4566	0	15
107	4567	0	15
107	4568	0	15
107	4569	0	15
107	4570	0	15
107	4571	0	15
107	4572	0	15
107	4573	0	15
107	4574	0	15
107	4575	0	15
107	4576	0	15
107	4577	0	15
107	4578	0	15
107	4579	0	15
107	4580	0	15
107	4581	0	15
107	4582	0	15
107	4583	0	15
107	4584	0	15
107	4585	0	15
107	4586	0	15
107	4587	0	15
107	4588	0	15
107	4589	0	15
107	4590	0	15
107	4591	0	15
107	4592	0	15
107	4593	0	15
107	4594	0	15
107	4595	0	15
107	4596	0	15
107	4597	0	15
107	4598	0	15
107	4599	0	15
107	4600	0	15
107	4605	0	15
107	4606	0	15
107	4607	0	15
107	4608	0	15
107	4609	0	15
107	4610	0	15
107	4611	0	15
107	4612	0	15
107	4613	0	15
107	4614	0	15
107	4615	0	15
107	4616	0	15
107	4617	0	15
107	4618	0	15
107	4619	0	15
107	4620	0	15
107	4621	0	15
107	4622	0	15
107	4623	0	15
107	4624	0	15
107	4625	0	15
107	4626	0	15
107	4627	0	15
107	4628	0	15
107	4629	0	15
107	4630	0	15
107	4631	0	15
107	4519	1	15
107	4520	1	15
107	4521	1	15
107	4522	1	15
107	4476	1	15
107	4477	1	15
107	4478	1	15
107	4479	1	15
107	4505	15	15
107	4506	15	15
107	4507	15	15
107	4632	0	15
107	4633	0	15
107	4634	0	15
107	4635	0	15
107	4636	0	15
107	4637	0	15
107	4638	0	15
107	4639	0	15
107	4640	0	15
107	4641	0	15
107	4642	0	15
107	4643	0	15
107	4644	0	15
107	4645	0	15
107	4646	0	15
107	4647	0	15
107	4648	0	15
107	4649	0	15
107	4650	0	15
107	4651	0	15
107	4652	0	15
107	4653	0	15
107	4654	0	15
107	4655	0	15
107	4656	0	15
107	4657	0	15
107	4658	0	15
107	4659	0	15
107	4660	0	15
107	4661	0	15
107	4662	0	15
107	4663	0	15
107	4664	0	15
107	4665	0	15
107	4666	0	15
107	4667	0	15
107	4668	0	15
107	4669	0	15
107	4670	0	15
107	4671	0	15
107	4672	0	15
107	4673	0	15
107	4674	0	15
107	4675	0	15
107	4676	0	15
107	4677	0	15
107	4678	0	15
107	4679	0	15
107	4680	0	15
107	4681	0	15
107	4682	0	15
107	4683	0	15
107	4684	0	15
107	4685	0	15
107	4686	0	15
107	4687	0	15
107	4688	0	15
107	4689	0	15
107	4690	0	15
107	4691	0	15
107	4692	0	15
107	4693	0	15
107	4694	0	15
107	4695	0	15
107	4696	0	15
108	3977	0	20
108	3978	0	20
108	3979	0	20
108	3980	0	20
108	3981	0	20
108	3982	0	20
108	3983	0	20
108	3984	0	20
108	3985	0	20
108	3986	0	20
108	3987	0	20
108	3988	0	20
108	3989	0	20
108	3990	0	20
108	3991	0	20
108	3992	0	20
108	3993	0	20
108	3994	0	20
108	3995	0	20
108	3996	0	20
108	3997	0	20
108	3998	0	20
108	3999	0	20
108	4000	0	20
108	4001	0	20
108	4002	0	20
108	4003	0	20
108	4004	0	20
108	4005	0	20
108	4006	0	20
108	4007	0	20
108	4008	0	20
108	4009	0	20
108	4010	0	20
108	4011	0	20
108	4012	0	20
108	4013	0	20
108	4014	0	20
108	4015	0	20
108	4016	0	20
108	4017	0	20
108	4018	0	20
108	4019	0	20
108	4020	0	20
108	4021	0	20
108	4022	0	20
108	4023	0	20
108	4024	0	20
108	4025	0	20
108	4026	0	20
108	4027	0	20
108	4028	0	20
108	4029	0	20
108	4030	0	20
108	4031	0	20
108	4032	0	20
108	4033	0	20
108	4034	0	20
108	4035	0	20
108	4036	0	20
108	4037	0	20
108	4038	0	20
108	4039	0	20
108	4040	0	20
108	4041	0	20
108	4042	0	20
108	4043	0	20
108	4044	0	20
108	4045	0	20
108	4046	0	20
108	4047	0	20
108	4048	0	20
108	4049	0	20
108	4050	0	20
108	4051	0	20
108	4052	0	20
108	4053	0	20
108	4054	0	20
108	4055	0	20
108	4056	0	20
108	4057	0	20
108	4058	0	20
108	4059	0	20
108	4060	0	20
108	4061	0	20
108	4062	0	20
108	4063	0	20
108	4064	0	20
108	4065	0	20
108	4066	0	20
108	4067	0	20
108	4068	0	20
108	4069	0	20
108	4070	0	20
108	4071	0	20
108	4072	0	20
108	4073	0	20
108	4074	0	20
108	4075	0	20
108	4076	0	20
108	4077	0	20
108	4078	0	20
108	4079	0	20
108	4080	0	20
108	4081	0	20
108	4082	0	20
108	4083	0	20
108	4084	0	20
108	4085	0	20
108	4086	0	20
108	4087	0	20
108	4088	0	20
108	4089	0	20
108	4090	0	20
108	4091	0	20
108	4092	0	20
108	4093	0	20
108	4094	0	20
108	4095	0	20
108	4096	0	20
108	4097	0	20
108	4098	0	20
108	4099	0	20
108	4100	0	20
108	4101	0	20
108	4102	0	20
108	4103	0	20
108	4104	0	20
108	4105	0	20
108	4106	0	20
108	4107	0	20
108	4108	0	20
108	4109	0	20
108	4110	0	20
108	4111	0	20
108	4112	0	20
108	4113	0	20
108	4114	0	20
108	4115	0	20
108	4116	0	20
108	4117	0	20
108	4118	0	20
108	4119	0	20
108	4120	0	20
108	4121	0	20
108	4122	0	20
108	4123	0	20
108	4124	0	20
108	4125	0	20
108	4126	0	20
108	4127	0	20
108	4128	0	20
108	4129	0	20
108	4130	0	20
108	4131	0	20
108	4132	0	20
108	4133	0	20
108	4134	0	20
108	4135	0	20
108	4136	0	20
108	4137	0	20
108	4138	0	20
108	4139	0	20
108	4140	0	20
108	4141	0	20
108	4142	0	20
108	4143	0	20
108	4144	0	20
108	4145	0	20
108	4146	0	20
108	4147	0	20
108	4148	0	20
108	4149	0	20
108	4150	0	20
108	4151	0	20
108	4152	0	20
108	4153	0	20
108	4154	0	20
108	4155	0	20
108	4156	0	20
108	4157	0	20
108	4158	0	20
108	4159	0	20
108	4160	0	20
108	4161	0	20
108	4162	0	20
108	4163	0	20
108	4164	0	20
108	4165	0	20
108	4166	0	20
108	4167	0	20
108	4168	0	20
108	4169	0	20
108	4170	0	20
108	4171	0	20
108	4172	0	20
108	4173	0	20
108	4174	0	20
108	4175	0	20
108	4176	0	20
108	4177	0	20
108	4178	0	20
108	4179	0	20
108	4180	0	20
108	4181	0	20
108	4182	0	20
108	4183	0	20
108	4184	0	20
108	4185	0	20
108	4186	0	20
108	4187	0	20
108	4188	0	20
108	4189	0	20
108	4190	0	20
108	4191	0	20
108	4192	0	20
108	4193	0	20
108	4194	0	20
108	4195	0	20
108	4196	0	20
108	4197	0	20
108	4198	0	20
108	4199	0	20
108	4200	0	20
108	4201	0	20
108	4202	0	20
108	4203	0	20
108	4204	0	20
108	4205	0	20
108	4206	0	20
108	4207	0	20
108	4208	0	20
108	4209	0	20
108	4210	0	20
108	4211	0	20
108	4212	0	20
108	4213	0	20
108	4214	0	20
108	4215	0	20
108	4216	0	20
108	4217	0	20
108	4218	0	20
108	4219	0	20
108	4220	0	20
108	4221	0	20
108	4222	0	20
108	4223	0	20
108	4224	0	20
108	4225	0	20
108	4226	0	20
108	4227	0	20
108	4228	0	20
108	4229	0	20
108	4230	0	20
108	4231	0	20
108	4232	0	20
108	4233	0	20
108	4234	0	20
108	4235	0	20
108	4236	0	20
108	4237	0	20
108	4238	0	20
108	4239	0	20
108	4240	0	20
108	4241	0	20
108	4242	0	20
108	4243	0	20
108	4244	0	20
108	4245	0	20
108	4246	0	20
108	4247	0	20
108	4248	0	20
108	4249	0	20
108	4250	0	20
108	4251	0	20
108	4252	0	20
108	4253	0	20
108	4254	0	20
108	4255	0	20
108	4256	0	20
108	4257	0	20
108	4258	0	20
108	4259	0	20
108	4260	0	20
108	4261	0	20
108	4262	0	20
108	4263	0	20
108	4264	0	20
108	4265	0	20
108	4266	0	20
108	4267	0	20
108	4268	0	20
108	4269	0	20
108	4270	0	20
108	4271	0	20
108	4272	0	20
108	4273	0	20
108	4274	0	20
108	4275	0	20
108	4276	0	20
108	4277	0	20
108	4278	0	20
108	4279	0	20
108	4280	0	20
108	4281	0	20
108	4282	0	20
108	4283	0	20
108	4284	0	20
108	4285	0	20
108	4286	0	20
108	4287	0	20
108	4288	0	20
108	4289	0	20
108	4290	0	20
108	4291	0	20
108	4292	0	20
108	4293	0	20
108	4294	0	20
108	4295	0	20
108	4296	0	20
108	4297	0	20
108	4298	0	20
108	4299	0	20
108	4300	0	20
108	4301	0	20
108	4302	0	20
108	4303	0	20
108	4304	0	20
108	4305	0	20
108	4306	0	20
108	4307	0	20
108	4308	0	20
108	4309	0	20
108	4310	0	20
108	4311	0	20
108	4312	0	20
108	4313	0	20
108	4314	0	20
108	4315	0	20
108	4316	0	20
108	4317	0	20
108	4318	0	20
108	4319	0	20
108	4320	0	20
108	4321	0	20
108	4322	0	20
108	4323	0	20
108	4324	0	20
108	4325	0	20
108	4326	0	20
108	4327	0	20
108	4330	0	20
108	4331	0	20
108	4332	0	20
108	4333	0	20
108	4334	0	20
108	4335	0	20
108	4336	0	20
108	4337	0	20
108	4338	0	20
108	4339	0	20
108	4340	0	20
108	4341	0	20
108	4342	0	20
108	4343	0	20
108	4344	0	20
108	4345	0	20
108	4346	0	20
108	4350	0	20
108	4351	0	20
108	4352	0	20
108	4353	0	20
108	4354	0	20
108	4355	0	20
108	4356	0	20
108	4357	0	20
108	4358	0	20
108	4359	0	20
108	4360	0	20
108	4362	0	20
108	4363	0	20
108	4364	0	20
108	4365	0	20
108	4366	0	20
108	4367	0	20
108	4368	0	20
108	4369	0	20
108	4370	0	20
108	4371	0	20
108	4372	0	20
108	4373	0	20
108	4374	0	20
108	4375	0	20
108	4376	0	20
108	4377	0	20
108	4378	0	20
108	4379	0	20
108	4380	0	20
108	4381	0	20
108	4382	0	20
108	4383	0	20
108	4384	0	20
108	4385	0	20
108	4386	0	20
108	4387	0	20
108	4388	0	20
108	4389	0	20
108	4390	0	20
108	4391	0	20
108	4392	0	20
108	4393	0	20
108	4394	0	20
108	4395	0	20
108	4396	0	20
108	4397	0	20
108	4398	0	20
108	4399	0	20
108	4400	0	20
108	4401	0	20
108	4402	0	20
108	4403	0	20
108	4404	0	20
108	4405	0	20
108	4406	0	20
108	4407	0	20
108	4408	0	20
108	4409	0	20
108	4410	0	20
108	4411	0	20
108	4412	0	20
108	4413	0	20
108	4416	0	20
108	4417	0	20
108	4418	0	20
108	4419	0	20
108	4420	0	20
108	4421	0	20
108	4422	0	20
108	4423	0	20
108	4424	0	20
108	4425	0	20
108	4426	0	20
108	4427	0	20
108	4428	0	20
108	4429	0	20
108	4430	0	20
108	4431	0	20
108	4432	0	20
108	4433	0	20
108	4434	0	20
108	4435	0	20
108	4436	0	20
108	4437	0	20
108	4438	0	20
108	4439	0	20
108	4440	0	20
108	4441	0	20
108	4442	0	20
108	4443	0	20
108	4444	0	20
108	4445	0	20
108	4446	0	20
108	4447	0	20
108	4448	0	20
108	4449	0	20
108	4450	0	20
108	4451	0	20
108	4452	0	20
108	4453	0	20
108	4454	0	20
108	4455	0	20
108	4456	0	20
108	4457	0	20
108	4458	0	20
108	4459	0	20
108	4460	0	20
108	4461	0	20
108	4462	0	20
108	4463	0	20
108	4464	0	20
108	4465	0	20
108	4466	0	20
108	4414	1	20
108	4347	20	20
108	4348	20	20
108	4328	1	20
108	4329	1	20
108	4467	0	20
108	4468	0	20
108	4469	0	20
108	4470	0	20
108	4471	0	20
108	4472	0	20
108	4473	0	20
108	4474	0	20
108	4475	0	20
108	4476	0	20
108	4477	0	20
108	4478	0	20
108	4479	0	20
108	4480	0	20
108	4481	0	20
108	4482	0	20
108	4483	0	20
108	4484	0	20
108	4485	0	20
108	4486	0	20
108	4487	0	20
108	4488	0	20
108	4489	0	20
108	4490	0	20
108	4491	0	20
108	4492	0	20
108	4493	0	20
108	4494	0	20
108	4495	0	20
108	4496	0	20
108	4497	0	20
108	4498	0	20
108	4499	0	20
108	4500	0	20
108	4501	0	20
108	4502	0	20
108	4503	0	20
108	4504	0	20
108	4505	0	20
108	4506	0	20
108	4507	0	20
108	4508	0	20
108	4509	0	20
108	4510	0	20
108	4511	0	20
108	4512	0	20
108	4513	0	20
108	4514	0	20
108	4515	0	20
108	4516	0	20
108	4517	0	20
108	4518	0	20
108	4519	0	20
108	4521	0	20
108	4522	0	20
108	4523	0	20
108	4524	0	20
108	4525	0	20
108	4526	0	20
108	4527	0	20
108	4528	0	20
108	4529	0	20
108	4530	0	20
108	4531	0	20
108	4532	0	20
108	4533	0	20
108	4534	0	20
108	4535	0	20
108	4536	0	20
108	4537	0	20
108	4538	0	20
108	4539	0	20
108	4540	0	20
108	4541	0	20
108	4542	0	20
108	4543	0	20
108	4544	0	20
108	4545	0	20
108	4546	0	20
108	4547	0	20
108	4548	0	20
108	4549	0	20
108	4550	0	20
108	4551	0	20
108	4552	0	20
108	4553	0	20
108	4554	0	20
108	4555	0	20
108	4556	0	20
108	4557	0	20
108	4558	0	20
108	4559	0	20
108	4560	0	20
108	4561	0	20
108	4562	0	20
108	4563	0	20
108	4564	0	20
108	4565	0	20
108	4566	0	20
108	4567	0	20
108	4568	0	20
108	4569	0	20
108	4570	0	20
108	4571	0	20
108	4572	0	20
108	4573	0	20
108	4574	0	20
108	4575	0	20
108	4576	0	20
108	4577	0	20
108	4578	0	20
108	4579	0	20
108	4580	0	20
108	4581	0	20
108	4582	0	20
108	4583	0	20
108	4584	0	20
108	4585	0	20
108	4586	0	20
108	4587	0	20
108	4591	0	20
108	4592	0	20
108	4593	0	20
108	4594	0	20
108	4595	0	20
108	4596	0	20
108	4597	0	20
108	4598	0	20
108	4599	0	20
108	4600	0	20
108	4601	0	20
108	4602	0	20
108	4603	0	20
108	4604	0	20
108	4605	0	20
108	4606	0	20
108	4607	0	20
108	4608	0	20
108	4609	0	20
108	4610	0	20
108	4611	0	20
108	4612	0	20
108	4613	0	20
108	4614	0	20
108	4615	0	20
108	4616	0	20
108	4617	0	20
108	4618	0	20
108	4619	0	20
108	4620	0	20
108	4621	0	20
108	4622	0	20
108	4623	0	20
108	4624	0	20
108	4625	0	20
108	4626	0	20
108	4627	0	20
108	4628	0	20
108	4629	0	20
108	4630	0	20
108	4631	0	20
108	4632	0	20
108	4633	0	20
108	4634	0	20
108	4635	0	20
108	4636	0	20
108	4637	0	20
108	4638	0	20
108	4639	0	20
108	4640	0	20
108	4641	0	20
108	4642	0	20
108	4643	0	20
108	4644	0	20
108	4645	0	20
108	4646	0	20
108	4647	0	20
108	4648	0	20
108	4649	0	20
108	4650	0	20
108	4651	0	20
108	4588	1	20
108	4652	0	20
108	4653	0	20
108	4654	0	20
108	4655	0	20
108	4656	0	20
108	4657	0	20
108	4658	0	20
108	4659	0	20
108	4660	0	20
108	4661	0	20
108	4662	0	20
108	4663	0	20
108	4664	0	20
108	4665	0	20
108	4666	0	20
108	4667	0	20
108	4668	0	20
108	4669	0	20
108	4670	0	20
108	4671	0	20
108	4672	0	20
108	4673	0	20
108	4674	0	20
108	4675	0	20
108	4676	0	20
108	4677	0	20
108	4678	0	20
108	4679	0	20
108	4680	0	20
108	4681	0	20
108	4682	0	20
108	4683	0	20
108	4684	0	20
108	4685	0	20
108	4686	0	20
108	4689	0	20
108	4690	0	20
108	4691	0	20
108	4692	0	20
108	4693	0	20
108	4694	0	20
108	4695	0	20
108	4696	0	20
109	3977	0	11
109	3978	0	11
109	3979	0	11
109	3980	0	11
109	3981	0	11
109	3982	0	11
109	3983	0	11
109	3984	0	11
109	3985	0	11
109	3986	0	11
109	3987	0	11
109	3988	0	11
109	3989	0	11
109	3990	0	11
109	3991	0	11
109	3992	0	11
109	3993	0	11
109	3994	0	11
109	3995	0	11
109	3996	0	11
109	3997	0	11
109	3998	0	11
109	3999	0	11
109	4000	0	11
109	4001	0	11
109	4002	0	11
109	4003	0	11
109	4004	0	11
109	4005	0	11
109	4006	0	11
109	4007	0	11
109	4008	0	11
109	4009	0	11
109	4010	0	11
109	4011	0	11
109	4012	0	11
109	4013	0	11
109	4014	0	11
109	4017	0	11
109	4018	0	11
109	4019	0	11
109	4020	0	11
109	4021	0	11
109	4022	0	11
109	4023	0	11
109	4024	0	11
109	4025	0	11
109	4026	0	11
109	4027	0	11
109	4028	0	11
109	4029	0	11
109	4030	0	11
109	4031	0	11
109	4032	0	11
109	4033	0	11
109	4034	0	11
109	4035	0	11
109	4036	0	11
109	4037	0	11
109	4038	0	11
109	4039	0	11
109	4040	0	11
109	4041	0	11
109	4042	0	11
109	4043	0	11
109	4044	0	11
109	4045	0	11
109	4046	0	11
109	4047	0	11
109	4048	0	11
109	4049	0	11
109	4050	0	11
109	4051	0	11
109	4052	0	11
109	4053	0	11
109	4054	0	11
109	4055	0	11
109	4056	0	11
109	4057	0	11
109	4058	0	11
109	4059	0	11
109	4060	0	11
109	4061	0	11
109	4062	0	11
109	4063	0	11
109	4064	0	11
109	4065	0	11
109	4066	0	11
109	4067	0	11
109	4068	0	11
109	4069	0	11
109	4070	0	11
109	4071	0	11
109	4072	0	11
109	4073	0	11
109	4074	0	11
109	4075	0	11
109	4076	0	11
109	4077	0	11
109	4078	0	11
109	4079	0	11
109	4080	0	11
109	4081	0	11
109	4082	0	11
109	4083	0	11
109	4084	0	11
109	4085	0	11
109	4086	0	11
109	4087	0	11
109	4088	0	11
109	4089	0	11
109	4090	0	11
109	4091	0	11
109	4092	0	11
109	4093	0	11
109	4094	0	11
109	4095	0	11
109	4096	0	11
109	4097	0	11
109	4098	0	11
109	4099	0	11
109	4100	0	11
109	4101	0	11
109	4102	0	11
109	4103	0	11
109	4104	0	11
109	4105	0	11
109	4106	0	11
109	4107	0	11
109	4108	0	11
109	4109	0	11
109	4110	0	11
109	4111	0	11
109	4112	0	11
109	4113	0	11
109	4114	0	11
109	4115	0	11
109	4116	0	11
108	4687	20	20
108	4688	20	20
109	4117	0	11
109	4118	0	11
109	4119	0	11
109	4120	0	11
109	4121	0	11
109	4122	0	11
109	4123	0	11
109	4124	0	11
109	4125	0	11
109	4126	0	11
109	4127	0	11
109	4128	0	11
109	4129	0	11
109	4130	0	11
109	4131	0	11
109	4132	0	11
109	4133	0	11
109	4134	0	11
109	4135	0	11
109	4136	0	11
109	4137	0	11
109	4138	0	11
109	4139	0	11
109	4140	0	11
109	4141	0	11
109	4142	0	11
109	4143	0	11
109	4144	0	11
109	4145	0	11
109	4146	0	11
109	4147	0	11
109	4148	0	11
109	4149	0	11
109	4150	0	11
109	4151	0	11
109	4152	0	11
109	4153	0	11
109	4154	0	11
109	4155	0	11
109	4156	0	11
109	4157	0	11
109	4158	0	11
109	4159	0	11
109	4160	0	11
109	4161	0	11
109	4162	0	11
109	4163	0	11
109	4164	0	11
109	4165	0	11
109	4166	0	11
109	4167	0	11
109	4168	0	11
109	4169	0	11
109	4170	0	11
109	4171	0	11
109	4172	0	11
109	4173	0	11
109	4174	0	11
109	4175	0	11
109	4176	0	11
109	4177	0	11
109	4178	0	11
109	4179	0	11
109	4180	0	11
109	4181	0	11
109	4182	0	11
109	4183	0	11
109	4184	0	11
109	4185	0	11
109	4186	0	11
109	4187	0	11
109	4188	0	11
109	4189	0	11
109	4190	0	11
109	4191	0	11
109	4192	0	11
109	4193	0	11
109	4194	0	11
109	4195	0	11
109	4196	0	11
109	4197	0	11
109	4198	0	11
109	4199	0	11
109	4200	0	11
109	4201	0	11
109	4202	0	11
109	4203	0	11
109	4204	0	11
109	4205	0	11
109	4206	0	11
109	4207	0	11
109	4208	0	11
109	4209	0	11
109	4210	0	11
109	4211	0	11
109	4212	0	11
109	4213	0	11
109	4214	0	11
109	4215	0	11
109	4216	0	11
109	4217	0	11
109	4218	0	11
109	4219	0	11
109	4220	0	11
109	4221	0	11
109	4222	0	11
109	4223	0	11
109	4224	0	11
109	4225	0	11
109	4226	0	11
109	4227	0	11
109	4228	0	11
109	4229	0	11
109	4230	0	11
109	4231	0	11
109	4232	0	11
109	4233	0	11
109	4234	0	11
109	4235	0	11
109	4236	0	11
109	4237	0	11
109	4238	0	11
109	4239	0	11
109	4240	0	11
109	4241	0	11
109	4242	0	11
109	4243	0	11
109	4244	0	11
109	4245	0	11
109	4246	0	11
109	4247	0	11
109	4248	0	11
109	4249	0	11
109	4250	0	11
109	4251	0	11
109	4252	0	11
109	4253	0	11
109	4254	0	11
109	4255	0	11
109	4256	0	11
109	4257	0	11
109	4258	0	11
109	4259	0	11
109	4260	0	11
109	4261	0	11
109	4262	0	11
109	4263	0	11
109	4264	0	11
109	4265	0	11
109	4266	0	11
109	4267	0	11
109	4268	0	11
109	4269	0	11
109	4270	0	11
109	4271	0	11
109	4272	0	11
109	4273	0	11
109	4274	0	11
109	4275	0	11
109	4276	0	11
109	4277	0	11
109	4278	0	11
109	4279	0	11
109	4280	0	11
109	4281	0	11
109	4282	0	11
109	4283	0	11
109	4284	0	11
109	4285	0	11
109	4286	0	11
109	4287	0	11
109	4288	0	11
109	4289	0	11
109	4290	0	11
109	4291	0	11
109	4292	0	11
109	4293	0	11
109	4294	0	11
109	4295	0	11
109	4296	0	11
109	4297	0	11
109	4298	0	11
109	4299	0	11
109	4300	0	11
109	4301	0	11
109	4302	0	11
109	4303	0	11
109	4304	0	11
109	4305	0	11
109	4306	0	11
109	4307	0	11
109	4308	0	11
109	4309	0	11
109	4310	0	11
109	4311	0	11
109	4312	0	11
109	4313	0	11
109	4314	0	11
109	4315	0	11
109	4316	0	11
109	4317	0	11
109	4318	0	11
109	4319	0	11
109	4320	0	11
109	4321	0	11
109	4322	0	11
109	4323	0	11
109	4324	0	11
109	4325	0	11
109	4326	0	11
109	4327	0	11
109	4328	0	11
109	4329	0	11
109	4330	0	11
109	4331	0	11
109	4332	0	11
109	4333	0	11
109	4334	0	11
109	4335	0	11
109	4336	0	11
109	4337	0	11
109	4338	0	11
109	4339	0	11
109	4340	0	11
109	4345	0	11
109	4346	0	11
109	4347	0	11
109	4348	0	11
109	4349	0	11
109	4350	0	11
109	4351	0	11
109	4352	0	11
109	4353	0	11
109	4354	0	11
109	4355	0	11
109	4356	0	11
109	4357	0	11
109	4358	0	11
109	4359	0	11
109	4360	0	11
109	4361	0	11
109	4362	0	11
109	4363	0	11
109	4364	0	11
109	4365	0	11
109	4366	0	11
109	4367	0	11
109	4368	0	11
109	4369	0	11
109	4370	0	11
109	4371	0	11
109	4372	0	11
109	4373	0	11
109	4374	0	11
109	4375	0	11
109	4376	0	11
109	4377	0	11
109	4378	0	11
109	4379	0	11
109	4380	0	11
109	4381	0	11
109	4382	0	11
109	4383	0	11
109	4384	0	11
109	4385	0	11
109	4386	0	11
109	4387	0	11
109	4388	0	11
109	4389	0	11
109	4390	0	11
109	4391	0	11
109	4392	0	11
109	4393	0	11
109	4394	0	11
109	4395	0	11
109	4396	0	11
109	4397	0	11
109	4398	0	11
109	4399	0	11
109	4400	0	11
109	4401	0	11
109	4402	0	11
109	4403	0	11
109	4404	0	11
109	4405	0	11
109	4406	0	11
109	4407	0	11
109	4408	0	11
109	4409	0	11
109	4410	0	11
109	4411	0	11
109	4412	0	11
109	4413	0	11
109	4414	0	11
109	4415	0	11
109	4416	0	11
109	4417	0	11
109	4418	0	11
109	4419	0	11
109	4420	0	11
109	4421	0	11
109	4422	0	11
109	4423	0	11
109	4424	0	11
109	4425	0	11
109	4426	0	11
109	4427	0	11
109	4428	0	11
109	4429	0	11
109	4430	0	11
109	4431	0	11
109	4432	0	11
109	4433	0	11
109	4434	0	11
109	4435	0	11
109	4436	0	11
109	4437	0	11
109	4438	0	11
109	4439	0	11
109	4440	0	11
109	4441	0	11
109	4442	0	11
109	4443	0	11
109	4444	0	11
109	4445	0	11
109	4446	0	11
109	4447	0	11
109	4448	0	11
109	4449	0	11
109	4450	0	11
109	4451	0	11
109	4452	0	11
109	4453	0	11
109	4454	0	11
109	4455	0	11
109	4456	0	11
109	4457	0	11
109	4458	0	11
109	4459	0	11
109	4460	0	11
109	4461	0	11
109	4462	0	11
109	4463	0	11
109	4464	0	11
109	4465	0	11
109	4466	0	11
109	4467	0	11
109	4468	0	11
109	4469	0	11
109	4470	0	11
109	4471	0	11
109	4472	0	11
109	4473	0	11
109	4474	0	11
109	4475	0	11
109	4476	0	11
109	4477	0	11
109	4478	0	11
109	4479	0	11
109	4480	0	11
109	4481	0	11
109	4482	0	11
109	4483	0	11
109	4484	0	11
109	4485	0	11
109	4486	0	11
109	4487	0	11
109	4488	0	11
109	4489	0	11
109	4490	0	11
109	4491	0	11
109	4492	0	11
109	4493	0	11
109	4494	0	11
109	4495	0	11
109	4496	0	11
109	4497	0	11
109	4498	0	11
109	4499	0	11
109	4500	0	11
109	4501	0	11
109	4502	0	11
109	4503	0	11
109	4504	0	11
109	4505	0	11
109	4506	0	11
109	4507	0	11
109	4508	0	11
109	4509	0	11
109	4510	0	11
109	4511	0	11
109	4512	0	11
109	4513	0	11
109	4514	0	11
109	4515	0	11
109	4516	0	11
109	4517	0	11
109	4518	0	11
109	4519	0	11
109	4520	0	11
109	4521	0	11
109	4522	0	11
109	4523	0	11
109	4524	0	11
109	4525	0	11
109	4526	0	11
109	4527	0	11
109	4528	0	11
109	4529	0	11
109	4530	0	11
109	4531	0	11
109	4532	0	11
109	4533	0	11
109	4534	0	11
109	4535	0	11
109	4536	0	11
109	4537	0	11
109	4538	0	11
109	4539	0	11
109	4540	0	11
109	4541	0	11
109	4542	0	11
109	4543	0	11
109	4544	0	11
109	4545	0	11
109	4546	0	11
109	4547	0	11
109	4548	0	11
109	4549	0	11
109	4550	0	11
109	4551	0	11
109	4552	0	11
109	4553	0	11
109	4554	0	11
109	4555	0	11
109	4556	0	11
109	4557	0	11
109	4558	0	11
109	4559	0	11
109	4560	0	11
109	4561	0	11
109	4562	0	11
109	4563	0	11
109	4564	0	11
109	4565	0	11
109	4566	0	11
109	4567	0	11
109	4568	0	11
109	4569	0	11
109	4570	0	11
109	4571	0	11
109	4572	0	11
109	4573	0	11
109	4574	0	11
109	4575	0	11
109	4576	0	11
109	4577	0	11
109	4578	0	11
109	4579	0	11
109	4580	0	11
109	4581	0	11
109	4582	0	11
109	4583	0	11
109	4584	0	11
109	4585	0	11
109	4586	0	11
109	4587	0	11
109	4588	0	11
109	4589	0	11
109	4590	0	11
109	4591	0	11
109	4592	0	11
109	4593	0	11
109	4594	0	11
109	4595	0	11
109	4596	0	11
109	4597	0	11
109	4598	0	11
109	4599	0	11
109	4600	0	11
109	4601	0	11
109	4602	0	11
109	4603	0	11
109	4604	0	11
109	4605	0	11
109	4606	0	11
109	4607	0	11
109	4608	0	11
109	4609	0	11
109	4610	0	11
109	4611	0	11
109	4612	0	11
109	4613	0	11
109	4614	0	11
109	4615	0	11
109	4616	0	11
109	4617	0	11
109	4618	0	11
109	4619	0	11
109	4620	0	11
109	4621	0	11
109	4622	0	11
109	4623	0	11
109	4624	0	11
109	4625	0	11
109	4626	0	11
109	4627	0	11
109	4628	0	11
109	4629	0	11
109	4630	0	11
109	4631	0	11
109	4632	0	11
109	4633	0	11
109	4634	0	11
109	4635	0	11
109	4636	0	11
109	4637	0	11
109	4638	0	11
109	4639	0	11
109	4640	0	11
109	4641	0	11
109	4642	0	11
109	4643	0	11
109	4644	0	11
109	4645	0	11
109	4646	0	11
109	4647	0	11
109	4648	0	11
109	4649	0	11
109	4650	0	11
109	4651	0	11
109	4652	0	11
109	4653	0	11
109	4654	0	11
109	4655	0	11
109	4656	0	11
109	4657	0	11
109	4658	0	11
109	4659	0	11
109	4660	0	11
109	4661	0	11
109	4662	0	11
109	4663	0	11
109	4664	0	11
109	4665	0	11
109	4666	0	11
109	4667	0	11
109	4668	0	11
109	4669	0	11
109	4670	0	11
109	4671	0	11
109	4672	0	11
109	4673	0	11
109	4674	0	11
109	4675	0	11
109	4676	0	11
109	4677	0	11
109	4678	0	11
109	4679	0	11
109	4680	0	11
109	4681	0	11
109	4682	0	11
109	4683	0	11
109	4684	0	11
109	4685	0	11
109	4686	0	11
109	4687	0	11
109	4688	0	11
109	4689	0	11
109	4690	0	11
109	4691	0	11
110	3977	0	6
110	3978	0	6
110	3979	0	6
110	3980	0	6
110	3981	0	6
110	3982	0	6
110	3983	0	6
110	3984	0	6
110	3985	0	6
110	3986	0	6
110	3987	0	6
110	3988	0	6
110	3989	0	6
110	3990	0	6
110	3991	0	6
110	3992	0	6
110	3993	0	6
110	3994	0	6
110	3995	0	6
110	3996	0	6
110	3997	0	6
110	3998	0	6
110	3999	0	6
110	4000	0	6
110	4001	0	6
110	4002	0	6
110	4003	0	6
110	4004	0	6
110	4005	0	6
110	4006	0	6
110	4007	0	6
110	4008	0	6
110	4009	0	6
110	4010	0	6
110	4011	0	6
110	4012	0	6
110	4013	0	6
110	4014	0	6
110	4015	0	6
110	4016	0	6
110	4017	0	6
110	4018	0	6
110	4019	0	6
110	4020	0	6
110	4021	0	6
110	4022	0	6
110	4023	0	6
110	4024	0	6
110	4025	0	6
110	4026	0	6
110	4027	0	6
110	4028	0	6
110	4029	0	6
110	4030	0	6
110	4031	0	6
110	4032	0	6
110	4033	0	6
110	4034	0	6
110	4035	0	6
110	4036	0	6
110	4037	0	6
110	4038	0	6
110	4039	0	6
110	4040	0	6
110	4041	0	6
110	4042	0	6
110	4043	0	6
110	4044	0	6
110	4045	0	6
110	4046	0	6
110	4047	0	6
110	4048	0	6
110	4049	0	6
110	4050	0	6
110	4051	0	6
110	4052	0	6
110	4053	0	6
110	4054	0	6
110	4055	0	6
110	4056	0	6
110	4057	0	6
110	4058	0	6
110	4059	0	6
110	4060	0	6
110	4061	0	6
110	4062	0	6
110	4063	0	6
110	4064	0	6
110	4065	0	6
110	4066	0	6
110	4067	0	6
110	4068	0	6
110	4069	0	6
110	4070	0	6
110	4071	0	6
110	4072	0	6
110	4073	0	6
110	4074	0	6
110	4075	0	6
110	4076	0	6
110	4077	0	6
110	4078	0	6
110	4079	0	6
110	4080	0	6
110	4081	0	6
110	4082	0	6
110	4083	0	6
110	4084	0	6
110	4085	0	6
110	4086	0	6
110	4087	0	6
110	4088	0	6
110	4089	0	6
110	4090	0	6
110	4091	0	6
110	4092	0	6
110	4093	0	6
110	4094	0	6
110	4095	0	6
110	4096	0	6
110	4097	0	6
110	4098	0	6
110	4099	0	6
110	4100	0	6
110	4101	0	6
110	4102	0	6
110	4103	0	6
110	4104	0	6
110	4105	0	6
110	4106	0	6
110	4107	0	6
110	4108	0	6
110	4109	0	6
110	4110	0	6
110	4111	0	6
110	4112	0	6
110	4113	0	6
110	4114	0	6
110	4115	0	6
110	4116	0	6
110	4117	0	6
110	4118	0	6
110	4119	0	6
110	4120	0	6
110	4125	0	6
110	4128	0	6
110	4129	0	6
110	4130	0	6
110	4131	0	6
110	4132	0	6
110	4133	0	6
110	4134	0	6
110	4135	0	6
110	4136	0	6
109	4692	1	11
109	4693	1	11
109	4694	1	11
109	4695	1	11
110	4126	1	6
110	4127	1	6
110	4137	0	6
110	4138	0	6
110	4139	0	6
110	4140	0	6
110	4141	0	6
110	4142	0	6
110	4143	0	6
110	4144	0	6
110	4145	0	6
110	4146	0	6
110	4147	0	6
110	4148	0	6
110	4149	0	6
110	4150	0	6
110	4151	0	6
110	4152	0	6
110	4153	0	6
110	4154	0	6
110	4155	0	6
110	4156	0	6
110	4157	0	6
110	4158	0	6
110	4159	0	6
110	4160	0	6
110	4161	0	6
110	4162	0	6
110	4163	0	6
110	4164	0	6
110	4165	0	6
110	4166	0	6
110	4167	0	6
110	4168	0	6
110	4169	0	6
110	4170	0	6
110	4171	0	6
110	4172	0	6
110	4173	0	6
110	4177	0	6
110	4178	0	6
110	4179	0	6
110	4180	0	6
110	4181	0	6
110	4182	0	6
110	4183	0	6
110	4184	0	6
110	4185	0	6
110	4186	0	6
110	4187	0	6
110	4188	0	6
110	4189	0	6
110	4190	0	6
110	4191	0	6
110	4192	0	6
110	4193	0	6
110	4194	0	6
110	4195	0	6
110	4196	0	6
110	4197	0	6
110	4198	0	6
110	4199	0	6
110	4200	0	6
110	4201	0	6
110	4202	0	6
110	4206	0	6
110	4207	0	6
110	4208	0	6
110	4209	0	6
110	4210	0	6
110	4211	0	6
110	4212	0	6
110	4213	0	6
110	4214	0	6
110	4215	0	6
110	4216	0	6
110	4217	0	6
110	4218	0	6
110	4219	0	6
110	4220	0	6
110	4221	0	6
110	4222	0	6
110	4223	0	6
110	4224	0	6
110	4225	0	6
110	4226	0	6
110	4227	0	6
110	4228	0	6
110	4229	0	6
110	4230	0	6
110	4231	0	6
110	4232	0	6
110	4233	0	6
110	4234	0	6
110	4235	0	6
110	4236	0	6
110	4237	0	6
110	4238	0	6
110	4239	0	6
110	4240	0	6
110	4241	0	6
110	4242	0	6
110	4243	0	6
110	4244	0	6
110	4245	0	6
110	4246	0	6
110	4247	0	6
110	4248	0	6
110	4249	0	6
110	4250	0	6
110	4251	0	6
110	4252	0	6
110	4253	0	6
110	4254	0	6
110	4255	0	6
110	4256	0	6
110	4257	0	6
110	4258	0	6
110	4259	0	6
110	4260	0	6
110	4261	0	6
110	4262	0	6
110	4263	0	6
110	4264	0	6
110	4265	0	6
110	4266	0	6
110	4267	0	6
110	4268	0	6
110	4269	0	6
110	4270	0	6
110	4271	0	6
110	4272	0	6
110	4273	0	6
110	4274	0	6
110	4275	0	6
110	4276	0	6
110	4277	0	6
110	4278	0	6
110	4279	0	6
110	4280	0	6
110	4281	0	6
110	4282	0	6
110	4283	0	6
110	4284	0	6
110	4285	0	6
110	4286	0	6
110	4287	0	6
110	4288	0	6
110	4289	0	6
110	4290	0	6
110	4291	0	6
110	4292	0	6
110	4293	0	6
110	4294	0	6
110	4295	0	6
110	4296	0	6
110	4297	0	6
110	4298	0	6
110	4299	0	6
110	4300	0	6
110	4301	0	6
110	4302	0	6
110	4303	0	6
110	4304	0	6
110	4305	0	6
110	4306	0	6
110	4307	0	6
110	4308	0	6
110	4309	0	6
110	4310	0	6
110	4311	0	6
110	4312	0	6
110	4313	0	6
110	4314	0	6
110	4315	0	6
110	4316	0	6
110	4317	0	6
110	4318	0	6
110	4319	0	6
110	4320	0	6
110	4321	0	6
110	4203	6	6
110	4204	6	6
110	4205	6	6
110	4322	0	6
110	4323	0	6
110	4324	0	6
110	4325	0	6
110	4326	0	6
110	4327	0	6
110	4328	0	6
110	4329	0	6
110	4330	0	6
110	4331	0	6
110	4332	0	6
110	4333	0	6
110	4334	0	6
110	4335	0	6
110	4336	0	6
110	4337	0	6
110	4338	0	6
110	4339	0	6
110	4340	0	6
110	4341	0	6
110	4342	0	6
110	4343	0	6
110	4344	0	6
110	4345	0	6
110	4346	0	6
110	4347	0	6
110	4348	0	6
110	4349	0	6
110	4350	0	6
110	4351	0	6
110	4352	0	6
110	4353	0	6
110	4354	0	6
110	4355	0	6
110	4356	0	6
110	4357	0	6
110	4358	0	6
110	4359	0	6
110	4360	0	6
110	4361	0	6
110	4362	0	6
110	4363	0	6
110	4364	0	6
110	4365	0	6
110	4366	0	6
110	4367	0	6
110	4368	0	6
110	4369	0	6
110	4370	0	6
110	4371	0	6
110	4372	0	6
110	4373	0	6
110	4374	0	6
110	4375	0	6
110	4376	0	6
110	4377	0	6
110	4378	0	6
110	4379	0	6
110	4380	0	6
110	4381	0	6
110	4382	0	6
110	4383	0	6
110	4384	0	6
110	4385	0	6
110	4386	0	6
110	4387	0	6
110	4388	0	6
110	4389	0	6
110	4390	0	6
110	4391	0	6
110	4392	0	6
110	4393	0	6
110	4394	0	6
110	4395	0	6
110	4400	0	6
110	4401	0	6
110	4402	0	6
110	4403	0	6
110	4404	0	6
110	4405	0	6
110	4406	0	6
110	4407	0	6
110	4408	0	6
110	4409	0	6
110	4410	0	6
110	4411	0	6
110	4412	0	6
110	4413	0	6
110	4414	0	6
110	4415	0	6
110	4416	0	6
110	4417	0	6
110	4418	0	6
110	4419	0	6
110	4420	0	6
110	4421	0	6
110	4422	0	6
110	4423	0	6
110	4424	0	6
110	4425	0	6
110	4426	0	6
110	4427	0	6
110	4428	0	6
110	4429	0	6
110	4430	0	6
110	4431	0	6
110	4432	0	6
110	4433	0	6
110	4434	0	6
110	4435	0	6
110	4436	0	6
110	4437	0	6
110	4438	0	6
110	4439	0	6
110	4440	0	6
110	4441	0	6
110	4442	0	6
110	4443	0	6
110	4444	0	6
110	4445	0	6
110	4446	0	6
110	4447	0	6
110	4448	0	6
110	4449	0	6
110	4450	0	6
110	4451	0	6
110	4452	0	6
110	4453	0	6
110	4454	0	6
110	4455	0	6
110	4456	0	6
110	4457	0	6
110	4458	0	6
110	4459	0	6
110	4460	0	6
110	4465	0	6
110	4466	0	6
110	4467	0	6
110	4468	0	6
110	4469	0	6
110	4470	0	6
110	4471	0	6
110	4472	0	6
110	4473	0	6
110	4474	0	6
110	4475	0	6
110	4476	0	6
110	4477	0	6
110	4478	0	6
110	4479	0	6
110	4480	0	6
110	4481	0	6
110	4482	0	6
110	4483	0	6
110	4484	0	6
110	4485	0	6
110	4486	0	6
110	4487	0	6
110	4488	0	6
110	4489	0	6
110	4490	0	6
110	4491	0	6
110	4492	0	6
110	4493	0	6
110	4494	0	6
110	4495	0	6
110	4496	0	6
110	4497	0	6
110	4498	0	6
110	4499	0	6
110	4500	0	6
110	4501	0	6
110	4502	0	6
110	4503	0	6
110	4504	0	6
110	4505	0	6
110	4506	0	6
110	4396	1	6
110	4397	1	6
110	4398	1	6
110	4399	1	6
110	4507	0	6
110	4508	0	6
110	4509	0	6
110	4510	0	6
110	4511	0	6
110	4512	0	6
110	4513	0	6
110	4514	0	6
110	4515	0	6
110	4516	0	6
110	4517	0	6
110	4518	0	6
110	4519	0	6
110	4520	0	6
110	4521	0	6
110	4522	0	6
110	4523	0	6
110	4524	0	6
110	4525	0	6
110	4526	0	6
110	4527	0	6
110	4528	0	6
110	4529	0	6
110	4530	0	6
110	4531	0	6
110	4532	0	6
110	4533	0	6
110	4534	0	6
110	4535	0	6
110	4536	0	6
110	4537	0	6
110	4538	0	6
110	4539	0	6
110	4540	0	6
110	4541	0	6
110	4542	0	6
110	4543	0	6
110	4544	0	6
110	4545	0	6
110	4546	0	6
110	4547	0	6
110	4548	0	6
110	4549	0	6
110	4550	0	6
110	4551	0	6
110	4552	0	6
110	4553	0	6
110	4554	0	6
110	4555	0	6
110	4556	0	6
110	4557	0	6
110	4558	0	6
110	4559	0	6
110	4560	0	6
110	4561	0	6
110	4562	0	6
110	4563	0	6
110	4564	0	6
110	4565	0	6
110	4566	0	6
110	4567	0	6
110	4568	0	6
110	4569	0	6
110	4570	0	6
110	4571	0	6
110	4572	0	6
110	4573	0	6
110	4574	0	6
110	4575	0	6
110	4576	0	6
110	4577	0	6
110	4578	0	6
110	4579	0	6
110	4580	0	6
110	4581	0	6
110	4582	0	6
110	4583	0	6
110	4584	0	6
110	4585	0	6
110	4586	0	6
110	4587	0	6
110	4588	0	6
110	4589	0	6
110	4590	0	6
110	4591	0	6
110	4592	0	6
110	4593	0	6
110	4594	0	6
110	4595	0	6
110	4596	0	6
110	4597	0	6
110	4598	0	6
110	4599	0	6
110	4600	0	6
110	4601	0	6
110	4602	0	6
110	4603	0	6
110	4604	0	6
110	4605	0	6
110	4606	0	6
110	4607	0	6
110	4608	0	6
110	4609	0	6
110	4610	0	6
110	4611	0	6
110	4612	0	6
110	4613	0	6
110	4614	0	6
110	4615	0	6
110	4616	0	6
110	4617	0	6
110	4618	0	6
110	4619	0	6
110	4620	0	6
110	4621	0	6
110	4622	0	6
110	4623	0	6
110	4624	0	6
110	4625	0	6
110	4626	0	6
110	4627	0	6
110	4628	0	6
110	4629	0	6
110	4630	0	6
110	4631	0	6
110	4632	0	6
110	4633	0	6
110	4634	0	6
110	4635	0	6
110	4636	0	6
110	4637	0	6
110	4638	0	6
110	4639	0	6
110	4640	0	6
110	4641	0	6
110	4642	0	6
110	4643	0	6
110	4644	0	6
110	4645	0	6
110	4646	0	6
110	4647	0	6
110	4648	0	6
110	4649	0	6
110	4650	0	6
110	4651	0	6
110	4652	0	6
110	4653	0	6
110	4654	0	6
110	4655	0	6
110	4656	0	6
110	4657	0	6
110	4658	0	6
110	4659	0	6
110	4660	0	6
110	4661	0	6
110	4662	0	6
110	4663	0	6
110	4668	0	6
110	4669	0	6
110	4670	0	6
110	4671	0	6
110	4672	0	6
110	4673	0	6
110	4674	0	6
110	4675	0	6
110	4676	0	6
110	4677	0	6
110	4678	0	6
110	4679	0	6
110	4680	0	6
110	4681	0	6
110	4682	0	6
110	4683	0	6
110	4684	0	6
110	4685	0	6
110	4686	0	6
110	4687	0	6
110	4688	0	6
110	4689	0	6
110	4690	0	6
110	4691	0	6
110	4692	0	6
110	4693	0	6
110	4694	0	6
110	4695	0	6
110	4696	0	6
111	3977	0	6
111	3978	0	6
111	3979	0	6
111	3980	0	6
111	3981	0	6
111	3982	0	6
111	3983	0	6
111	3984	0	6
111	3985	0	6
111	3986	0	6
111	3987	0	6
111	3988	0	6
111	3989	0	6
111	3990	0	6
111	3991	0	6
111	3992	0	6
111	3993	0	6
111	3994	0	6
111	3995	0	6
111	3996	0	6
111	3997	0	6
111	3998	0	6
111	3999	0	6
111	4000	0	6
111	4001	0	6
111	4002	0	6
111	4003	0	6
111	4004	0	6
111	4005	0	6
111	4007	0	6
111	4008	0	6
111	4009	0	6
111	4010	0	6
111	4011	0	6
111	4012	0	6
111	4013	0	6
111	4014	0	6
111	4015	0	6
111	4016	0	6
111	4017	0	6
111	4018	0	6
111	4019	0	6
111	4020	0	6
111	4021	0	6
111	4022	0	6
111	4023	0	6
111	4024	0	6
111	4025	0	6
111	4026	0	6
111	4027	0	6
111	4028	0	6
111	4029	0	6
111	4030	0	6
111	4031	0	6
111	4032	0	6
111	4033	0	6
111	4034	0	6
111	4035	0	6
111	4036	0	6
111	4037	0	6
111	4038	0	6
111	4039	0	6
111	4040	0	6
111	4041	0	6
111	4042	0	6
111	4043	0	6
111	4044	0	6
111	4045	0	6
111	4046	0	6
111	4047	0	6
111	4048	0	6
111	4049	0	6
111	4050	0	6
111	4051	0	6
111	4052	0	6
111	4053	0	6
111	4054	0	6
111	4055	0	6
111	4056	0	6
111	4057	0	6
111	4058	0	6
111	4059	0	6
111	4060	0	6
111	4061	0	6
111	4062	0	6
111	4063	0	6
111	4064	0	6
111	4065	0	6
111	4066	0	6
111	4067	0	6
111	4068	0	6
111	4069	0	6
111	4070	0	6
111	4071	0	6
111	4072	0	6
111	4073	0	6
111	4074	0	6
111	4075	0	6
111	4076	0	6
111	4077	0	6
111	4078	0	6
111	4079	0	6
111	4080	0	6
111	4081	0	6
111	4082	0	6
111	4083	0	6
111	4087	0	6
111	4088	0	6
111	4089	0	6
111	4090	0	6
111	4091	0	6
111	4092	0	6
111	4093	0	6
111	4094	0	6
111	4095	0	6
111	4096	0	6
111	4097	0	6
111	4098	0	6
111	4099	0	6
111	4100	0	6
111	4101	0	6
111	4102	0	6
111	4103	0	6
111	4104	0	6
111	4105	0	6
111	4106	0	6
111	4107	0	6
111	4108	0	6
111	4109	0	6
111	4110	0	6
111	4111	0	6
111	4112	0	6
111	4113	0	6
111	4114	0	6
111	4115	0	6
111	4116	0	6
111	4117	0	6
111	4118	0	6
111	4119	0	6
111	4120	0	6
111	4121	0	6
111	4122	0	6
111	4123	0	6
111	4124	0	6
111	4125	0	6
111	4126	0	6
111	4127	0	6
111	4128	0	6
111	4129	0	6
111	4130	0	6
111	4131	0	6
111	4132	0	6
111	4133	0	6
111	4134	0	6
111	4141	0	6
111	4142	0	6
111	4143	0	6
111	4144	0	6
111	4145	0	6
111	4146	0	6
111	4147	0	6
111	4148	0	6
111	4149	0	6
111	4150	0	6
111	4151	0	6
111	4152	0	6
111	4153	0	6
111	4154	0	6
111	4155	0	6
111	4156	0	6
111	4084	1	6
111	4135	1	6
111	4136	1	6
111	4137	1	6
111	4157	0	6
111	4158	0	6
111	4159	0	6
111	4160	0	6
111	4161	0	6
111	4162	0	6
111	4163	0	6
111	4164	0	6
111	4165	0	6
111	4166	0	6
111	4167	0	6
111	4168	0	6
111	4169	0	6
111	4170	0	6
111	4171	0	6
111	4172	0	6
111	4173	0	6
111	4174	0	6
111	4175	0	6
111	4176	0	6
111	4177	0	6
111	4178	0	6
111	4182	0	6
111	4183	0	6
111	4184	0	6
111	4185	0	6
111	4186	0	6
111	4187	0	6
111	4188	0	6
111	4189	0	6
111	4190	0	6
111	4191	0	6
111	4192	0	6
111	4193	0	6
111	4194	0	6
111	4195	0	6
111	4196	0	6
111	4197	0	6
111	4198	0	6
111	4199	0	6
111	4200	0	6
111	4201	0	6
111	4202	0	6
111	4203	0	6
111	4204	0	6
111	4205	0	6
111	4206	0	6
111	4207	0	6
111	4208	0	6
111	4209	0	6
111	4210	0	6
111	4211	0	6
111	4212	0	6
111	4213	0	6
111	4214	0	6
111	4215	0	6
111	4216	0	6
111	4217	0	6
111	4218	0	6
111	4219	0	6
111	4220	0	6
111	4221	0	6
111	4222	0	6
111	4223	0	6
111	4224	0	6
111	4225	0	6
111	4226	0	6
111	4227	0	6
111	4228	0	6
111	4229	0	6
111	4230	0	6
111	4233	0	6
111	4234	0	6
111	4235	0	6
111	4236	0	6
111	4237	0	6
111	4238	0	6
111	4239	0	6
111	4240	0	6
111	4241	0	6
111	4242	0	6
111	4243	0	6
111	4244	0	6
111	4245	0	6
111	4246	0	6
111	4247	0	6
111	4248	0	6
111	4249	0	6
111	4250	0	6
111	4251	0	6
111	4252	0	6
111	4253	0	6
111	4254	0	6
111	4255	0	6
111	4256	0	6
111	4257	0	6
111	4258	0	6
111	4259	0	6
111	4260	0	6
111	4261	0	6
111	4262	0	6
111	4263	0	6
111	4264	0	6
111	4265	0	6
111	4268	0	6
111	4269	0	6
111	4270	0	6
111	4271	0	6
111	4272	0	6
111	4273	0	6
111	4274	0	6
111	4275	0	6
111	4276	0	6
111	4277	0	6
111	4278	0	6
111	4279	0	6
111	4280	0	6
111	4281	0	6
111	4282	0	6
111	4283	0	6
111	4284	0	6
111	4285	0	6
111	4286	0	6
111	4287	0	6
111	4288	0	6
111	4289	0	6
111	4290	0	6
111	4291	0	6
111	4292	0	6
111	4293	0	6
111	4294	0	6
111	4295	0	6
111	4296	0	6
111	4297	0	6
111	4298	0	6
111	4299	0	6
111	4300	0	6
111	4301	0	6
111	4302	0	6
111	4303	0	6
111	4304	0	6
111	4305	0	6
111	4306	0	6
111	4307	0	6
111	4308	0	6
111	4309	0	6
111	4310	0	6
111	4311	0	6
111	4312	0	6
111	4313	0	6
111	4314	0	6
111	4315	0	6
111	4316	0	6
111	4317	0	6
111	4318	0	6
111	4319	0	6
111	4320	0	6
111	4321	0	6
111	4322	0	6
111	4323	0	6
111	4324	0	6
111	4325	0	6
111	4326	0	6
111	4327	0	6
111	4328	0	6
111	4329	0	6
111	4330	0	6
111	4331	0	6
111	4332	0	6
111	4333	0	6
111	4334	0	6
111	4335	0	6
111	4336	0	6
111	4337	0	6
111	4338	0	6
111	4339	0	6
111	4340	0	6
111	4341	0	6
111	4266	6	6
111	4267	6	6
111	4231	1	6
111	4232	1	6
111	4342	0	6
111	4343	0	6
111	4344	0	6
111	4345	0	6
111	4346	0	6
111	4347	0	6
111	4348	0	6
111	4349	0	6
111	4350	0	6
111	4351	0	6
111	4352	0	6
111	4353	0	6
111	4354	0	6
111	4355	0	6
111	4356	0	6
111	4357	0	6
111	4358	0	6
111	4359	0	6
111	4360	0	6
111	4361	0	6
111	4362	0	6
111	4363	0	6
111	4364	0	6
111	4365	0	6
111	4366	0	6
111	4367	0	6
111	4368	0	6
111	4369	0	6
111	4370	0	6
111	4371	0	6
111	4372	0	6
111	4373	0	6
111	4374	0	6
111	4375	0	6
111	4376	0	6
111	4377	0	6
111	4378	0	6
111	4379	0	6
111	4380	0	6
111	4381	0	6
111	4382	0	6
111	4383	0	6
111	4384	0	6
111	4385	0	6
111	4386	0	6
111	4387	0	6
111	4388	0	6
111	4389	0	6
111	4390	0	6
111	4391	0	6
111	4392	0	6
111	4393	0	6
111	4394	0	6
111	4395	0	6
111	4396	0	6
111	4397	0	6
111	4398	0	6
111	4399	0	6
111	4400	0	6
111	4401	0	6
111	4402	0	6
111	4403	0	6
111	4404	0	6
111	4405	0	6
111	4406	0	6
111	4407	0	6
111	4408	0	6
111	4409	0	6
111	4410	0	6
111	4411	0	6
111	4412	0	6
111	4413	0	6
111	4414	0	6
111	4415	0	6
111	4416	0	6
111	4417	0	6
111	4418	0	6
111	4419	0	6
111	4420	0	6
111	4421	0	6
111	4422	0	6
111	4423	0	6
111	4424	0	6
111	4425	0	6
111	4426	0	6
111	4427	0	6
111	4428	0	6
111	4429	0	6
111	4430	0	6
111	4431	0	6
111	4432	0	6
111	4433	0	6
111	4434	0	6
111	4435	0	6
111	4436	0	6
111	4438	0	6
111	4439	0	6
111	4440	0	6
111	4441	0	6
111	4442	0	6
111	4443	0	6
111	4444	0	6
111	4445	0	6
111	4446	0	6
111	4447	0	6
111	4448	0	6
111	4449	0	6
111	4450	0	6
111	4451	0	6
111	4452	0	6
111	4453	0	6
111	4454	0	6
111	4455	0	6
111	4456	0	6
111	4457	0	6
111	4458	0	6
111	4459	0	6
111	4460	0	6
111	4461	0	6
111	4462	0	6
111	4463	0	6
111	4464	0	6
111	4465	0	6
111	4466	0	6
111	4467	0	6
111	4468	0	6
111	4469	0	6
111	4470	0	6
111	4471	0	6
111	4472	0	6
111	4473	0	6
111	4474	0	6
111	4475	0	6
111	4476	0	6
111	4477	0	6
111	4478	0	6
111	4479	0	6
111	4480	0	6
111	4481	0	6
111	4482	0	6
111	4483	0	6
111	4484	0	6
111	4485	0	6
111	4486	0	6
111	4487	0	6
111	4488	0	6
111	4489	0	6
111	4490	0	6
111	4491	0	6
111	4492	0	6
111	4493	0	6
111	4494	0	6
111	4495	0	6
111	4496	0	6
111	4497	0	6
111	4498	0	6
111	4499	0	6
111	4500	0	6
111	4501	0	6
111	4502	0	6
111	4503	0	6
111	4504	0	6
111	4505	0	6
111	4506	0	6
111	4507	0	6
111	4508	0	6
111	4509	0	6
111	4510	0	6
111	4511	0	6
111	4512	0	6
111	4513	0	6
111	4514	0	6
111	4515	0	6
111	4516	0	6
111	4517	0	6
111	4518	0	6
111	4519	0	6
111	4520	0	6
111	4521	0	6
111	4522	0	6
111	4523	0	6
111	4524	0	6
111	4525	0	6
111	4526	0	6
111	4527	0	6
111	4528	0	6
111	4529	0	6
111	4531	0	6
111	4532	0	6
111	4533	0	6
111	4534	0	6
111	4535	0	6
111	4536	0	6
111	4537	0	6
111	4538	0	6
111	4539	0	6
111	4540	0	6
111	4541	0	6
111	4542	0	6
111	4543	0	6
111	4544	0	6
111	4545	0	6
111	4546	0	6
111	4547	0	6
111	4548	0	6
111	4549	0	6
111	4550	0	6
111	4551	0	6
111	4552	0	6
111	4553	0	6
111	4554	0	6
111	4555	0	6
111	4556	0	6
111	4557	0	6
111	4558	0	6
111	4559	0	6
111	4560	0	6
111	4561	0	6
111	4562	0	6
111	4563	0	6
111	4564	0	6
111	4565	0	6
111	4566	0	6
111	4567	0	6
111	4568	0	6
111	4569	0	6
111	4570	0	6
111	4571	0	6
111	4572	0	6
111	4573	0	6
111	4574	0	6
111	4575	0	6
111	4576	0	6
111	4577	0	6
111	4578	0	6
111	4579	0	6
111	4580	0	6
111	4581	0	6
111	4582	0	6
111	4583	0	6
111	4584	0	6
111	4585	0	6
111	4586	0	6
111	4587	0	6
111	4588	0	6
111	4589	0	6
111	4590	0	6
111	4591	0	6
111	4592	0	6
111	4593	0	6
111	4594	0	6
111	4595	0	6
111	4596	0	6
111	4597	0	6
111	4598	0	6
111	4599	0	6
111	4600	0	6
111	4601	0	6
111	4602	0	6
111	4603	0	6
111	4604	0	6
111	4605	0	6
111	4606	0	6
111	4607	0	6
111	4608	0	6
111	4609	0	6
111	4610	0	6
111	4611	0	6
111	4612	0	6
111	4613	0	6
111	4614	0	6
111	4615	0	6
111	4616	0	6
111	4617	0	6
111	4618	0	6
111	4619	0	6
111	4620	0	6
111	4621	0	6
111	4622	0	6
111	4623	0	6
111	4624	0	6
111	4625	0	6
111	4626	0	6
111	4627	0	6
111	4628	0	6
111	4629	0	6
111	4630	0	6
111	4631	0	6
111	4632	0	6
111	4633	0	6
111	4634	0	6
111	4635	0	6
111	4636	0	6
111	4637	0	6
111	4638	0	6
111	4639	0	6
111	4640	0	6
111	4641	0	6
111	4642	0	6
111	4643	0	6
111	4644	0	6
111	4645	0	6
111	4646	0	6
111	4647	0	6
111	4648	0	6
111	4649	0	6
111	4650	0	6
111	4651	0	6
111	4652	0	6
111	4653	0	6
111	4654	0	6
111	4655	0	6
111	4656	0	6
111	4657	0	6
111	4658	0	6
111	4659	0	6
111	4660	0	6
111	4661	0	6
111	4662	0	6
111	4663	0	6
111	4664	0	6
111	4665	0	6
111	4666	0	6
111	4667	0	6
111	4668	0	6
111	4669	0	6
111	4670	0	6
111	4671	0	6
111	4672	0	6
111	4673	0	6
111	4674	0	6
111	4675	0	6
111	4676	0	6
111	4677	0	6
111	4678	0	6
111	4679	0	6
111	4680	0	6
111	4681	0	6
111	4682	0	6
111	4683	0	6
111	4684	0	6
111	4685	0	6
111	4686	0	6
111	4687	0	6
111	4688	0	6
111	4689	0	6
111	4690	0	6
111	4691	0	6
111	4692	0	6
111	4693	0	6
111	4694	0	6
111	4695	0	6
111	4696	0	6
112	3977	0	13
112	3978	0	13
112	3979	0	13
112	3980	0	13
112	3981	0	13
112	3982	0	13
112	3983	0	13
112	3984	0	13
112	3985	0	13
112	3986	0	13
112	3987	0	13
112	3988	0	13
112	3989	0	13
112	3990	0	13
112	3991	0	13
112	3992	0	13
112	3993	0	13
112	3994	0	13
112	3995	0	13
112	3996	0	13
112	3997	0	13
112	3998	0	13
112	3999	0	13
112	4000	0	13
112	4001	0	13
112	4002	0	13
112	4003	0	13
112	4004	0	13
112	4005	0	13
112	4006	0	13
112	4007	0	13
112	4008	0	13
112	4009	0	13
112	4010	0	13
112	4011	0	13
112	4012	0	13
112	4013	0	13
112	4014	0	13
112	4015	0	13
112	4016	0	13
112	4017	0	13
112	4018	0	13
112	4019	0	13
112	4020	0	13
112	4021	0	13
112	4022	0	13
112	4023	0	13
112	4024	0	13
112	4025	0	13
112	4026	0	13
112	4027	0	13
112	4028	0	13
112	4029	0	13
112	4030	0	13
112	4031	0	13
112	4032	0	13
112	4033	0	13
112	4034	0	13
112	4035	0	13
112	4036	0	13
112	4037	0	13
112	4038	0	13
112	4039	0	13
112	4040	0	13
112	4041	0	13
112	4042	0	13
112	4043	0	13
112	4044	0	13
112	4045	0	13
112	4046	0	13
112	4047	0	13
112	4048	0	13
112	4049	0	13
112	4050	0	13
112	4051	0	13
112	4052	0	13
112	4053	0	13
112	4054	0	13
112	4055	0	13
112	4056	0	13
112	4057	0	13
112	4058	0	13
112	4059	0	13
112	4060	0	13
112	4061	0	13
112	4062	0	13
112	4063	0	13
112	4064	0	13
112	4065	0	13
112	4066	0	13
112	4067	0	13
112	4068	0	13
112	4069	0	13
112	4070	0	13
112	4071	0	13
112	4072	0	13
112	4073	0	13
112	4074	0	13
112	4075	0	13
112	4076	0	13
112	4077	0	13
112	4078	0	13
112	4079	0	13
112	4080	0	13
112	4081	0	13
112	4082	0	13
112	4083	0	13
112	4084	0	13
112	4085	0	13
112	4086	0	13
112	4087	0	13
112	4088	0	13
112	4089	0	13
112	4090	0	13
112	4091	0	13
112	4092	0	13
112	4093	0	13
112	4094	0	13
112	4095	0	13
112	4096	0	13
112	4097	0	13
112	4098	0	13
112	4099	0	13
112	4100	0	13
112	4101	0	13
112	4102	0	13
112	4103	0	13
112	4104	0	13
112	4105	0	13
112	4106	0	13
112	4107	0	13
112	4108	0	13
112	4109	0	13
112	4110	0	13
112	4111	0	13
112	4112	0	13
112	4113	0	13
112	4114	0	13
112	4115	0	13
112	4116	0	13
112	4117	0	13
112	4118	0	13
112	4119	0	13
112	4120	0	13
112	4121	0	13
112	4122	0	13
112	4123	0	13
112	4124	0	13
112	4125	0	13
112	4126	0	13
112	4127	0	13
112	4128	0	13
112	4129	0	13
112	4130	0	13
112	4131	0	13
112	4132	0	13
112	4133	0	13
112	4134	0	13
112	4135	0	13
112	4136	0	13
112	4137	0	13
112	4138	0	13
112	4139	0	13
112	4140	0	13
112	4141	0	13
112	4142	0	13
112	4143	0	13
112	4144	0	13
112	4145	0	13
112	4146	0	13
112	4147	0	13
112	4148	0	13
112	4149	0	13
112	4150	0	13
112	4151	0	13
112	4152	0	13
112	4153	0	13
112	4154	0	13
112	4155	0	13
112	4156	0	13
112	4157	0	13
112	4158	0	13
112	4159	0	13
112	4160	0	13
112	4161	0	13
112	4162	0	13
112	4163	0	13
112	4164	0	13
112	4165	0	13
112	4166	0	13
112	4167	0	13
112	4168	0	13
112	4169	0	13
112	4170	0	13
112	4171	0	13
112	4172	0	13
112	4173	0	13
112	4174	0	13
112	4175	0	13
112	4176	0	13
112	4177	0	13
112	4178	0	13
112	4179	0	13
112	4180	0	13
112	4181	0	13
112	4182	0	13
112	4183	0	13
112	4184	0	13
112	4185	0	13
112	4186	0	13
112	4187	0	13
112	4188	0	13
112	4189	0	13
112	4190	0	13
112	4191	0	13
112	4192	0	13
112	4193	0	13
112	4194	0	13
112	4195	0	13
112	4196	0	13
112	4197	0	13
112	4198	0	13
112	4199	0	13
112	4200	0	13
112	4201	0	13
112	4202	0	13
112	4203	0	13
112	4204	0	13
112	4205	0	13
112	4206	0	13
112	4207	0	13
112	4208	0	13
112	4209	0	13
112	4210	0	13
112	4211	0	13
112	4212	0	13
112	4213	0	13
112	4214	0	13
112	4215	0	13
112	4216	0	13
112	4217	0	13
112	4218	0	13
112	4219	0	13
112	4220	0	13
112	4221	0	13
112	4222	0	13
112	4223	0	13
112	4224	0	13
112	4225	0	13
112	4226	0	13
112	4227	0	13
112	4228	0	13
112	4229	0	13
112	4230	0	13
112	4231	0	13
112	4232	0	13
112	4233	0	13
112	4234	0	13
112	4235	0	13
112	4236	0	13
112	4237	0	13
112	4238	0	13
112	4239	0	13
112	4240	0	13
112	4241	0	13
112	4242	0	13
112	4243	0	13
112	4244	0	13
112	4245	0	13
112	4246	0	13
112	4247	0	13
112	4248	0	13
112	4249	0	13
112	4250	0	13
112	4251	0	13
112	4252	0	13
112	4253	0	13
112	4254	0	13
112	4255	0	13
112	4256	0	13
112	4257	0	13
112	4258	0	13
112	4259	0	13
112	4260	0	13
112	4261	0	13
112	4262	0	13
112	4263	0	13
112	4264	0	13
112	4265	0	13
112	4266	0	13
112	4267	0	13
112	4268	0	13
112	4269	0	13
112	4270	0	13
112	4271	0	13
112	4272	0	13
112	4273	0	13
112	4274	0	13
112	4275	0	13
112	4276	0	13
112	4277	0	13
112	4278	0	13
112	4279	0	13
112	4280	0	13
112	4281	0	13
112	4282	0	13
112	4283	0	13
112	4284	0	13
112	4285	0	13
112	4286	0	13
112	4287	0	13
112	4288	0	13
112	4291	0	13
112	4292	0	13
112	4293	0	13
112	4294	0	13
112	4295	0	13
112	4296	0	13
112	4297	0	13
112	4298	0	13
112	4299	0	13
112	4300	0	13
112	4301	0	13
112	4302	0	13
112	4303	0	13
112	4304	0	13
112	4305	0	13
112	4306	0	13
112	4307	0	13
112	4308	0	13
112	4309	0	13
112	4310	0	13
112	4311	0	13
112	4312	0	13
112	4313	0	13
112	4316	0	13
112	4317	0	13
112	4318	0	13
112	4319	0	13
112	4320	0	13
112	4321	0	13
112	4322	0	13
112	4323	0	13
112	4324	0	13
112	4325	0	13
112	4326	0	13
112	4327	0	13
112	4328	0	13
112	4329	0	13
112	4330	0	13
112	4331	0	13
112	4332	0	13
112	4333	0	13
112	4334	0	13
112	4335	0	13
112	4336	0	13
112	4337	0	13
112	4338	0	13
112	4339	0	13
112	4340	0	13
112	4341	0	13
112	4342	0	13
112	4343	0	13
112	4344	0	13
112	4345	0	13
112	4346	0	13
112	4351	0	13
112	4352	0	13
112	4353	0	13
112	4354	0	13
112	4355	0	13
112	4356	0	13
112	4357	0	13
112	4358	0	13
112	4359	0	13
112	4360	0	13
112	4361	0	13
112	4314	1	13
112	4315	1	13
112	4289	1	13
112	4290	1	13
112	4362	0	13
112	4363	0	13
112	4364	0	13
112	4365	0	13
112	4366	0	13
112	4367	0	13
112	4368	0	13
112	4369	0	13
112	4370	0	13
112	4371	0	13
112	4372	0	13
112	4373	0	13
112	4374	0	13
112	4375	0	13
112	4376	0	13
112	4377	0	13
112	4378	0	13
112	4379	0	13
112	4380	0	13
112	4381	0	13
112	4382	0	13
112	4383	0	13
112	4384	0	13
112	4385	0	13
112	4386	0	13
112	4387	0	13
112	4388	0	13
112	4389	0	13
112	4390	0	13
112	4391	0	13
112	4392	0	13
112	4393	0	13
112	4394	0	13
112	4395	0	13
112	4396	0	13
112	4397	0	13
112	4398	0	13
112	4399	0	13
112	4400	0	13
112	4401	0	13
112	4402	0	13
112	4403	0	13
112	4404	0	13
112	4405	0	13
112	4406	0	13
112	4407	0	13
112	4408	0	13
112	4409	0	13
112	4410	0	13
112	4411	0	13
112	4412	0	13
112	4413	0	13
112	4414	0	13
112	4415	0	13
112	4416	0	13
112	4417	0	13
112	4418	0	13
112	4419	0	13
112	4420	0	13
112	4421	0	13
112	4422	0	13
112	4423	0	13
112	4424	0	13
112	4425	0	13
112	4426	0	13
112	4427	0	13
112	4428	0	13
112	4429	0	13
112	4430	0	13
112	4431	0	13
112	4432	0	13
112	4433	0	13
112	4440	0	13
112	4441	0	13
112	4442	0	13
112	4443	0	13
112	4444	0	13
112	4445	0	13
112	4446	0	13
112	4447	0	13
112	4448	0	13
112	4449	0	13
112	4450	0	13
112	4451	0	13
112	4452	0	13
112	4453	0	13
112	4454	0	13
112	4455	0	13
112	4456	0	13
112	4457	0	13
112	4458	0	13
112	4459	0	13
112	4460	0	13
112	4461	0	13
112	4462	0	13
112	4463	0	13
112	4464	0	13
112	4465	0	13
112	4466	0	13
112	4467	0	13
112	4468	0	13
112	4469	0	13
112	4470	0	13
112	4471	0	13
112	4472	0	13
112	4473	0	13
112	4474	0	13
112	4475	0	13
112	4476	0	13
112	4477	0	13
112	4478	0	13
112	4479	0	13
112	4480	0	13
112	4481	0	13
112	4482	0	13
112	4483	0	13
112	4484	0	13
112	4485	0	13
112	4486	0	13
112	4487	0	13
112	4488	0	13
112	4489	0	13
112	4490	0	13
112	4491	0	13
112	4492	0	13
112	4493	0	13
112	4494	0	13
112	4495	0	13
112	4496	0	13
112	4497	0	13
112	4498	0	13
112	4499	0	13
112	4500	0	13
112	4501	0	13
112	4502	0	13
112	4503	0	13
112	4504	0	13
112	4505	0	13
112	4506	0	13
112	4507	0	13
112	4508	0	13
112	4509	0	13
112	4510	0	13
112	4511	0	13
112	4512	0	13
112	4513	0	13
112	4514	0	13
112	4515	0	13
112	4516	0	13
112	4517	0	13
112	4518	0	13
112	4519	0	13
112	4520	0	13
112	4521	0	13
112	4522	0	13
112	4523	0	13
112	4524	0	13
112	4525	0	13
112	4526	0	13
112	4527	0	13
112	4528	0	13
112	4529	0	13
112	4530	0	13
112	4531	0	13
112	4532	0	13
112	4533	0	13
112	4534	0	13
112	4535	0	13
112	4536	0	13
112	4537	0	13
112	4538	0	13
112	4539	0	13
112	4540	0	13
112	4541	0	13
112	4542	0	13
112	4543	0	13
112	4544	0	13
112	4545	0	13
112	4546	0	13
112	4438	13	13
112	4439	13	13
112	4547	0	13
112	4548	0	13
112	4549	0	13
112	4550	0	13
112	4551	0	13
112	4552	0	13
112	4553	0	13
112	4554	0	13
112	4555	0	13
112	4556	0	13
112	4557	0	13
112	4558	0	13
112	4559	0	13
112	4560	0	13
112	4561	0	13
112	4562	0	13
112	4563	0	13
112	4564	0	13
112	4565	0	13
112	4566	0	13
112	4567	0	13
112	4568	0	13
112	4569	0	13
112	4570	0	13
112	4571	0	13
112	4572	0	13
112	4573	0	13
112	4574	0	13
112	4575	0	13
112	4576	0	13
112	4577	0	13
112	4578	0	13
112	4579	0	13
112	4580	0	13
112	4581	0	13
112	4582	0	13
112	4583	0	13
112	4584	0	13
112	4585	0	13
112	4586	0	13
112	4587	0	13
112	4588	0	13
112	4589	0	13
112	4590	0	13
112	4591	0	13
112	4592	0	13
112	4593	0	13
112	4594	0	13
112	4595	0	13
112	4596	0	13
112	4597	0	13
112	4598	0	13
112	4599	0	13
112	4600	0	13
112	4601	0	13
112	4602	0	13
112	4603	0	13
112	4604	0	13
112	4605	0	13
112	4606	0	13
112	4607	0	13
112	4608	0	13
112	4609	0	13
112	4610	0	13
112	4611	0	13
112	4612	0	13
112	4613	0	13
112	4614	0	13
112	4615	0	13
112	4616	0	13
112	4617	0	13
112	4618	0	13
112	4619	0	13
112	4620	0	13
112	4621	0	13
112	4622	0	13
112	4623	0	13
112	4624	0	13
112	4625	0	13
112	4626	0	13
112	4627	0	13
112	4628	0	13
112	4629	0	13
112	4630	0	13
112	4631	0	13
112	4632	0	13
112	4633	0	13
112	4634	0	13
112	4635	0	13
112	4636	0	13
112	4637	0	13
112	4638	0	13
112	4639	0	13
112	4640	0	13
112	4641	0	13
112	4642	0	13
112	4643	0	13
112	4644	0	13
112	4645	0	13
112	4646	0	13
112	4647	0	13
112	4648	0	13
112	4649	0	13
112	4650	0	13
112	4651	0	13
112	4652	0	13
112	4653	0	13
112	4654	0	13
112	4655	0	13
112	4656	0	13
112	4657	0	13
112	4658	0	13
112	4659	0	13
112	4660	0	13
112	4661	0	13
112	4662	0	13
112	4663	0	13
112	4664	0	13
112	4665	0	13
112	4666	0	13
112	4667	0	13
112	4668	0	13
112	4669	0	13
112	4670	0	13
112	4671	0	13
112	4672	0	13
112	4673	0	13
112	4674	0	13
112	4675	0	13
112	4676	0	13
112	4677	0	13
112	4678	0	13
112	4679	0	13
112	4680	0	13
112	4681	0	13
112	4682	0	13
112	4683	0	13
112	4684	0	13
112	4685	0	13
112	4686	0	13
112	4687	0	13
112	4688	0	13
112	4689	0	13
112	4690	0	13
112	4691	0	13
112	4692	0	13
112	4693	0	13
112	4694	0	13
112	4695	0	13
112	4696	0	13
113	3977	0	19
113	3978	0	19
113	3979	0	19
113	3980	0	19
113	3981	0	19
113	3982	0	19
113	3983	0	19
113	3984	0	19
113	3985	0	19
113	3986	0	19
113	3987	0	19
113	3988	0	19
113	3989	0	19
113	3990	0	19
113	3991	0	19
113	3992	0	19
113	3993	0	19
113	3994	0	19
113	3995	0	19
113	3996	0	19
113	3997	0	19
113	3998	0	19
113	3999	0	19
113	4000	0	19
113	4001	0	19
113	4002	0	19
113	4003	0	19
113	4004	0	19
113	4005	0	19
113	4006	0	19
113	4007	0	19
113	4008	0	19
113	4009	0	19
113	4010	0	19
113	4011	0	19
113	4012	0	19
113	4013	0	19
113	4014	0	19
113	4015	0	19
113	4016	0	19
113	4017	0	19
113	4018	0	19
113	4019	0	19
113	4020	0	19
113	4021	0	19
113	4022	0	19
113	4023	0	19
113	4024	0	19
113	4025	0	19
113	4026	0	19
113	4027	0	19
113	4028	0	19
113	4029	0	19
113	4030	0	19
113	4031	0	19
113	4032	0	19
113	4033	0	19
113	4034	0	19
113	4035	0	19
113	4036	0	19
113	4037	0	19
113	4038	0	19
113	4039	0	19
113	4040	0	19
113	4041	0	19
113	4042	0	19
113	4043	0	19
113	4044	0	19
113	4045	0	19
113	4046	0	19
113	4047	0	19
113	4048	0	19
113	4049	0	19
113	4050	0	19
113	4051	0	19
113	4052	0	19
113	4053	0	19
113	4054	0	19
113	4055	0	19
113	4056	0	19
113	4057	0	19
113	4058	0	19
113	4059	0	19
113	4060	0	19
113	4061	0	19
113	4062	0	19
113	4063	0	19
113	4064	0	19
113	4065	0	19
113	4066	0	19
113	4067	0	19
113	4068	0	19
113	4069	0	19
113	4070	0	19
113	4071	0	19
113	4072	0	19
113	4073	0	19
113	4074	0	19
113	4075	0	19
113	4076	0	19
113	4077	0	19
113	4078	0	19
113	4079	0	19
113	4080	0	19
113	4081	0	19
113	4082	0	19
113	4083	0	19
113	4084	0	19
113	4085	0	19
113	4086	0	19
113	4087	0	19
113	4088	0	19
113	4089	0	19
113	4090	0	19
113	4091	0	19
113	4092	0	19
113	4093	0	19
113	4094	0	19
113	4095	0	19
113	4096	0	19
113	4097	0	19
113	4098	0	19
113	4099	0	19
113	4100	0	19
113	4101	0	19
113	4102	0	19
113	4103	0	19
113	4104	0	19
113	4105	0	19
113	4106	0	19
113	4107	0	19
113	4108	0	19
113	4109	0	19
113	4110	0	19
113	4111	0	19
113	4112	0	19
113	4113	0	19
113	4114	0	19
113	4115	0	19
113	4116	0	19
113	4117	0	19
113	4118	0	19
113	4119	0	19
113	4120	0	19
113	4121	0	19
113	4122	0	19
113	4123	0	19
113	4124	0	19
113	4125	0	19
113	4126	0	19
113	4127	0	19
113	4128	0	19
113	4129	0	19
113	4130	0	19
113	4131	0	19
113	4132	0	19
113	4133	0	19
113	4134	0	19
113	4135	0	19
113	4136	0	19
113	4137	0	19
113	4138	0	19
113	4139	0	19
113	4140	0	19
113	4141	0	19
113	4142	0	19
113	4143	0	19
113	4144	0	19
113	4145	0	19
113	4146	0	19
113	4147	0	19
113	4148	0	19
113	4149	0	19
113	4150	0	19
113	4151	0	19
113	4152	0	19
113	4153	0	19
113	4154	0	19
113	4155	0	19
113	4156	0	19
113	4157	0	19
113	4158	0	19
113	4159	0	19
113	4160	0	19
113	4161	0	19
113	4162	0	19
113	4163	0	19
113	4164	0	19
113	4165	0	19
113	4166	0	19
113	4167	0	19
113	4168	0	19
113	4175	0	19
113	4176	0	19
113	4177	0	19
113	4178	0	19
113	4179	0	19
113	4180	0	19
113	4181	0	19
113	4182	0	19
113	4183	0	19
113	4184	0	19
113	4185	0	19
113	4186	0	19
113	4187	0	19
113	4188	0	19
113	4189	0	19
113	4190	0	19
113	4191	0	19
113	4192	0	19
113	4193	0	19
113	4194	0	19
113	4195	0	19
113	4196	0	19
113	4172	1	19
113	4173	1	19
113	4174	1	19
113	4197	0	19
113	4198	0	19
113	4199	0	19
113	4200	0	19
113	4201	0	19
113	4202	0	19
113	4203	0	19
113	4204	0	19
113	4205	0	19
113	4206	0	19
113	4207	0	19
113	4208	0	19
113	4209	0	19
113	4210	0	19
113	4211	0	19
113	4212	0	19
113	4213	0	19
113	4214	0	19
113	4215	0	19
113	4216	0	19
113	4217	0	19
113	4218	0	19
113	4219	0	19
113	4220	0	19
113	4221	0	19
113	4222	0	19
113	4223	0	19
113	4224	0	19
113	4225	0	19
113	4226	0	19
113	4227	0	19
113	4228	0	19
113	4229	0	19
113	4230	0	19
113	4231	0	19
113	4232	0	19
113	4233	0	19
113	4234	0	19
113	4235	0	19
113	4236	0	19
113	4237	0	19
113	4238	0	19
113	4239	0	19
113	4240	0	19
113	4241	0	19
113	4242	0	19
113	4243	0	19
113	4244	0	19
113	4245	0	19
113	4246	0	19
113	4247	0	19
113	4248	0	19
113	4249	0	19
113	4250	0	19
113	4251	0	19
113	4252	0	19
113	4253	0	19
113	4254	0	19
113	4255	0	19
113	4256	0	19
113	4257	0	19
113	4258	0	19
113	4259	0	19
113	4260	0	19
113	4261	0	19
113	4262	0	19
113	4263	0	19
113	4264	0	19
113	4265	0	19
113	4266	0	19
113	4267	0	19
113	4268	0	19
113	4269	0	19
113	4270	0	19
113	4271	0	19
113	4272	0	19
113	4273	0	19
113	4274	0	19
113	4275	0	19
113	4276	0	19
113	4277	0	19
113	4278	0	19
113	4279	0	19
113	4280	0	19
113	4281	0	19
113	4282	0	19
113	4283	0	19
113	4284	0	19
113	4285	0	19
113	4286	0	19
113	4287	0	19
113	4288	0	19
113	4289	0	19
113	4290	0	19
113	4291	0	19
113	4292	0	19
113	4293	0	19
113	4294	0	19
113	4295	0	19
113	4296	0	19
113	4297	0	19
113	4298	0	19
113	4299	0	19
113	4300	0	19
113	4301	0	19
113	4302	0	19
113	4303	0	19
113	4304	0	19
113	4305	0	19
113	4306	0	19
113	4307	0	19
113	4308	0	19
113	4309	0	19
113	4310	0	19
113	4311	0	19
113	4312	0	19
113	4313	0	19
113	4314	0	19
113	4315	0	19
113	4316	0	19
113	4317	0	19
113	4318	0	19
113	4319	0	19
113	4320	0	19
113	4321	0	19
113	4322	0	19
113	4323	0	19
113	4324	0	19
113	4325	0	19
113	4326	0	19
113	4327	0	19
113	4328	0	19
113	4329	0	19
113	4330	0	19
113	4331	0	19
113	4332	0	19
113	4333	0	19
113	4334	0	19
113	4335	0	19
113	4336	0	19
113	4337	0	19
113	4338	0	19
113	4339	0	19
113	4340	0	19
113	4341	0	19
113	4342	0	19
113	4343	0	19
113	4344	0	19
113	4345	0	19
113	4346	0	19
113	4347	0	19
113	4348	0	19
113	4349	0	19
113	4350	0	19
113	4351	0	19
113	4352	0	19
113	4353	0	19
113	4354	0	19
113	4355	0	19
113	4356	0	19
113	4357	0	19
113	4358	0	19
113	4359	0	19
113	4360	0	19
113	4361	0	19
113	4362	0	19
113	4363	0	19
113	4364	0	19
113	4365	0	19
113	4366	0	19
113	4367	0	19
113	4368	0	19
113	4369	0	19
113	4370	0	19
113	4377	0	19
113	4378	0	19
113	4379	0	19
113	4380	0	19
113	4381	0	19
113	4382	0	19
113	4383	0	19
113	4384	0	19
113	4385	0	19
113	4386	0	19
113	4387	0	19
113	4388	0	19
113	4389	0	19
113	4390	0	19
113	4391	0	19
113	4392	0	19
113	4393	0	19
113	4394	0	19
113	4395	0	19
113	4396	0	19
113	4397	0	19
113	4398	0	19
113	4399	0	19
113	4400	0	19
113	4401	0	19
113	4402	0	19
113	4403	0	19
113	4404	0	19
113	4405	0	19
113	4406	0	19
113	4407	0	19
113	4408	0	19
113	4409	0	19
113	4410	0	19
113	4411	0	19
113	4412	0	19
113	4413	0	19
113	4414	0	19
113	4415	0	19
113	4416	0	19
113	4417	0	19
113	4418	0	19
113	4419	0	19
113	4420	0	19
113	4421	0	19
113	4422	0	19
113	4423	0	19
113	4424	0	19
113	4425	0	19
113	4426	0	19
113	4427	0	19
113	4428	0	19
113	4429	0	19
113	4430	0	19
113	4431	0	19
113	4432	0	19
113	4433	0	19
113	4434	0	19
113	4435	0	19
113	4436	0	19
113	4437	0	19
113	4438	0	19
113	4439	0	19
113	4440	0	19
113	4441	0	19
113	4442	0	19
113	4443	0	19
113	4444	0	19
113	4445	0	19
113	4446	0	19
113	4447	0	19
113	4448	0	19
113	4449	0	19
113	4450	0	19
113	4451	0	19
113	4452	0	19
113	4453	0	19
113	4454	0	19
113	4455	0	19
113	4456	0	19
113	4457	0	19
113	4458	0	19
113	4459	0	19
113	4460	0	19
113	4461	0	19
113	4462	0	19
113	4463	0	19
113	4464	0	19
113	4465	0	19
113	4466	0	19
113	4467	0	19
113	4468	0	19
113	4469	0	19
113	4470	0	19
113	4471	0	19
113	4472	0	19
113	4473	0	19
113	4474	0	19
113	4475	0	19
113	4476	0	19
113	4477	0	19
113	4478	0	19
113	4479	0	19
113	4480	0	19
113	4481	0	19
113	4482	0	19
113	4483	0	19
113	4484	0	19
113	4485	0	19
113	4486	0	19
113	4487	0	19
113	4488	0	19
113	4489	0	19
113	4490	0	19
113	4491	0	19
113	4492	0	19
113	4493	0	19
113	4494	0	19
113	4495	0	19
113	4496	0	19
113	4497	0	19
113	4498	0	19
113	4499	0	19
113	4500	0	19
113	4501	0	19
113	4502	0	19
113	4503	0	19
113	4504	0	19
113	4505	0	19
113	4506	0	19
113	4507	0	19
113	4508	0	19
113	4509	0	19
113	4510	0	19
113	4511	0	19
113	4512	0	19
113	4513	0	19
113	4514	0	19
113	4515	0	19
113	4516	0	19
113	4517	0	19
113	4518	0	19
113	4519	0	19
113	4520	0	19
113	4521	0	19
113	4522	0	19
113	4523	0	19
113	4524	0	19
113	4525	0	19
113	4526	0	19
113	4527	0	19
113	4528	0	19
113	4529	0	19
113	4530	0	19
113	4531	0	19
113	4532	0	19
113	4533	0	19
113	4534	0	19
113	4535	0	19
113	4536	0	19
113	4537	0	19
113	4538	0	19
113	4539	0	19
113	4540	0	19
113	4541	0	19
113	4542	0	19
113	4543	0	19
113	4544	0	19
113	4545	0	19
113	4546	0	19
113	4547	0	19
113	4548	0	19
113	4549	0	19
113	4550	0	19
113	4551	0	19
113	4552	0	19
113	4553	0	19
113	4554	0	19
113	4555	0	19
113	4556	0	19
113	4557	0	19
113	4558	0	19
113	4559	0	19
113	4560	0	19
113	4561	0	19
113	4562	0	19
113	4563	0	19
113	4564	0	19
113	4565	0	19
113	4566	0	19
113	4567	0	19
113	4568	0	19
113	4569	0	19
113	4570	0	19
113	4571	0	19
113	4572	0	19
113	4573	0	19
113	4574	0	19
113	4575	0	19
113	4576	0	19
113	4577	0	19
113	4578	0	19
113	4579	0	19
113	4580	0	19
113	4581	0	19
113	4582	0	19
113	4583	0	19
113	4584	0	19
113	4585	0	19
113	4586	0	19
113	4587	0	19
113	4588	0	19
113	4589	0	19
113	4590	0	19
113	4591	0	19
113	4592	0	19
113	4593	0	19
113	4594	0	19
113	4595	0	19
113	4597	0	19
113	4598	0	19
113	4599	0	19
113	4600	0	19
113	4601	0	19
113	4602	0	19
113	4603	0	19
113	4604	0	19
113	4605	0	19
113	4606	0	19
113	4607	0	19
113	4608	0	19
113	4609	0	19
113	4610	0	19
113	4611	0	19
113	4612	0	19
113	4613	0	19
113	4614	0	19
113	4615	0	19
113	4616	0	19
113	4617	0	19
113	4618	0	19
113	4619	0	19
113	4620	0	19
113	4621	0	19
113	4622	0	19
113	4623	0	19
113	4624	0	19
113	4625	0	19
113	4626	0	19
113	4627	0	19
113	4628	0	19
113	4629	0	19
113	4630	0	19
113	4631	0	19
113	4632	0	19
113	4633	0	19
113	4634	0	19
113	4635	0	19
113	4636	0	19
113	4637	0	19
113	4638	0	19
113	4639	0	19
113	4640	0	19
113	4641	0	19
113	4642	0	19
113	4643	0	19
113	4644	0	19
113	4645	0	19
113	4646	0	19
113	4647	0	19
113	4648	0	19
113	4649	0	19
113	4650	0	19
113	4651	0	19
113	4652	0	19
113	4653	0	19
113	4654	0	19
113	4655	0	19
113	4656	0	19
113	4657	0	19
113	4658	0	19
113	4659	0	19
113	4660	0	19
113	4661	0	19
113	4662	0	19
113	4663	0	19
113	4668	0	19
113	4669	0	19
113	4670	0	19
113	4671	0	19
113	4672	0	19
113	4673	0	19
113	4674	0	19
113	4675	0	19
113	4676	0	19
113	4677	0	19
113	4678	0	19
113	4679	0	19
113	4680	0	19
113	4681	0	19
113	4682	0	19
113	4683	0	19
113	4688	0	19
113	4689	0	19
113	4690	0	19
113	4691	0	19
113	4692	0	19
113	4693	0	19
113	4694	0	19
113	4695	0	19
113	4696	0	19
114	3977	0	10
114	3978	0	10
114	3979	0	10
114	3980	0	10
114	3981	0	10
114	3982	0	10
114	3983	0	10
114	3984	0	10
114	3985	0	10
114	3986	0	10
114	3987	0	10
114	3988	0	10
114	3989	0	10
114	3990	0	10
114	3991	0	10
114	3992	0	10
114	3993	0	10
114	3994	0	10
114	3995	0	10
114	3996	0	10
114	3997	0	10
114	3998	0	10
114	3999	0	10
114	4000	0	10
114	4001	0	10
114	4002	0	10
114	4003	0	10
114	4004	0	10
114	4005	0	10
114	4006	0	10
114	4007	0	10
114	4008	0	10
114	4009	0	10
114	4010	0	10
114	4011	0	10
114	4012	0	10
114	4013	0	10
114	4014	0	10
114	4015	0	10
114	4016	0	10
114	4017	0	10
114	4018	0	10
114	4019	0	10
114	4020	0	10
114	4021	0	10
114	4022	0	10
114	4023	0	10
114	4024	0	10
114	4025	0	10
114	4026	0	10
114	4027	0	10
114	4028	0	10
114	4029	0	10
114	4030	0	10
114	4031	0	10
113	4596	19	19
113	4664	1	19
113	4665	1	19
113	4666	1	19
113	4667	1	19
114	4032	0	10
114	4033	0	10
114	4034	0	10
114	4035	0	10
114	4036	0	10
114	4037	0	10
114	4038	0	10
114	4039	0	10
114	4040	0	10
114	4041	0	10
114	4042	0	10
114	4043	0	10
114	4044	0	10
114	4045	0	10
114	4046	0	10
114	4047	0	10
114	4048	0	10
114	4049	0	10
114	4050	0	10
114	4051	0	10
114	4052	0	10
114	4053	0	10
114	4054	0	10
114	4055	0	10
114	4056	0	10
114	4057	0	10
114	4058	0	10
114	4059	0	10
114	4060	0	10
114	4061	0	10
114	4062	0	10
114	4063	0	10
114	4064	0	10
114	4065	0	10
114	4066	0	10
114	4067	0	10
114	4068	0	10
114	4069	0	10
114	4070	0	10
114	4071	0	10
114	4072	0	10
114	4073	0	10
114	4074	0	10
114	4075	0	10
114	4076	0	10
114	4077	0	10
114	4078	0	10
114	4079	0	10
114	4080	0	10
114	4081	0	10
114	4082	0	10
114	4083	0	10
114	4084	0	10
114	4085	0	10
114	4086	0	10
114	4087	0	10
114	4088	0	10
114	4089	0	10
114	4090	0	10
114	4091	0	10
114	4092	0	10
114	4093	0	10
114	4094	0	10
114	4095	0	10
114	4096	0	10
114	4097	0	10
114	4098	0	10
114	4099	0	10
114	4100	0	10
114	4101	0	10
114	4102	0	10
114	4103	0	10
114	4104	0	10
114	4105	0	10
114	4106	0	10
114	4107	0	10
114	4108	0	10
114	4109	0	10
114	4110	0	10
114	4111	0	10
114	4112	0	10
114	4113	0	10
114	4114	0	10
114	4115	0	10
114	4116	0	10
114	4117	0	10
114	4118	0	10
114	4119	0	10
114	4120	0	10
114	4121	0	10
114	4125	0	10
114	4126	0	10
114	4127	0	10
114	4128	0	10
114	4129	0	10
114	4130	0	10
114	4131	0	10
114	4132	0	10
114	4133	0	10
114	4134	0	10
114	4135	0	10
114	4136	0	10
114	4137	0	10
114	4138	0	10
114	4139	0	10
114	4140	0	10
114	4141	0	10
114	4142	0	10
114	4143	0	10
114	4144	0	10
114	4145	0	10
114	4146	0	10
114	4147	0	10
114	4148	0	10
114	4151	0	10
114	4152	0	10
114	4153	0	10
114	4154	0	10
114	4155	0	10
114	4156	0	10
114	4157	0	10
114	4158	0	10
114	4159	0	10
114	4160	0	10
114	4161	0	10
114	4162	0	10
114	4163	0	10
114	4164	0	10
114	4165	0	10
114	4166	0	10
114	4167	0	10
114	4168	0	10
114	4169	0	10
114	4170	0	10
114	4171	0	10
114	4172	0	10
114	4173	0	10
114	4174	0	10
114	4175	0	10
114	4176	0	10
114	4177	0	10
114	4178	0	10
114	4179	0	10
114	4180	0	10
114	4181	0	10
114	4182	0	10
114	4183	0	10
114	4184	0	10
114	4185	0	10
114	4186	0	10
114	4187	0	10
114	4188	0	10
114	4189	0	10
114	4190	0	10
114	4191	0	10
114	4192	0	10
114	4193	0	10
114	4194	0	10
114	4195	0	10
114	4196	0	10
114	4197	0	10
114	4198	0	10
114	4199	0	10
114	4200	0	10
114	4201	0	10
114	4202	0	10
114	4203	0	10
114	4204	0	10
114	4205	0	10
114	4206	0	10
114	4210	0	10
114	4211	0	10
114	4212	0	10
114	4213	0	10
114	4214	0	10
114	4215	0	10
114	4216	0	10
114	4207	1	10
114	4208	1	10
114	4122	1	10
114	4123	1	10
114	4124	1	10
114	4217	0	10
114	4218	0	10
114	4219	0	10
114	4220	0	10
114	4221	0	10
114	4222	0	10
114	4223	0	10
114	4224	0	10
114	4225	0	10
114	4226	0	10
114	4227	0	10
114	4228	0	10
114	4229	0	10
114	4230	0	10
114	4231	0	10
114	4232	0	10
114	4233	0	10
114	4234	0	10
114	4240	0	10
114	4241	0	10
114	4242	0	10
114	4243	0	10
114	4244	0	10
114	4245	0	10
114	4246	0	10
114	4247	0	10
114	4248	0	10
114	4249	0	10
114	4250	0	10
114	4251	0	10
114	4252	0	10
114	4253	0	10
114	4254	0	10
114	4255	0	10
114	4256	0	10
114	4257	0	10
114	4258	0	10
114	4259	0	10
114	4260	0	10
114	4261	0	10
114	4262	0	10
114	4263	0	10
114	4264	0	10
114	4265	0	10
114	4266	0	10
114	4267	0	10
114	4268	0	10
114	4269	0	10
114	4270	0	10
114	4271	0	10
114	4272	0	10
114	4273	0	10
114	4274	0	10
114	4275	0	10
114	4276	0	10
114	4277	0	10
114	4278	0	10
114	4282	0	10
114	4283	0	10
114	4284	0	10
114	4285	0	10
114	4286	0	10
114	4287	0	10
114	4288	0	10
114	4289	0	10
114	4294	0	10
114	4295	0	10
114	4296	0	10
114	4297	0	10
114	4298	0	10
114	4299	0	10
114	4300	0	10
114	4301	0	10
114	4302	0	10
114	4303	0	10
114	4304	0	10
114	4305	0	10
114	4306	0	10
114	4307	0	10
114	4308	0	10
114	4309	0	10
114	4310	0	10
114	4311	0	10
114	4312	0	10
114	4313	0	10
114	4314	0	10
114	4315	0	10
114	4316	0	10
114	4317	0	10
114	4318	0	10
114	4319	0	10
114	4320	0	10
114	4321	0	10
114	4322	0	10
114	4323	0	10
114	4324	0	10
114	4325	0	10
114	4326	0	10
114	4327	0	10
114	4328	0	10
114	4329	0	10
114	4330	0	10
114	4331	0	10
114	4332	0	10
114	4333	0	10
114	4334	0	10
114	4335	0	10
114	4336	0	10
114	4337	0	10
114	4338	0	10
114	4339	0	10
114	4340	0	10
114	4341	0	10
114	4342	0	10
114	4343	0	10
114	4344	0	10
114	4345	0	10
114	4346	0	10
114	4347	0	10
114	4348	0	10
114	4349	0	10
114	4350	0	10
114	4351	0	10
114	4352	0	10
114	4353	0	10
114	4354	0	10
114	4355	0	10
114	4356	0	10
114	4357	0	10
114	4358	0	10
114	4359	0	10
114	4360	0	10
114	4361	0	10
114	4362	0	10
114	4363	0	10
114	4364	0	10
114	4365	0	10
114	4366	0	10
114	4367	0	10
114	4368	0	10
114	4369	0	10
114	4370	0	10
114	4371	0	10
114	4372	0	10
114	4373	0	10
114	4374	0	10
114	4375	0	10
114	4376	0	10
114	4377	0	10
114	4378	0	10
114	4379	0	10
114	4380	0	10
114	4381	0	10
114	4382	0	10
114	4383	0	10
114	4384	0	10
114	4385	0	10
114	4386	0	10
114	4387	0	10
114	4388	0	10
114	4389	0	10
114	4390	0	10
114	4391	0	10
114	4392	0	10
114	4393	0	10
114	4394	0	10
114	4395	0	10
114	4396	0	10
114	4397	0	10
114	4398	0	10
114	4399	0	10
114	4400	0	10
114	4401	0	10
114	4290	10	10
114	4291	10	10
114	4292	10	10
114	4293	10	10
114	4279	1	10
114	4280	1	10
114	4281	1	10
114	4402	0	10
114	4403	0	10
114	4404	0	10
114	4405	0	10
114	4406	0	10
114	4407	0	10
114	4408	0	10
114	4409	0	10
114	4410	0	10
114	4411	0	10
114	4412	0	10
114	4413	0	10
114	4414	0	10
114	4415	0	10
114	4416	0	10
114	4417	0	10
114	4418	0	10
114	4419	0	10
114	4420	0	10
114	4421	0	10
114	4422	0	10
114	4423	0	10
114	4424	0	10
114	4425	0	10
114	4426	0	10
114	4427	0	10
114	4428	0	10
114	4429	0	10
114	4430	0	10
114	4431	0	10
114	4432	0	10
114	4433	0	10
114	4434	0	10
114	4435	0	10
114	4436	0	10
114	4437	0	10
114	4438	0	10
114	4439	0	10
114	4440	0	10
114	4441	0	10
114	4442	0	10
114	4443	0	10
114	4444	0	10
114	4445	0	10
114	4446	0	10
114	4447	0	10
114	4448	0	10
114	4449	0	10
114	4450	0	10
114	4451	0	10
114	4452	0	10
114	4453	0	10
114	4454	0	10
114	4455	0	10
114	4456	0	10
114	4457	0	10
114	4458	0	10
114	4459	0	10
114	4460	0	10
114	4461	0	10
114	4462	0	10
114	4463	0	10
114	4464	0	10
114	4465	0	10
114	4466	0	10
114	4467	0	10
114	4468	0	10
114	4469	0	10
114	4470	0	10
114	4471	0	10
114	4472	0	10
114	4473	0	10
114	4474	0	10
114	4475	0	10
114	4476	0	10
114	4477	0	10
114	4478	0	10
114	4479	0	10
114	4480	0	10
114	4481	0	10
114	4482	0	10
114	4483	0	10
114	4484	0	10
114	4485	0	10
114	4486	0	10
114	4487	0	10
114	4488	0	10
114	4489	0	10
114	4490	0	10
114	4491	0	10
114	4492	0	10
114	4493	0	10
114	4494	0	10
114	4495	0	10
114	4496	0	10
114	4497	0	10
114	4498	0	10
114	4499	0	10
114	4500	0	10
114	4501	0	10
114	4502	0	10
114	4503	0	10
114	4504	0	10
114	4505	0	10
114	4506	0	10
114	4507	0	10
114	4508	0	10
114	4509	0	10
114	4510	0	10
114	4511	0	10
114	4512	0	10
114	4513	0	10
114	4514	0	10
114	4515	0	10
114	4516	0	10
114	4517	0	10
114	4518	0	10
114	4519	0	10
114	4520	0	10
114	4521	0	10
114	4522	0	10
114	4523	0	10
114	4524	0	10
114	4525	0	10
114	4526	0	10
114	4527	0	10
114	4528	0	10
114	4529	0	10
114	4530	0	10
114	4531	0	10
114	4532	0	10
114	4533	0	10
114	4534	0	10
114	4535	0	10
114	4536	0	10
114	4537	0	10
114	4538	0	10
114	4539	0	10
114	4540	0	10
114	4541	0	10
114	4542	0	10
114	4543	0	10
114	4544	0	10
114	4545	0	10
114	4546	0	10
114	4547	0	10
114	4548	0	10
114	4549	0	10
114	4550	0	10
114	4551	0	10
114	4552	0	10
114	4553	0	10
114	4554	0	10
114	4555	0	10
114	4556	0	10
114	4557	0	10
114	4558	0	10
114	4559	0	10
114	4560	0	10
114	4561	0	10
114	4562	0	10
114	4563	0	10
114	4564	0	10
114	4565	0	10
114	4566	0	10
114	4567	0	10
114	4568	0	10
114	4569	0	10
114	4570	0	10
114	4575	0	10
114	4576	0	10
114	4577	0	10
114	4578	0	10
114	4579	0	10
114	4580	0	10
114	4581	0	10
114	4582	0	10
114	4583	0	10
114	4584	0	10
114	4585	0	10
114	4586	0	10
114	4587	0	10
114	4588	0	10
114	4589	0	10
114	4590	0	10
114	4591	0	10
114	4592	0	10
114	4593	0	10
114	4594	0	10
114	4595	0	10
114	4596	0	10
114	4597	0	10
114	4598	0	10
114	4599	0	10
114	4600	0	10
114	4601	0	10
114	4602	0	10
114	4603	0	10
114	4604	0	10
114	4605	0	10
114	4606	0	10
114	4607	0	10
114	4608	0	10
114	4609	0	10
114	4610	0	10
114	4611	0	10
114	4612	0	10
114	4613	0	10
114	4614	0	10
114	4615	0	10
114	4616	0	10
114	4617	0	10
114	4618	0	10
114	4619	0	10
114	4620	0	10
114	4621	0	10
114	4622	0	10
114	4623	0	10
114	4624	0	10
114	4625	0	10
114	4626	0	10
114	4627	0	10
114	4628	0	10
114	4629	0	10
114	4630	0	10
114	4631	0	10
114	4632	0	10
114	4633	0	10
114	4634	0	10
114	4635	0	10
114	4636	0	10
114	4637	0	10
114	4638	0	10
114	4639	0	10
114	4640	0	10
114	4641	0	10
114	4642	0	10
114	4643	0	10
114	4644	0	10
114	4645	0	10
114	4646	0	10
114	4647	0	10
114	4648	0	10
114	4649	0	10
114	4650	0	10
114	4651	0	10
114	4652	0	10
114	4653	0	10
114	4654	0	10
114	4655	0	10
114	4656	0	10
114	4657	0	10
114	4658	0	10
114	4659	0	10
114	4660	0	10
114	4661	0	10
114	4662	0	10
114	4663	0	10
114	4664	0	10
114	4665	0	10
114	4666	0	10
114	4667	0	10
114	4668	0	10
114	4669	0	10
114	4670	0	10
114	4671	0	10
114	4672	0	10
114	4673	0	10
114	4674	0	10
114	4675	0	10
114	4676	0	10
114	4677	0	10
114	4678	0	10
114	4679	0	10
114	4680	0	10
114	4681	0	10
114	4682	0	10
114	4683	0	10
114	4684	0	10
114	4685	0	10
114	4686	0	10
114	4687	0	10
114	4688	0	10
114	4689	0	10
114	4690	0	10
114	4691	0	10
114	4692	0	10
114	4693	0	10
114	4694	0	10
114	4695	0	10
114	4696	0	10
115	3977	0	19
115	3978	0	19
115	3979	0	19
115	3980	0	19
115	3981	0	19
115	3982	0	19
115	3983	0	19
115	3984	0	19
115	3985	0	19
115	3986	0	19
115	3987	0	19
115	3988	0	19
115	3989	0	19
115	3990	0	19
115	3991	0	19
115	3992	0	19
115	3993	0	19
115	3994	0	19
115	3995	0	19
115	3996	0	19
115	3997	0	19
115	3998	0	19
115	3999	0	19
115	4000	0	19
115	4001	0	19
115	4002	0	19
115	4003	0	19
115	4004	0	19
115	4005	0	19
115	4006	0	19
115	4007	0	19
115	4008	0	19
115	4009	0	19
115	4010	0	19
115	4011	0	19
115	4012	0	19
115	4013	0	19
115	4014	0	19
115	4015	0	19
115	4016	0	19
115	4017	0	19
115	4018	0	19
115	4019	0	19
115	4020	0	19
115	4021	0	19
115	4022	0	19
115	4023	0	19
115	4024	0	19
115	4025	0	19
115	4026	0	19
115	4027	0	19
115	4028	0	19
115	4029	0	19
115	4030	0	19
115	4031	0	19
115	4032	0	19
115	4033	0	19
115	4034	0	19
115	4035	0	19
115	4036	0	19
115	4037	0	19
115	4038	0	19
115	4039	0	19
115	4040	0	19
115	4041	0	19
115	4042	0	19
115	4043	0	19
115	4044	0	19
115	4045	0	19
115	4046	0	19
115	4047	0	19
115	4048	0	19
115	4049	0	19
115	4050	0	19
115	4051	0	19
115	4052	0	19
115	4053	0	19
115	4054	0	19
115	4055	0	19
115	4056	0	19
115	4057	0	19
115	4058	0	19
115	4059	0	19
115	4060	0	19
115	4061	0	19
115	4062	0	19
115	4063	0	19
115	4064	0	19
115	4065	0	19
115	4066	0	19
115	4067	0	19
115	4068	0	19
115	4069	0	19
115	4070	0	19
115	4071	0	19
115	4072	0	19
115	4073	0	19
115	4074	0	19
115	4075	0	19
115	4076	0	19
115	4077	0	19
115	4078	0	19
115	4079	0	19
115	4080	0	19
115	4081	0	19
115	4082	0	19
115	4083	0	19
115	4084	0	19
115	4085	0	19
115	4086	0	19
115	4087	0	19
115	4088	0	19
115	4089	0	19
115	4090	0	19
115	4091	0	19
115	4092	0	19
115	4093	0	19
115	4094	0	19
115	4095	0	19
115	4096	0	19
115	4097	0	19
115	4098	0	19
115	4099	0	19
115	4100	0	19
115	4101	0	19
115	4102	0	19
115	4103	0	19
115	4104	0	19
115	4105	0	19
115	4106	0	19
115	4107	0	19
115	4108	0	19
115	4109	0	19
115	4110	0	19
115	4111	0	19
115	4112	0	19
115	4113	0	19
115	4114	0	19
115	4115	0	19
115	4116	0	19
115	4117	0	19
115	4118	0	19
115	4119	0	19
115	4120	0	19
115	4121	0	19
115	4122	0	19
115	4123	0	19
115	4124	0	19
115	4125	0	19
115	4126	0	19
115	4127	0	19
115	4128	0	19
115	4129	0	19
115	4130	0	19
115	4131	0	19
115	4132	0	19
115	4133	0	19
115	4134	0	19
115	4135	0	19
115	4136	0	19
115	4137	0	19
115	4138	0	19
115	4139	0	19
115	4140	0	19
115	4141	0	19
115	4142	0	19
115	4143	0	19
115	4144	0	19
115	4145	0	19
115	4146	0	19
115	4147	0	19
115	4148	0	19
115	4149	0	19
115	4150	0	19
115	4151	0	19
115	4152	0	19
115	4153	0	19
115	4154	0	19
115	4155	0	19
115	4156	0	19
115	4157	0	19
115	4158	0	19
115	4159	0	19
115	4160	0	19
115	4161	0	19
115	4162	0	19
115	4163	0	19
115	4164	0	19
115	4165	0	19
115	4166	0	19
115	4167	0	19
115	4168	0	19
115	4169	0	19
115	4170	0	19
115	4171	0	19
115	4172	0	19
115	4173	0	19
115	4174	0	19
115	4175	0	19
115	4176	0	19
115	4177	0	19
115	4178	0	19
115	4179	0	19
115	4180	0	19
115	4181	0	19
115	4182	0	19
115	4183	0	19
115	4184	0	19
115	4185	0	19
115	4186	0	19
115	4187	0	19
115	4188	0	19
115	4189	0	19
115	4190	0	19
115	4191	0	19
115	4192	0	19
115	4193	0	19
115	4194	0	19
115	4195	0	19
115	4196	0	19
115	4197	0	19
115	4198	0	19
115	4199	0	19
115	4200	0	19
115	4201	0	19
115	4202	0	19
115	4203	0	19
115	4204	0	19
115	4205	0	19
115	4206	0	19
115	4207	0	19
115	4208	0	19
115	4209	0	19
115	4210	0	19
115	4211	0	19
115	4212	0	19
115	4213	0	19
115	4214	0	19
115	4215	0	19
115	4216	0	19
115	4217	0	19
115	4218	0	19
115	4219	0	19
115	4220	0	19
115	4221	0	19
115	4222	0	19
115	4223	0	19
115	4224	0	19
115	4225	0	19
115	4226	0	19
115	4227	0	19
115	4228	0	19
115	4229	0	19
115	4230	0	19
115	4231	0	19
115	4232	0	19
115	4233	0	19
115	4234	0	19
115	4235	0	19
115	4236	0	19
115	4237	0	19
115	4238	0	19
115	4239	0	19
115	4240	0	19
115	4241	0	19
115	4242	0	19
115	4243	0	19
115	4244	0	19
115	4245	0	19
115	4246	0	19
115	4247	0	19
115	4248	0	19
115	4249	0	19
115	4250	0	19
115	4251	0	19
115	4252	0	19
115	4253	0	19
115	4254	0	19
115	4255	0	19
115	4256	0	19
115	4257	0	19
115	4258	0	19
115	4259	0	19
115	4260	0	19
115	4261	0	19
115	4262	0	19
115	4263	0	19
115	4264	0	19
115	4265	0	19
115	4266	0	19
115	4267	0	19
115	4268	0	19
115	4269	0	19
115	4270	0	19
115	4271	0	19
115	4272	0	19
115	4273	0	19
115	4274	0	19
115	4275	0	19
115	4276	0	19
115	4277	0	19
115	4278	0	19
115	4279	0	19
115	4280	0	19
115	4281	0	19
115	4282	0	19
115	4283	0	19
115	4284	0	19
115	4285	0	19
115	4286	0	19
115	4287	0	19
115	4288	0	19
115	4289	0	19
115	4290	0	19
115	4291	0	19
115	4292	0	19
115	4293	0	19
115	4294	0	19
115	4295	0	19
115	4296	0	19
115	4297	0	19
115	4298	0	19
115	4299	0	19
115	4300	0	19
115	4301	0	19
115	4302	0	19
115	4303	0	19
115	4304	0	19
115	4305	0	19
115	4306	0	19
115	4307	0	19
115	4308	0	19
115	4309	0	19
115	4310	0	19
115	4311	0	19
115	4312	0	19
115	4313	0	19
115	4314	0	19
115	4315	0	19
115	4316	0	19
115	4317	0	19
115	4318	0	19
115	4319	0	19
115	4320	0	19
115	4321	0	19
115	4322	0	19
115	4323	0	19
115	4324	0	19
115	4325	0	19
115	4326	0	19
115	4327	0	19
115	4328	0	19
115	4329	0	19
115	4330	0	19
115	4331	0	19
115	4332	0	19
115	4333	0	19
115	4334	0	19
115	4335	0	19
115	4336	0	19
115	4337	0	19
115	4338	0	19
115	4339	0	19
115	4340	0	19
115	4341	0	19
115	4342	0	19
115	4343	0	19
115	4344	0	19
115	4345	0	19
115	4346	0	19
115	4347	0	19
115	4348	0	19
115	4349	0	19
115	4350	0	19
115	4351	0	19
115	4352	0	19
115	4353	0	19
115	4354	0	19
115	4355	0	19
115	4356	0	19
115	4357	0	19
115	4358	0	19
115	4359	0	19
115	4360	0	19
115	4361	0	19
115	4362	0	19
115	4363	0	19
115	4364	0	19
115	4365	0	19
115	4366	0	19
115	4367	0	19
115	4368	0	19
115	4369	0	19
115	4370	0	19
115	4371	0	19
115	4372	0	19
115	4373	0	19
115	4374	0	19
115	4375	0	19
115	4376	0	19
115	4377	0	19
115	4378	0	19
115	4379	0	19
115	4380	0	19
115	4381	0	19
115	4382	0	19
115	4383	0	19
115	4384	0	19
115	4385	0	19
115	4386	0	19
115	4387	0	19
115	4388	0	19
115	4389	0	19
115	4390	0	19
115	4391	0	19
115	4392	0	19
115	4393	0	19
115	4394	0	19
115	4395	0	19
115	4396	0	19
115	4397	0	19
115	4398	0	19
115	4399	0	19
115	4400	0	19
115	4401	0	19
115	4402	0	19
115	4403	0	19
115	4404	0	19
115	4405	0	19
115	4406	0	19
115	4407	0	19
115	4408	0	19
115	4409	0	19
115	4410	0	19
115	4411	0	19
115	4412	0	19
115	4413	0	19
115	4414	0	19
115	4415	0	19
115	4416	0	19
115	4417	0	19
115	4418	0	19
115	4419	0	19
115	4420	0	19
115	4421	0	19
115	4422	0	19
115	4423	0	19
115	4424	0	19
115	4425	0	19
115	4426	0	19
115	4427	0	19
115	4428	0	19
115	4429	0	19
115	4430	0	19
115	4431	0	19
115	4432	0	19
115	4433	0	19
115	4434	0	19
115	4435	0	19
115	4436	0	19
115	4437	0	19
115	4438	0	19
115	4439	0	19
115	4440	0	19
115	4441	0	19
115	4442	0	19
115	4443	0	19
115	4444	0	19
115	4445	0	19
115	4446	0	19
115	4447	0	19
115	4448	0	19
115	4449	0	19
115	4450	0	19
115	4451	0	19
115	4452	0	19
115	4453	0	19
115	4454	0	19
115	4455	0	19
115	4456	0	19
115	4457	0	19
115	4458	0	19
115	4459	0	19
115	4460	0	19
115	4461	0	19
115	4462	0	19
115	4463	0	19
115	4464	0	19
115	4465	0	19
115	4466	0	19
115	4467	0	19
115	4468	0	19
115	4469	0	19
115	4470	0	19
115	4471	0	19
115	4472	0	19
115	4473	0	19
115	4474	0	19
115	4475	0	19
115	4476	0	19
115	4477	0	19
115	4478	0	19
115	4479	0	19
115	4480	0	19
115	4481	0	19
115	4482	0	19
115	4483	0	19
115	4484	0	19
115	4485	0	19
115	4486	0	19
115	4487	0	19
115	4488	0	19
115	4489	0	19
115	4490	0	19
115	4491	0	19
115	4492	0	19
115	4493	0	19
115	4494	0	19
115	4495	0	19
115	4496	0	19
115	4497	0	19
115	4498	0	19
115	4499	0	19
115	4500	0	19
115	4501	0	19
115	4502	0	19
115	4503	0	19
115	4504	0	19
115	4505	0	19
115	4506	0	19
115	4507	0	19
115	4508	0	19
115	4509	0	19
115	4510	0	19
115	4511	0	19
115	4512	0	19
115	4513	0	19
115	4514	0	19
115	4515	0	19
115	4516	0	19
115	4517	0	19
115	4518	0	19
115	4519	0	19
115	4520	0	19
115	4521	0	19
115	4522	0	19
115	4523	0	19
115	4524	0	19
115	4525	0	19
115	4526	0	19
115	4527	0	19
115	4528	0	19
115	4529	0	19
115	4530	0	19
115	4531	0	19
115	4532	0	19
115	4533	0	19
115	4534	0	19
115	4535	0	19
115	4536	0	19
115	4537	0	19
115	4538	0	19
115	4539	0	19
115	4540	0	19
115	4541	0	19
115	4542	0	19
115	4543	0	19
115	4544	0	19
115	4545	0	19
115	4546	0	19
115	4547	0	19
115	4548	0	19
115	4549	0	19
115	4550	0	19
115	4551	0	19
115	4552	0	19
115	4553	0	19
115	4554	0	19
115	4555	0	19
115	4556	0	19
115	4557	0	19
115	4558	0	19
115	4559	0	19
115	4560	0	19
115	4561	0	19
115	4562	0	19
115	4567	0	19
115	4568	0	19
115	4569	0	19
115	4570	0	19
115	4571	0	19
115	4572	0	19
115	4573	0	19
115	4574	0	19
115	4575	0	19
115	4576	0	19
115	4577	0	19
115	4578	0	19
115	4579	0	19
115	4580	0	19
115	4581	0	19
115	4582	0	19
115	4583	0	19
115	4584	0	19
115	4585	0	19
115	4586	0	19
115	4587	0	19
115	4588	0	19
115	4589	0	19
115	4590	0	19
115	4591	0	19
115	4592	0	19
115	4593	0	19
115	4594	0	19
115	4595	0	19
115	4596	0	19
115	4597	0	19
115	4598	0	19
115	4599	0	19
115	4600	0	19
115	4601	0	19
115	4602	0	19
115	4603	0	19
115	4604	0	19
115	4605	0	19
115	4606	0	19
115	4607	0	19
115	4608	0	19
115	4609	0	19
115	4610	0	19
115	4611	0	19
115	4612	0	19
115	4613	0	19
115	4614	0	19
115	4615	0	19
115	4616	0	19
115	4617	0	19
115	4618	0	19
115	4619	0	19
115	4620	0	19
115	4621	0	19
115	4622	0	19
115	4623	0	19
115	4624	0	19
115	4625	0	19
115	4626	0	19
115	4627	0	19
115	4628	0	19
115	4629	0	19
115	4630	0	19
115	4631	0	19
115	4632	0	19
115	4633	0	19
115	4634	0	19
115	4635	0	19
115	4636	0	19
115	4637	0	19
115	4638	0	19
115	4639	0	19
115	4640	0	19
115	4641	0	19
115	4642	0	19
115	4643	0	19
115	4644	0	19
115	4645	0	19
115	4646	0	19
115	4647	0	19
115	4648	0	19
115	4649	0	19
115	4650	0	19
115	4651	0	19
115	4652	0	19
115	4654	0	19
115	4655	0	19
115	4656	0	19
115	4657	0	19
115	4658	0	19
115	4659	0	19
115	4660	0	19
115	4661	0	19
115	4662	0	19
115	4663	0	19
115	4664	0	19
115	4665	0	19
115	4666	0	19
115	4667	0	19
115	4668	0	19
115	4669	0	19
115	4670	0	19
115	4671	0	19
115	4672	0	19
115	4673	0	19
115	4674	0	19
115	4675	0	19
115	4676	0	19
115	4677	0	19
115	4678	0	19
115	4679	0	19
115	4680	0	19
115	4681	0	19
115	4682	0	19
115	4683	0	19
115	4684	0	19
115	4685	0	19
115	4686	0	19
115	4687	0	19
115	4688	0	19
115	4689	0	19
115	4690	0	19
115	4691	0	19
115	4692	0	19
115	4693	0	19
115	4694	0	19
115	4695	0	19
115	4696	0	19
116	3977	0	5
116	3978	0	5
116	3979	0	5
116	3980	0	5
116	3981	0	5
116	3982	0	5
116	3983	0	5
116	3984	0	5
116	3985	0	5
116	3986	0	5
116	3987	0	5
116	3988	0	5
116	3989	0	5
116	3990	0	5
116	3991	0	5
116	3992	0	5
116	3993	0	5
116	3994	0	5
116	3995	0	5
116	3996	0	5
116	3997	0	5
116	3998	0	5
116	3999	0	5
116	4000	0	5
116	4001	0	5
116	4002	0	5
116	4003	0	5
116	4004	0	5
116	4005	0	5
116	4006	0	5
116	4007	0	5
116	4008	0	5
116	4009	0	5
116	4010	0	5
116	4011	0	5
116	4012	0	5
116	4013	0	5
116	4014	0	5
116	4015	0	5
116	4016	0	5
116	4017	0	5
116	4018	0	5
116	4019	0	5
116	4020	0	5
116	4021	0	5
116	4022	0	5
116	4023	0	5
116	4024	0	5
116	4025	0	5
116	4026	0	5
116	4027	0	5
116	4028	0	5
116	4029	0	5
116	4030	0	5
116	4031	0	5
116	4032	0	5
116	4033	0	5
116	4034	0	5
116	4035	0	5
116	4036	0	5
116	4037	0	5
116	4038	0	5
116	4039	0	5
116	4040	0	5
116	4041	0	5
116	4042	0	5
116	4043	0	5
116	4044	0	5
116	4045	0	5
116	4046	0	5
116	4047	0	5
116	4048	0	5
116	4049	0	5
116	4054	0	5
116	4055	0	5
116	4056	0	5
116	4057	0	5
116	4058	0	5
116	4059	0	5
116	4060	0	5
116	4061	0	5
116	4062	0	5
116	4063	0	5
116	4064	0	5
116	4065	0	5
116	4066	0	5
116	4067	0	5
116	4068	0	5
116	4069	0	5
116	4070	0	5
116	4071	0	5
115	4653	1	19
116	4072	0	5
116	4073	0	5
116	4074	0	5
116	4075	0	5
116	4076	0	5
116	4077	0	5
116	4078	0	5
116	4079	0	5
116	4080	0	5
116	4081	0	5
116	4082	0	5
116	4083	0	5
116	4084	0	5
116	4085	0	5
116	4086	0	5
116	4087	0	5
116	4088	0	5
116	4089	0	5
116	4090	0	5
116	4091	0	5
116	4092	0	5
116	4093	0	5
116	4094	0	5
116	4095	0	5
116	4096	0	5
116	4097	0	5
116	4098	0	5
116	4099	0	5
116	4100	0	5
116	4101	0	5
116	4102	0	5
116	4103	0	5
116	4104	0	5
116	4105	0	5
116	4106	0	5
116	4107	0	5
116	4108	0	5
116	4109	0	5
116	4110	0	5
116	4111	0	5
116	4112	0	5
116	4113	0	5
116	4114	0	5
116	4115	0	5
116	4116	0	5
116	4117	0	5
116	4118	0	5
116	4119	0	5
116	4120	0	5
116	4121	0	5
116	4122	0	5
116	4123	0	5
116	4124	0	5
116	4125	0	5
116	4126	0	5
116	4127	0	5
116	4128	0	5
116	4129	0	5
116	4130	0	5
116	4131	0	5
116	4132	0	5
116	4133	0	5
116	4134	0	5
116	4135	0	5
116	4136	0	5
116	4137	0	5
116	4138	0	5
116	4139	0	5
116	4140	0	5
116	4141	0	5
116	4142	0	5
116	4143	0	5
116	4144	0	5
116	4145	0	5
116	4146	0	5
116	4147	0	5
116	4148	0	5
116	4149	0	5
116	4150	0	5
116	4151	0	5
116	4152	0	5
116	4153	0	5
116	4154	0	5
116	4155	0	5
116	4156	0	5
116	4157	0	5
116	4158	0	5
116	4159	0	5
116	4160	0	5
116	4161	0	5
116	4162	0	5
116	4163	0	5
116	4164	0	5
116	4165	0	5
116	4166	0	5
116	4167	0	5
116	4168	0	5
116	4169	0	5
116	4170	0	5
116	4171	0	5
116	4172	0	5
116	4173	0	5
116	4174	0	5
116	4175	0	5
116	4176	0	5
116	4177	0	5
116	4178	0	5
116	4179	0	5
116	4180	0	5
116	4181	0	5
116	4182	0	5
116	4183	0	5
116	4184	0	5
116	4185	0	5
116	4186	0	5
116	4187	0	5
116	4188	0	5
116	4189	0	5
116	4190	0	5
116	4191	0	5
116	4192	0	5
116	4193	0	5
116	4194	0	5
116	4195	0	5
116	4196	0	5
116	4197	0	5
116	4198	0	5
116	4199	0	5
116	4200	0	5
116	4201	0	5
116	4202	0	5
116	4203	0	5
116	4204	0	5
116	4205	0	5
116	4206	0	5
116	4207	0	5
116	4208	0	5
116	4209	0	5
116	4210	0	5
116	4211	0	5
116	4212	0	5
116	4213	0	5
116	4214	0	5
116	4215	0	5
116	4216	0	5
116	4217	0	5
116	4218	0	5
116	4219	0	5
116	4220	0	5
116	4221	0	5
116	4222	0	5
116	4223	0	5
116	4224	0	5
116	4225	0	5
116	4226	0	5
116	4227	0	5
116	4233	0	5
116	4234	0	5
116	4235	0	5
116	4236	0	5
116	4237	0	5
116	4238	0	5
116	4239	0	5
116	4240	0	5
116	4241	0	5
116	4242	0	5
116	4243	0	5
116	4244	0	5
116	4245	0	5
116	4246	0	5
116	4247	0	5
116	4248	0	5
116	4249	0	5
116	4250	0	5
116	4251	0	5
116	4252	0	5
116	4253	0	5
116	4254	0	5
116	4255	0	5
116	4228	1	5
116	4259	0	5
116	4260	0	5
116	4261	0	5
116	4262	0	5
116	4263	0	5
116	4264	0	5
116	4265	0	5
116	4266	0	5
116	4267	0	5
116	4268	0	5
116	4269	0	5
116	4270	0	5
116	4271	0	5
116	4272	0	5
116	4273	0	5
116	4274	0	5
116	4275	0	5
116	4276	0	5
116	4277	0	5
116	4278	0	5
116	4279	0	5
116	4280	0	5
116	4281	0	5
116	4282	0	5
116	4283	0	5
116	4284	0	5
116	4285	0	5
116	4286	0	5
116	4287	0	5
116	4288	0	5
116	4289	0	5
116	4290	0	5
116	4291	0	5
116	4292	0	5
116	4293	0	5
116	4294	0	5
116	4295	0	5
116	4296	0	5
116	4297	0	5
116	4298	0	5
116	4299	0	5
116	4300	0	5
116	4301	0	5
116	4302	0	5
116	4303	0	5
116	4304	0	5
116	4305	0	5
116	4306	0	5
116	4307	0	5
116	4308	0	5
116	4309	0	5
116	4310	0	5
116	4311	0	5
116	4312	0	5
116	4313	0	5
116	4314	0	5
116	4315	0	5
116	4316	0	5
116	4317	0	5
116	4318	0	5
116	4319	0	5
116	4320	0	5
116	4321	0	5
116	4322	0	5
116	4323	0	5
116	4324	0	5
116	4325	0	5
116	4326	0	5
116	4327	0	5
116	4328	0	5
116	4329	0	5
116	4330	0	5
116	4331	0	5
116	4332	0	5
116	4333	0	5
116	4334	0	5
116	4335	0	5
116	4336	0	5
116	4337	0	5
116	4338	0	5
116	4339	0	5
116	4340	0	5
116	4341	0	5
116	4342	0	5
116	4343	0	5
116	4344	0	5
116	4345	0	5
116	4346	0	5
116	4347	0	5
116	4348	0	5
116	4349	0	5
116	4350	0	5
116	4351	0	5
116	4352	0	5
116	4353	0	5
116	4354	0	5
116	4355	0	5
116	4356	0	5
116	4357	0	5
116	4358	0	5
116	4359	0	5
116	4360	0	5
116	4361	0	5
116	4362	0	5
116	4363	0	5
116	4364	0	5
116	4365	0	5
116	4366	0	5
116	4367	0	5
116	4368	0	5
116	4369	0	5
116	4370	0	5
116	4371	0	5
116	4372	0	5
116	4373	0	5
116	4374	0	5
116	4375	0	5
116	4376	0	5
116	4377	0	5
116	4378	0	5
116	4379	0	5
116	4380	0	5
116	4381	0	5
116	4382	0	5
116	4383	0	5
116	4384	0	5
116	4385	0	5
116	4386	0	5
116	4387	0	5
116	4388	0	5
116	4389	0	5
116	4390	0	5
116	4391	0	5
116	4392	0	5
116	4393	0	5
116	4394	0	5
116	4395	0	5
116	4396	0	5
116	4397	0	5
116	4398	0	5
116	4399	0	5
116	4400	0	5
116	4401	0	5
116	4402	0	5
116	4403	0	5
116	4404	0	5
116	4405	0	5
116	4406	0	5
116	4407	0	5
116	4408	0	5
116	4412	0	5
116	4413	0	5
116	4417	0	5
116	4418	0	5
116	4419	0	5
116	4420	0	5
116	4421	0	5
116	4422	0	5
116	4423	0	5
116	4424	0	5
116	4425	0	5
116	4426	0	5
116	4427	0	5
116	4428	0	5
116	4429	0	5
116	4430	0	5
116	4431	0	5
116	4432	0	5
116	4433	0	5
116	4434	0	5
116	4435	0	5
116	4436	0	5
116	4437	0	5
116	4438	0	5
116	4439	0	5
116	4440	0	5
116	4441	0	5
116	4414	5	5
116	4415	5	5
116	4409	1	5
116	4410	1	5
116	4411	1	5
116	4442	0	5
116	4443	0	5
116	4444	0	5
116	4445	0	5
116	4446	0	5
116	4447	0	5
116	4448	0	5
116	4449	0	5
116	4450	0	5
116	4451	0	5
116	4452	0	5
116	4453	0	5
116	4454	0	5
116	4455	0	5
116	4456	0	5
116	4457	0	5
116	4458	0	5
116	4459	0	5
116	4460	0	5
116	4461	0	5
116	4462	0	5
116	4463	0	5
116	4464	0	5
116	4465	0	5
116	4466	0	5
116	4467	0	5
116	4468	0	5
116	4469	0	5
116	4470	0	5
116	4471	0	5
116	4472	0	5
116	4473	0	5
116	4474	0	5
116	4475	0	5
116	4476	0	5
116	4477	0	5
116	4478	0	5
116	4479	0	5
116	4480	0	5
116	4481	0	5
116	4482	0	5
116	4483	0	5
116	4484	0	5
116	4485	0	5
116	4486	0	5
116	4487	0	5
116	4488	0	5
116	4489	0	5
116	4490	0	5
116	4491	0	5
116	4492	0	5
116	4493	0	5
116	4494	0	5
116	4495	0	5
116	4496	0	5
116	4497	0	5
116	4498	0	5
116	4499	0	5
116	4500	0	5
116	4501	0	5
116	4502	0	5
116	4503	0	5
116	4504	0	5
116	4505	0	5
116	4506	0	5
116	4507	0	5
116	4508	0	5
116	4509	0	5
116	4510	0	5
116	4511	0	5
116	4512	0	5
116	4513	0	5
116	4514	0	5
116	4515	0	5
116	4516	0	5
116	4517	0	5
116	4518	0	5
116	4519	0	5
116	4520	0	5
116	4521	0	5
116	4522	0	5
116	4523	0	5
116	4524	0	5
116	4525	0	5
116	4526	0	5
116	4527	0	5
116	4528	0	5
116	4529	0	5
116	4530	0	5
116	4531	0	5
116	4532	0	5
116	4533	0	5
116	4534	0	5
116	4535	0	5
116	4536	0	5
116	4537	0	5
116	4538	0	5
116	4539	0	5
116	4540	0	5
116	4541	0	5
116	4542	0	5
116	4543	0	5
116	4544	0	5
116	4545	0	5
116	4546	0	5
116	4547	0	5
116	4548	0	5
116	4549	0	5
116	4550	0	5
116	4551	0	5
116	4552	0	5
116	4553	0	5
116	4554	0	5
116	4555	0	5
116	4556	0	5
116	4557	0	5
116	4558	0	5
116	4559	0	5
116	4560	0	5
116	4561	0	5
116	4562	0	5
116	4563	0	5
116	4564	0	5
116	4565	0	5
116	4566	0	5
116	4567	0	5
116	4568	0	5
116	4569	0	5
116	4570	0	5
116	4571	0	5
116	4572	0	5
116	4573	0	5
116	4574	0	5
116	4575	0	5
116	4576	0	5
116	4577	0	5
116	4578	0	5
116	4579	0	5
116	4580	0	5
116	4581	0	5
116	4582	0	5
116	4583	0	5
116	4584	0	5
116	4585	0	5
116	4586	0	5
116	4587	0	5
116	4588	0	5
116	4589	0	5
116	4590	0	5
116	4591	0	5
116	4592	0	5
116	4593	0	5
116	4594	0	5
116	4595	0	5
116	4596	0	5
116	4597	0	5
116	4598	0	5
116	4599	0	5
116	4600	0	5
116	4601	0	5
116	4602	0	5
116	4603	0	5
116	4604	0	5
116	4605	0	5
116	4606	0	5
116	4607	0	5
116	4608	0	5
116	4609	0	5
116	4610	0	5
116	4611	0	5
116	4612	0	5
116	4613	0	5
116	4614	0	5
116	4615	0	5
116	4616	0	5
116	4617	0	5
116	4618	0	5
116	4619	0	5
116	4620	0	5
116	4621	0	5
116	4622	0	5
116	4623	0	5
116	4624	0	5
116	4625	0	5
116	4626	0	5
116	4627	0	5
116	4628	0	5
116	4629	0	5
116	4630	0	5
116	4631	0	5
116	4632	0	5
116	4633	0	5
116	4634	0	5
116	4635	0	5
116	4636	0	5
116	4637	0	5
116	4638	0	5
116	4639	0	5
116	4640	0	5
116	4641	0	5
116	4642	0	5
116	4643	0	5
116	4644	0	5
116	4645	0	5
116	4646	0	5
116	4647	0	5
116	4648	0	5
116	4649	0	5
116	4650	0	5
116	4651	0	5
116	4652	0	5
116	4653	0	5
116	4654	0	5
116	4655	0	5
116	4656	0	5
116	4657	0	5
116	4658	0	5
116	4659	0	5
116	4660	0	5
116	4661	0	5
116	4662	0	5
116	4663	0	5
116	4664	0	5
116	4665	0	5
116	4666	0	5
116	4667	0	5
116	4668	0	5
116	4669	0	5
116	4670	0	5
116	4671	0	5
116	4672	0	5
116	4673	0	5
116	4674	0	5
116	4675	0	5
116	4676	0	5
116	4677	0	5
116	4678	0	5
116	4679	0	5
116	4680	0	5
116	4681	0	5
116	4682	0	5
116	4683	0	5
116	4684	0	5
116	4685	0	5
116	4686	0	5
116	4687	0	5
116	4688	0	5
116	4689	0	5
116	4690	0	5
116	4691	0	5
116	4692	0	5
116	4693	0	5
116	4694	0	5
116	4695	0	5
116	4696	0	5
117	3977	0	5
117	3978	0	5
117	3979	0	5
117	3980	0	5
117	3981	0	5
117	3982	0	5
117	3983	0	5
117	3984	0	5
117	3985	0	5
117	3986	0	5
117	3987	0	5
117	3988	0	5
117	3989	0	5
117	3990	0	5
117	3991	0	5
117	3992	0	5
117	3993	0	5
117	3994	0	5
117	3995	0	5
117	3996	0	5
117	3997	0	5
117	3998	0	5
117	3999	0	5
117	4000	0	5
117	4001	0	5
117	4002	0	5
117	4003	0	5
117	4004	0	5
117	4005	0	5
117	4006	0	5
117	4007	0	5
117	4008	0	5
117	4009	0	5
117	4010	0	5
117	4011	0	5
117	4012	0	5
117	4013	0	5
117	4014	0	5
117	4015	0	5
117	4016	0	5
117	4017	0	5
117	4018	0	5
117	4019	0	5
117	4020	0	5
117	4021	0	5
117	4022	0	5
117	4023	0	5
117	4024	0	5
117	4025	0	5
117	4026	0	5
117	4027	0	5
117	4028	0	5
117	4029	0	5
117	4030	0	5
117	4031	0	5
117	4032	0	5
117	4033	0	5
117	4034	0	5
117	4035	0	5
117	4036	0	5
117	4037	0	5
117	4038	0	5
117	4043	0	5
117	4044	0	5
117	4045	0	5
117	4046	0	5
117	4047	0	5
117	4048	0	5
117	4049	0	5
117	4050	0	5
117	4051	0	5
117	4052	0	5
117	4053	0	5
117	4054	0	5
117	4055	0	5
117	4056	0	5
117	4057	0	5
117	4058	0	5
117	4059	0	5
117	4060	0	5
117	4061	0	5
117	4062	0	5
117	4063	0	5
117	4064	0	5
117	4065	0	5
117	4066	0	5
117	4067	0	5
117	4068	0	5
117	4069	0	5
117	4070	0	5
117	4071	0	5
117	4072	0	5
117	4073	0	5
117	4074	0	5
117	4075	0	5
117	4076	0	5
117	4078	0	5
117	4079	0	5
117	4080	0	5
117	4081	0	5
117	4082	0	5
117	4083	0	5
117	4084	0	5
117	4085	0	5
117	4086	0	5
117	4087	0	5
117	4088	0	5
117	4089	0	5
117	4090	0	5
117	4091	0	5
117	4077	1	5
117	4092	0	5
117	4093	0	5
117	4094	0	5
117	4095	0	5
117	4096	0	5
117	4097	0	5
117	4098	0	5
117	4099	0	5
117	4100	0	5
117	4101	0	5
117	4102	0	5
117	4103	0	5
117	4104	0	5
117	4105	0	5
117	4106	0	5
117	4107	0	5
117	4108	0	5
117	4109	0	5
117	4110	0	5
117	4111	0	5
117	4112	0	5
117	4113	0	5
117	4114	0	5
117	4115	0	5
117	4116	0	5
117	4117	0	5
117	4118	0	5
117	4119	0	5
117	4120	0	5
117	4121	0	5
117	4122	0	5
117	4123	0	5
117	4124	0	5
117	4125	0	5
117	4126	0	5
117	4127	0	5
117	4128	0	5
117	4129	0	5
117	4130	0	5
117	4131	0	5
117	4132	0	5
117	4133	0	5
117	4134	0	5
117	4135	0	5
117	4136	0	5
117	4137	0	5
117	4138	0	5
117	4139	0	5
117	4140	0	5
117	4141	0	5
117	4142	0	5
117	4143	0	5
117	4144	0	5
117	4145	0	5
117	4146	0	5
117	4147	0	5
117	4148	0	5
117	4149	0	5
117	4150	0	5
117	4151	0	5
117	4152	0	5
117	4153	0	5
117	4154	0	5
117	4155	0	5
117	4156	0	5
117	4157	0	5
117	4158	0	5
117	4159	0	5
117	4160	0	5
117	4161	0	5
117	4162	0	5
117	4163	0	5
117	4164	0	5
117	4165	0	5
117	4166	0	5
117	4167	0	5
117	4168	0	5
117	4169	0	5
117	4170	0	5
117	4171	0	5
117	4172	0	5
117	4173	0	5
117	4174	0	5
117	4175	0	5
117	4176	0	5
117	4177	0	5
117	4178	0	5
117	4179	0	5
117	4180	0	5
117	4181	0	5
117	4182	0	5
117	4183	0	5
117	4184	0	5
117	4185	0	5
117	4186	0	5
117	4187	0	5
117	4188	0	5
117	4189	0	5
117	4190	0	5
117	4191	0	5
117	4192	0	5
117	4193	0	5
117	4194	0	5
117	4195	0	5
117	4196	0	5
117	4197	0	5
117	4198	0	5
117	4199	0	5
117	4200	0	5
117	4201	0	5
117	4202	0	5
117	4203	0	5
117	4204	0	5
117	4205	0	5
117	4206	0	5
117	4207	0	5
117	4208	0	5
117	4209	0	5
117	4210	0	5
117	4211	0	5
117	4212	0	5
117	4213	0	5
117	4214	0	5
117	4215	0	5
117	4216	0	5
117	4217	0	5
117	4218	0	5
117	4219	0	5
117	4220	0	5
117	4221	0	5
117	4222	0	5
117	4223	0	5
117	4224	0	5
117	4225	0	5
117	4226	0	5
117	4227	0	5
117	4228	0	5
117	4229	0	5
117	4230	0	5
117	4231	0	5
117	4232	0	5
117	4233	0	5
117	4234	0	5
117	4235	0	5
117	4236	0	5
117	4237	0	5
117	4238	0	5
117	4239	0	5
117	4240	0	5
117	4241	0	5
117	4242	0	5
117	4243	0	5
117	4244	0	5
117	4245	0	5
117	4246	0	5
117	4247	0	5
117	4248	0	5
117	4249	0	5
117	4250	0	5
117	4251	0	5
117	4252	0	5
117	4253	0	5
117	4254	0	5
117	4255	0	5
117	4256	0	5
117	4257	0	5
117	4258	0	5
117	4259	0	5
117	4260	0	5
117	4261	0	5
117	4262	0	5
117	4263	0	5
117	4264	0	5
117	4265	0	5
117	4266	0	5
117	4267	0	5
117	4268	0	5
117	4269	0	5
117	4270	0	5
117	4271	0	5
117	4272	0	5
117	4273	0	5
117	4274	0	5
117	4275	0	5
117	4276	0	5
117	4277	0	5
117	4278	0	5
117	4279	0	5
117	4280	0	5
117	4281	0	5
117	4282	0	5
117	4283	0	5
117	4284	0	5
117	4285	0	5
117	4286	0	5
117	4287	0	5
117	4288	0	5
117	4289	0	5
117	4290	0	5
117	4291	0	5
117	4292	0	5
117	4293	0	5
117	4294	0	5
117	4295	0	5
117	4296	0	5
117	4297	0	5
117	4298	0	5
117	4299	0	5
117	4300	0	5
117	4301	0	5
117	4302	0	5
117	4303	0	5
117	4304	0	5
117	4305	0	5
117	4306	0	5
117	4307	0	5
117	4308	0	5
117	4309	0	5
117	4310	0	5
117	4311	0	5
117	4312	0	5
117	4313	0	5
117	4314	0	5
117	4315	0	5
117	4316	0	5
117	4317	0	5
117	4318	0	5
117	4319	0	5
117	4320	0	5
117	4321	0	5
117	4322	0	5
117	4323	0	5
117	4324	0	5
117	4325	0	5
117	4326	0	5
117	4327	0	5
117	4328	0	5
117	4329	0	5
117	4330	0	5
117	4331	0	5
117	4332	0	5
117	4333	0	5
117	4334	0	5
117	4335	0	5
117	4336	0	5
117	4337	0	5
117	4338	0	5
117	4339	0	5
117	4340	0	5
117	4341	0	5
117	4342	0	5
117	4343	0	5
117	4344	0	5
117	4345	0	5
117	4346	0	5
117	4347	0	5
117	4348	0	5
117	4349	0	5
117	4350	0	5
117	4351	0	5
117	4352	0	5
117	4353	0	5
117	4354	0	5
117	4355	0	5
117	4356	0	5
117	4357	0	5
117	4358	0	5
117	4359	0	5
117	4360	0	5
117	4361	0	5
117	4362	0	5
117	4363	0	5
117	4364	0	5
117	4365	0	5
117	4366	0	5
117	4367	0	5
117	4368	0	5
117	4369	0	5
117	4370	0	5
117	4371	0	5
117	4372	0	5
117	4373	0	5
117	4374	0	5
117	4375	0	5
117	4376	0	5
117	4377	0	5
117	4378	0	5
117	4379	0	5
117	4380	0	5
117	4381	0	5
117	4382	0	5
117	4383	0	5
117	4384	0	5
117	4385	0	5
117	4386	0	5
117	4387	0	5
117	4388	0	5
117	4389	0	5
117	4390	0	5
117	4391	0	5
117	4392	0	5
117	4393	0	5
117	4394	0	5
117	4395	0	5
117	4396	0	5
117	4397	0	5
117	4398	0	5
117	4399	0	5
117	4400	0	5
117	4401	0	5
117	4402	0	5
117	4403	0	5
117	4404	0	5
117	4405	0	5
117	4406	0	5
117	4407	0	5
117	4408	0	5
117	4409	0	5
117	4410	0	5
117	4411	0	5
117	4412	0	5
117	4413	0	5
117	4414	0	5
117	4415	0	5
117	4416	0	5
117	4417	0	5
117	4418	0	5
117	4419	0	5
117	4420	0	5
117	4421	0	5
117	4422	0	5
117	4423	0	5
117	4424	0	5
117	4425	0	5
117	4426	0	5
117	4427	0	5
117	4428	0	5
117	4429	0	5
117	4430	0	5
117	4431	0	5
117	4432	0	5
117	4433	0	5
117	4434	0	5
117	4435	0	5
117	4436	0	5
117	4437	0	5
117	4438	0	5
117	4439	0	5
117	4440	0	5
117	4441	0	5
117	4442	0	5
117	4443	0	5
117	4444	0	5
117	4445	0	5
117	4446	0	5
117	4447	0	5
117	4448	0	5
117	4449	0	5
117	4450	0	5
117	4451	0	5
117	4452	0	5
117	4453	0	5
117	4454	0	5
117	4455	0	5
117	4456	0	5
117	4457	0	5
117	4458	0	5
117	4459	0	5
117	4460	0	5
117	4461	0	5
117	4462	0	5
117	4463	0	5
117	4464	0	5
117	4465	0	5
117	4466	0	5
117	4467	0	5
117	4468	0	5
117	4469	0	5
117	4470	0	5
117	4471	0	5
117	4472	0	5
117	4473	0	5
117	4474	0	5
117	4475	0	5
117	4476	0	5
117	4477	0	5
117	4478	0	5
117	4479	0	5
117	4480	0	5
117	4481	0	5
117	4482	0	5
117	4483	0	5
117	4484	0	5
117	4485	0	5
117	4486	0	5
117	4487	0	5
117	4488	0	5
117	4489	0	5
117	4490	0	5
117	4491	0	5
117	4492	0	5
117	4493	0	5
117	4494	0	5
117	4495	0	5
117	4496	0	5
117	4497	0	5
117	4498	0	5
117	4499	0	5
117	4500	0	5
117	4501	0	5
117	4502	0	5
117	4503	0	5
117	4504	0	5
117	4505	0	5
117	4506	0	5
117	4507	0	5
117	4508	0	5
117	4509	0	5
117	4510	0	5
117	4511	0	5
117	4512	0	5
117	4513	0	5
117	4514	0	5
117	4515	0	5
117	4516	0	5
117	4517	0	5
117	4518	0	5
117	4519	0	5
117	4520	0	5
117	4521	0	5
117	4522	0	5
117	4523	0	5
117	4524	0	5
117	4525	0	5
117	4526	0	5
117	4527	0	5
117	4528	0	5
117	4529	0	5
117	4530	0	5
117	4531	0	5
117	4532	0	5
117	4533	0	5
117	4534	0	5
117	4535	0	5
117	4536	0	5
117	4537	0	5
117	4538	0	5
117	4542	0	5
117	4543	0	5
117	4544	0	5
117	4545	0	5
117	4546	0	5
117	4547	0	5
117	4548	0	5
117	4549	0	5
117	4550	0	5
117	4551	0	5
117	4552	0	5
117	4553	0	5
117	4554	0	5
117	4555	0	5
117	4556	0	5
117	4557	0	5
117	4558	0	5
117	4559	0	5
117	4560	0	5
117	4561	0	5
117	4562	0	5
117	4563	0	5
117	4564	0	5
117	4565	0	5
117	4566	0	5
117	4567	0	5
117	4568	0	5
117	4569	0	5
117	4570	0	5
117	4571	0	5
117	4572	0	5
117	4573	0	5
117	4574	0	5
117	4575	0	5
117	4576	0	5
117	4577	0	5
117	4578	0	5
117	4579	0	5
117	4580	0	5
117	4581	0	5
117	4582	0	5
117	4583	0	5
117	4584	0	5
117	4585	0	5
117	4586	0	5
117	4587	0	5
117	4588	0	5
117	4589	0	5
117	4590	0	5
117	4591	0	5
117	4592	0	5
117	4593	0	5
117	4594	0	5
117	4595	0	5
117	4598	0	5
117	4599	0	5
117	4600	0	5
117	4601	0	5
117	4602	0	5
117	4603	0	5
117	4604	0	5
117	4605	0	5
117	4609	0	5
117	4610	0	5
117	4611	0	5
117	4612	0	5
117	4613	0	5
117	4614	0	5
117	4615	0	5
117	4616	0	5
117	4617	0	5
117	4618	0	5
117	4619	0	5
117	4620	0	5
117	4621	0	5
117	4622	0	5
117	4623	0	5
117	4624	0	5
117	4625	0	5
117	4626	0	5
117	4627	0	5
117	4628	0	5
117	4629	0	5
117	4630	0	5
117	4631	0	5
117	4632	0	5
117	4633	0	5
117	4634	0	5
117	4635	0	5
117	4636	0	5
117	4637	0	5
117	4638	0	5
117	4639	0	5
117	4640	0	5
117	4641	0	5
117	4642	0	5
117	4643	0	5
117	4644	0	5
117	4645	0	5
117	4646	0	5
117	4596	1	5
117	4597	1	5
117	4539	5	5
117	4540	5	5
117	4541	5	5
117	4647	0	5
117	4648	0	5
117	4649	0	5
117	4650	0	5
117	4651	0	5
117	4652	0	5
117	4653	0	5
117	4654	0	5
117	4655	0	5
117	4656	0	5
117	4657	0	5
117	4658	0	5
117	4659	0	5
117	4660	0	5
117	4661	0	5
117	4662	0	5
117	4663	0	5
117	4664	0	5
117	4665	0	5
117	4666	0	5
117	4667	0	5
117	4668	0	5
117	4669	0	5
117	4670	0	5
117	4671	0	5
117	4672	0	5
117	4673	0	5
117	4674	0	5
117	4675	0	5
117	4676	0	5
117	4677	0	5
117	4678	0	5
117	4679	0	5
117	4680	0	5
117	4681	0	5
117	4682	0	5
117	4689	0	5
117	4690	0	5
117	4691	0	5
117	4692	0	5
117	4693	0	5
117	4694	0	5
117	4695	0	5
117	4696	0	5
118	3977	0	19
118	3978	0	19
118	3979	0	19
118	3980	0	19
118	3981	0	19
118	3982	0	19
118	3983	0	19
118	3984	0	19
118	3985	0	19
118	3986	0	19
118	3987	0	19
118	3988	0	19
118	3989	0	19
118	3990	0	19
118	3991	0	19
118	3992	0	19
118	3993	0	19
118	3994	0	19
118	3995	0	19
118	3996	0	19
118	3997	0	19
118	3998	0	19
118	3999	0	19
118	4000	0	19
118	4001	0	19
118	4002	0	19
118	4003	0	19
118	4004	0	19
118	4005	0	19
118	4006	0	19
118	4007	0	19
118	4008	0	19
118	4009	0	19
118	4010	0	19
118	4011	0	19
118	4012	0	19
118	4013	0	19
118	4014	0	19
118	4015	0	19
118	4016	0	19
118	4017	0	19
118	4018	0	19
118	4019	0	19
118	4020	0	19
118	4021	0	19
118	4022	0	19
118	4023	0	19
118	4024	0	19
118	4025	0	19
118	4026	0	19
118	4027	0	19
118	4028	0	19
118	4029	0	19
118	4030	0	19
118	4031	0	19
118	4032	0	19
118	4033	0	19
118	4034	0	19
118	4035	0	19
118	4036	0	19
118	4037	0	19
118	4038	0	19
118	4039	0	19
118	4040	0	19
118	4041	0	19
118	4042	0	19
118	4043	0	19
118	4044	0	19
118	4045	0	19
118	4046	0	19
118	4047	0	19
118	4048	0	19
118	4049	0	19
118	4050	0	19
118	4051	0	19
118	4052	0	19
118	4053	0	19
118	4054	0	19
118	4055	0	19
118	4056	0	19
118	4057	0	19
118	4058	0	19
118	4059	0	19
118	4060	0	19
118	4061	0	19
118	4062	0	19
118	4063	0	19
118	4064	0	19
118	4065	0	19
118	4066	0	19
118	4067	0	19
118	4068	0	19
118	4069	0	19
118	4070	0	19
118	4071	0	19
118	4072	0	19
118	4073	0	19
118	4074	0	19
118	4075	0	19
118	4076	0	19
118	4077	0	19
118	4078	0	19
118	4079	0	19
118	4080	0	19
118	4081	0	19
118	4082	0	19
118	4083	0	19
118	4084	0	19
118	4085	0	19
118	4086	0	19
118	4087	0	19
118	4088	0	19
118	4089	0	19
118	4090	0	19
118	4091	0	19
118	4092	0	19
118	4093	0	19
118	4094	0	19
118	4095	0	19
118	4096	0	19
118	4097	0	19
118	4098	0	19
118	4099	0	19
118	4100	0	19
118	4101	0	19
118	4102	0	19
118	4103	0	19
118	4104	0	19
118	4105	0	19
118	4106	0	19
118	4107	0	19
118	4108	0	19
118	4109	0	19
118	4110	0	19
118	4111	0	19
118	4112	0	19
118	4113	0	19
118	4114	0	19
118	4115	0	19
118	4116	0	19
118	4117	0	19
118	4118	0	19
118	4119	0	19
118	4120	0	19
118	4121	0	19
118	4122	0	19
118	4123	0	19
118	4124	0	19
118	4125	0	19
118	4126	0	19
118	4127	0	19
118	4128	0	19
118	4129	0	19
118	4130	0	19
118	4131	0	19
118	4132	0	19
118	4133	0	19
118	4134	0	19
118	4135	0	19
118	4136	0	19
118	4137	0	19
118	4138	0	19
118	4139	0	19
118	4140	0	19
118	4141	0	19
118	4142	0	19
118	4143	0	19
118	4144	0	19
118	4145	0	19
118	4146	0	19
118	4147	0	19
118	4148	0	19
118	4149	0	19
118	4150	0	19
118	4151	0	19
118	4152	0	19
118	4153	0	19
118	4154	0	19
118	4160	0	19
118	4161	0	19
118	4162	0	19
118	4163	0	19
118	4164	0	19
118	4165	0	19
118	4166	0	19
118	4167	0	19
118	4168	0	19
118	4169	0	19
118	4170	0	19
118	4171	0	19
118	4172	0	19
118	4173	0	19
118	4174	0	19
118	4175	0	19
118	4176	0	19
118	4177	0	19
118	4178	0	19
118	4179	0	19
118	4180	0	19
118	4181	0	19
118	4182	0	19
118	4183	0	19
118	4184	0	19
118	4185	0	19
118	4186	0	19
118	4187	0	19
118	4188	0	19
118	4189	0	19
118	4190	0	19
118	4191	0	19
118	4192	0	19
118	4193	0	19
118	4194	0	19
118	4195	0	19
118	4196	0	19
118	4197	0	19
118	4198	0	19
118	4199	0	19
118	4200	0	19
118	4201	0	19
118	4202	0	19
118	4203	0	19
118	4204	0	19
118	4205	0	19
118	4206	0	19
118	4207	0	19
118	4208	0	19
118	4209	0	19
118	4210	0	19
118	4211	0	19
118	4212	0	19
118	4213	0	19
118	4214	0	19
118	4215	0	19
118	4216	0	19
118	4217	0	19
118	4218	0	19
118	4219	0	19
118	4220	0	19
118	4221	0	19
118	4222	0	19
118	4223	0	19
118	4224	0	19
118	4225	0	19
118	4226	0	19
118	4227	0	19
118	4228	0	19
118	4229	0	19
118	4230	0	19
118	4231	0	19
118	4232	0	19
118	4233	0	19
118	4234	0	19
118	4235	0	19
118	4236	0	19
118	4237	0	19
118	4238	0	19
118	4239	0	19
118	4240	0	19
118	4241	0	19
118	4242	0	19
118	4243	0	19
118	4244	0	19
118	4245	0	19
118	4246	0	19
118	4247	0	19
118	4248	0	19
118	4249	0	19
118	4250	0	19
118	4251	0	19
118	4252	0	19
118	4253	0	19
118	4254	0	19
118	4255	0	19
118	4256	0	19
118	4257	0	19
118	4258	0	19
118	4259	0	19
118	4260	0	19
118	4261	0	19
118	4262	0	19
118	4263	0	19
118	4264	0	19
118	4265	0	19
118	4266	0	19
118	4267	0	19
118	4268	0	19
118	4269	0	19
118	4270	0	19
118	4271	0	19
118	4272	0	19
118	4273	0	19
118	4274	0	19
118	4275	0	19
118	4276	0	19
118	4277	0	19
118	4278	0	19
118	4279	0	19
118	4280	0	19
118	4281	0	19
118	4282	0	19
118	4283	0	19
118	4284	0	19
118	4285	0	19
118	4286	0	19
118	4287	0	19
118	4288	0	19
118	4289	0	19
118	4290	0	19
118	4291	0	19
118	4292	0	19
118	4293	0	19
118	4294	0	19
118	4295	0	19
118	4296	0	19
118	4297	0	19
118	4298	0	19
118	4300	0	19
118	4301	0	19
118	4302	0	19
118	4303	0	19
118	4304	0	19
118	4305	0	19
118	4306	0	19
118	4307	0	19
118	4308	0	19
118	4309	0	19
118	4310	0	19
118	4311	0	19
118	4312	0	19
118	4313	0	19
118	4314	0	19
118	4315	0	19
118	4316	0	19
118	4317	0	19
118	4318	0	19
118	4319	0	19
118	4320	0	19
118	4321	0	19
118	4322	0	19
118	4323	0	19
118	4324	0	19
118	4325	0	19
118	4326	0	19
118	4327	0	19
118	4328	0	19
118	4329	0	19
118	4330	0	19
118	4331	0	19
118	4332	0	19
118	4333	0	19
118	4334	0	19
118	4335	0	19
118	4336	0	19
118	4337	0	19
118	4338	0	19
118	4339	0	19
118	4340	0	19
118	4341	0	19
118	4342	0	19
118	4343	0	19
118	4344	0	19
118	4345	0	19
118	4346	0	19
118	4347	0	19
118	4348	0	19
118	4349	0	19
118	4350	0	19
118	4351	0	19
118	4352	0	19
118	4353	0	19
118	4354	0	19
118	4355	0	19
118	4356	0	19
118	4357	0	19
118	4358	0	19
118	4359	0	19
118	4360	0	19
118	4361	0	19
118	4362	0	19
118	4363	0	19
118	4364	0	19
118	4365	0	19
118	4366	0	19
118	4367	0	19
118	4368	0	19
118	4369	0	19
118	4370	0	19
118	4371	0	19
118	4372	0	19
118	4373	0	19
118	4374	0	19
118	4375	0	19
118	4376	0	19
118	4377	0	19
118	4378	0	19
118	4379	0	19
118	4380	0	19
118	4381	0	19
118	4382	0	19
118	4383	0	19
118	4384	0	19
118	4385	0	19
118	4386	0	19
118	4387	0	19
118	4388	0	19
118	4389	0	19
118	4390	0	19
118	4391	0	19
118	4392	0	19
118	4393	0	19
118	4394	0	19
118	4395	0	19
118	4396	0	19
118	4397	0	19
118	4398	0	19
118	4399	0	19
118	4400	0	19
118	4401	0	19
118	4402	0	19
118	4403	0	19
118	4404	0	19
118	4405	0	19
118	4406	0	19
118	4407	0	19
118	4408	0	19
118	4409	0	19
118	4410	0	19
118	4411	0	19
118	4412	0	19
118	4413	0	19
118	4414	0	19
118	4415	0	19
118	4416	0	19
118	4417	0	19
118	4418	0	19
118	4419	0	19
118	4420	0	19
118	4421	0	19
118	4422	0	19
118	4423	0	19
118	4424	0	19
118	4425	0	19
118	4426	0	19
118	4427	0	19
118	4428	0	19
118	4429	0	19
118	4430	0	19
118	4431	0	19
118	4432	0	19
118	4433	0	19
118	4434	0	19
118	4435	0	19
118	4436	0	19
118	4437	0	19
118	4438	0	19
118	4439	0	19
118	4440	0	19
118	4441	0	19
118	4442	0	19
118	4443	0	19
118	4444	0	19
118	4445	0	19
118	4446	0	19
118	4447	0	19
118	4448	0	19
118	4449	0	19
118	4450	0	19
118	4451	0	19
118	4452	0	19
118	4453	0	19
118	4454	0	19
118	4455	0	19
118	4456	0	19
118	4457	0	19
118	4458	0	19
118	4459	0	19
118	4460	0	19
118	4461	0	19
118	4462	0	19
118	4463	0	19
118	4464	0	19
118	4465	0	19
118	4466	0	19
118	4467	0	19
118	4468	0	19
118	4469	0	19
118	4470	0	19
118	4471	0	19
118	4472	0	19
118	4473	0	19
118	4474	0	19
118	4475	0	19
118	4476	0	19
118	4477	0	19
118	4478	0	19
118	4479	0	19
118	4480	0	19
118	4481	0	19
118	4482	0	19
118	4483	0	19
118	4484	0	19
118	4485	0	19
118	4492	0	19
118	4493	0	19
118	4494	0	19
118	4495	0	19
118	4496	0	19
118	4497	0	19
118	4498	0	19
118	4499	0	19
118	4500	0	19
118	4501	0	19
118	4502	0	19
118	4503	0	19
118	4504	0	19
118	4505	0	19
118	4506	0	19
118	4507	0	19
118	4508	0	19
118	4509	0	19
118	4510	0	19
118	4511	0	19
118	4512	0	19
118	4513	0	19
118	4514	0	19
118	4515	0	19
118	4516	0	19
118	4517	0	19
118	4518	0	19
118	4519	0	19
118	4520	0	19
118	4521	0	19
118	4522	0	19
118	4523	0	19
118	4524	0	19
118	4525	0	19
118	4526	0	19
118	4527	0	19
118	4528	0	19
118	4529	0	19
118	4530	0	19
118	4531	0	19
118	4532	0	19
118	4533	0	19
118	4534	0	19
118	4535	0	19
118	4536	0	19
118	4537	0	19
118	4538	0	19
118	4539	0	19
118	4540	0	19
118	4541	0	19
118	4542	0	19
118	4543	0	19
118	4544	0	19
118	4545	0	19
118	4546	0	19
118	4547	0	19
118	4548	0	19
118	4549	0	19
118	4550	0	19
118	4551	0	19
118	4552	0	19
118	4553	0	19
118	4554	0	19
118	4555	0	19
118	4556	0	19
118	4557	0	19
118	4558	0	19
118	4559	0	19
118	4560	0	19
118	4561	0	19
118	4562	0	19
118	4563	0	19
118	4564	0	19
118	4565	0	19
118	4566	0	19
118	4567	0	19
118	4568	0	19
118	4569	0	19
118	4570	0	19
118	4571	0	19
118	4572	0	19
118	4573	0	19
118	4574	0	19
118	4575	0	19
118	4576	0	19
118	4577	0	19
118	4578	0	19
118	4579	0	19
118	4580	0	19
118	4581	0	19
118	4582	0	19
118	4583	0	19
118	4584	0	19
118	4585	0	19
118	4586	0	19
118	4587	0	19
118	4588	0	19
118	4589	0	19
118	4590	0	19
118	4593	0	19
118	4594	0	19
118	4595	0	19
118	4596	0	19
118	4597	0	19
118	4598	0	19
118	4599	0	19
118	4600	0	19
118	4601	0	19
118	4602	0	19
118	4603	0	19
118	4604	0	19
118	4605	0	19
118	4606	0	19
118	4607	0	19
118	4608	0	19
118	4609	0	19
118	4610	0	19
118	4611	0	19
118	4612	0	19
118	4613	0	19
118	4614	0	19
118	4615	0	19
118	4616	0	19
118	4617	0	19
118	4618	0	19
118	4619	0	19
118	4620	0	19
118	4621	0	19
118	4622	0	19
118	4623	0	19
118	4624	0	19
118	4625	0	19
118	4629	0	19
118	4630	0	19
118	4631	0	19
118	4632	0	19
118	4633	0	19
118	4634	0	19
118	4635	0	19
118	4636	0	19
118	4637	0	19
118	4638	0	19
118	4639	0	19
118	4640	0	19
118	4641	0	19
118	4642	0	19
118	4643	0	19
118	4644	0	19
118	4645	0	19
118	4646	0	19
118	4647	0	19
118	4648	0	19
118	4649	0	19
118	4650	0	19
118	4651	0	19
118	4652	0	19
118	4653	0	19
118	4654	0	19
118	4655	0	19
118	4656	0	19
118	4657	0	19
118	4658	0	19
118	4659	0	19
118	4660	0	19
118	4661	0	19
118	4662	0	19
118	4663	0	19
118	4664	0	19
118	4665	0	19
118	4666	0	19
118	4626	19	19
118	4627	19	19
118	4628	19	19
118	4591	1	19
118	4592	1	19
118	4667	0	19
118	4668	0	19
118	4669	0	19
118	4670	0	19
118	4671	0	19
118	4672	0	19
118	4673	0	19
118	4674	0	19
118	4675	0	19
118	4676	0	19
118	4677	0	19
118	4678	0	19
118	4679	0	19
118	4680	0	19
118	4681	0	19
118	4682	0	19
118	4683	0	19
118	4684	0	19
118	4685	0	19
118	4686	0	19
118	4687	0	19
118	4688	0	19
118	4689	0	19
118	4690	0	19
118	4691	0	19
118	4692	0	19
118	4693	0	19
118	4694	0	19
118	4695	0	19
118	4696	0	19
119	3977	0	13
119	3978	0	13
119	3979	0	13
119	3980	0	13
119	3981	0	13
119	3982	0	13
119	3983	0	13
119	3984	0	13
119	3985	0	13
119	3986	0	13
119	3987	0	13
119	3988	0	13
119	3989	0	13
119	3990	0	13
119	3991	0	13
119	3992	0	13
119	3993	0	13
119	3994	0	13
119	3995	0	13
119	3996	0	13
119	3997	0	13
119	3998	0	13
119	3999	0	13
119	4000	0	13
119	4001	0	13
119	4002	0	13
119	4003	0	13
119	4004	0	13
119	4005	0	13
119	4006	0	13
119	4007	0	13
119	4008	0	13
119	4009	0	13
119	4010	0	13
119	4011	0	13
119	4012	0	13
119	4013	0	13
119	4014	0	13
119	4015	0	13
119	4016	0	13
119	4017	0	13
119	4018	0	13
119	4019	0	13
119	4020	0	13
119	4021	0	13
119	4022	0	13
119	4023	0	13
119	4024	0	13
119	4025	0	13
119	4026	0	13
119	4027	0	13
119	4028	0	13
119	4029	0	13
119	4030	0	13
119	4031	0	13
119	4032	0	13
119	4033	0	13
119	4034	0	13
119	4035	0	13
119	4036	0	13
119	4037	0	13
119	4038	0	13
119	4039	0	13
119	4040	0	13
119	4041	0	13
119	4042	0	13
119	4043	0	13
119	4044	0	13
119	4045	0	13
119	4046	0	13
119	4047	0	13
119	4048	0	13
119	4049	0	13
119	4050	0	13
119	4051	0	13
119	4052	0	13
119	4053	0	13
119	4054	0	13
119	4055	0	13
119	4056	0	13
119	4057	0	13
119	4058	0	13
119	4059	0	13
119	4060	0	13
119	4061	0	13
119	4062	0	13
119	4063	0	13
119	4064	0	13
119	4065	0	13
119	4066	0	13
119	4067	0	13
119	4068	0	13
119	4069	0	13
119	4070	0	13
119	4071	0	13
119	4072	0	13
119	4073	0	13
119	4074	0	13
119	4075	0	13
119	4076	0	13
119	4077	0	13
119	4078	0	13
119	4079	0	13
119	4080	0	13
119	4081	0	13
119	4082	0	13
119	4083	0	13
119	4084	0	13
119	4085	0	13
119	4086	0	13
119	4093	0	13
119	4094	0	13
119	4095	0	13
119	4096	0	13
119	4097	0	13
119	4098	0	13
119	4099	0	13
119	4100	0	13
119	4101	0	13
119	4102	0	13
119	4103	0	13
119	4104	0	13
119	4105	0	13
119	4106	0	13
119	4107	0	13
119	4108	0	13
119	4109	0	13
119	4110	0	13
119	4111	0	13
119	4112	0	13
119	4113	0	13
119	4114	0	13
119	4115	0	13
119	4116	0	13
119	4117	0	13
119	4118	0	13
119	4119	0	13
119	4120	0	13
119	4121	0	13
119	4122	0	13
119	4123	0	13
119	4124	0	13
119	4131	0	13
119	4087	1	13
119	4088	1	13
119	4089	1	13
119	4090	1	13
119	4091	1	13
119	4092	1	13
119	4132	0	13
119	4133	0	13
119	4134	0	13
119	4135	0	13
119	4136	0	13
119	4137	0	13
119	4138	0	13
119	4139	0	13
119	4140	0	13
119	4141	0	13
119	4142	0	13
119	4143	0	13
119	4144	0	13
119	4145	0	13
119	4146	0	13
119	4147	0	13
119	4148	0	13
119	4149	0	13
119	4150	0	13
119	4151	0	13
119	4152	0	13
119	4153	0	13
119	4154	0	13
119	4155	0	13
119	4156	0	13
119	4157	0	13
119	4158	0	13
119	4159	0	13
119	4160	0	13
119	4161	0	13
119	4162	0	13
119	4163	0	13
119	4164	0	13
119	4165	0	13
119	4166	0	13
119	4167	0	13
119	4168	0	13
119	4169	0	13
119	4170	0	13
119	4171	0	13
119	4172	0	13
119	4173	0	13
119	4174	0	13
119	4175	0	13
119	4176	0	13
119	4177	0	13
119	4178	0	13
119	4179	0	13
119	4180	0	13
119	4181	0	13
119	4182	0	13
119	4183	0	13
119	4184	0	13
119	4185	0	13
119	4186	0	13
119	4187	0	13
119	4188	0	13
119	4189	0	13
119	4190	0	13
119	4191	0	13
119	4192	0	13
119	4193	0	13
119	4194	0	13
119	4195	0	13
119	4196	0	13
119	4197	0	13
119	4198	0	13
119	4199	0	13
119	4200	0	13
119	4201	0	13
119	4202	0	13
119	4203	0	13
119	4204	0	13
119	4205	0	13
119	4206	0	13
119	4207	0	13
119	4208	0	13
119	4209	0	13
119	4210	0	13
119	4211	0	13
119	4212	0	13
119	4213	0	13
119	4214	0	13
119	4215	0	13
119	4216	0	13
119	4217	0	13
119	4218	0	13
119	4219	0	13
119	4220	0	13
119	4221	0	13
119	4222	0	13
119	4223	0	13
119	4224	0	13
119	4225	0	13
119	4226	0	13
119	4227	0	13
119	4228	0	13
119	4229	0	13
119	4230	0	13
119	4231	0	13
119	4232	0	13
119	4233	0	13
119	4234	0	13
119	4235	0	13
119	4236	0	13
119	4237	0	13
119	4238	0	13
119	4239	0	13
119	4240	0	13
119	4241	0	13
119	4242	0	13
119	4243	0	13
119	4244	0	13
119	4245	0	13
119	4246	0	13
119	4247	0	13
119	4248	0	13
119	4249	0	13
119	4250	0	13
119	4251	0	13
119	4252	0	13
119	4253	0	13
119	4254	0	13
119	4255	0	13
119	4256	0	13
119	4257	0	13
119	4258	0	13
119	4259	0	13
119	4260	0	13
119	4261	0	13
119	4262	0	13
119	4263	0	13
119	4264	0	13
119	4265	0	13
119	4266	0	13
119	4267	0	13
119	4268	0	13
119	4269	0	13
119	4270	0	13
119	4271	0	13
119	4272	0	13
119	4273	0	13
119	4274	0	13
119	4275	0	13
119	4276	0	13
119	4277	0	13
119	4278	0	13
119	4279	0	13
119	4280	0	13
119	4281	0	13
119	4282	0	13
119	4283	0	13
119	4284	0	13
119	4285	0	13
119	4286	0	13
119	4287	0	13
119	4288	0	13
119	4289	0	13
119	4290	0	13
119	4291	0	13
119	4292	0	13
119	4293	0	13
119	4294	0	13
119	4295	0	13
119	4296	0	13
119	4297	0	13
119	4298	0	13
119	4299	0	13
119	4300	0	13
119	4301	0	13
119	4302	0	13
119	4303	0	13
119	4304	0	13
119	4305	0	13
119	4306	0	13
119	4307	0	13
119	4308	0	13
119	4309	0	13
119	4310	0	13
119	4311	0	13
119	4312	0	13
119	4313	0	13
119	4314	0	13
119	4315	0	13
119	4316	0	13
119	4317	0	13
119	4318	0	13
119	4319	0	13
119	4320	0	13
119	4321	0	13
119	4322	0	13
119	4323	0	13
119	4324	0	13
119	4325	0	13
119	4326	0	13
119	4327	0	13
119	4328	0	13
119	4329	0	13
119	4330	0	13
119	4331	0	13
119	4332	0	13
119	4333	0	13
119	4334	0	13
119	4335	0	13
119	4336	0	13
119	4337	0	13
119	4338	0	13
119	4339	0	13
119	4340	0	13
119	4341	0	13
119	4342	0	13
119	4343	0	13
119	4344	0	13
119	4345	0	13
119	4346	0	13
119	4347	0	13
119	4348	0	13
119	4349	0	13
119	4350	0	13
119	4351	0	13
119	4352	0	13
119	4353	0	13
119	4354	0	13
119	4355	0	13
119	4356	0	13
119	4357	0	13
119	4358	0	13
119	4359	0	13
119	4360	0	13
119	4361	0	13
119	4362	0	13
119	4363	0	13
119	4364	0	13
119	4365	0	13
119	4366	0	13
119	4367	0	13
119	4368	0	13
119	4369	0	13
119	4370	0	13
119	4371	0	13
119	4372	0	13
119	4373	0	13
119	4374	0	13
119	4375	0	13
119	4376	0	13
119	4377	0	13
119	4378	0	13
119	4379	0	13
119	4380	0	13
119	4381	0	13
119	4382	0	13
119	4383	0	13
119	4384	0	13
119	4385	0	13
119	4386	0	13
119	4387	0	13
119	4388	0	13
119	4389	0	13
119	4390	0	13
119	4391	0	13
119	4392	0	13
119	4393	0	13
119	4394	0	13
119	4395	0	13
119	4396	0	13
119	4397	0	13
119	4398	0	13
119	4399	0	13
119	4400	0	13
119	4401	0	13
119	4402	0	13
119	4403	0	13
119	4404	0	13
119	4405	0	13
119	4406	0	13
119	4407	0	13
119	4408	0	13
119	4409	0	13
119	4410	0	13
119	4411	0	13
119	4412	0	13
119	4413	0	13
119	4414	0	13
119	4415	0	13
119	4416	0	13
119	4417	0	13
119	4418	0	13
119	4419	0	13
119	4420	0	13
119	4421	0	13
119	4422	0	13
119	4423	0	13
119	4424	0	13
119	4425	0	13
119	4426	0	13
119	4427	0	13
119	4428	0	13
119	4429	0	13
119	4430	0	13
119	4431	0	13
119	4432	0	13
119	4436	0	13
119	4437	0	13
119	4438	0	13
119	4439	0	13
119	4440	0	13
119	4441	0	13
119	4442	0	13
119	4443	0	13
119	4444	0	13
119	4445	0	13
119	4446	0	13
119	4447	0	13
119	4448	0	13
119	4449	0	13
119	4450	0	13
119	4451	0	13
119	4452	0	13
119	4453	0	13
119	4454	0	13
119	4455	0	13
119	4456	0	13
119	4457	0	13
119	4458	0	13
119	4459	0	13
119	4460	0	13
119	4461	0	13
119	4462	0	13
119	4463	0	13
119	4464	0	13
119	4465	0	13
119	4466	0	13
119	4467	0	13
119	4468	0	13
119	4469	0	13
119	4470	0	13
119	4471	0	13
119	4472	0	13
119	4473	0	13
119	4474	0	13
119	4475	0	13
119	4476	0	13
119	4477	0	13
119	4478	0	13
119	4479	0	13
119	4480	0	13
119	4481	0	13
119	4484	0	13
119	4485	0	13
119	4486	0	13
119	4487	0	13
119	4488	0	13
119	4489	0	13
119	4490	0	13
119	4491	0	13
119	4492	0	13
119	4493	0	13
119	4494	0	13
119	4495	0	13
119	4496	0	13
119	4497	0	13
119	4498	0	13
119	4499	0	13
119	4500	0	13
119	4501	0	13
119	4482	1	13
119	4483	1	13
119	4502	0	13
119	4503	0	13
119	4504	0	13
119	4505	0	13
119	4506	0	13
119	4507	0	13
119	4508	0	13
119	4509	0	13
119	4510	0	13
119	4511	0	13
119	4512	0	13
119	4513	0	13
119	4514	0	13
119	4515	0	13
119	4516	0	13
119	4517	0	13
119	4518	0	13
119	4519	0	13
119	4520	0	13
119	4521	0	13
119	4522	0	13
119	4523	0	13
119	4524	0	13
119	4525	0	13
119	4526	0	13
119	4527	0	13
119	4528	0	13
119	4529	0	13
119	4530	0	13
119	4531	0	13
119	4532	0	13
119	4533	0	13
119	4534	0	13
119	4535	0	13
119	4536	0	13
119	4537	0	13
119	4538	0	13
119	4539	0	13
119	4540	0	13
119	4541	0	13
119	4542	0	13
119	4543	0	13
119	4544	0	13
119	4545	0	13
119	4546	0	13
119	4547	0	13
119	4548	0	13
119	4549	0	13
119	4550	0	13
119	4551	0	13
119	4552	0	13
119	4553	0	13
119	4554	0	13
119	4555	0	13
119	4556	0	13
119	4557	0	13
119	4558	0	13
119	4559	0	13
119	4560	0	13
119	4561	0	13
119	4562	0	13
119	4563	0	13
119	4564	0	13
119	4565	0	13
119	4566	0	13
119	4567	0	13
119	4568	0	13
119	4569	0	13
119	4570	0	13
119	4571	0	13
119	4572	0	13
119	4573	0	13
119	4574	0	13
119	4575	0	13
119	4576	0	13
119	4577	0	13
119	4578	0	13
119	4579	0	13
119	4580	0	13
119	4581	0	13
119	4582	0	13
119	4583	0	13
119	4584	0	13
119	4585	0	13
119	4586	0	13
119	4587	0	13
119	4588	0	13
119	4589	0	13
119	4590	0	13
119	4591	0	13
119	4592	0	13
119	4593	0	13
119	4594	0	13
119	4595	0	13
119	4596	0	13
119	4597	0	13
119	4598	0	13
119	4599	0	13
119	4600	0	13
119	4601	0	13
119	4602	0	13
119	4603	0	13
119	4604	0	13
119	4605	0	13
119	4606	0	13
119	4607	0	13
119	4608	0	13
119	4609	0	13
119	4610	0	13
119	4611	0	13
119	4612	0	13
119	4613	0	13
119	4614	0	13
119	4615	0	13
119	4616	0	13
119	4617	0	13
119	4618	0	13
119	4619	0	13
119	4620	0	13
119	4621	0	13
119	4622	0	13
119	4623	0	13
119	4624	0	13
119	4625	0	13
119	4626	0	13
119	4627	0	13
119	4628	0	13
119	4629	0	13
119	4630	0	13
119	4631	0	13
119	4632	0	13
119	4633	0	13
119	4634	0	13
119	4635	0	13
119	4636	0	13
119	4637	0	13
119	4638	0	13
119	4639	0	13
119	4640	0	13
119	4641	0	13
119	4642	0	13
119	4643	0	13
119	4644	0	13
119	4645	0	13
119	4646	0	13
119	4647	0	13
119	4648	0	13
119	4649	0	13
119	4650	0	13
119	4651	0	13
119	4652	0	13
119	4653	0	13
119	4654	0	13
119	4655	0	13
119	4656	0	13
119	4657	0	13
119	4658	0	13
119	4659	0	13
119	4660	0	13
119	4661	0	13
119	4662	0	13
119	4663	0	13
119	4664	0	13
119	4665	0	13
119	4666	0	13
119	4667	0	13
119	4668	0	13
119	4669	0	13
119	4670	0	13
119	4671	0	13
119	4672	0	13
119	4673	0	13
119	4674	0	13
119	4675	0	13
119	4676	0	13
119	4677	0	13
119	4678	0	13
119	4679	0	13
119	4680	0	13
119	4681	0	13
119	4682	0	13
119	4683	0	13
119	4684	0	13
119	4685	0	13
119	4686	0	13
119	4687	0	13
119	4688	0	13
119	4689	0	13
119	4690	0	13
119	4691	0	13
119	4692	0	13
119	4693	0	13
119	4694	0	13
119	4695	0	13
119	4696	0	13
120	3977	0	19
120	3978	0	19
120	3979	0	19
120	3980	0	19
120	3981	0	19
120	3982	0	19
120	3983	0	19
120	3984	0	19
120	3985	0	19
120	3986	0	19
120	3987	0	19
120	3988	0	19
120	3989	0	19
120	3990	0	19
120	3991	0	19
120	3992	0	19
120	3993	0	19
120	3994	0	19
120	3995	0	19
120	3996	0	19
120	3997	0	19
120	3998	0	19
120	3999	0	19
120	4000	0	19
120	4001	0	19
120	4002	0	19
120	4003	0	19
120	4004	0	19
120	4005	0	19
120	4006	0	19
120	4007	0	19
120	4008	0	19
120	4009	0	19
120	4010	0	19
120	4011	0	19
120	4012	0	19
120	4013	0	19
120	4014	0	19
120	4015	0	19
120	4016	0	19
120	4017	0	19
120	4018	0	19
120	4019	0	19
120	4020	0	19
120	4021	0	19
120	4022	0	19
120	4023	0	19
120	4024	0	19
120	4025	0	19
120	4026	0	19
120	4027	0	19
120	4028	0	19
120	4029	0	19
120	4030	0	19
120	4031	0	19
120	4032	0	19
120	4033	0	19
120	4034	0	19
120	4035	0	19
120	4036	0	19
120	4037	0	19
120	4038	0	19
120	4039	0	19
120	4040	0	19
120	4041	0	19
120	4042	0	19
120	4043	0	19
120	4044	0	19
120	4045	0	19
120	4046	0	19
120	4047	0	19
120	4048	0	19
120	4049	0	19
120	4050	0	19
120	4051	0	19
120	4052	0	19
120	4053	0	19
120	4054	0	19
120	4055	0	19
120	4056	0	19
120	4057	0	19
120	4058	0	19
120	4059	0	19
120	4060	0	19
120	4061	0	19
120	4062	0	19
120	4063	0	19
120	4064	0	19
120	4065	0	19
120	4066	0	19
120	4067	0	19
120	4068	0	19
120	4069	0	19
120	4070	0	19
120	4071	0	19
120	4072	0	19
120	4073	0	19
120	4074	0	19
120	4075	0	19
120	4076	0	19
120	4077	0	19
120	4078	0	19
120	4079	0	19
120	4080	0	19
120	4081	0	19
120	4082	0	19
120	4083	0	19
120	4084	0	19
120	4085	0	19
120	4086	0	19
120	4087	0	19
120	4088	0	19
120	4089	0	19
120	4090	0	19
120	4091	0	19
120	4092	0	19
120	4093	0	19
120	4094	0	19
120	4095	0	19
120	4096	0	19
120	4097	0	19
120	4098	0	19
120	4099	0	19
120	4100	0	19
120	4101	0	19
120	4102	0	19
120	4103	0	19
120	4104	0	19
120	4105	0	19
120	4106	0	19
120	4107	0	19
120	4108	0	19
120	4109	0	19
120	4110	0	19
120	4111	0	19
120	4112	0	19
120	4113	0	19
120	4114	0	19
120	4115	0	19
120	4116	0	19
120	4117	0	19
120	4118	0	19
120	4119	0	19
120	4120	0	19
120	4121	0	19
120	4122	0	19
120	4123	0	19
120	4124	0	19
120	4125	0	19
120	4126	0	19
120	4127	0	19
120	4128	0	19
120	4129	0	19
120	4130	0	19
120	4131	0	19
120	4136	0	19
120	4137	0	19
120	4138	0	19
120	4139	0	19
120	4140	0	19
120	4141	0	19
120	4142	0	19
120	4143	0	19
120	4144	0	19
120	4145	0	19
120	4146	0	19
120	4147	0	19
120	4148	0	19
120	4149	0	19
120	4150	0	19
120	4151	0	19
120	4152	0	19
120	4153	0	19
120	4154	0	19
120	4155	0	19
120	4156	0	19
120	4157	0	19
120	4158	0	19
120	4159	0	19
120	4160	0	19
120	4161	0	19
120	4162	0	19
120	4163	0	19
120	4164	0	19
120	4165	0	19
120	4166	0	19
120	4167	0	19
120	4168	0	19
120	4169	0	19
120	4170	0	19
120	4171	0	19
120	4172	0	19
120	4173	0	19
120	4174	0	19
120	4175	0	19
120	4176	0	19
120	4177	0	19
120	4178	0	19
120	4179	0	19
120	4180	0	19
120	4181	0	19
120	4182	0	19
120	4183	0	19
120	4186	0	19
120	4187	0	19
120	4188	0	19
120	4189	0	19
120	4190	0	19
120	4191	0	19
120	4192	0	19
120	4193	0	19
120	4194	0	19
120	4195	0	19
120	4196	0	19
120	4197	0	19
120	4198	0	19
120	4199	0	19
120	4200	0	19
120	4201	0	19
120	4202	0	19
120	4203	0	19
120	4204	0	19
120	4205	0	19
120	4206	0	19
120	4207	0	19
120	4208	0	19
120	4209	0	19
120	4210	0	19
120	4211	0	19
120	4212	0	19
120	4213	0	19
120	4214	0	19
120	4215	0	19
120	4216	0	19
120	4217	0	19
120	4218	0	19
120	4219	0	19
120	4220	0	19
120	4221	0	19
120	4222	0	19
120	4223	0	19
120	4224	0	19
120	4225	0	19
120	4226	0	19
120	4227	0	19
120	4230	0	19
120	4231	0	19
120	4232	0	19
120	4233	0	19
120	4234	0	19
120	4235	0	19
120	4236	0	19
120	4237	0	19
120	4238	0	19
120	4239	0	19
120	4240	0	19
120	4241	0	19
120	4242	0	19
120	4243	0	19
120	4244	0	19
120	4245	0	19
120	4249	0	19
120	4250	0	19
120	4251	0	19
120	4252	0	19
120	4253	0	19
120	4254	0	19
120	4255	0	19
120	4256	0	19
120	4257	0	19
120	4258	0	19
120	4259	0	19
120	4260	0	19
120	4261	0	19
120	4262	0	19
120	4263	0	19
120	4264	0	19
120	4265	0	19
120	4266	0	19
120	4267	0	19
120	4268	0	19
120	4269	0	19
120	4276	0	19
120	4277	0	19
120	4278	0	19
120	4279	0	19
120	4280	0	19
120	4281	0	19
120	4282	0	19
120	4283	0	19
120	4284	0	19
120	4285	0	19
120	4286	0	19
120	4287	0	19
120	4288	0	19
120	4289	0	19
120	4290	0	19
120	4291	0	19
120	4292	0	19
120	4293	0	19
120	4294	0	19
120	4295	0	19
120	4296	0	19
120	4297	0	19
120	4298	0	19
120	4299	0	19
120	4300	0	19
120	4301	0	19
120	4302	0	19
120	4303	0	19
120	4304	0	19
120	4305	0	19
120	4306	0	19
120	4307	0	19
120	4308	0	19
120	4309	0	19
120	4310	0	19
120	4311	0	19
120	4312	0	19
120	4313	0	19
120	4314	0	19
120	4315	0	19
120	4316	0	19
120	4317	0	19
120	4318	0	19
120	4319	0	19
120	4320	0	19
120	4321	0	19
120	4322	0	19
120	4323	0	19
120	4324	0	19
120	4325	0	19
120	4326	0	19
120	4327	0	19
120	4328	0	19
120	4329	0	19
120	4330	0	19
120	4331	0	19
120	4332	0	19
120	4333	0	19
120	4334	0	19
120	4335	0	19
120	4336	0	19
120	4184	19	19
120	4185	19	19
120	4228	1	19
120	4229	1	19
120	4270	19	19
120	4271	19	19
120	4272	19	19
120	4337	0	19
120	4338	0	19
120	4339	0	19
120	4340	0	19
120	4341	0	19
120	4342	0	19
120	4343	0	19
120	4344	0	19
120	4345	0	19
120	4346	0	19
120	4347	0	19
120	4348	0	19
120	4349	0	19
120	4350	0	19
120	4351	0	19
120	4352	0	19
120	4353	0	19
120	4354	0	19
120	4355	0	19
120	4356	0	19
120	4357	0	19
120	4358	0	19
120	4359	0	19
120	4360	0	19
120	4361	0	19
120	4362	0	19
120	4363	0	19
120	4364	0	19
120	4365	0	19
120	4366	0	19
120	4367	0	19
120	4368	0	19
120	4369	0	19
120	4370	0	19
120	4371	0	19
120	4372	0	19
120	4373	0	19
120	4374	0	19
120	4375	0	19
120	4376	0	19
120	4377	0	19
120	4378	0	19
120	4379	0	19
120	4380	0	19
120	4381	0	19
120	4382	0	19
120	4383	0	19
120	4384	0	19
120	4385	0	19
120	4386	0	19
120	4387	0	19
120	4388	0	19
120	4389	0	19
120	4390	0	19
120	4391	0	19
120	4392	0	19
120	4393	0	19
120	4394	0	19
120	4395	0	19
120	4396	0	19
120	4397	0	19
120	4398	0	19
120	4399	0	19
120	4400	0	19
120	4401	0	19
120	4402	0	19
120	4403	0	19
120	4404	0	19
120	4405	0	19
120	4406	0	19
120	4407	0	19
120	4408	0	19
120	4409	0	19
120	4410	0	19
120	4411	0	19
120	4412	0	19
120	4413	0	19
120	4414	0	19
120	4415	0	19
120	4416	0	19
120	4417	0	19
120	4418	0	19
120	4419	0	19
120	4420	0	19
120	4421	0	19
120	4422	0	19
120	4423	0	19
120	4429	0	19
120	4430	0	19
120	4431	0	19
120	4432	0	19
120	4433	0	19
120	4434	0	19
120	4435	0	19
120	4436	0	19
120	4437	0	19
120	4438	0	19
120	4439	0	19
120	4440	0	19
120	4441	0	19
120	4442	0	19
120	4443	0	19
120	4444	0	19
120	4445	0	19
120	4446	0	19
120	4447	0	19
120	4448	0	19
120	4449	0	19
120	4450	0	19
120	4451	0	19
120	4452	0	19
120	4453	0	19
120	4454	0	19
120	4455	0	19
120	4456	0	19
120	4457	0	19
120	4458	0	19
120	4459	0	19
120	4460	0	19
120	4461	0	19
120	4462	0	19
120	4463	0	19
120	4464	0	19
120	4465	0	19
120	4466	0	19
120	4467	0	19
120	4468	0	19
120	4469	0	19
120	4470	0	19
120	4471	0	19
120	4472	0	19
120	4473	0	19
120	4474	0	19
120	4475	0	19
120	4476	0	19
120	4477	0	19
120	4478	0	19
120	4479	0	19
120	4480	0	19
120	4481	0	19
120	4482	0	19
120	4483	0	19
120	4484	0	19
120	4485	0	19
120	4486	0	19
120	4487	0	19
120	4488	0	19
120	4489	0	19
120	4490	0	19
120	4491	0	19
120	4492	0	19
120	4493	0	19
120	4494	0	19
120	4495	0	19
120	4496	0	19
120	4497	0	19
120	4498	0	19
120	4499	0	19
120	4500	0	19
120	4501	0	19
120	4502	0	19
120	4503	0	19
120	4504	0	19
120	4505	0	19
120	4506	0	19
120	4507	0	19
120	4508	0	19
120	4509	0	19
120	4510	0	19
120	4511	0	19
120	4512	0	19
120	4513	0	19
120	4514	0	19
120	4515	0	19
120	4516	0	19
120	4517	0	19
120	4518	0	19
120	4519	0	19
120	4520	0	19
120	4521	0	19
120	4522	0	19
120	4523	0	19
120	4524	0	19
120	4525	0	19
120	4526	0	19
120	4527	0	19
120	4528	0	19
120	4529	0	19
120	4530	0	19
120	4531	0	19
120	4532	0	19
120	4533	0	19
120	4534	0	19
120	4535	0	19
120	4536	0	19
120	4537	0	19
120	4538	0	19
120	4539	0	19
120	4540	0	19
120	4541	0	19
120	4542	0	19
120	4543	0	19
120	4544	0	19
120	4545	0	19
120	4546	0	19
120	4547	0	19
120	4548	0	19
120	4549	0	19
120	4550	0	19
120	4551	0	19
120	4552	0	19
120	4553	0	19
120	4554	0	19
120	4555	0	19
120	4556	0	19
120	4557	0	19
120	4558	0	19
120	4559	0	19
120	4560	0	19
120	4561	0	19
120	4562	0	19
120	4563	0	19
120	4564	0	19
120	4565	0	19
120	4566	0	19
120	4567	0	19
120	4568	0	19
120	4569	0	19
120	4570	0	19
120	4571	0	19
120	4572	0	19
120	4573	0	19
120	4574	0	19
120	4575	0	19
120	4576	0	19
120	4577	0	19
120	4578	0	19
120	4579	0	19
120	4580	0	19
120	4581	0	19
120	4582	0	19
120	4583	0	19
120	4584	0	19
120	4585	0	19
120	4586	0	19
120	4587	0	19
120	4588	0	19
120	4589	0	19
120	4590	0	19
120	4591	0	19
120	4592	0	19
120	4593	0	19
120	4594	0	19
120	4595	0	19
120	4596	0	19
120	4597	0	19
120	4598	0	19
120	4599	0	19
120	4600	0	19
120	4601	0	19
120	4602	0	19
120	4603	0	19
120	4604	0	19
120	4605	0	19
120	4606	0	19
120	4607	0	19
120	4608	0	19
120	4609	0	19
120	4610	0	19
120	4611	0	19
120	4612	0	19
120	4613	0	19
120	4614	0	19
120	4615	0	19
120	4616	0	19
120	4617	0	19
120	4618	0	19
120	4619	0	19
120	4620	0	19
120	4621	0	19
120	4622	0	19
120	4623	0	19
120	4624	0	19
120	4625	0	19
120	4626	0	19
120	4627	0	19
120	4628	0	19
120	4629	0	19
120	4630	0	19
120	4631	0	19
120	4632	0	19
120	4633	0	19
120	4634	0	19
120	4635	0	19
120	4636	0	19
120	4637	0	19
120	4638	0	19
120	4639	0	19
120	4640	0	19
120	4641	0	19
120	4642	0	19
120	4643	0	19
120	4644	0	19
120	4645	0	19
120	4646	0	19
120	4647	0	19
120	4648	0	19
120	4649	0	19
120	4650	0	19
120	4651	0	19
120	4652	0	19
120	4653	0	19
120	4654	0	19
120	4655	0	19
120	4656	0	19
120	4657	0	19
120	4658	0	19
120	4659	0	19
120	4660	0	19
120	4661	0	19
120	4662	0	19
120	4663	0	19
120	4664	0	19
120	4665	0	19
120	4666	0	19
120	4667	0	19
120	4668	0	19
120	4669	0	19
120	4670	0	19
120	4671	0	19
120	4672	0	19
120	4673	0	19
120	4674	0	19
120	4675	0	19
120	4676	0	19
120	4677	0	19
120	4678	0	19
120	4679	0	19
120	4680	0	19
120	4681	0	19
120	4682	0	19
120	4683	0	19
120	4684	0	19
120	4685	0	19
120	4686	0	19
120	4687	0	19
120	4688	0	19
120	4689	0	19
120	4690	0	19
120	4691	0	19
120	4692	0	19
120	4693	0	19
120	4694	0	19
120	4695	0	19
120	4696	0	19
121	3977	0	16
121	3978	0	16
121	3979	0	16
121	3980	0	16
121	3981	0	16
121	3982	0	16
121	3983	0	16
121	3984	0	16
121	3985	0	16
121	3986	0	16
121	3987	0	16
121	3988	0	16
121	3989	0	16
121	3990	0	16
121	3991	0	16
121	3992	0	16
121	3993	0	16
121	3994	0	16
121	3995	0	16
121	3996	0	16
121	3997	0	16
121	3998	0	16
121	3999	0	16
121	4000	0	16
121	4001	0	16
121	4002	0	16
121	4003	0	16
121	4004	0	16
121	4005	0	16
121	4011	0	16
121	4012	0	16
121	4013	0	16
121	4014	0	16
121	4015	0	16
121	4016	0	16
121	4017	0	16
121	4018	0	16
121	4019	0	16
121	4020	0	16
121	4021	0	16
121	4022	0	16
121	4023	0	16
121	4024	0	16
121	4025	0	16
121	4026	0	16
121	4027	0	16
121	4028	0	16
121	4029	0	16
121	4030	0	16
121	4031	0	16
121	4032	0	16
121	4033	0	16
121	4034	0	16
121	4035	0	16
121	4036	0	16
121	4037	0	16
121	4038	0	16
121	4039	0	16
121	4040	0	16
121	4041	0	16
121	4042	0	16
121	4043	0	16
121	4044	0	16
121	4045	0	16
121	4046	0	16
121	4047	0	16
121	4048	0	16
121	4049	0	16
121	4050	0	16
121	4051	0	16
121	4052	0	16
121	4053	0	16
121	4054	0	16
121	4055	0	16
121	4056	0	16
121	4057	0	16
121	4058	0	16
121	4059	0	16
121	4060	0	16
121	4061	0	16
121	4062	0	16
121	4063	0	16
121	4064	0	16
121	4065	0	16
121	4066	0	16
121	4067	0	16
121	4068	0	16
121	4069	0	16
121	4070	0	16
121	4071	0	16
121	4072	0	16
121	4073	0	16
121	4074	0	16
121	4075	0	16
121	4076	0	16
121	4077	0	16
121	4078	0	16
121	4079	0	16
121	4080	0	16
121	4081	0	16
121	4082	0	16
121	4083	0	16
121	4084	0	16
121	4085	0	16
121	4086	0	16
121	4087	0	16
121	4088	0	16
121	4089	0	16
121	4090	0	16
121	4091	0	16
121	4092	0	16
121	4093	0	16
121	4094	0	16
121	4095	0	16
121	4096	0	16
121	4097	0	16
121	4098	0	16
121	4099	0	16
121	4100	0	16
121	4101	0	16
121	4102	0	16
121	4103	0	16
121	4104	0	16
121	4105	0	16
121	4106	0	16
121	4107	0	16
121	4108	0	16
121	4109	0	16
121	4110	0	16
121	4111	0	16
121	4112	0	16
121	4113	0	16
121	4114	0	16
121	4115	0	16
121	4116	0	16
121	4117	0	16
121	4118	0	16
121	4119	0	16
121	4120	0	16
121	4121	0	16
121	4122	0	16
121	4123	0	16
121	4124	0	16
121	4125	0	16
121	4126	0	16
121	4127	0	16
121	4128	0	16
121	4129	0	16
121	4130	0	16
121	4131	0	16
121	4132	0	16
121	4133	0	16
121	4134	0	16
121	4135	0	16
121	4136	0	16
121	4137	0	16
121	4138	0	16
121	4139	0	16
121	4140	0	16
121	4141	0	16
121	4142	0	16
121	4143	0	16
121	4144	0	16
121	4145	0	16
121	4146	0	16
121	4147	0	16
121	4148	0	16
121	4149	0	16
121	4150	0	16
121	4151	0	16
121	4152	0	16
121	4153	0	16
121	4154	0	16
121	4155	0	16
121	4156	0	16
121	4157	0	16
121	4158	0	16
121	4159	0	16
121	4160	0	16
121	4161	0	16
121	4162	0	16
121	4163	0	16
121	4164	0	16
121	4165	0	16
121	4166	0	16
121	4167	0	16
121	4168	0	16
121	4169	0	16
121	4170	0	16
121	4171	0	16
121	4172	0	16
121	4173	0	16
121	4174	0	16
121	4175	0	16
121	4176	0	16
121	4177	0	16
121	4178	0	16
121	4179	0	16
121	4180	0	16
121	4181	0	16
121	4182	0	16
121	4183	0	16
121	4184	0	16
121	4185	0	16
121	4186	0	16
121	4187	0	16
121	4188	0	16
121	4189	0	16
121	4190	0	16
121	4191	0	16
121	4192	0	16
121	4193	0	16
121	4194	0	16
121	4195	0	16
121	4196	0	16
121	4197	0	16
121	4198	0	16
121	4199	0	16
121	4200	0	16
121	4201	0	16
121	4202	0	16
121	4203	0	16
121	4204	0	16
121	4205	0	16
121	4206	0	16
121	4207	0	16
121	4208	0	16
121	4209	0	16
121	4210	0	16
121	4211	0	16
121	4213	0	16
121	4214	0	16
121	4215	0	16
121	4216	0	16
121	4217	0	16
121	4218	0	16
121	4219	0	16
121	4220	0	16
121	4221	0	16
121	4222	0	16
121	4223	0	16
121	4224	0	16
121	4225	0	16
121	4226	0	16
121	4227	0	16
121	4228	0	16
121	4229	0	16
121	4230	0	16
121	4231	0	16
121	4232	0	16
121	4233	0	16
121	4234	0	16
121	4235	0	16
121	4236	0	16
121	4237	0	16
121	4238	0	16
121	4239	0	16
121	4240	0	16
121	4241	0	16
121	4242	0	16
121	4243	0	16
121	4244	0	16
121	4245	0	16
121	4252	0	16
121	4253	0	16
121	4254	0	16
121	4255	0	16
121	4256	0	16
121	4257	0	16
121	4258	0	16
121	4259	0	16
121	4260	0	16
121	4261	0	16
121	4262	0	16
121	4263	0	16
121	4264	0	16
121	4265	0	16
121	4266	0	16
121	4267	0	16
121	4268	0	16
121	4269	0	16
121	4270	0	16
121	4271	0	16
121	4272	0	16
121	4273	0	16
121	4274	0	16
121	4275	0	16
121	4276	0	16
121	4277	0	16
121	4278	0	16
121	4279	0	16
121	4280	0	16
121	4281	0	16
121	4282	0	16
121	4283	0	16
121	4284	0	16
121	4285	0	16
121	4286	0	16
121	4287	0	16
121	4288	0	16
121	4289	0	16
121	4290	0	16
121	4291	0	16
121	4292	0	16
121	4293	0	16
121	4294	0	16
121	4295	0	16
121	4296	0	16
121	4297	0	16
121	4298	0	16
121	4299	0	16
121	4300	0	16
121	4301	0	16
121	4302	0	16
121	4303	0	16
121	4304	0	16
121	4305	0	16
121	4306	0	16
121	4307	0	16
121	4308	0	16
121	4309	0	16
121	4310	0	16
121	4311	0	16
121	4312	0	16
121	4313	0	16
121	4314	0	16
121	4315	0	16
121	4316	0	16
121	4317	0	16
121	4318	0	16
121	4319	0	16
121	4320	0	16
121	4321	0	16
121	4322	0	16
121	4323	0	16
121	4324	0	16
121	4325	0	16
121	4326	0	16
121	4327	0	16
121	4328	0	16
121	4329	0	16
121	4330	0	16
121	4331	0	16
121	4332	0	16
121	4333	0	16
121	4334	0	16
121	4335	0	16
121	4336	0	16
121	4337	0	16
121	4338	0	16
121	4339	0	16
121	4340	0	16
121	4341	0	16
121	4342	0	16
121	4343	0	16
121	4344	0	16
121	4345	0	16
121	4346	0	16
121	4347	0	16
121	4348	0	16
121	4349	0	16
121	4350	0	16
121	4351	0	16
121	4354	0	16
121	4355	0	16
121	4356	0	16
121	4246	1	16
121	4247	1	16
121	4212	1	16
121	4357	0	16
121	4358	0	16
121	4359	0	16
121	4360	0	16
121	4361	0	16
121	4362	0	16
121	4363	0	16
121	4364	0	16
121	4365	0	16
121	4366	0	16
121	4367	0	16
121	4368	0	16
121	4369	0	16
121	4370	0	16
121	4371	0	16
121	4372	0	16
121	4373	0	16
121	4374	0	16
121	4375	0	16
121	4376	0	16
121	4377	0	16
121	4378	0	16
121	4379	0	16
121	4380	0	16
121	4381	0	16
121	4382	0	16
121	4383	0	16
121	4384	0	16
121	4385	0	16
121	4386	0	16
121	4387	0	16
121	4388	0	16
121	4389	0	16
121	4390	0	16
121	4391	0	16
121	4392	0	16
121	4393	0	16
121	4394	0	16
121	4395	0	16
121	4396	0	16
121	4397	0	16
121	4398	0	16
121	4399	0	16
121	4400	0	16
121	4401	0	16
121	4402	0	16
121	4403	0	16
121	4404	0	16
121	4405	0	16
121	4406	0	16
121	4407	0	16
121	4408	0	16
121	4409	0	16
121	4410	0	16
121	4411	0	16
121	4412	0	16
121	4413	0	16
121	4414	0	16
121	4415	0	16
121	4416	0	16
121	4417	0	16
121	4418	0	16
121	4419	0	16
121	4420	0	16
121	4421	0	16
121	4422	0	16
121	4423	0	16
121	4424	0	16
121	4425	0	16
121	4426	0	16
121	4427	0	16
121	4432	0	16
121	4433	0	16
121	4434	0	16
121	4435	0	16
121	4436	0	16
121	4437	0	16
121	4438	0	16
121	4439	0	16
121	4440	0	16
121	4441	0	16
121	4442	0	16
121	4443	0	16
121	4444	0	16
121	4445	0	16
121	4446	0	16
121	4447	0	16
121	4448	0	16
121	4449	0	16
121	4450	0	16
121	4451	0	16
121	4452	0	16
121	4453	0	16
121	4454	0	16
121	4455	0	16
121	4456	0	16
121	4457	0	16
121	4458	0	16
121	4459	0	16
121	4460	0	16
121	4461	0	16
121	4462	0	16
121	4463	0	16
121	4464	0	16
121	4465	0	16
121	4466	0	16
121	4467	0	16
121	4468	0	16
121	4469	0	16
121	4470	0	16
121	4471	0	16
121	4472	0	16
121	4473	0	16
121	4474	0	16
121	4475	0	16
121	4476	0	16
121	4477	0	16
121	4478	0	16
121	4479	0	16
121	4480	0	16
121	4481	0	16
121	4482	0	16
121	4483	0	16
121	4484	0	16
121	4485	0	16
121	4486	0	16
121	4487	0	16
121	4488	0	16
121	4489	0	16
121	4490	0	16
121	4491	0	16
121	4492	0	16
121	4493	0	16
121	4494	0	16
121	4495	0	16
121	4496	0	16
121	4497	0	16
121	4498	0	16
121	4499	0	16
121	4500	0	16
121	4501	0	16
121	4502	0	16
121	4503	0	16
121	4504	0	16
121	4505	0	16
121	4506	0	16
121	4507	0	16
121	4508	0	16
121	4509	0	16
121	4510	0	16
121	4511	0	16
121	4512	0	16
121	4513	0	16
121	4514	0	16
121	4515	0	16
121	4516	0	16
121	4517	0	16
121	4518	0	16
121	4519	0	16
121	4520	0	16
121	4521	0	16
121	4522	0	16
121	4523	0	16
121	4524	0	16
121	4525	0	16
121	4526	0	16
121	4527	0	16
121	4528	0	16
121	4529	0	16
121	4530	0	16
121	4531	0	16
121	4532	0	16
121	4533	0	16
121	4534	0	16
121	4535	0	16
121	4536	0	16
121	4537	0	16
121	4538	0	16
121	4539	0	16
121	4540	0	16
121	4541	0	16
121	4542	0	16
121	4543	0	16
121	4544	0	16
121	4545	0	16
121	4546	0	16
121	4547	0	16
121	4548	0	16
121	4549	0	16
121	4550	0	16
121	4551	0	16
121	4552	0	16
121	4553	0	16
121	4554	0	16
121	4555	0	16
121	4556	0	16
121	4557	0	16
121	4558	0	16
121	4559	0	16
121	4560	0	16
121	4561	0	16
121	4562	0	16
121	4563	0	16
121	4564	0	16
121	4565	0	16
121	4566	0	16
121	4567	0	16
121	4568	0	16
121	4569	0	16
121	4570	0	16
121	4571	0	16
121	4572	0	16
121	4573	0	16
121	4574	0	16
121	4575	0	16
121	4576	0	16
121	4582	0	16
121	4583	0	16
121	4584	0	16
121	4585	0	16
121	4586	0	16
121	4587	0	16
121	4588	0	16
121	4589	0	16
121	4590	0	16
121	4591	0	16
121	4592	0	16
121	4593	0	16
121	4594	0	16
121	4595	0	16
121	4596	0	16
121	4597	0	16
121	4598	0	16
121	4599	0	16
121	4600	0	16
121	4601	0	16
121	4602	0	16
121	4603	0	16
121	4604	0	16
121	4605	0	16
121	4606	0	16
121	4607	0	16
121	4608	0	16
121	4609	0	16
121	4610	0	16
121	4611	0	16
121	4612	0	16
121	4613	0	16
121	4614	0	16
121	4615	0	16
121	4616	0	16
121	4617	0	16
121	4618	0	16
121	4619	0	16
121	4620	0	16
121	4621	0	16
121	4622	0	16
121	4623	0	16
121	4624	0	16
121	4625	0	16
121	4626	0	16
121	4627	0	16
121	4628	0	16
121	4629	0	16
121	4630	0	16
121	4631	0	16
121	4632	0	16
121	4633	0	16
121	4634	0	16
121	4635	0	16
121	4636	0	16
121	4637	0	16
121	4638	0	16
121	4639	0	16
121	4640	0	16
121	4641	0	16
121	4642	0	16
121	4643	0	16
121	4644	0	16
121	4645	0	16
121	4646	0	16
121	4647	0	16
121	4648	0	16
121	4649	0	16
121	4650	0	16
121	4651	0	16
121	4652	0	16
121	4653	0	16
121	4654	0	16
121	4655	0	16
121	4656	0	16
121	4657	0	16
121	4658	0	16
121	4659	0	16
121	4660	0	16
121	4661	0	16
121	4662	0	16
121	4663	0	16
121	4664	0	16
121	4665	0	16
121	4666	0	16
121	4667	0	16
121	4668	0	16
121	4669	0	16
121	4670	0	16
121	4671	0	16
121	4672	0	16
121	4679	0	16
121	4680	0	16
121	4681	0	16
121	4682	0	16
121	4683	0	16
121	4684	0	16
121	4685	0	16
121	4686	0	16
121	4687	0	16
121	4688	0	16
121	4689	0	16
121	4690	0	16
121	4691	0	16
121	4692	0	16
121	4693	0	16
121	4694	0	16
121	4695	0	16
121	4696	0	16
107	4601	15	15
107	4602	15	15
107	4603	15	15
107	4604	15	15
111	4179	6	6
111	4180	6	6
111	4181	6	6
109	4015	1	11
109	4016	1	11
121	4352	1	16
121	4353	1	16
114	4235	10	10
114	4236	10	10
114	4237	10	10
114	4238	10	10
114	4239	10	10
116	4050	1	5
116	4051	1	5
116	4052	1	5
116	4053	1	5
107	4523	1	15
107	4524	1	15
104	4438	1	5
104	4150	1	5
104	4151	1	5
104	4152	1	5
104	4153	1	5
104	4154	1	5
111	4006	1	6
103	4596	1	8
121	4673	1	16
121	4674	1	16
121	4675	1	16
121	4676	1	16
121	4677	1	16
103	4597	1	8
103	4598	1	8
103	4599	1	8
103	4600	1	8
108	4361	20	20
108	4415	1	20
114	4571	1	10
114	4572	1	10
114	4573	1	10
114	4574	1	10
102	4677	19	19
102	4678	19	19
102	4679	19	19
102	4680	19	19
102	4681	19	19
108	4520	20	20
108	4589	1	20
108	4590	1	20
105	4495	1	20
105	4496	1	20
105	4497	1	20
108	4349	20	20
120	4132	1	19
120	4133	1	19
120	4134	1	19
120	4135	1	19
110	4121	6	6
110	4122	6	6
110	4123	6	6
110	4124	6	6
102	4658	19	19
119	4433	1	13
119	4434	1	13
119	4435	1	13
121	4428	1	16
121	4429	1	16
121	4430	1	16
121	4431	1	16
113	4684	19	19
113	4685	19	19
113	4686	19	19
113	4687	19	19
117	4683	5	5
117	4684	5	5
117	4685	5	5
117	4686	5	5
117	4687	5	5
117	4688	5	5
110	4461	6	6
110	4462	6	6
110	4463	6	6
110	4464	6	6
106	4293	1	13
106	4294	1	13
106	4295	1	13
106	4296	1	13
106	4297	1	13
106	4298	1	13
111	4437	1	6
107	4029	1	15
107	4030	1	15
106	4428	1	13
106	4429	1	13
106	4430	1	13
106	4431	1	13
106	4432	1	13
109	4696	1	11
117	4606	1	5
117	4607	1	5
117	4608	1	5
121	4006	1	16
121	4007	1	16
121	4008	1	16
121	4009	1	16
121	4010	1	16
114	4149	10	10
114	4150	10	10
112	4347	13	13
112	4348	13	13
112	4349	13	13
112	4350	13	13
117	4039	1	5
117	4040	1	5
117	4041	1	5
117	4042	1	5
121	4577	1	16
121	4578	1	16
121	4579	1	16
121	4580	1	16
121	4581	1	16
116	4256	5	5
116	4257	5	5
116	4258	5	5
120	4246	19	19
120	4247	19	19
120	4248	19	19
110	4664	1	6
110	4665	1	6
110	4666	1	6
110	4667	1	6
102	4155	19	19
102	4156	19	19
102	4157	19	19
102	4158	19	19
102	4159	19	19
102	4160	19	19
118	4486	1	19
118	4487	1	19
118	4488	1	19
118	4489	1	19
118	4490	1	19
118	4491	1	19
118	4155	19	19
118	4156	19	19
118	4157	19	19
118	4158	19	19
118	4159	19	19
121	4248	1	16
121	4249	1	16
121	4250	1	16
121	4251	1	16
118	4299	1	19
105	4252	1	20
105	4253	1	20
105	4254	1	20
105	4255	1	20
105	4256	1	20
105	4257	1	20
113	4169	1	19
111	4085	1	6
111	4086	1	6
104	4318	5	5
105	4207	20	20
105	4208	20	20
105	4209	20	20
105	4210	20	20
105	4211	20	20
110	4174	1	6
110	4175	1	6
110	4176	1	6
103	4293	8	8
121	4678	1	16
114	4209	1	10
113	4170	2	19
113	4171	2	19
104	4534	1	5
104	4535	1	5
116	4416	5	5
119	4125	1	13
119	4126	1	13
119	4127	1	13
119	4128	1	13
119	4129	1	13
119	4130	1	13
113	4371	19	19
113	4372	19	19
113	4373	19	19
113	4374	19	19
113	4375	19	19
113	4376	19	19
106	4184	1	13
106	4185	1	13
106	4186	1	13
103	4213	1	8
120	4273	19	19
120	4274	19	19
120	4275	19	19
109	4341	11	11
109	4342	11	11
109	4343	11	11
109	4344	11	11
111	4530	1	6
116	4229	1	5
116	4230	1	5
112	4434	13	13
112	4435	13	13
112	4436	13	13
112	4437	13	13
116	4231	1	5
116	4232	1	5
104	4577	1	5
104	4578	1	5
104	4579	1	5
104	4580	1	5
104	4581	1	5
104	4582	1	5
120	4424	19	19
120	4425	19	19
120	4426	19	19
120	4427	19	19
120	4428	19	19
111	4138	1	6
111	4139	1	6
111	4140	1	6
104	4349	1	5
104	4350	1	5
104	4351	1	5
103	4060	1	8
103	4061	1	8
103	4062	1	8
103	4063	1	8
115	4563	19	19
115	4564	19	19
115	4565	19	19
115	4566	19	19
\.


--
-- Data for Name: TimeSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."TimeSlot" (slot_id, slot_date, start_time, end_time, bookable) FROM stdin;
3977	2026-12-06	08:00:00	08:30:00	t
3978	2026-12-06	08:30:00	09:00:00	t
3979	2026-12-06	09:00:00	09:30:00	t
3980	2026-12-06	09:30:00	10:00:00	t
3981	2026-12-06	10:00:00	10:30:00	t
3982	2026-12-06	10:30:00	11:00:00	t
3983	2026-12-06	11:00:00	11:30:00	t
3984	2026-12-06	11:30:00	12:00:00	t
3985	2026-12-06	12:00:00	12:30:00	t
3986	2026-12-06	12:30:00	13:00:00	t
3987	2026-12-06	13:00:00	13:30:00	t
3988	2026-12-06	13:30:00	14:00:00	t
3989	2026-12-06	14:00:00	14:30:00	t
3990	2026-12-06	14:30:00	15:00:00	t
3991	2026-12-06	15:00:00	15:30:00	t
3992	2026-12-06	15:30:00	16:00:00	t
3993	2026-12-06	16:00:00	16:30:00	t
3994	2026-12-06	16:30:00	17:00:00	t
3995	2026-12-06	17:00:00	17:30:00	t
3996	2026-12-06	17:30:00	18:00:00	t
3997	2026-12-06	18:00:00	18:30:00	t
3998	2026-12-06	18:30:00	19:00:00	t
3999	2026-12-06	19:00:00	19:30:00	t
4000	2026-12-06	19:30:00	20:00:00	t
4001	2026-12-07	08:00:00	08:30:00	t
4002	2026-12-07	08:30:00	09:00:00	t
4003	2026-12-07	09:00:00	09:30:00	t
4004	2026-12-07	09:30:00	10:00:00	t
4005	2026-12-07	10:00:00	10:30:00	t
4006	2026-12-07	10:30:00	11:00:00	t
4007	2026-12-07	11:00:00	11:30:00	t
4008	2026-12-07	11:30:00	12:00:00	t
4009	2026-12-07	12:00:00	12:30:00	t
4010	2026-12-07	12:30:00	13:00:00	t
4011	2026-12-07	13:00:00	13:30:00	t
4012	2026-12-07	13:30:00	14:00:00	t
4013	2026-12-07	14:00:00	14:30:00	t
4014	2026-12-07	14:30:00	15:00:00	t
4015	2026-12-07	15:00:00	15:30:00	t
4016	2026-12-07	15:30:00	16:00:00	t
4017	2026-12-07	16:00:00	16:30:00	t
4018	2026-12-07	16:30:00	17:00:00	t
4019	2026-12-07	17:00:00	17:30:00	t
4020	2026-12-07	17:30:00	18:00:00	t
4021	2026-12-07	18:00:00	18:30:00	t
4022	2026-12-07	18:30:00	19:00:00	t
4023	2026-12-07	19:00:00	19:30:00	t
4024	2026-12-07	19:30:00	20:00:00	t
4025	2026-12-08	08:00:00	08:30:00	t
4026	2026-12-08	08:30:00	09:00:00	t
4027	2026-12-08	09:00:00	09:30:00	t
4028	2026-12-08	09:30:00	10:00:00	t
4029	2026-12-08	10:00:00	10:30:00	t
4030	2026-12-08	10:30:00	11:00:00	t
4031	2026-12-08	11:00:00	11:30:00	t
4032	2026-12-08	11:30:00	12:00:00	t
4033	2026-12-08	12:00:00	12:30:00	t
4034	2026-12-08	12:30:00	13:00:00	t
4035	2026-12-08	13:00:00	13:30:00	t
4036	2026-12-08	13:30:00	14:00:00	t
4037	2026-12-08	14:00:00	14:30:00	t
4038	2026-12-08	14:30:00	15:00:00	t
4039	2026-12-08	15:00:00	15:30:00	t
4040	2026-12-08	15:30:00	16:00:00	t
4041	2026-12-08	16:00:00	16:30:00	t
4042	2026-12-08	16:30:00	17:00:00	t
4043	2026-12-08	17:00:00	17:30:00	t
4044	2026-12-08	17:30:00	18:00:00	t
4045	2026-12-08	18:00:00	18:30:00	t
4046	2026-12-08	18:30:00	19:00:00	t
4047	2026-12-08	19:00:00	19:30:00	t
4048	2026-12-08	19:30:00	20:00:00	t
4049	2026-12-09	08:00:00	08:30:00	t
4050	2026-12-09	08:30:00	09:00:00	t
4051	2026-12-09	09:00:00	09:30:00	t
4052	2026-12-09	09:30:00	10:00:00	t
4053	2026-12-09	10:00:00	10:30:00	t
4054	2026-12-09	10:30:00	11:00:00	t
4055	2026-12-09	11:00:00	11:30:00	t
4056	2026-12-09	11:30:00	12:00:00	t
4057	2026-12-09	12:00:00	12:30:00	t
4058	2026-12-09	12:30:00	13:00:00	t
4059	2026-12-09	13:00:00	13:30:00	t
4060	2026-12-09	13:30:00	14:00:00	t
4061	2026-12-09	14:00:00	14:30:00	t
4062	2026-12-09	14:30:00	15:00:00	t
4063	2026-12-09	15:00:00	15:30:00	t
4064	2026-12-09	15:30:00	16:00:00	t
4065	2026-12-09	16:00:00	16:30:00	t
4066	2026-12-09	16:30:00	17:00:00	t
4067	2026-12-09	17:00:00	17:30:00	t
4068	2026-12-09	17:30:00	18:00:00	t
4069	2026-12-09	18:00:00	18:30:00	t
4070	2026-12-09	18:30:00	19:00:00	t
4071	2026-12-09	19:00:00	19:30:00	t
4072	2026-12-09	19:30:00	20:00:00	t
4073	2026-12-10	08:00:00	08:30:00	t
4074	2026-12-10	08:30:00	09:00:00	t
4075	2026-12-10	09:00:00	09:30:00	t
4076	2026-12-10	09:30:00	10:00:00	t
4077	2026-12-10	10:00:00	10:30:00	t
4078	2026-12-10	10:30:00	11:00:00	t
4079	2026-12-10	11:00:00	11:30:00	t
4080	2026-12-10	11:30:00	12:00:00	t
4081	2026-12-10	12:00:00	12:30:00	t
4082	2026-12-10	12:30:00	13:00:00	t
4083	2026-12-10	13:00:00	13:30:00	t
4084	2026-12-10	13:30:00	14:00:00	t
4085	2026-12-10	14:00:00	14:30:00	t
4086	2026-12-10	14:30:00	15:00:00	t
4087	2026-12-10	15:00:00	15:30:00	t
4088	2026-12-10	15:30:00	16:00:00	t
4089	2026-12-10	16:00:00	16:30:00	t
4090	2026-12-10	16:30:00	17:00:00	t
4091	2026-12-10	17:00:00	17:30:00	t
4092	2026-12-10	17:30:00	18:00:00	t
4093	2026-12-10	18:00:00	18:30:00	t
4094	2026-12-10	18:30:00	19:00:00	t
4095	2026-12-10	19:00:00	19:30:00	t
4096	2026-12-10	19:30:00	20:00:00	t
4097	2026-12-11	08:00:00	08:30:00	t
4098	2026-12-11	08:30:00	09:00:00	t
4099	2026-12-11	09:00:00	09:30:00	t
4100	2026-12-11	09:30:00	10:00:00	t
4101	2026-12-11	10:00:00	10:30:00	t
4102	2026-12-11	10:30:00	11:00:00	t
4103	2026-12-11	11:00:00	11:30:00	t
4104	2026-12-11	11:30:00	12:00:00	t
4105	2026-12-11	12:00:00	12:30:00	t
4106	2026-12-11	12:30:00	13:00:00	t
4107	2026-12-11	13:00:00	13:30:00	t
4108	2026-12-11	13:30:00	14:00:00	t
4109	2026-12-11	14:00:00	14:30:00	t
4110	2026-12-11	14:30:00	15:00:00	t
4111	2026-12-11	15:00:00	15:30:00	t
4112	2026-12-11	15:30:00	16:00:00	t
4113	2026-12-11	16:00:00	16:30:00	t
4114	2026-12-11	16:30:00	17:00:00	t
4115	2026-12-11	17:00:00	17:30:00	t
4116	2026-12-11	17:30:00	18:00:00	t
4117	2026-12-11	18:00:00	18:30:00	t
4118	2026-12-11	18:30:00	19:00:00	t
4119	2026-12-11	19:00:00	19:30:00	t
4120	2026-12-11	19:30:00	20:00:00	t
4121	2026-12-12	08:00:00	08:30:00	t
4122	2026-12-12	08:30:00	09:00:00	t
4123	2026-12-12	09:00:00	09:30:00	t
4124	2026-12-12	09:30:00	10:00:00	t
4125	2026-12-12	10:00:00	10:30:00	t
4126	2026-12-12	10:30:00	11:00:00	t
4127	2026-12-12	11:00:00	11:30:00	t
4128	2026-12-12	11:30:00	12:00:00	t
4129	2026-12-12	12:00:00	12:30:00	t
4130	2026-12-12	12:30:00	13:00:00	t
4131	2026-12-12	13:00:00	13:30:00	t
4132	2026-12-12	13:30:00	14:00:00	t
4133	2026-12-12	14:00:00	14:30:00	t
4134	2026-12-12	14:30:00	15:00:00	t
4135	2026-12-12	15:00:00	15:30:00	t
4136	2026-12-12	15:30:00	16:00:00	t
4137	2026-12-12	16:00:00	16:30:00	t
4138	2026-12-12	16:30:00	17:00:00	t
4139	2026-12-12	17:00:00	17:30:00	t
4140	2026-12-12	17:30:00	18:00:00	t
4141	2026-12-12	18:00:00	18:30:00	t
4142	2026-12-12	18:30:00	19:00:00	t
4143	2026-12-12	19:00:00	19:30:00	t
4144	2026-12-12	19:30:00	20:00:00	t
4145	2026-12-13	08:00:00	08:30:00	t
4146	2026-12-13	08:30:00	09:00:00	t
4147	2026-12-13	09:00:00	09:30:00	t
4148	2026-12-13	09:30:00	10:00:00	t
4149	2026-12-13	10:00:00	10:30:00	t
4150	2026-12-13	10:30:00	11:00:00	t
4151	2026-12-13	11:00:00	11:30:00	t
4152	2026-12-13	11:30:00	12:00:00	t
4153	2026-12-13	12:00:00	12:30:00	t
4154	2026-12-13	12:30:00	13:00:00	t
4155	2026-12-13	13:00:00	13:30:00	t
4156	2026-12-13	13:30:00	14:00:00	t
4157	2026-12-13	14:00:00	14:30:00	t
4158	2026-12-13	14:30:00	15:00:00	t
4159	2026-12-13	15:00:00	15:30:00	t
4160	2026-12-13	15:30:00	16:00:00	t
4161	2026-12-13	16:00:00	16:30:00	t
4162	2026-12-13	16:30:00	17:00:00	t
4163	2026-12-13	17:00:00	17:30:00	t
4164	2026-12-13	17:30:00	18:00:00	t
4165	2026-12-13	18:00:00	18:30:00	t
4166	2026-12-13	18:30:00	19:00:00	t
4167	2026-12-13	19:00:00	19:30:00	t
4168	2026-12-13	19:30:00	20:00:00	t
4169	2026-12-14	08:00:00	08:30:00	t
4170	2026-12-14	08:30:00	09:00:00	t
4171	2026-12-14	09:00:00	09:30:00	t
4172	2026-12-14	09:30:00	10:00:00	t
4173	2026-12-14	10:00:00	10:30:00	t
4174	2026-12-14	10:30:00	11:00:00	t
4175	2026-12-14	11:00:00	11:30:00	t
4176	2026-12-14	11:30:00	12:00:00	t
4177	2026-12-14	12:00:00	12:30:00	t
4178	2026-12-14	12:30:00	13:00:00	t
4179	2026-12-14	13:00:00	13:30:00	t
4180	2026-12-14	13:30:00	14:00:00	t
4181	2026-12-14	14:00:00	14:30:00	t
4182	2026-12-14	14:30:00	15:00:00	t
4183	2026-12-14	15:00:00	15:30:00	t
4184	2026-12-14	15:30:00	16:00:00	t
4185	2026-12-14	16:00:00	16:30:00	t
4186	2026-12-14	16:30:00	17:00:00	t
4187	2026-12-14	17:00:00	17:30:00	t
4188	2026-12-14	17:30:00	18:00:00	t
4189	2026-12-14	18:00:00	18:30:00	t
4190	2026-12-14	18:30:00	19:00:00	t
4191	2026-12-14	19:00:00	19:30:00	t
4192	2026-12-14	19:30:00	20:00:00	t
4193	2026-12-15	08:00:00	08:30:00	t
4194	2026-12-15	08:30:00	09:00:00	t
4195	2026-12-15	09:00:00	09:30:00	t
4196	2026-12-15	09:30:00	10:00:00	t
4197	2026-12-15	10:00:00	10:30:00	t
4198	2026-12-15	10:30:00	11:00:00	t
4199	2026-12-15	11:00:00	11:30:00	t
4200	2026-12-15	11:30:00	12:00:00	t
4201	2026-12-15	12:00:00	12:30:00	t
4202	2026-12-15	12:30:00	13:00:00	t
4203	2026-12-15	13:00:00	13:30:00	t
4204	2026-12-15	13:30:00	14:00:00	t
4205	2026-12-15	14:00:00	14:30:00	t
4206	2026-12-15	14:30:00	15:00:00	t
4207	2026-12-15	15:00:00	15:30:00	t
4208	2026-12-15	15:30:00	16:00:00	t
4209	2026-12-15	16:00:00	16:30:00	t
4210	2026-12-15	16:30:00	17:00:00	t
4211	2026-12-15	17:00:00	17:30:00	t
4212	2026-12-15	17:30:00	18:00:00	t
4213	2026-12-15	18:00:00	18:30:00	t
4214	2026-12-15	18:30:00	19:00:00	t
4215	2026-12-15	19:00:00	19:30:00	t
4216	2026-12-15	19:30:00	20:00:00	t
4217	2026-12-16	08:00:00	08:30:00	t
4218	2026-12-16	08:30:00	09:00:00	t
4219	2026-12-16	09:00:00	09:30:00	t
4220	2026-12-16	09:30:00	10:00:00	t
4221	2026-12-16	10:00:00	10:30:00	t
4222	2026-12-16	10:30:00	11:00:00	t
4223	2026-12-16	11:00:00	11:30:00	t
4224	2026-12-16	11:30:00	12:00:00	t
4225	2026-12-16	12:00:00	12:30:00	t
4226	2026-12-16	12:30:00	13:00:00	t
4227	2026-12-16	13:00:00	13:30:00	t
4228	2026-12-16	13:30:00	14:00:00	t
4229	2026-12-16	14:00:00	14:30:00	t
4230	2026-12-16	14:30:00	15:00:00	t
4231	2026-12-16	15:00:00	15:30:00	t
4232	2026-12-16	15:30:00	16:00:00	t
4233	2026-12-16	16:00:00	16:30:00	t
4234	2026-12-16	16:30:00	17:00:00	t
4235	2026-12-16	17:00:00	17:30:00	t
4236	2026-12-16	17:30:00	18:00:00	t
4237	2026-12-16	18:00:00	18:30:00	t
4238	2026-12-16	18:30:00	19:00:00	t
4239	2026-12-16	19:00:00	19:30:00	t
4240	2026-12-16	19:30:00	20:00:00	t
4241	2026-12-17	08:00:00	08:30:00	t
4242	2026-12-17	08:30:00	09:00:00	t
4243	2026-12-17	09:00:00	09:30:00	t
4244	2026-12-17	09:30:00	10:00:00	t
4245	2026-12-17	10:00:00	10:30:00	t
4246	2026-12-17	10:30:00	11:00:00	t
4247	2026-12-17	11:00:00	11:30:00	t
4248	2026-12-17	11:30:00	12:00:00	t
4249	2026-12-17	12:00:00	12:30:00	t
4250	2026-12-17	12:30:00	13:00:00	t
4251	2026-12-17	13:00:00	13:30:00	t
4252	2026-12-17	13:30:00	14:00:00	t
4253	2026-12-17	14:00:00	14:30:00	t
4254	2026-12-17	14:30:00	15:00:00	t
4255	2026-12-17	15:00:00	15:30:00	t
4256	2026-12-17	15:30:00	16:00:00	t
4257	2026-12-17	16:00:00	16:30:00	t
4258	2026-12-17	16:30:00	17:00:00	t
4259	2026-12-17	17:00:00	17:30:00	t
4260	2026-12-17	17:30:00	18:00:00	t
4261	2026-12-17	18:00:00	18:30:00	t
4262	2026-12-17	18:30:00	19:00:00	t
4263	2026-12-17	19:00:00	19:30:00	t
4264	2026-12-17	19:30:00	20:00:00	t
4265	2026-12-18	08:00:00	08:30:00	t
4266	2026-12-18	08:30:00	09:00:00	t
4267	2026-12-18	09:00:00	09:30:00	t
4268	2026-12-18	09:30:00	10:00:00	t
4269	2026-12-18	10:00:00	10:30:00	t
4270	2026-12-18	10:30:00	11:00:00	t
4271	2026-12-18	11:00:00	11:30:00	t
4272	2026-12-18	11:30:00	12:00:00	t
4273	2026-12-18	12:00:00	12:30:00	t
4274	2026-12-18	12:30:00	13:00:00	t
4275	2026-12-18	13:00:00	13:30:00	t
4276	2026-12-18	13:30:00	14:00:00	t
4277	2026-12-18	14:00:00	14:30:00	t
4278	2026-12-18	14:30:00	15:00:00	t
4279	2026-12-18	15:00:00	15:30:00	t
4280	2026-12-18	15:30:00	16:00:00	t
4281	2026-12-18	16:00:00	16:30:00	t
4282	2026-12-18	16:30:00	17:00:00	t
4283	2026-12-18	17:00:00	17:30:00	t
4284	2026-12-18	17:30:00	18:00:00	t
4285	2026-12-18	18:00:00	18:30:00	t
4286	2026-12-18	18:30:00	19:00:00	t
4287	2026-12-18	19:00:00	19:30:00	t
4288	2026-12-18	19:30:00	20:00:00	t
4289	2026-12-19	08:00:00	08:30:00	t
4290	2026-12-19	08:30:00	09:00:00	t
4291	2026-12-19	09:00:00	09:30:00	t
4292	2026-12-19	09:30:00	10:00:00	t
4293	2026-12-19	10:00:00	10:30:00	t
4294	2026-12-19	10:30:00	11:00:00	t
4295	2026-12-19	11:00:00	11:30:00	t
4296	2026-12-19	11:30:00	12:00:00	t
4297	2026-12-19	12:00:00	12:30:00	t
4298	2026-12-19	12:30:00	13:00:00	t
4299	2026-12-19	13:00:00	13:30:00	t
4300	2026-12-19	13:30:00	14:00:00	t
4301	2026-12-19	14:00:00	14:30:00	t
4302	2026-12-19	14:30:00	15:00:00	t
4303	2026-12-19	15:00:00	15:30:00	t
4304	2026-12-19	15:30:00	16:00:00	t
4305	2026-12-19	16:00:00	16:30:00	t
4306	2026-12-19	16:30:00	17:00:00	t
4307	2026-12-19	17:00:00	17:30:00	t
4308	2026-12-19	17:30:00	18:00:00	t
4309	2026-12-19	18:00:00	18:30:00	t
4310	2026-12-19	18:30:00	19:00:00	t
4311	2026-12-19	19:00:00	19:30:00	t
4312	2026-12-19	19:30:00	20:00:00	t
4313	2026-12-20	08:00:00	08:30:00	t
4314	2026-12-20	08:30:00	09:00:00	t
4315	2026-12-20	09:00:00	09:30:00	t
4316	2026-12-20	09:30:00	10:00:00	t
4317	2026-12-20	10:00:00	10:30:00	t
4318	2026-12-20	10:30:00	11:00:00	t
4319	2026-12-20	11:00:00	11:30:00	t
4320	2026-12-20	11:30:00	12:00:00	t
4321	2026-12-20	12:00:00	12:30:00	t
4322	2026-12-20	12:30:00	13:00:00	t
4323	2026-12-20	13:00:00	13:30:00	t
4324	2026-12-20	13:30:00	14:00:00	t
4325	2026-12-20	14:00:00	14:30:00	t
4326	2026-12-20	14:30:00	15:00:00	t
4327	2026-12-20	15:00:00	15:30:00	t
4328	2026-12-20	15:30:00	16:00:00	t
4329	2026-12-20	16:00:00	16:30:00	t
4330	2026-12-20	16:30:00	17:00:00	t
4331	2026-12-20	17:00:00	17:30:00	t
4332	2026-12-20	17:30:00	18:00:00	t
4333	2026-12-20	18:00:00	18:30:00	t
4334	2026-12-20	18:30:00	19:00:00	t
4335	2026-12-20	19:00:00	19:30:00	t
4336	2026-12-20	19:30:00	20:00:00	t
4337	2026-12-21	08:00:00	08:30:00	t
4338	2026-12-21	08:30:00	09:00:00	t
4339	2026-12-21	09:00:00	09:30:00	t
4340	2026-12-21	09:30:00	10:00:00	t
4341	2026-12-21	10:00:00	10:30:00	t
4342	2026-12-21	10:30:00	11:00:00	t
4343	2026-12-21	11:00:00	11:30:00	t
4344	2026-12-21	11:30:00	12:00:00	t
4345	2026-12-21	12:00:00	12:30:00	t
4346	2026-12-21	12:30:00	13:00:00	t
4347	2026-12-21	13:00:00	13:30:00	t
4348	2026-12-21	13:30:00	14:00:00	t
4349	2026-12-21	14:00:00	14:30:00	t
4350	2026-12-21	14:30:00	15:00:00	t
4351	2026-12-21	15:00:00	15:30:00	t
4352	2026-12-21	15:30:00	16:00:00	t
4353	2026-12-21	16:00:00	16:30:00	t
4354	2026-12-21	16:30:00	17:00:00	t
4355	2026-12-21	17:00:00	17:30:00	t
4356	2026-12-21	17:30:00	18:00:00	t
4357	2026-12-21	18:00:00	18:30:00	t
4358	2026-12-21	18:30:00	19:00:00	t
4359	2026-12-21	19:00:00	19:30:00	t
4360	2026-12-21	19:30:00	20:00:00	t
4361	2026-12-22	08:00:00	08:30:00	t
4362	2026-12-22	08:30:00	09:00:00	t
4363	2026-12-22	09:00:00	09:30:00	t
4364	2026-12-22	09:30:00	10:00:00	t
4365	2026-12-22	10:00:00	10:30:00	t
4366	2026-12-22	10:30:00	11:00:00	t
4367	2026-12-22	11:00:00	11:30:00	t
4368	2026-12-22	11:30:00	12:00:00	t
4369	2026-12-22	12:00:00	12:30:00	t
4370	2026-12-22	12:30:00	13:00:00	t
4371	2026-12-22	13:00:00	13:30:00	t
4372	2026-12-22	13:30:00	14:00:00	t
4373	2026-12-22	14:00:00	14:30:00	t
4374	2026-12-22	14:30:00	15:00:00	t
4375	2026-12-22	15:00:00	15:30:00	t
4376	2026-12-22	15:30:00	16:00:00	t
4377	2026-12-22	16:00:00	16:30:00	t
4378	2026-12-22	16:30:00	17:00:00	t
4379	2026-12-22	17:00:00	17:30:00	t
4380	2026-12-22	17:30:00	18:00:00	t
4381	2026-12-22	18:00:00	18:30:00	t
4382	2026-12-22	18:30:00	19:00:00	t
4383	2026-12-22	19:00:00	19:30:00	t
4384	2026-12-22	19:30:00	20:00:00	t
4385	2026-12-23	08:00:00	08:30:00	t
4386	2026-12-23	08:30:00	09:00:00	t
4387	2026-12-23	09:00:00	09:30:00	t
4388	2026-12-23	09:30:00	10:00:00	t
4389	2026-12-23	10:00:00	10:30:00	t
4390	2026-12-23	10:30:00	11:00:00	t
4391	2026-12-23	11:00:00	11:30:00	t
4392	2026-12-23	11:30:00	12:00:00	t
4393	2026-12-23	12:00:00	12:30:00	t
4394	2026-12-23	12:30:00	13:00:00	t
4395	2026-12-23	13:00:00	13:30:00	t
4396	2026-12-23	13:30:00	14:00:00	t
4397	2026-12-23	14:00:00	14:30:00	t
4398	2026-12-23	14:30:00	15:00:00	t
4399	2026-12-23	15:00:00	15:30:00	t
4400	2026-12-23	15:30:00	16:00:00	t
4401	2026-12-23	16:00:00	16:30:00	t
4402	2026-12-23	16:30:00	17:00:00	t
4403	2026-12-23	17:00:00	17:30:00	t
4404	2026-12-23	17:30:00	18:00:00	t
4405	2026-12-23	18:00:00	18:30:00	t
4406	2026-12-23	18:30:00	19:00:00	t
4407	2026-12-23	19:00:00	19:30:00	t
4408	2026-12-23	19:30:00	20:00:00	t
4409	2026-12-24	08:00:00	08:30:00	t
4410	2026-12-24	08:30:00	09:00:00	t
4411	2026-12-24	09:00:00	09:30:00	t
4412	2026-12-24	09:30:00	10:00:00	t
4413	2026-12-24	10:00:00	10:30:00	t
4414	2026-12-24	10:30:00	11:00:00	t
4415	2026-12-24	11:00:00	11:30:00	t
4416	2026-12-24	11:30:00	12:00:00	t
4417	2026-12-24	12:00:00	12:30:00	t
4418	2026-12-24	12:30:00	13:00:00	t
4419	2026-12-24	13:00:00	13:30:00	t
4420	2026-12-24	13:30:00	14:00:00	t
4421	2026-12-24	14:00:00	14:30:00	t
4422	2026-12-24	14:30:00	15:00:00	t
4423	2026-12-24	15:00:00	15:30:00	t
4424	2026-12-24	15:30:00	16:00:00	t
4425	2026-12-24	16:00:00	16:30:00	t
4426	2026-12-24	16:30:00	17:00:00	t
4427	2026-12-24	17:00:00	17:30:00	t
4428	2026-12-24	17:30:00	18:00:00	t
4429	2026-12-24	18:00:00	18:30:00	t
4430	2026-12-24	18:30:00	19:00:00	t
4431	2026-12-24	19:00:00	19:30:00	t
4432	2026-12-24	19:30:00	20:00:00	t
4433	2026-12-25	08:00:00	08:30:00	t
4434	2026-12-25	08:30:00	09:00:00	t
4435	2026-12-25	09:00:00	09:30:00	t
4436	2026-12-25	09:30:00	10:00:00	t
4437	2026-12-25	10:00:00	10:30:00	t
4438	2026-12-25	10:30:00	11:00:00	t
4439	2026-12-25	11:00:00	11:30:00	t
4440	2026-12-25	11:30:00	12:00:00	t
4441	2026-12-25	12:00:00	12:30:00	t
4442	2026-12-25	12:30:00	13:00:00	t
4443	2026-12-25	13:00:00	13:30:00	t
4444	2026-12-25	13:30:00	14:00:00	t
4445	2026-12-25	14:00:00	14:30:00	t
4446	2026-12-25	14:30:00	15:00:00	t
4447	2026-12-25	15:00:00	15:30:00	t
4448	2026-12-25	15:30:00	16:00:00	t
4449	2026-12-25	16:00:00	16:30:00	t
4450	2026-12-25	16:30:00	17:00:00	t
4451	2026-12-25	17:00:00	17:30:00	t
4452	2026-12-25	17:30:00	18:00:00	t
4453	2026-12-25	18:00:00	18:30:00	t
4454	2026-12-25	18:30:00	19:00:00	t
4455	2026-12-25	19:00:00	19:30:00	t
4456	2026-12-25	19:30:00	20:00:00	t
4457	2026-12-26	08:00:00	08:30:00	t
4458	2026-12-26	08:30:00	09:00:00	t
4459	2026-12-26	09:00:00	09:30:00	t
4460	2026-12-26	09:30:00	10:00:00	t
4461	2026-12-26	10:00:00	10:30:00	t
4462	2026-12-26	10:30:00	11:00:00	t
4463	2026-12-26	11:00:00	11:30:00	t
4464	2026-12-26	11:30:00	12:00:00	t
4465	2026-12-26	12:00:00	12:30:00	t
4466	2026-12-26	12:30:00	13:00:00	t
4467	2026-12-26	13:00:00	13:30:00	t
4468	2026-12-26	13:30:00	14:00:00	t
4469	2026-12-26	14:00:00	14:30:00	t
4470	2026-12-26	14:30:00	15:00:00	t
4471	2026-12-26	15:00:00	15:30:00	t
4472	2026-12-26	15:30:00	16:00:00	t
4473	2026-12-26	16:00:00	16:30:00	t
4474	2026-12-26	16:30:00	17:00:00	t
4475	2026-12-26	17:00:00	17:30:00	t
4476	2026-12-26	17:30:00	18:00:00	t
4477	2026-12-26	18:00:00	18:30:00	t
4478	2026-12-26	18:30:00	19:00:00	t
4479	2026-12-26	19:00:00	19:30:00	t
4480	2026-12-26	19:30:00	20:00:00	t
4481	2026-12-27	08:00:00	08:30:00	t
4482	2026-12-27	08:30:00	09:00:00	t
4483	2026-12-27	09:00:00	09:30:00	t
4484	2026-12-27	09:30:00	10:00:00	t
4485	2026-12-27	10:00:00	10:30:00	t
4486	2026-12-27	10:30:00	11:00:00	t
4487	2026-12-27	11:00:00	11:30:00	t
4488	2026-12-27	11:30:00	12:00:00	t
4489	2026-12-27	12:00:00	12:30:00	t
4490	2026-12-27	12:30:00	13:00:00	t
4491	2026-12-27	13:00:00	13:30:00	t
4492	2026-12-27	13:30:00	14:00:00	t
4493	2026-12-27	14:00:00	14:30:00	t
4494	2026-12-27	14:30:00	15:00:00	t
4495	2026-12-27	15:00:00	15:30:00	t
4496	2026-12-27	15:30:00	16:00:00	t
4497	2026-12-27	16:00:00	16:30:00	t
4498	2026-12-27	16:30:00	17:00:00	t
4499	2026-12-27	17:00:00	17:30:00	t
4500	2026-12-27	17:30:00	18:00:00	t
4501	2026-12-27	18:00:00	18:30:00	t
4502	2026-12-27	18:30:00	19:00:00	t
4503	2026-12-27	19:00:00	19:30:00	t
4504	2026-12-27	19:30:00	20:00:00	t
4505	2026-12-28	08:00:00	08:30:00	t
4506	2026-12-28	08:30:00	09:00:00	t
4507	2026-12-28	09:00:00	09:30:00	t
4508	2026-12-28	09:30:00	10:00:00	t
4509	2026-12-28	10:00:00	10:30:00	t
4510	2026-12-28	10:30:00	11:00:00	t
4511	2026-12-28	11:00:00	11:30:00	t
4512	2026-12-28	11:30:00	12:00:00	t
4513	2026-12-28	12:00:00	12:30:00	t
4514	2026-12-28	12:30:00	13:00:00	t
4515	2026-12-28	13:00:00	13:30:00	t
4516	2026-12-28	13:30:00	14:00:00	t
4517	2026-12-28	14:00:00	14:30:00	t
4518	2026-12-28	14:30:00	15:00:00	t
4519	2026-12-28	15:00:00	15:30:00	t
4520	2026-12-28	15:30:00	16:00:00	t
4521	2026-12-28	16:00:00	16:30:00	t
4522	2026-12-28	16:30:00	17:00:00	t
4523	2026-12-28	17:00:00	17:30:00	t
4524	2026-12-28	17:30:00	18:00:00	t
4525	2026-12-28	18:00:00	18:30:00	t
4526	2026-12-28	18:30:00	19:00:00	t
4527	2026-12-28	19:00:00	19:30:00	t
4528	2026-12-28	19:30:00	20:00:00	t
4529	2026-12-29	08:00:00	08:30:00	t
4530	2026-12-29	08:30:00	09:00:00	t
4531	2026-12-29	09:00:00	09:30:00	t
4532	2026-12-29	09:30:00	10:00:00	t
4533	2026-12-29	10:00:00	10:30:00	t
4534	2026-12-29	10:30:00	11:00:00	t
4535	2026-12-29	11:00:00	11:30:00	t
4536	2026-12-29	11:30:00	12:00:00	t
4537	2026-12-29	12:00:00	12:30:00	t
4538	2026-12-29	12:30:00	13:00:00	t
4539	2026-12-29	13:00:00	13:30:00	t
4540	2026-12-29	13:30:00	14:00:00	t
4541	2026-12-29	14:00:00	14:30:00	t
4542	2026-12-29	14:30:00	15:00:00	t
4543	2026-12-29	15:00:00	15:30:00	t
4544	2026-12-29	15:30:00	16:00:00	t
4545	2026-12-29	16:00:00	16:30:00	t
4546	2026-12-29	16:30:00	17:00:00	t
4547	2026-12-29	17:00:00	17:30:00	t
4548	2026-12-29	17:30:00	18:00:00	t
4549	2026-12-29	18:00:00	18:30:00	t
4550	2026-12-29	18:30:00	19:00:00	t
4551	2026-12-29	19:00:00	19:30:00	t
4552	2026-12-29	19:30:00	20:00:00	t
4553	2026-12-30	08:00:00	08:30:00	t
4554	2026-12-30	08:30:00	09:00:00	t
4555	2026-12-30	09:00:00	09:30:00	t
4556	2026-12-30	09:30:00	10:00:00	t
4557	2026-12-30	10:00:00	10:30:00	t
4558	2026-12-30	10:30:00	11:00:00	t
4559	2026-12-30	11:00:00	11:30:00	t
4560	2026-12-30	11:30:00	12:00:00	t
4561	2026-12-30	12:00:00	12:30:00	t
4562	2026-12-30	12:30:00	13:00:00	t
4563	2026-12-30	13:00:00	13:30:00	t
4564	2026-12-30	13:30:00	14:00:00	t
4565	2026-12-30	14:00:00	14:30:00	t
4566	2026-12-30	14:30:00	15:00:00	t
4567	2026-12-30	15:00:00	15:30:00	t
4568	2026-12-30	15:30:00	16:00:00	t
4569	2026-12-30	16:00:00	16:30:00	t
4570	2026-12-30	16:30:00	17:00:00	t
4571	2026-12-30	17:00:00	17:30:00	t
4572	2026-12-30	17:30:00	18:00:00	t
4573	2026-12-30	18:00:00	18:30:00	t
4574	2026-12-30	18:30:00	19:00:00	t
4575	2026-12-30	19:00:00	19:30:00	t
4576	2026-12-30	19:30:00	20:00:00	t
4577	2026-12-31	08:00:00	08:30:00	t
4578	2026-12-31	08:30:00	09:00:00	t
4579	2026-12-31	09:00:00	09:30:00	t
4580	2026-12-31	09:30:00	10:00:00	t
4581	2026-12-31	10:00:00	10:30:00	t
4582	2026-12-31	10:30:00	11:00:00	t
4583	2026-12-31	11:00:00	11:30:00	t
4584	2026-12-31	11:30:00	12:00:00	t
4585	2026-12-31	12:00:00	12:30:00	t
4586	2026-12-31	12:30:00	13:00:00	t
4587	2026-12-31	13:00:00	13:30:00	t
4588	2026-12-31	13:30:00	14:00:00	t
4589	2026-12-31	14:00:00	14:30:00	t
4590	2026-12-31	14:30:00	15:00:00	t
4591	2026-12-31	15:00:00	15:30:00	t
4592	2026-12-31	15:30:00	16:00:00	t
4593	2026-12-31	16:00:00	16:30:00	t
4594	2026-12-31	16:30:00	17:00:00	t
4595	2026-12-31	17:00:00	17:30:00	t
4596	2026-12-31	17:30:00	18:00:00	t
4597	2026-12-31	18:00:00	18:30:00	t
4598	2026-12-31	18:30:00	19:00:00	t
4599	2026-12-31	19:00:00	19:30:00	t
4600	2026-12-31	19:30:00	20:00:00	t
4601	2027-01-01	08:00:00	08:30:00	t
4602	2027-01-01	08:30:00	09:00:00	t
4603	2027-01-01	09:00:00	09:30:00	t
4604	2027-01-01	09:30:00	10:00:00	t
4605	2027-01-01	10:00:00	10:30:00	t
4606	2027-01-01	10:30:00	11:00:00	t
4607	2027-01-01	11:00:00	11:30:00	t
4608	2027-01-01	11:30:00	12:00:00	t
4609	2027-01-01	12:00:00	12:30:00	t
4610	2027-01-01	12:30:00	13:00:00	t
4611	2027-01-01	13:00:00	13:30:00	t
4612	2027-01-01	13:30:00	14:00:00	t
4613	2027-01-01	14:00:00	14:30:00	t
4614	2027-01-01	14:30:00	15:00:00	t
4615	2027-01-01	15:00:00	15:30:00	t
4616	2027-01-01	15:30:00	16:00:00	t
4617	2027-01-01	16:00:00	16:30:00	t
4618	2027-01-01	16:30:00	17:00:00	t
4619	2027-01-01	17:00:00	17:30:00	t
4620	2027-01-01	17:30:00	18:00:00	t
4621	2027-01-01	18:00:00	18:30:00	t
4622	2027-01-01	18:30:00	19:00:00	t
4623	2027-01-01	19:00:00	19:30:00	t
4624	2027-01-01	19:30:00	20:00:00	t
4625	2027-01-02	08:00:00	08:30:00	t
4626	2027-01-02	08:30:00	09:00:00	t
4627	2027-01-02	09:00:00	09:30:00	t
4628	2027-01-02	09:30:00	10:00:00	t
4629	2027-01-02	10:00:00	10:30:00	t
4630	2027-01-02	10:30:00	11:00:00	t
4631	2027-01-02	11:00:00	11:30:00	t
4632	2027-01-02	11:30:00	12:00:00	t
4633	2027-01-02	12:00:00	12:30:00	t
4634	2027-01-02	12:30:00	13:00:00	t
4635	2027-01-02	13:00:00	13:30:00	t
4636	2027-01-02	13:30:00	14:00:00	t
4637	2027-01-02	14:00:00	14:30:00	t
4638	2027-01-02	14:30:00	15:00:00	t
4639	2027-01-02	15:00:00	15:30:00	t
4640	2027-01-02	15:30:00	16:00:00	t
4641	2027-01-02	16:00:00	16:30:00	t
4642	2027-01-02	16:30:00	17:00:00	t
4643	2027-01-02	17:00:00	17:30:00	t
4644	2027-01-02	17:30:00	18:00:00	t
4645	2027-01-02	18:00:00	18:30:00	t
4646	2027-01-02	18:30:00	19:00:00	t
4647	2027-01-02	19:00:00	19:30:00	t
4648	2027-01-02	19:30:00	20:00:00	t
4649	2027-01-03	08:00:00	08:30:00	t
4650	2027-01-03	08:30:00	09:00:00	t
4651	2027-01-03	09:00:00	09:30:00	t
4652	2027-01-03	09:30:00	10:00:00	t
4653	2027-01-03	10:00:00	10:30:00	t
4654	2027-01-03	10:30:00	11:00:00	t
4655	2027-01-03	11:00:00	11:30:00	t
4656	2027-01-03	11:30:00	12:00:00	t
4657	2027-01-03	12:00:00	12:30:00	t
4658	2027-01-03	12:30:00	13:00:00	t
4659	2027-01-03	13:00:00	13:30:00	t
4660	2027-01-03	13:30:00	14:00:00	t
4661	2027-01-03	14:00:00	14:30:00	t
4662	2027-01-03	14:30:00	15:00:00	t
4663	2027-01-03	15:00:00	15:30:00	t
4664	2027-01-03	15:30:00	16:00:00	t
4665	2027-01-03	16:00:00	16:30:00	t
4666	2027-01-03	16:30:00	17:00:00	t
4667	2027-01-03	17:00:00	17:30:00	t
4668	2027-01-03	17:30:00	18:00:00	t
4669	2027-01-03	18:00:00	18:30:00	t
4670	2027-01-03	18:30:00	19:00:00	t
4671	2027-01-03	19:00:00	19:30:00	t
4672	2027-01-03	19:30:00	20:00:00	t
4673	2027-01-04	08:00:00	08:30:00	t
4674	2027-01-04	08:30:00	09:00:00	t
4675	2027-01-04	09:00:00	09:30:00	t
4676	2027-01-04	09:30:00	10:00:00	t
4677	2027-01-04	10:00:00	10:30:00	t
4678	2027-01-04	10:30:00	11:00:00	t
4679	2027-01-04	11:00:00	11:30:00	t
4680	2027-01-04	11:30:00	12:00:00	t
4681	2027-01-04	12:00:00	12:30:00	t
4682	2027-01-04	12:30:00	13:00:00	t
4683	2027-01-04	13:00:00	13:30:00	t
4684	2027-01-04	13:30:00	14:00:00	t
4685	2027-01-04	14:00:00	14:30:00	t
4686	2027-01-04	14:30:00	15:00:00	t
4687	2027-01-04	15:00:00	15:30:00	t
4688	2027-01-04	15:30:00	16:00:00	t
4689	2027-01-04	16:00:00	16:30:00	t
4690	2027-01-04	16:30:00	17:00:00	t
4691	2027-01-04	17:00:00	17:30:00	t
4692	2027-01-04	17:30:00	18:00:00	t
4693	2027-01-04	18:00:00	18:30:00	t
4694	2027-01-04	18:30:00	19:00:00	t
4695	2027-01-04	19:00:00	19:30:00	t
4696	2027-01-04	19:30:00	20:00:00	t
\.


--
-- Data for Name: User; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."User" (user_id, name) FROM stdin;
84554069	Douglas Martinez
39909141	Lori Henderson
23020192	Joshua Diaz
27237975	Christy Nguyen
41254480	Nathan Bradshaw
79323243	Joshua Powell
26551356	Crystal Thomas
11107442	Caroline Townsend
31570321	Raymond White
48717572	Chelsea Ballard
89152120	Mary Turner
60617147	Alicia Moore
11614519	Russell Roberts
62549042	Melissa Sims
30855535	Megan Whitehead
42824844	Brandy Pope
36143888	David Garcia
80401014	Joseph Holt
68003702	Michelle Elliott
12381627	Trevor Davis
88388173	William Reed
34117560	Sharon Shepherd
43412204	Jason Bryant
73730745	Janet Gomez
42601425	Eric Peters
54097810	Clinton Brown
80381706	Barbara Lowe
65736577	Robert Evans
75974185	Leslie Gardner
65502441	Brian Garcia
42424805	Michael Rosales
90088155	Tiffany Thomas
75396253	Stephanie Franklin
50985535	Meghan Welch
62255611	Nicholas Ruiz
80976676	Sherri Peterson
31042498	Jackie Martinez
32741554	Victor Mcbride
59792244	Joseph Yates
41128558	Jimmy Chang
98021175	David Peterson
40521194	William Le
75612737	Stuart Solomon
15536191	Dr. Antonio Mooney
30076646	Cynthia Ortiz
29281366	Sarah Melendez
80907597	Wendy Coleman
12105930	Brad Bruce
39745329	Jessica Rose
65115004	Tanner Parker
59505781	Joseph Zhang
57070051	Kevin Acosta
76272401	Anthony Price
81959270	Elizabeth Brown
27207610	Crystal Carroll
20155943	Cheryl Barton
29738221	Jeff Herman
41397246	Alan Williams
75631224	Nicole Smith
19683342	Joseph Warner
69169090	Regina Anderson
79584343	Patricia Hernandez
37874868	Marissa Wallace
29365887	Christy Morris
38269078	David Atkinson
89871893	Michael Knight
27523578	Jennifer Robertson
45536145	Susan Morales
68441180	Tyler Cantrell
52637421	Zachary Hunter
32748719	Jamie Keller
28273500	Amanda Turner
34959916	Nicole Bell
75143205	Tommy Miller
16032647	Makayla Wong
90983500	Damon Parks
68169049	Richard Richard
27446101	Kendra Wilson
26303161	Brandon Day
31841352	Ryan Morris
65892679	Chelsea Gibson
20351677	Linda Wagner
64511971	Jessica Booth
14362353	Jacqueline Rodriguez
43401192	Robin Nash
98289780	Steven Lara
79303488	Kristin Elliott
82787412	Emma Pearson
56874875	Joe Page
97878818	John Johnson
34103502	Amber Stone
45761123	Lydia Moreno
13185873	Benjamin Evans
26640143	Anthony Morris
52755722	Brian Jones
44411423	Travis Humphrey
93656920	Andrea Davidson
85986968	Erica Jennings
18279953	Joseph Jordan
30181761	James Moreno
36879050	Carmen Thompson
78725769	Derek Walters
27888176	Emma Herrera
19489212	Michael Rogers
33156155	Sherry Li
17091794	Robert Fowler
58566953	Samantha Bowers
35835530	Denise Brown
53217312	Lisa Harris
33274578	Leroy Taylor
62127185	Dakota Hicks
55188553	Gary Henderson
15998562	Alexandra Brown
43241364	Christopher Franklin
73275582	Cynthia Leach
41565695	Amy Johnson
40200820	Logan Carey
55831071	Zachary Graham
22637968	Donna Shaw
31010114	Tracy Henson
73709624	Patricia Lester
10080753	Diana Ashley
17760270	Randall Peterson
46716177	Joseph Craig
23126695	Sharon Webb
12597838	Tommy Graham
71190967	Crystal Morrison
67732310	Anthony Ramirez
15512806	Richard Garcia
19869313	Jessica Edwards
11389553	Brandon Whitaker
75801528	Jose Barron
56324008	Donald Stewart
77803568	Nicholas Hernandez
84485697	Mary Salazar
66826966	Andrew Payne
85222374	Johnny Sanders
19940551	Alexander Lee
23767024	Riley Wiley
77687391	Leah Gallegos
73066492	Nicole Ochoa
35000954	James Dyer
20395760	Chelsea Ponce
52610941	Cheyenne King
42271565	David King
83842500	Joseph Clark
53239553	Lindsey Allen
70009060	James Johnson
14623334	Mark Dunn
32212730	Alexander Bell
76866838	Brenda Fitzgerald
73834056	Laura Alvarez
91041504	Steven Clements
15722668	James Boone
50620065	Kimberly Butler
99465694	Andrew Moyer
43415910	Samuel Lawrence
97684150	Roy Martinez
14544282	Tracy Robinson
42086742	Carl Carr
67700033	John Cochran Jr.
87272420	Barry Gray
65381629	Paul Fernandez
47144852	Nichole Mason
21729268	Robert Graves
43668294	Michael Kramer
14398185	Keith Wright
26531348	Melanie Thomas
64822957	Gregory Guzman
69896525	Sarah Mills
75903569	Daniel Strickland
44940154	Patricia Miles
34711766	Michael Pineda
96540173	Sierra Gonzalez
69075156	Adam Waters
10480323	James Callahan
96753177	Angela Johnston
67974219	Ashley Day
33477284	Peter Hudson
35645199	Amanda Flores
38280694	Steven Payne
94994944	Julia Garcia
59691550	Erik Brown
40130368	Donna Ryan
91348076	Isaiah Carrillo
52579708	Christopher Young
56249465	Mary Dean
90949081	Jonathan Kane
92295886	Brandon Moran
99997296	Bradley Garner
10761111	Dr. Julia Evans MD
84463702	Wesley Beck
73136590	Kathleen Hernandez
39843159	Natalie Davenport
49022616	Diana Moore
80413075	Sharon Carter
51948318	Carol Mccormick
56059967	Kim Flores
48848487	Karina Williams
55131404	Jeremy Cook
88487203	Bonnie Johnson
53338625	Margaret Jensen
49692659	Sabrina Pittman
76752087	Veronica Forbes
20375829	Mary Roman
10346769	Jacob Olson
16394431	Hailey Jackson
87278501	Wayne Farrell
19579454	Patrick Dixon
77065428	Dr. Tyler Robinson PhD
88017621	David Sanchez
84758667	Michael Reed
75077804	Renee Mccoy
92491629	Robert Waters
68709335	Cheryl Santos
21418709	Logan Wood
51663667	Gregory Turner
93355698	Ryan Smith
90254562	Rebecca Lambert
31174280	Dr. Sandra Murphy
75277104	Isaiah Greer
75832860	Jeffrey Nelson
94879563	Jeffrey Gentry
81528859	Michael Rivera
88736029	Matthew Tapia
79944987	Anthony Wolfe
29756449	Micheal Taylor
62065018	Robert Wagner
42134144	Cristina Walker
84423925	Melissa Conrad
31111715	Scott Smith
31498449	Amanda Smith
63499151	Gabrielle Hall
98708525	Edward Fisher
90328002	Andrew Dixon
49398868	Raymond Hamilton
25838197	Jennifer Brady
75424924	Olivia Wright
71873205	David Robbins
52072208	Mr. Paul Moore MD
63922824	Matthew Scott
67555430	Shannon Calhoun
77964411	Aaron Garcia
21325082	Edwin Shepard
35826824	Robert Hernandez
33456685	Shawn Harris
97442313	Ann Mack
71202260	Holly Johnson
96884508	Kyle Mann
94601483	Andrew Taylor
73105653	Carolyn Johnson
65968180	Barbara Kirby
26229392	Zachary Lopez
40828162	Mary Nguyen
54037379	Julie Weaver
64947503	Eric Miller
21944526	Robert Brooks
43509532	Derrick Taylor
40964070	Joseph Mcclure
34035423	Devon Moore
27037658	Christine Gordon
70508708	Wendy Cook
20255692	Susan Davis
55927855	Mitchell Boyle
76760384	Cheryl Walsh
93099077	Thomas Snyder
22337448	Norma Rubio
14608525	Joe Morales
18162401	Michelle Alexander
48793508	Christine Reid
64703490	Jessica Cole
69538053	Patricia Jones
69328031	Maria Wilson
34576358	Samantha Harmon
30344935	Bradley Ross
77625721	John Fox
91970963	Debra Stevens
90400951	Veronica Moon
19162208	Alexa Bell
70133365	Wendy Luna
32500073	Julian Harris
71625488	David Brown
42895387	Jeremy Clark
54727753	Robert Davis
80282450	Nicholas Sanders
94985490	Benjamin Miller
89019265	Angela Miller
89756467	Rebecca Gonzales
14742374	Aaron Norris
47488474	Jeffery Schmidt
41505983	Jacob Garcia
33861256	Andrew Cummings
28538237	Angela Stanley
85820172	Kirsten Mitchell
79632427	Debra Wheeler
90058520	Craig Hernandez
81683852	David Brown
84444914	Sara Burns
70892888	William Thompson
69061528	Nancy Wilson
51651442	Jeffrey Figueroa
61556267	Justin Mcdowell
58592862	Brianna Mcdonald
11571190	Allen Shepard
71242319	Michael Odom
61595648	Francisco Patterson
46231940	Rebecca Oneill
59780929	Craig Evans
12064687	Karen Welch
55844066	Juan Lewis
33300309	Adam Howard
71385567	Theresa White
53884989	Cameron Gonzalez
66514019	Crystal Vance
90121117	Candace Jones
15365009	Mario Tucker
68767963	Taylor Hicks
18674557	Mr. Eric Butler MD
39794566	Stacey Espinoza
20158014	Jennifer Cameron
42429722	Darryl Reese
21529465	Edward Medina
84515229	Melissa Ramirez
10638136	Elizabeth Gonzalez
19328514	Paul Kelley
94959564	Courtney Hardy
83751381	Kimberly Huerta
59232796	Richard Smith
42292900	Sarah Clay
88898080	Nancy Ortiz
63265728	Tracy Simmons
38901873	Michele Lowery
85846469	Christina Crane
74604215	Timothy Lewis
30381216	David Young
13469605	Amy Taylor
40977834	Kimberly Hernandez
28003590	Lisa Fisher
11271762	Lisa Zimmerman
59392885	Steven Olson
27131370	Francisco Rodriguez
96120220	Jeffrey Sanchez
10116746	Benjamin Wright MD
59147524	Nicholas Santana
87740142	Barry Rivera
29226198	Terry Dennis
82268529	Justin Chavez
68232813	Tanner Taylor
13578681	Keith Franco
86004644	David Nielsen
99139164	Brittany Foster
74465248	Todd Simmons
63314419	Aaron Larson
89758579	Fernando Martinez
79960242	Kelly Scott
70552033	Michael Davidson
86192975	Jennifer Coleman
64091975	Rebecca Thompson
67086849	Christine Perkins DDS
89502714	Laura Rios
10408206	Dr. Melody Anthony
78674811	Amanda Taylor
80165558	David Elliott
19956599	Laura Erickson
84854013	Jacqueline Morales
63349429	Caleb Salinas
90957169	Kenneth West
80874797	Connie Melendez
78043663	William Robinson
75630495	Casey Fisher
13491569	David Parker
83726315	Robert Woodard
36065860	Peter Wilson
33857727	Jessica Mccoy
16930999	Scott Harris
97218814	Steven Castro
83913716	Vincent Davis
60403402	April Fox
86969305	David Bishop
39238132	Henry Cabrera
24964713	Megan Bolton
17918547	Jodi Arnold
58718853	Amy Scott
43428837	Christina Zamora
60445892	Kelly Smith
65302544	Michael Walsh
78425724	Ashley Jones
38787244	Veronica Smith
87754197	Marco Mcdaniel
65738359	Roger Foster
80399009	Raymond Delacruz
32223683	Jason Baker
22809648	Mary Hampton
62384815	Nicole Schmitt
85223009	Dennis Moody
98350998	Pamela Keller
45706000	Jeffrey Sampson
96011840	Tina Reed
39669811	Latoya Nunez
37405072	Martin Thomas
36427236	Alyssa Horn
65121195	Tammie James
83511583	Michelle Richardson
78665124	Christopher George
63160820	Heather Miller
92697333	Amber Cole
69078234	Kathleen Perez
26361269	Michelle Collins
34918852	Bonnie Gould
22050943	Patrick Roberts
96591720	Dr. Angel Brown MD
96913267	Alexander Bailey
28758813	Deborah Collins
66444727	Michael Harris
19474604	Lori Johnson
99813451	Robin Johnson
41761574	Kevin Ray
75278811	Tommy Martinez
72077880	Angela Wallace
42514099	Jose Oliver
47294479	Julia Martinez
64611390	Colin Hampton
45085812	Michelle Jones
65295165	David Reed
30287208	Michael Anderson
92051006	Christopher Ford
26974976	David Carpenter
90989715	Kendra Goodwin
21939103	Melissa Robbins
24224636	Andrew Porter
18409283	Joseph Elliott
84454037	Emma Graham
87581849	Joshua Haley
80621657	Gerald Chang
45992718	James Torres
89163262	Brandi Thomas
17849639	Jeremiah Thompson DDS
45118816	Brittany Thomas
64232247	Jordan Mueller
22561278	Theresa Mercer
96311119	Vanessa Walker
27916877	Jordan Williams
87974951	Jeffrey Castillo
95641241	David Jimenez
34209271	Rebecca Soto
79300704	Kenneth Harris
38250747	Todd Ferguson
20431173	Laura Perez
40404000	Nicholas Santos
85978258	Danielle Lyons
50778537	Justin Thompson
43411631	Leon Lamb
51198718	Shannon Wilson
72579537	Adam Richardson
92596622	Lisa Cooper
40656218	Shawn Short
64528020	Matthew Baxter
60572856	Tina Moore
19201687	Mark Boyle
90644950	Tammy Miller
90473611	Sean Gray
10988649	Patrick Ruiz
18307820	Peggy Green
13071434	Mrs. Julie Adams
47938338	Geoffrey Peterson
34723118	Nathan Rhodes
74792781	Logan Cline
87885878	Ellen Brown
14419864	Laurie White
60652076	Brian Kelly
35678238	Austin Skinner
84782135	Clayton Jacobs
63689982	Andrew Cunningham
19465515	Michael Tanner
99797771	Miss Teresa Townsend
81786492	Robert Griffin
72873392	Danielle Ward
56147817	Christopher Martin
54739365	John Walsh
67976052	Ann Logan
28123895	Donna Reeves
30253836	Sarah Glenn
65310591	Sheila Reynolds
76315234	Aaron Brennan
97147532	Darrell Burns
47310609	Jill Edwards
29769271	Patricia White
65167077	Christopher Jackson
56782311	Sonia Acosta
92504828	Holly Richardson
72379042	Melissa Newton
61144934	Randy Butler
10084979	Wayne Graham
55858854	Sarah Black
88078759	Jeffery Shelton
51543419	Daniel Evans
67307594	Bethany Hayes
13854918	Brian Hickman
90215544	Kelly Douglas
20996039	April Duarte
\.


--
-- Data for Name: Venue; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Venue" (venue_id, type_id, venue_name, capacity) FROM stdin;
102	56	Venue_top	19
103	60	Venue_visit	8
104	57	Venue_prepare	5
105	58	Venue_team	20
106	62	Venue_seven	13
107	57	Venue_inside	15
108	56	Venue_stand	20
109	57	Venue_imagine	11
110	57	Venue_smile	6
111	60	Venue_order	6
112	63	Venue_can	13
113	57	Venue_speech	19
114	60	Venue_reach	10
115	63	Venue_begin	19
116	62	Venue_much	5
117	58	Venue_expert	5
118	57	Venue_son	19
119	59	Venue_bar	13
120	61	Venue_current	19
121	63	Venue_degree	16
\.


--
-- Data for Name: Waitlist; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Waitlist" (waitlist_id, booking_id, venue_id, slot_id, "position", joined_at, promoted_at) FROM stdin;
\.


--
-- Name: Booking_booking_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Booking_booking_id_seq"', 4316, true);


--
-- Name: NotificationList_notification_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."NotificationList_notification_id_seq"', 5, true);


--
-- Name: ResourceType_type_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."ResourceType_type_id_seq"', 63, true);


--
-- Name: TimeSlot_slot_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."TimeSlot_slot_id_seq"', 4696, true);


--
-- Name: Venue_venue_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Venue_venue_id_seq"', 121, true);


--
-- Name: Waitlist_waitlist_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Waitlist_waitlist_id_seq"', 5, true);


--
-- Name: BookingSlot BookingSlot_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."BookingSlot"
    ADD CONSTRAINT "BookingSlot_pkey" PRIMARY KEY (booking_id, slot_id);


--
-- Name: Booking Booking_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Booking"
    ADD CONSTRAINT "Booking_pkey" PRIMARY KEY (booking_id);


--
-- Name: CourseSchedule CourseSchedule_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."CourseSchedule"
    ADD CONSTRAINT "CourseSchedule_pkey" PRIMARY KEY (venue_id, slot_id);


--
-- Name: NotificationList NotificationList_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."NotificationList"
    ADD CONSTRAINT "NotificationList_pkey" PRIMARY KEY (notification_id);


--
-- Name: ResourceType ResourceType_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."ResourceType"
    ADD CONSTRAINT "ResourceType_pkey" PRIMARY KEY (type_id);


--
-- Name: ResourceType ResourceType_type_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."ResourceType"
    ADD CONSTRAINT "ResourceType_type_name_key" UNIQUE (type_name);


--
-- Name: SlotInventory SlotInventory_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."SlotInventory"
    ADD CONSTRAINT "SlotInventory_pkey" PRIMARY KEY (venue_id, slot_id);


--
-- Name: TimeSlot TimeSlot_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."TimeSlot"
    ADD CONSTRAINT "TimeSlot_pkey" PRIMARY KEY (slot_id);


--
-- Name: User User_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."User"
    ADD CONSTRAINT "User_pkey" PRIMARY KEY (user_id);


--
-- Name: Venue Venue_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Venue"
    ADD CONSTRAINT "Venue_pkey" PRIMARY KEY (venue_id);


--
-- Name: Waitlist Waitlist_booking_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT "Waitlist_booking_id_key" UNIQUE (booking_id);


--
-- Name: Waitlist Waitlist_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT "Waitlist_pkey" PRIMARY KEY (waitlist_id);


--
-- Name: TimeSlot slot_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."TimeSlot"
    ADD CONSTRAINT slot_unique UNIQUE (slot_date, start_time);


--
-- Name: Venue venue_unique_name; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Venue"
    ADD CONSTRAINT venue_unique_name UNIQUE (type_id, venue_name);


--
-- Name: Waitlist waitlist_unique_position; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT waitlist_unique_position UNIQUE (venue_id, slot_id, "position") DEFERRABLE;


--
-- Name: booking_user_status_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX booking_user_status_idx ON public."Booking" USING btree (user_id, status);


--
-- Name: booking_venue_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX booking_venue_idx ON public."Booking" USING btree (venue_id);


--
-- Name: bookingslot_slot_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX bookingslot_slot_idx ON public."BookingSlot" USING btree (slot_id);


--
-- Name: notification_user_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX notification_user_idx ON public."NotificationList" USING btree (user_id);


--
-- Name: waitlist_queue_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX waitlist_queue_idx ON public."Waitlist" USING btree (venue_id, slot_id, "position");


--
-- Name: Booking booking_admission_trg; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER booking_admission_trg BEFORE INSERT ON public."Booking" FOR EACH ROW EXECUTE FUNCTION public.booking_admission();


--
-- Name: Booking booking_enqueue_trg; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER booking_enqueue_trg AFTER INSERT ON public."Booking" FOR EACH ROW EXECUTE FUNCTION public.booking_enqueue();


--
-- Name: Booking booking_fill_slots_trg; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER booking_fill_slots_trg AFTER INSERT OR UPDATE OF slot_range ON public."Booking" FOR EACH ROW EXECUTE FUNCTION public.booking_fill_slots();


--
-- Name: Booking booking_group_displace_trg; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER booking_group_displace_trg AFTER INSERT ON public."Booking" FOR EACH ROW EXECUTE FUNCTION public.booking_group_displace();


--
-- Name: Booking booking_status_trg; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER booking_status_trg AFTER UPDATE OF status ON public."Booking" FOR EACH ROW EXECUTE FUNCTION public.booking_after_update();


--
-- Name: BookingSlot BookingSlot_booking_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."BookingSlot"
    ADD CONSTRAINT "BookingSlot_booking_id_fkey" FOREIGN KEY (booking_id) REFERENCES public."Booking"(booking_id);


--
-- Name: BookingSlot BookingSlot_slot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."BookingSlot"
    ADD CONSTRAINT "BookingSlot_slot_id_fkey" FOREIGN KEY (slot_id) REFERENCES public."TimeSlot"(slot_id);


--
-- Name: Booking Booking_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Booking"
    ADD CONSTRAINT "Booking_user_id_fkey" FOREIGN KEY (user_id) REFERENCES public."User"(user_id);


--
-- Name: Booking Booking_venue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Booking"
    ADD CONSTRAINT "Booking_venue_id_fkey" FOREIGN KEY (venue_id) REFERENCES public."Venue"(venue_id);


--
-- Name: CourseSchedule CourseSchedule_slot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."CourseSchedule"
    ADD CONSTRAINT "CourseSchedule_slot_id_fkey" FOREIGN KEY (slot_id) REFERENCES public."TimeSlot"(slot_id);


--
-- Name: CourseSchedule CourseSchedule_venue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."CourseSchedule"
    ADD CONSTRAINT "CourseSchedule_venue_id_fkey" FOREIGN KEY (venue_id) REFERENCES public."Venue"(venue_id);


--
-- Name: NotificationList NotificationList_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."NotificationList"
    ADD CONSTRAINT "NotificationList_user_id_fkey" FOREIGN KEY (user_id) REFERENCES public."User"(user_id);


--
-- Name: NotificationList NotificationList_venue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."NotificationList"
    ADD CONSTRAINT "NotificationList_venue_id_fkey" FOREIGN KEY (venue_id) REFERENCES public."Venue"(venue_id);


--
-- Name: SlotInventory SlotInventory_slot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."SlotInventory"
    ADD CONSTRAINT "SlotInventory_slot_id_fkey" FOREIGN KEY (slot_id) REFERENCES public."TimeSlot"(slot_id);


--
-- Name: SlotInventory SlotInventory_venue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."SlotInventory"
    ADD CONSTRAINT "SlotInventory_venue_id_fkey" FOREIGN KEY (venue_id) REFERENCES public."Venue"(venue_id);


--
-- Name: Venue Venue_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Venue"
    ADD CONSTRAINT "Venue_type_id_fkey" FOREIGN KEY (type_id) REFERENCES public."ResourceType"(type_id);


--
-- Name: Waitlist Waitlist_booking_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT "Waitlist_booking_id_fkey" FOREIGN KEY (booking_id) REFERENCES public."Booking"(booking_id);


--
-- Name: Waitlist Waitlist_slot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT "Waitlist_slot_id_fkey" FOREIGN KEY (slot_id) REFERENCES public."TimeSlot"(slot_id);


--
-- Name: Waitlist Waitlist_venue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public."Waitlist"
    ADD CONSTRAINT "Waitlist_venue_id_fkey" FOREIGN KEY (venue_id) REFERENCES public."Venue"(venue_id);


--
-- PostgreSQL database dump complete
--

\unrestrict WzlxD0StYUqcVLDBBwcvdI9uAM8N5Ois0iJVaaNar3u5SOqqbu82x8EO3UN1iKd

