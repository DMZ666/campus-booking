--
-- PostgreSQL database dump
--

\restrict ZWXbqYP2uCu1tNEEduFYzZgC8D3bjW2NcgC6hCBtXAonbsypXVd91H7T2g6Bbo1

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
2	20230002	6	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 15:00:00")
3	20230003	6	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
4	20230004	6	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
5	20230005	6	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
6	20230006	6	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
8	20230008	6	INDIVIDUAL	\N	Waitlisted	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
9	20230001	5	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-07 09:00:00","2026-12-07 10:30:00")
10	20230002	1	INDIVIDUAL	\N	Confirmed	2026-12-04 11:06:54.801417	["2026-12-08 16:00:00","2026-12-08 17:00:00")
11	20230003	6	INDIVIDUAL	\N	Cancelled	2026-12-04 11:06:54.801417	["2026-12-09 10:00:00","2026-12-09 10:30:00")
12	20230004	4	INDIVIDUAL	\N	Completed	2026-12-04 11:06:54.801417	["2026-12-03 09:00:00","2026-12-03 10:30:00")
13	20230005	6	INDIVIDUAL	\N	Promoted	2026-12-04 11:06:54.801417	["2026-12-09 10:00:00","2026-12-09 10:30:00")
15	00000001	6	GROUP	APPROVED	Confirmed	2026-12-04 11:06:54.801417	["2026-12-11 09:00:00","2026-12-11 11:00:00")
14	20230006	6	INDIVIDUAL	\N	Cancelled	2026-12-04 11:06:54.801417	["2026-12-11 09:30:00","2026-12-11 10:30:00")
1	20230001	6	INDIVIDUAL	\N	Cancelled	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 16:00:00")
7	20230007	6	INDIVIDUAL	\N	Promoted	2026-12-04 11:06:54.801417	["2026-12-07 14:00:00","2026-12-07 14:30:00")
88	95018391	25	INDIVIDUAL	\N	Confirmed	2026-12-04 14:29:09.928193	["2026-12-10 18:30:00","2026-12-10 19:30:00")
33	00000001	6	GROUP	APPROVED	Confirmed	2026-12-04 11:21:02.436272	["2026-12-14 14:00:00","2026-12-14 15:00:00")
32	20230002	6	INDIVIDUAL	\N	Cancelled	2026-12-04 11:21:02.436272	["2026-12-14 14:00:00","2026-12-14 15:00:00")
89	69636371	24	GROUP	APPROVED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-09 14:30:00","2026-12-09 15:30:00")
90	44097398	3	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-12 18:30:00","2026-12-12 20:30:00")
91	97559919	36	GROUP	REJECTED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-08 12:00:00","2026-12-08 12:30:00")
92	83780239	14	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-06 17:30:00","2026-12-06 20:00:00")
93	61781581	21	GROUP	APPROVED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-07 18:00:00","2026-12-07 18:30:00")
94	41394551	15	GROUP	APPROVED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-09 11:00:00","2026-12-09 11:30:00")
95	36666376	7	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-12 17:00:00","2026-12-12 17:30:00")
96	71596653	17	INDIVIDUAL	\N	Confirmed	2026-12-04 14:29:09.928193	["2026-12-10 10:30:00","2026-12-10 13:30:00")
97	77943288	29	GROUP	REJECTED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-12 09:30:00","2026-12-12 10:00:00")
98	20230006	37	GROUP	APPROVED	Confirmed	2026-12-04 14:29:09.928193	["2026-12-12 14:00:00","2026-12-12 14:30:00")
99	20230007	15	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-07 08:00:00","2026-12-07 10:00:00")
100	88769419	23	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-12 17:30:00","2026-12-12 19:30:00")
101	20230007	28	GROUP	REJECTED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-08 10:00:00","2026-12-08 12:00:00")
102	41507618	1	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-06 17:30:00","2026-12-06 18:00:00")
103	20230004	22	INDIVIDUAL	\N	Confirmed	2026-12-04 14:29:09.928193	["2026-12-08 12:30:00","2026-12-08 14:00:00")
104	20230004	15	GROUP	APPROVED	Cancelled	2026-12-04 14:29:09.928193	["2026-12-08 11:00:00","2026-12-08 14:00:00")
105	45848384	27	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-10 11:00:00","2026-12-10 13:30:00")
106	36666376	22	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-09 11:30:00","2026-12-09 12:30:00")
107	44154104	28	INDIVIDUAL	\N	Cancelled	2026-12-04 14:29:09.928193	["2026-12-07 09:00:00","2026-12-07 09:30:00")
108	35956706	37	GROUP	APPROVED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-08 11:00:00","2026-12-08 13:30:00")
109	20230001	8	INDIVIDUAL	\N	Confirmed	2026-12-04 14:30:16.503103	["2026-12-12 17:00:00","2026-12-12 17:30:00")
110	83780239	32	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-07 12:00:00","2026-12-07 15:00:00")
111	60572460	41	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-06 10:00:00","2026-12-06 12:30:00")
112	88769419	25	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-07 10:00:00","2026-12-07 11:30:00")
113	38101371	41	GROUP	REJECTED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 14:00:00","2026-12-09 15:00:00")
114	46422927	24	GROUP	REJECTED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-11 15:00:00","2026-12-11 16:30:00")
115	61236276	12	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-06 08:30:00","2026-12-06 09:30:00")
116	73569296	17	GROUP	APPROVED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 10:00:00","2026-12-09 12:30:00")
117	29423895	40	INDIVIDUAL	\N	Confirmed	2026-12-04 14:30:16.503103	["2026-12-12 14:00:00","2026-12-12 17:00:00")
118	34708185	38	GROUP	APPROVED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-08 11:30:00","2026-12-08 14:30:00")
119	14788709	28	INDIVIDUAL	\N	Confirmed	2026-12-04 14:30:16.503103	["2026-12-11 09:30:00","2026-12-11 10:00:00")
120	62497092	10	GROUP	REJECTED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 17:30:00","2026-12-09 20:00:00")
121	38101371	24	GROUP	APPROVED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 16:00:00","2026-12-09 17:00:00")
122	21482824	3	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-11 17:30:00","2026-12-11 18:00:00")
123	83854474	19	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 12:00:00","2026-12-09 14:30:00")
124	90850764	28	GROUP	REJECTED	Cancelled	2026-12-04 14:30:16.503103	["2026-12-09 18:30:00","2026-12-09 19:00:00")
125	95018391	5	INDIVIDUAL	\N	Cancelled	2026-12-04 14:30:16.503103	["2026-12-06 14:00:00","2026-12-06 14:30:00")
126	74429157	35	GROUP	APPROVED	Confirmed	2026-12-04 14:30:16.503103	["2026-12-11 18:30:00","2026-12-11 20:30:00")
127	13798776	2	INDIVIDUAL	\N	Confirmed	2026-12-04 14:30:16.503103	["2026-12-10 08:30:00","2026-12-10 10:00:00")
\.


--
-- Data for Name: BookingSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."BookingSlot" (booking_id, slot_id) FROM stdin;
1	453
1	469
1	485
1	501
2	453
2	469
3	453
4	453
5	453
6	453
7	453
8	453
9	293
9	309
9	325
10	518
10	534
11	327
12	289
12	305
12	321
13	327
14	313
14	329
15	297
15	313
15	329
15	345
88	600
88	616
89	471
89	487
90	602
90	618
32	460
32	476
33	460
33	476
90	634
90	650
91	390
92	564
92	580
92	596
92	612
92	628
93	581
94	359
95	554
96	344
96	360
96	376
96	392
96	408
96	424
97	314
98	458
99	261
99	277
99	293
99	309
100	570
100	586
100	602
100	618
101	326
101	342
101	358
101	374
102	564
103	406
103	422
103	438
104	358
104	374
104	390
104	406
104	422
104	438
105	360
105	376
105	392
105	408
105	424
106	375
106	391
107	293
108	358
108	374
108	390
108	406
108	422
109	554
110	389
110	405
110	421
110	437
110	453
110	469
111	324
111	340
111	356
111	372
111	388
112	325
112	341
112	357
113	455
113	471
114	489
114	505
114	521
115	276
115	292
116	327
116	343
116	359
116	375
116	391
117	458
117	474
117	490
117	506
117	522
117	538
118	374
118	390
118	406
118	422
118	438
118	454
119	313
120	567
120	583
120	599
120	615
120	631
121	519
121	535
122	569
123	391
123	407
123	423
123	439
123	455
124	599
125	452
126	601
126	617
126	633
126	649
127	280
127	296
127	312
\.


--
-- Data for Name: CourseSchedule; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."CourseSchedule" (venue_id, slot_id, occupied) FROM stdin;
2	259	t
2	275	t
2	291	t
2	307	t
4	452	t
4	468	t
4	484	t
4	500	t
1	218	t
1	281	t
1	323	f
1	105	t
1	522	f
1	58	t
2	529	t
2	103	t
2	649	t
2	537	t
2	676	t
2	65	t
3	230	f
3	231	f
3	709	f
3	208	t
3	455	f
3	416	t
4	268	t
4	654	t
4	662	f
4	572	f
4	378	t
5	436	f
5	470	f
5	444	t
5	253	t
5	694	t
5	410	f
6	397	t
6	612	t
6	535	t
6	60	f
6	29	t
6	156	t
7	505	t
7	476	t
7	277	t
7	383	f
7	72	f
7	425	f
8	746	t
8	536	f
8	231	t
8	325	f
8	295	t
8	478	f
10	614	t
10	129	f
10	447	f
10	255	f
10	32	f
10	249	t
11	613	t
11	203	t
11	346	f
11	299	f
11	236	t
11	258	t
12	78	t
12	499	t
12	746	f
12	180	t
12	415	f
12	668	f
13	615	t
13	160	t
13	114	f
13	190	t
13	777	t
13	719	t
1	651	t
1	503	t
1	527	f
1	215	f
1	13	t
1	433	f
2	182	f
2	647	f
2	83	f
2	764	t
2	359	f
2	473	f
3	41	f
3	468	t
3	33	t
3	477	f
3	352	t
3	217	t
4	328	f
4	511	t
4	370	f
4	211	t
4	713	f
4	428	f
5	5	t
5	374	t
5	614	t
5	708	t
5	702	t
5	57	t
6	618	t
6	204	f
6	205	t
6	632	t
6	503	t
6	594	f
7	603	f
7	163	t
7	271	t
7	92	t
7	107	t
7	709	f
8	247	t
8	490	f
8	307	t
8	162	t
8	498	t
8	591	f
10	559	f
10	213	f
10	471	f
10	224	f
10	715	f
10	477	t
11	103	f
11	58	t
11	557	f
11	403	t
11	611	t
11	265	t
12	737	t
12	397	t
12	81	f
12	334	f
12	66	t
12	650	t
13	665	f
13	668	f
13	285	f
13	19	f
13	772	f
13	703	t
14	175	f
14	354	f
14	543	t
14	614	t
14	664	t
14	41	t
15	163	f
15	444	f
15	143	f
15	695	t
15	260	t
15	437	t
16	467	t
16	608	f
16	321	f
16	16	t
16	469	f
16	551	t
17	568	f
17	598	f
17	122	t
17	237	t
17	374	t
17	125	t
1	570	f
1	740	f
1	494	f
1	704	f
1	132	f
1	124	f
1	330	t
1	161	t
2	685	t
2	568	t
2	481	f
2	226	f
2	170	t
2	733	f
2	228	t
2	33	t
3	750	t
3	113	t
3	247	f
3	513	f
3	558	t
3	250	t
3	695	t
3	538	f
4	264	f
4	750	t
4	388	f
4	802	t
4	543	t
4	489	t
4	187	t
4	577	t
5	59	t
5	314	f
5	4	t
5	238	t
5	395	f
5	476	f
5	640	f
5	696	t
6	646	f
6	578	f
6	569	t
6	471	f
6	33	f
6	258	t
6	769	f
6	425	t
7	368	f
7	349	f
7	758	f
7	189	t
7	408	t
7	473	t
7	622	t
7	554	t
8	335	t
8	280	t
8	468	f
8	26	f
8	350	t
8	690	t
8	554	f
8	218	f
10	136	t
10	673	f
10	664	f
10	457	t
10	514	f
10	346	t
10	627	f
10	199	f
11	433	f
11	604	f
11	657	f
11	637	t
11	444	t
11	683	t
11	267	t
11	351	f
12	418	f
12	590	t
12	679	t
12	663	f
12	175	f
12	20	t
12	167	f
12	390	f
13	516	f
13	268	f
13	495	f
13	450	f
13	605	f
13	497	t
13	729	f
13	583	f
14	711	f
14	535	f
14	725	f
14	48	f
14	613	t
14	134	t
14	745	f
14	596	f
15	732	t
15	421	f
15	98	f
15	680	f
15	141	f
15	253	t
15	147	f
15	517	f
16	115	t
16	4	f
16	447	f
16	237	t
16	454	f
16	195	t
16	525	f
16	709	f
17	90	f
17	545	f
17	231	t
17	610	f
17	244	t
17	739	f
17	667	t
17	194	f
18	450	f
18	616	f
18	143	t
18	508	t
18	341	t
18	370	t
18	580	f
18	291	t
19	212	f
19	1	f
19	287	f
19	219	t
19	568	f
19	230	t
19	380	f
19	530	f
20	644	t
20	547	f
20	402	f
20	537	f
20	605	t
20	320	f
20	153	f
20	664	f
21	106	t
21	545	f
21	563	f
21	695	t
21	183	f
21	322	t
21	505	f
21	675	f
1	426	f
1	338	f
1	225	t
1	678	f
1	340	t
1	606	f
2	699	f
2	257	f
2	582	f
2	616	f
2	53	t
2	308	t
2	439	t
2	670	t
3	624	f
3	106	t
3	42	t
3	104	f
3	38	f
3	372	f
3	216	f
3	756	f
4	470	t
4	785	f
4	127	t
4	181	f
4	600	t
4	567	f
4	570	f
4	286	f
5	252	f
5	604	f
5	172	f
5	781	t
5	425	t
5	642	t
5	735	t
5	438	t
6	652	t
6	320	f
6	169	t
6	409	f
6	672	t
6	755	t
6	197	t
6	305	t
7	379	f
7	69	t
7	456	t
7	223	f
7	87	f
7	200	f
7	179	t
8	108	t
8	101	t
8	188	t
8	510	f
8	756	t
8	609	t
8	165	f
8	722	t
10	653	f
10	141	t
10	711	t
10	297	f
10	22	t
10	422	t
10	69	t
10	703	t
11	437	t
11	40	f
11	116	t
11	566	t
11	246	t
11	92	t
11	647	t
11	371	f
12	604	t
12	380	t
12	516	t
12	124	t
12	689	t
12	386	f
12	10	f
12	627	f
13	388	t
13	637	f
13	222	f
13	66	t
13	428	f
13	1	t
13	707	f
13	378	t
14	431	f
14	308	t
14	419	f
14	144	t
14	248	t
14	151	f
14	77	f
14	311	t
15	328	f
15	374	f
15	239	t
15	548	t
15	13	f
15	790	f
15	602	t
16	202	f
16	692	t
16	427	t
16	104	t
16	32	t
16	373	f
16	591	t
16	79	f
17	681	f
17	724	f
17	105	t
17	277	t
17	611	t
17	620	f
17	119	f
17	787	t
18	471	t
18	538	t
18	522	f
18	159	f
18	720	t
18	594	t
18	29	f
18	420	t
19	334	t
19	733	f
19	104	t
19	346	f
19	632	f
19	32	t
19	311	f
19	307	f
20	481	t
20	731	f
20	740	f
20	179	f
20	773	f
20	230	f
20	353	f
20	20	t
21	698	t
21	254	t
21	88	f
21	376	t
21	536	t
21	429	f
21	300	f
21	399	t
22	247	f
22	714	t
22	213	t
22	249	f
22	193	t
22	733	t
22	661	f
22	446	f
23	666	f
23	397	f
23	86	t
23	149	f
23	238	t
23	418	t
23	475	t
23	455	f
24	303	t
24	746	f
24	141	t
24	4	f
24	338	t
24	532	t
24	605	t
24	328	f
25	337	t
25	275	t
25	288	t
25	332	f
25	233	t
25	494	f
25	90	f
25	495	f
1	82	f
1	686	f
1	168	f
1	343	f
1	553	f
1	418	f
1	576	f
1	109	f
2	77	f
2	241	f
2	100	f
2	254	f
2	723	f
2	123	f
2	98	f
2	644	f
3	694	f
3	484	f
3	389	f
3	681	f
3	536	f
3	415	f
3	28	f
3	57	f
4	768	f
4	314	f
4	451	f
4	100	f
4	3	f
4	71	f
4	226	f
4	498	f
5	703	f
5	687	f
5	108	f
5	733	f
5	84	f
5	307	f
5	170	f
5	204	f
6	316	f
6	476	f
6	163	f
6	512	f
6	725	f
6	793	f
6	446	f
6	339	f
7	23	f
7	370	f
7	426	f
7	538	f
7	528	f
7	551	f
7	732	f
7	763	f
8	137	f
8	657	f
8	368	f
8	336	f
8	105	f
8	192	f
8	357	f
8	170	f
10	662	f
10	684	f
10	210	f
10	379	f
10	773	f
10	567	f
10	52	f
10	107	f
11	545	f
11	296	f
11	477	f
11	624	f
11	171	f
11	170	f
11	753	f
11	503	f
12	336	f
12	760	f
12	143	f
12	662	f
12	327	f
12	130	f
13	633	f
13	764	f
13	251	f
13	656	f
13	110	f
13	333	f
13	342	f
13	655	f
14	620	f
14	568	f
14	316	f
14	317	f
14	296	f
14	589	f
14	528	f
14	383	f
15	129	f
15	450	f
15	37	f
15	641	f
15	305	f
15	449	f
15	227	f
16	627	f
16	671	f
16	153	f
16	205	f
16	578	f
16	647	f
16	228	f
16	407	f
17	317	f
17	24	f
17	711	f
17	677	f
17	226	f
17	102	f
17	67	f
17	17	f
18	698	f
18	462	f
18	154	f
18	602	f
18	661	f
18	326	f
18	55	f
18	205	f
19	473	f
19	757	f
19	116	f
19	260	f
19	111	f
19	407	f
19	420	f
20	476	f
20	604	f
20	72	f
20	199	f
20	600	f
20	522	f
20	424	f
20	91	f
21	199	f
21	475	f
21	771	f
21	487	f
21	277	f
21	92	f
21	706	f
22	394	f
22	787	f
22	476	f
22	808	f
22	263	f
22	527	f
22	610	f
22	454	f
23	561	f
23	598	f
23	496	f
23	352	f
23	497	f
23	75	f
23	461	f
23	184	f
24	599	f
24	27	f
24	582	f
24	26	f
24	796	f
24	319	f
24	480	f
24	148	f
25	491	f
25	623	f
25	473	f
25	545	f
25	594	f
25	742	f
25	240	f
25	629	f
26	437	f
26	464	f
26	574	f
26	268	f
26	544	f
26	398	f
26	457	f
26	230	f
27	562	f
27	170	f
27	148	f
27	597	f
27	66	f
27	73	f
27	512	f
27	691	f
28	376	f
28	416	f
28	472	f
28	708	f
28	64	f
28	81	f
28	443	f
28	281	f
29	391	f
29	750	f
29	473	f
29	633	f
29	197	f
29	629	f
29	570	f
29	432	f
1	524	f
1	482	f
1	235	f
1	648	f
1	483	f
1	463	f
1	763	f
2	134	f
2	634	f
2	290	f
2	178	f
2	738	f
2	375	f
2	706	f
3	214	f
3	761	f
3	153	f
3	574	f
3	701	f
3	495	f
3	139	f
3	204	f
4	55	f
4	535	f
4	273	f
4	209	f
4	395	f
4	159	f
4	131	f
4	398	f
5	177	f
5	402	f
5	424	f
5	734	f
5	728	f
5	161	f
5	335	f
6	106	f
6	753	f
6	597	f
6	735	f
6	358	f
6	253	f
6	300	f
7	485	f
7	517	f
7	77	f
7	468	f
7	587	f
7	230	f
7	789	f
7	252	f
8	538	f
8	376	f
8	88	f
8	385	f
8	417	f
8	67	f
8	346	f
8	428	f
10	4	f
10	287	f
10	787	f
10	153	f
10	320	f
10	500	f
10	785	f
10	730	f
11	257	f
11	243	f
11	314	f
11	228	f
11	204	f
11	245	f
11	311	f
11	608	f
12	349	f
12	670	f
12	183	f
12	119	f
12	714	f
12	616	f
12	28	f
12	168	f
13	715	f
13	265	f
13	407	f
13	574	f
13	369	f
13	508	f
13	658	f
14	763	f
14	805	f
14	374	f
14	250	f
14	497	f
14	530	f
14	178	f
14	663	f
15	465	f
15	595	f
15	638	f
15	408	f
15	196	f
15	166	f
15	404	f
16	662	f
16	243	f
16	456	f
16	474	f
16	78	f
16	182	f
16	751	f
17	280	f
17	688	f
17	7	f
17	79	f
17	656	f
17	275	f
17	268	f
17	334	f
18	222	f
18	323	f
18	64	f
18	764	f
18	651	f
18	224	f
18	507	f
19	108	f
19	180	f
19	202	f
19	339	f
19	391	f
19	141	f
19	171	f
20	384	f
20	746	f
20	641	f
20	480	f
20	717	f
20	357	f
20	207	f
20	106	f
21	182	f
21	38	f
21	402	f
21	523	f
21	512	f
21	560	f
21	671	f
21	451	f
22	563	f
22	264	f
22	768	f
22	258	f
22	757	f
22	578	f
22	133	f
22	68	f
23	689	f
23	519	f
23	517	f
23	378	f
23	582	f
23	126	f
23	465	f
23	501	f
24	418	f
24	107	f
24	638	f
24	132	f
24	694	f
24	658	f
24	700	f
24	287	f
25	528	f
25	703	f
25	583	f
25	601	f
25	649	f
25	458	f
25	503	f
26	701	f
26	723	f
26	106	f
26	36	f
26	395	f
26	535	f
26	558	f
26	541	f
27	367	f
27	376	f
27	657	f
27	432	f
27	101	f
27	744	f
27	453	f
27	30	f
28	751	f
28	496	f
28	193	f
28	431	f
28	710	f
28	369	f
28	189	f
29	416	f
29	78	f
29	688	f
29	242	f
29	129	f
29	32	f
29	388	f
29	512	f
30	311	f
30	72	f
30	600	f
30	234	f
30	664	f
30	295	f
30	560	f
30	596	f
31	613	f
31	384	f
31	633	f
31	277	f
31	247	f
31	412	f
31	337	f
31	506	f
32	573	f
32	246	f
32	354	f
32	691	f
32	716	f
32	89	f
32	360	f
32	310	f
33	722	f
33	119	f
33	532	f
33	323	f
33	452	f
33	305	f
33	437	f
33	283	f
1	531	f
1	439	f
1	217	f
1	22	f
1	567	f
1	713	f
1	721	f
1	198	f
2	718	f
2	25	f
2	534	f
2	246	f
2	92	f
2	581	f
2	45	f
2	309	f
3	370	f
3	95	f
3	251	f
3	199	f
3	581	f
3	790	f
3	802	f
4	528	f
4	736	f
4	607	f
4	751	f
4	490	f
4	198	f
4	249	f
4	698	f
5	644	f
5	99	f
5	181	f
5	661	f
5	499	f
5	608	f
5	280	f
5	744	f
6	111	f
6	114	f
6	802	f
6	751	f
6	765	f
6	57	f
6	172	f
6	345	f
7	756	f
7	181	f
7	222	f
7	343	f
7	614	f
7	300	f
7	644	f
7	272	f
8	327	f
8	177	f
8	492	f
8	729	f
8	540	f
8	720	f
8	291	f
10	112	f
10	571	f
10	393	f
10	566	f
10	66	f
10	404	f
10	694	f
10	37	f
11	76	f
11	508	f
11	77	f
11	661	f
11	602	f
11	358	f
11	472	f
11	356	f
12	464	f
12	414	f
12	179	f
12	504	f
12	370	f
12	551	f
12	82	f
13	701	f
13	675	f
13	308	f
13	463	f
13	778	f
13	559	f
13	173	f
13	766	f
14	521	f
14	556	f
14	489	f
14	547	f
14	541	f
14	658	f
14	479	f
14	691	f
15	632	f
15	405	f
15	646	f
15	717	f
15	134	f
15	157	f
15	154	f
16	51	f
16	657	f
16	354	f
16	725	f
16	331	f
16	312	f
16	618	f
16	191	f
17	481	f
17	178	f
17	165	f
17	448	f
17	501	f
17	345	f
17	161	f
17	309	f
18	625	f
18	235	f
18	533	f
18	730	f
18	411	f
18	125	f
18	232	f
18	23	f
19	176	f
19	234	f
19	106	f
19	194	f
19	328	f
19	338	f
19	21	f
19	79	f
20	168	f
20	315	f
20	203	f
20	90	f
20	331	f
20	633	f
20	587	f
20	346	f
21	323	f
21	414	f
21	354	f
21	378	f
21	244	f
21	375	f
21	211	f
21	687	f
22	524	f
22	138	f
22	348	f
22	207	f
22	773	f
22	162	f
22	601	f
22	665	f
23	157	f
23	521	f
23	676	f
23	618	f
23	594	f
23	646	f
23	164	f
23	160	f
24	517	f
24	761	f
24	698	f
24	250	f
24	526	f
24	495	f
24	719	f
24	640	f
25	372	f
25	733	f
25	188	f
25	653	f
25	362	f
25	46	f
25	604	f
26	324	f
26	475	f
26	494	f
26	443	f
26	578	f
26	211	f
26	392	f
26	745	f
27	235	f
27	506	f
27	197	f
27	745	f
27	413	f
27	202	f
27	359	f
27	586	f
28	693	f
28	486	f
28	149	f
28	137	f
28	594	f
28	440	f
28	197	f
28	244	f
29	214	f
29	578	f
29	604	f
29	765	f
29	96	f
29	165	f
29	634	f
30	540	f
30	720	f
30	213	f
30	294	f
30	613	f
30	526	f
30	785	f
30	83	f
31	545	f
31	262	f
31	515	f
31	561	f
31	540	f
31	698	f
31	765	f
31	731	f
32	36	f
32	245	f
32	767	f
32	211	f
32	808	f
32	333	f
32	133	f
32	602	f
33	250	f
33	789	f
33	426	f
33	734	f
33	712	f
33	209	f
33	749	f
33	388	f
34	94	f
34	493	f
34	553	f
34	201	f
34	348	f
34	800	f
34	738	f
34	597	f
35	316	f
35	216	f
35	330	f
35	497	f
35	3	f
35	658	f
35	507	f
35	72	f
36	653	f
36	771	f
36	189	f
36	94	f
36	656	f
36	639	f
36	21	f
36	485	f
37	221	f
37	181	f
37	389	f
37	678	f
37	498	f
37	639	f
37	328	f
37	466	f
1	352	f
1	741	f
1	727	f
1	502	f
1	111	f
1	121	f
1	521	f
2	430	f
2	304	f
2	255	f
2	110	f
2	51	f
2	327	f
2	292	f
2	501	f
3	219	f
3	753	f
3	39	f
3	205	f
3	744	f
3	350	f
3	382	f
3	222	f
4	544	f
4	23	f
4	109	f
4	503	f
4	618	f
4	673	f
4	142	f
4	206	f
5	715	f
5	203	f
5	340	f
5	522	f
5	461	f
5	727	f
5	356	f
6	321	f
6	648	f
6	26	f
6	67	f
6	598	f
6	287	f
6	68	f
6	674	f
7	731	f
7	761	f
7	57	f
7	123	f
7	513	f
7	221	f
7	56	f
7	389	f
8	683	f
8	322	f
8	695	f
8	3	f
8	459	f
8	323	f
8	582	f
10	265	f
10	414	f
10	583	f
10	55	f
10	760	f
10	78	f
11	585	f
11	556	f
11	405	f
11	53	f
11	623	f
11	446	f
11	435	f
11	763	f
12	113	f
12	543	f
12	364	f
12	683	f
12	295	f
12	664	f
12	23	f
12	782	f
13	677	f
13	288	f
13	283	f
13	5	f
13	377	f
13	512	f
14	204	f
14	727	f
14	206	f
14	755	f
14	96	f
14	329	f
14	441	f
15	186	f
15	386	f
15	99	f
15	204	f
15	333	f
15	523	f
15	650	f
15	354	f
16	475	f
16	540	f
16	275	f
16	222	f
16	680	f
16	3	f
17	157	f
17	518	f
17	580	f
17	630	f
17	113	f
17	332	f
17	469	f
17	483	f
18	519	f
18	623	f
18	51	f
18	188	f
18	677	f
18	95	f
18	262	f
18	2	f
19	503	f
19	644	f
19	672	f
19	617	f
19	494	f
19	213	f
19	699	f
20	478	f
20	75	f
20	249	f
20	243	f
20	648	f
20	69	f
20	385	f
21	753	f
21	245	f
21	40	f
21	540	f
21	457	f
21	170	f
21	725	f
21	565	f
22	52	f
22	560	f
22	503	f
22	499	f
22	719	f
22	723	f
23	175	f
23	690	f
23	576	f
23	525	f
23	706	f
23	1	f
23	628	f
23	213	f
24	73	f
24	426	f
24	404	f
24	119	f
24	393	f
24	71	f
24	113	f
25	96	f
25	252	f
25	388	f
25	77	f
25	312	f
25	791	f
25	39	f
25	659	f
26	486	f
26	192	f
26	637	f
26	69	f
26	243	f
26	529	f
26	105	f
26	70	f
27	731	f
27	329	f
27	99	f
27	421	f
27	762	f
27	314	f
27	553	f
28	205	f
28	633	f
28	255	f
28	312	f
28	456	f
28	192	f
28	655	f
29	35	f
29	243	f
29	711	f
29	343	f
29	500	f
29	737	f
29	77	f
30	534	f
30	26	f
30	587	f
30	223	f
30	140	f
30	649	f
30	527	f
30	25	f
31	695	f
31	278	f
31	502	f
31	5	f
31	215	f
31	710	f
31	160	f
31	362	f
32	429	f
32	434	f
32	529	f
32	519	f
32	642	f
32	804	f
32	748	f
32	154	f
33	716	f
33	489	f
33	259	f
33	808	f
33	252	f
33	757	f
33	665	f
33	210	f
34	276	f
34	6	f
34	262	f
34	23	f
34	761	f
34	298	f
34	373	f
34	681	f
35	105	f
35	610	f
35	189	f
35	276	f
35	481	f
35	351	f
35	56	f
35	88	f
36	30	f
36	433	f
36	62	f
36	496	f
36	423	f
36	88	f
36	296	f
36	183	f
37	671	f
37	30	f
37	141	f
37	695	f
37	683	f
37	579	f
37	59	f
37	652	f
38	375	f
38	132	f
38	540	f
38	571	f
38	344	f
38	74	f
38	210	f
38	535	f
39	227	f
39	249	f
39	639	f
39	107	f
39	457	f
39	339	f
39	597	f
39	45	f
40	238	f
40	265	f
40	30	f
40	463	f
40	38	f
40	285	f
40	568	f
40	324	f
41	625	f
41	673	f
41	246	f
41	244	f
41	399	f
41	409	f
41	395	f
41	639	f
\.


--
-- Data for Name: NotificationList; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."NotificationList" (notification_id, user_id, venue_id, booking_time, venue_name, reason, created_at) FROM stdin;
1	20230006	6	["2026-12-11 09:30:00","2026-12-11 10:30:00")	Seminar Room A	GROUP_DISPLACE	2026-12-04 11:06:54.801417
2	20230005	6	["2026-12-09 10:00:00","2026-12-09 10:30:00")	Seminar Room A	WAITLIST_PROMOTED	2026-12-04 11:06:54.801417
3	20230007	6	["2026-12-07 14:00:00","2026-12-07 14:30:00")	Seminar Room A	WAITLIST_PROMOTED	2026-12-04 11:21:02.436272
4	20230002	6	["2026-12-14 14:00:00","2026-12-14 15:00:00")	Seminar Room A	GROUP_DISPLACE	2026-12-04 11:21:02.436272
\.


--
-- Data for Name: ResourceType; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."ResourceType" (type_id, type_name, duration_limited, course_conflict) FROM stdin;
1	Outdoor Space	t	f
2	Gymnasium	t	f
3	Computer Classroom	t	t
4	Multimedia Classroom	f	t
5	Study Room	f	f
6	Seminar Room	t	f
7	Live Studio	t	f
8	eat	t	f
9	pressure	t	t
10	act	f	t
11	evidence	f	t
12	expect	t	t
13	court	t	t
14	site	f	f
15	own	t	f
16	physical	f	t
17	blue	t	f
18	on	t	t
19	player	f	t
20	across	f	t
21	poor	f	f
22	still	t	f
23	amount	f	t
24	friend	t	t
25	visit	t	f
26	wish	t	f
27	section	f	f
29	analysis	f	f
30	suffer	f	t
31	should	f	t
\.


--
-- Data for Name: SlotInventory; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."SlotInventory" (venue_id, slot_id, booked_count, capacity) FROM stdin;
1	675	0	20
1	198	0	20
1	361	0	20
1	207	0	20
1	594	0	20
1	714	0	20
5	293	1	50
5	309	1	50
5	325	1	50
1	518	1	20
1	534	1	20
4	289	1	100
4	305	1	100
4	321	1	100
6	327	1	6
6	297	6	6
6	313	6	6
6	329	6	6
6	345	6	6
1	277	0	20
1	356	0	20
1	309	0	20
1	498	0	20
2	413	0	40
2	579	0	40
2	369	0	40
2	471	0	40
2	718	0	40
2	526	0	40
2	402	0	40
2	595	0	40
2	666	0	40
2	411	0	40
3	707	0	40
3	680	0	40
3	97	0	40
3	62	0	40
3	729	0	40
6	469	1	6
6	485	0	6
6	501	0	6
6	453	6	6
6	460	6	6
6	476	6	6
3	209	0	40
3	299	0	40
3	694	0	40
3	171	0	40
3	706	0	40
4	260	0	100
4	13	0	100
4	365	0	100
4	248	0	100
4	252	0	100
4	502	0	100
4	213	0	100
4	683	0	100
4	749	0	100
4	545	0	100
5	648	0	50
5	681	0	50
5	486	0	50
5	728	0	50
5	507	0	50
5	402	0	50
5	384	0	50
5	299	0	50
5	586	0	50
5	720	0	50
6	320	0	6
6	472	0	6
6	534	0	6
6	372	0	6
6	87	0	6
6	716	0	6
6	771	0	6
6	424	0	6
6	668	0	6
7	222	0	4
7	270	0	4
7	324	0	4
7	686	0	4
7	719	0	4
7	99	0	4
7	86	0	4
7	73	0	4
7	127	0	4
7	150	0	4
8	424	0	4
8	142	0	4
8	190	0	4
8	574	0	4
8	179	0	4
8	104	0	4
8	331	0	4
8	340	0	4
8	297	0	4
8	293	0	4
10	414	0	6
10	215	0	6
10	572	0	6
10	307	0	6
10	702	0	6
10	41	0	6
10	338	0	6
10	162	0	6
10	428	0	6
10	566	0	6
11	718	0	9
11	384	0	9
11	647	0	9
11	319	0	9
11	768	0	9
11	190	0	9
11	365	0	9
11	413	0	9
11	466	0	9
11	753	0	9
12	723	0	11
12	594	0	11
12	421	0	11
12	696	0	11
12	320	0	11
12	651	0	11
12	771	0	11
12	108	0	11
12	361	0	11
12	699	0	11
13	239	0	15
13	697	0	15
13	167	0	15
13	457	0	15
13	568	0	15
13	434	0	15
13	373	0	15
13	347	0	15
13	259	0	15
13	9	0	15
22	1	0	12
22	2	0	12
1	171	0	20
1	659	0	20
1	196	0	20
1	24	0	20
1	782	0	20
1	418	0	20
1	154	0	20
1	613	0	20
1	769	0	20
1	761	0	20
2	268	0	40
2	535	0	40
2	93	0	40
2	30	0	40
2	477	0	40
2	75	0	40
2	49	0	40
2	749	0	40
2	443	0	40
2	355	0	40
3	376	0	40
3	81	0	40
3	531	0	40
3	168	0	40
3	482	0	40
3	437	0	40
3	323	0	40
3	562	0	40
3	567	0	40
3	3	0	40
4	47	0	100
4	60	0	100
4	594	0	100
4	90	0	100
4	503	0	100
4	187	0	100
4	182	0	100
4	644	0	100
4	734	0	100
4	680	0	100
5	705	0	50
5	426	0	50
5	242	0	50
5	756	0	50
5	427	0	50
5	713	0	50
5	82	0	50
5	677	0	50
5	565	0	50
6	287	0	6
6	187	0	6
6	395	0	6
6	267	0	6
6	676	0	6
6	18	0	6
6	137	0	6
6	591	0	6
6	239	0	6
6	386	0	6
7	650	0	4
7	461	0	4
7	156	0	4
7	568	0	4
7	451	0	4
7	44	0	4
7	322	0	4
7	497	0	4
7	307	0	4
7	361	0	4
8	719	0	4
8	118	0	4
8	326	0	4
8	49	0	4
8	342	0	4
8	503	0	4
8	418	0	4
8	100	0	4
8	440	0	4
10	728	0	6
10	361	0	6
10	32	0	6
10	424	0	6
10	218	0	6
10	291	0	6
10	378	0	6
10	187	0	6
10	142	0	6
10	376	0	6
11	506	0	9
11	320	0	9
11	766	0	9
11	274	0	9
11	102	0	9
11	262	0	9
11	287	0	9
11	199	0	9
11	486	0	9
11	388	0	9
12	650	0	11
12	492	0	11
12	402	0	11
12	170	0	11
12	581	0	11
12	94	0	11
12	45	0	11
12	120	0	11
12	538	0	11
12	311	0	11
13	65	0	15
13	751	0	15
13	154	0	15
13	276	0	15
13	573	0	15
13	281	0	15
13	406	0	15
13	551	0	15
13	36	0	15
13	421	0	15
14	335	0	8
14	568	0	8
14	266	0	8
14	478	0	8
14	365	0	8
14	804	0	8
14	479	0	8
14	756	0	8
14	781	0	8
14	512	0	8
15	416	0	5
15	782	0	5
15	2	0	5
15	468	0	5
15	366	0	5
15	667	0	5
15	392	0	5
15	214	0	5
15	754	0	5
15	746	0	5
16	742	0	11
16	468	0	11
16	761	0	11
16	282	0	11
16	511	0	11
16	268	0	11
16	393	0	11
16	351	0	11
16	269	0	11
16	15	0	11
17	341	0	8
17	532	0	8
17	372	0	8
17	50	0	8
17	474	0	8
17	288	0	8
17	69	0	8
17	220	0	8
17	352	0	8
17	377	0	8
22	3	0	12
22	4	0	12
22	5	0	12
22	6	0	12
22	7	0	12
22	8	0	12
22	9	0	12
22	10	0	12
1	1	0	20
1	2	0	20
1	3	0	20
1	4	0	20
1	5	0	20
1	6	0	20
1	7	0	20
1	8	0	20
1	9	0	20
1	10	0	20
1	11	0	20
1	12	0	20
1	13	0	20
1	14	0	20
1	15	0	20
1	16	0	20
1	17	0	20
1	18	0	20
1	19	0	20
1	20	0	20
1	21	0	20
1	22	0	20
1	23	0	20
1	25	0	20
1	26	0	20
1	27	0	20
1	28	0	20
1	29	0	20
1	30	0	20
1	31	0	20
1	32	0	20
1	33	0	20
1	34	0	20
1	35	0	20
1	36	0	20
1	37	0	20
1	38	0	20
1	39	0	20
1	40	0	20
1	41	0	20
1	42	0	20
1	43	0	20
1	44	0	20
1	45	0	20
1	46	0	20
1	47	0	20
1	48	0	20
1	49	0	20
1	50	0	20
1	51	0	20
1	52	0	20
1	53	0	20
1	54	0	20
1	55	0	20
1	56	0	20
1	57	0	20
1	58	0	20
1	59	0	20
1	60	0	20
1	61	0	20
1	62	0	20
1	63	0	20
1	64	0	20
1	65	0	20
1	66	0	20
1	67	0	20
1	68	0	20
1	69	0	20
1	70	0	20
1	71	0	20
1	72	0	20
1	73	0	20
1	74	0	20
1	75	0	20
1	76	0	20
1	77	0	20
1	78	0	20
1	79	0	20
1	80	0	20
1	81	0	20
1	82	0	20
1	83	0	20
1	84	0	20
1	85	0	20
1	86	0	20
1	87	0	20
1	88	0	20
1	89	0	20
1	90	0	20
1	91	0	20
1	92	0	20
1	93	0	20
1	94	0	20
1	95	0	20
1	96	0	20
1	97	0	20
1	98	0	20
1	99	0	20
1	100	0	20
1	101	0	20
1	102	0	20
1	103	0	20
1	104	0	20
1	105	0	20
1	106	0	20
1	107	0	20
1	108	0	20
1	109	0	20
1	110	0	20
1	111	0	20
1	112	0	20
1	113	0	20
1	114	0	20
1	115	0	20
1	116	0	20
1	117	0	20
1	118	0	20
1	119	0	20
1	120	0	20
1	121	0	20
1	122	0	20
1	123	0	20
1	124	0	20
1	125	0	20
1	126	0	20
1	127	0	20
1	128	0	20
1	129	0	20
1	130	0	20
1	131	0	20
1	132	0	20
1	133	0	20
1	134	0	20
1	135	0	20
1	136	0	20
1	137	0	20
1	138	0	20
1	139	0	20
1	140	0	20
1	141	0	20
1	142	0	20
1	143	0	20
1	144	0	20
1	145	0	20
1	146	0	20
1	147	0	20
1	148	0	20
1	149	0	20
1	150	0	20
1	151	0	20
1	152	0	20
1	153	0	20
1	155	0	20
1	156	0	20
1	157	0	20
1	158	0	20
1	159	0	20
1	160	0	20
1	161	0	20
1	162	0	20
1	163	0	20
1	164	0	20
1	165	0	20
1	166	0	20
1	167	0	20
1	168	0	20
1	169	0	20
1	170	0	20
1	172	0	20
1	173	0	20
1	174	0	20
1	175	0	20
1	176	0	20
1	177	0	20
1	178	0	20
1	179	0	20
1	180	0	20
1	181	0	20
1	182	0	20
1	183	0	20
1	184	0	20
1	185	0	20
1	186	0	20
1	187	0	20
1	188	0	20
1	189	0	20
1	190	0	20
1	191	0	20
1	192	0	20
1	193	0	20
1	194	0	20
1	195	0	20
1	197	0	20
1	199	0	20
1	200	0	20
1	201	0	20
1	202	0	20
1	203	0	20
1	204	0	20
1	205	0	20
1	206	0	20
1	208	0	20
1	209	0	20
1	210	0	20
1	211	0	20
1	212	0	20
1	213	0	20
1	214	0	20
1	215	0	20
1	216	0	20
1	217	0	20
1	218	0	20
1	219	0	20
1	220	0	20
1	221	0	20
1	222	0	20
1	223	0	20
1	224	0	20
1	225	0	20
1	226	0	20
1	227	0	20
1	228	0	20
1	229	0	20
1	230	0	20
1	231	0	20
1	232	0	20
1	233	0	20
1	234	0	20
1	235	0	20
1	236	0	20
1	237	0	20
1	238	0	20
1	239	0	20
1	240	0	20
1	241	0	20
1	242	0	20
1	243	0	20
1	244	0	20
1	245	0	20
1	246	0	20
1	247	0	20
1	248	0	20
1	249	0	20
1	250	0	20
1	251	0	20
1	252	0	20
1	253	0	20
1	254	0	20
1	255	0	20
1	256	0	20
1	257	0	20
1	258	0	20
1	259	0	20
1	260	0	20
1	261	0	20
1	262	0	20
1	263	0	20
1	264	0	20
1	265	0	20
1	266	0	20
1	267	0	20
1	268	0	20
1	269	0	20
1	270	0	20
1	271	0	20
1	272	0	20
1	273	0	20
1	274	0	20
1	275	0	20
1	276	0	20
1	278	0	20
1	279	0	20
1	280	0	20
1	281	0	20
1	282	0	20
1	283	0	20
1	284	0	20
1	285	0	20
1	286	0	20
1	287	0	20
1	288	0	20
1	289	0	20
1	290	0	20
1	291	0	20
1	292	0	20
1	293	0	20
1	294	0	20
1	295	0	20
1	296	0	20
1	297	0	20
1	298	0	20
1	299	0	20
1	300	0	20
1	301	0	20
1	302	0	20
1	303	0	20
1	304	0	20
1	305	0	20
1	306	0	20
1	307	0	20
1	308	0	20
1	310	0	20
1	311	0	20
1	312	0	20
1	313	0	20
1	314	0	20
1	315	0	20
1	316	0	20
1	317	0	20
1	318	0	20
1	319	0	20
1	320	0	20
1	321	0	20
1	322	0	20
1	323	0	20
1	324	0	20
1	325	0	20
1	326	0	20
1	327	0	20
1	328	0	20
1	329	0	20
1	330	0	20
1	331	0	20
1	332	0	20
1	333	0	20
1	334	0	20
1	335	0	20
1	336	0	20
1	337	0	20
1	338	0	20
1	339	0	20
1	340	0	20
1	341	0	20
1	342	0	20
1	343	0	20
1	344	0	20
1	345	0	20
1	346	0	20
1	347	0	20
1	348	0	20
1	349	0	20
1	350	0	20
1	351	0	20
1	352	0	20
1	353	0	20
1	354	0	20
1	355	0	20
1	357	0	20
1	358	0	20
1	359	0	20
1	360	0	20
1	362	0	20
1	363	0	20
1	364	0	20
1	365	0	20
1	366	0	20
1	367	0	20
1	368	0	20
1	369	0	20
1	370	0	20
1	371	0	20
1	372	0	20
1	373	0	20
1	374	0	20
1	375	0	20
1	376	0	20
1	377	0	20
1	378	0	20
1	379	0	20
1	380	0	20
1	381	0	20
1	382	0	20
1	383	0	20
1	384	0	20
1	385	0	20
1	386	0	20
1	387	0	20
1	388	0	20
1	389	0	20
1	390	0	20
1	391	0	20
1	392	0	20
1	393	0	20
1	394	0	20
1	395	0	20
1	396	0	20
1	397	0	20
1	398	0	20
1	399	0	20
1	400	0	20
1	401	0	20
1	402	0	20
1	403	0	20
1	404	0	20
1	405	0	20
1	406	0	20
1	407	0	20
1	408	0	20
1	409	0	20
1	410	0	20
1	411	0	20
1	412	0	20
1	413	0	20
1	414	0	20
1	415	0	20
1	416	0	20
1	417	0	20
1	419	0	20
1	420	0	20
1	421	0	20
1	422	0	20
1	423	0	20
1	424	0	20
1	425	0	20
1	426	0	20
1	427	0	20
1	428	0	20
1	429	0	20
1	430	0	20
1	431	0	20
1	432	0	20
1	433	0	20
1	434	0	20
1	435	0	20
1	436	0	20
1	437	0	20
1	438	0	20
1	439	0	20
1	440	0	20
1	441	0	20
1	442	0	20
1	443	0	20
1	444	0	20
1	445	0	20
1	446	0	20
1	447	0	20
1	448	0	20
1	449	0	20
1	450	0	20
1	451	0	20
1	452	0	20
1	453	0	20
1	454	0	20
1	455	0	20
1	456	0	20
1	457	0	20
1	458	0	20
1	459	0	20
1	460	0	20
1	461	0	20
1	462	0	20
1	463	0	20
1	464	0	20
1	465	0	20
1	466	0	20
1	467	0	20
1	468	0	20
1	469	0	20
1	470	0	20
1	471	0	20
1	472	0	20
1	473	0	20
1	474	0	20
1	475	0	20
1	476	0	20
1	477	0	20
1	478	0	20
1	479	0	20
1	480	0	20
1	481	0	20
1	482	0	20
1	483	0	20
1	484	0	20
1	485	0	20
1	486	0	20
1	487	0	20
1	488	0	20
1	489	0	20
1	490	0	20
1	491	0	20
1	492	0	20
1	493	0	20
1	494	0	20
1	495	0	20
1	496	0	20
1	497	0	20
1	499	0	20
1	500	0	20
1	501	0	20
1	502	0	20
1	503	0	20
1	504	0	20
1	505	0	20
1	506	0	20
1	507	0	20
1	508	0	20
1	509	0	20
1	510	0	20
1	511	0	20
1	512	0	20
1	513	0	20
1	514	0	20
1	515	0	20
1	516	0	20
1	517	0	20
1	519	0	20
1	520	0	20
1	521	0	20
1	522	0	20
1	523	0	20
1	524	0	20
1	525	0	20
1	526	0	20
1	527	0	20
1	528	0	20
1	529	0	20
1	530	0	20
1	531	0	20
1	532	0	20
1	533	0	20
1	535	0	20
1	536	0	20
1	537	0	20
1	538	0	20
1	539	0	20
1	540	0	20
1	541	0	20
1	542	0	20
1	543	0	20
1	544	0	20
1	545	0	20
1	546	0	20
1	547	0	20
1	548	0	20
1	549	0	20
1	550	0	20
1	551	0	20
1	552	0	20
1	553	0	20
1	554	0	20
1	555	0	20
1	556	0	20
1	557	0	20
1	558	0	20
1	559	0	20
1	560	0	20
1	561	0	20
1	562	0	20
1	563	0	20
1	564	0	20
1	565	0	20
1	566	0	20
1	567	0	20
1	568	0	20
1	569	0	20
1	570	0	20
1	571	0	20
1	572	0	20
1	573	0	20
1	574	0	20
1	575	0	20
1	576	0	20
1	577	0	20
1	578	0	20
1	579	0	20
1	580	0	20
1	581	0	20
1	582	0	20
1	583	0	20
1	584	0	20
1	585	0	20
1	586	0	20
1	587	0	20
1	588	0	20
1	589	0	20
1	590	0	20
1	591	0	20
1	592	0	20
1	593	0	20
1	595	0	20
1	596	0	20
1	597	0	20
1	598	0	20
1	599	0	20
1	600	0	20
1	601	0	20
1	602	0	20
1	603	0	20
1	604	0	20
1	605	0	20
1	606	0	20
1	607	0	20
1	608	0	20
1	609	0	20
1	610	0	20
1	611	0	20
1	612	0	20
1	614	0	20
1	615	0	20
1	616	0	20
1	617	0	20
1	618	0	20
1	619	0	20
1	620	0	20
1	621	0	20
1	622	0	20
1	623	0	20
1	624	0	20
1	625	0	20
1	626	0	20
1	627	0	20
1	628	0	20
1	629	0	20
1	630	0	20
1	631	0	20
1	632	0	20
1	633	0	20
1	634	0	20
1	635	0	20
1	636	0	20
1	637	0	20
1	638	0	20
1	639	0	20
1	640	0	20
1	641	0	20
1	642	0	20
1	643	0	20
1	644	0	20
1	645	0	20
1	646	0	20
1	647	0	20
1	648	0	20
1	649	0	20
1	650	0	20
1	651	0	20
1	652	0	20
1	653	0	20
1	654	0	20
1	655	0	20
1	656	0	20
1	657	0	20
1	658	0	20
1	660	0	20
1	661	0	20
1	662	0	20
1	663	0	20
1	664	0	20
1	665	0	20
1	666	0	20
1	667	0	20
1	668	0	20
1	669	0	20
1	670	0	20
1	671	0	20
1	672	0	20
1	673	0	20
1	674	0	20
1	676	0	20
1	677	0	20
1	678	0	20
1	679	0	20
1	680	0	20
1	681	0	20
1	682	0	20
1	683	0	20
1	684	0	20
1	685	0	20
1	686	0	20
1	687	0	20
1	688	0	20
1	689	0	20
1	690	0	20
1	691	0	20
1	692	0	20
1	693	0	20
1	694	0	20
1	695	0	20
1	696	0	20
1	697	0	20
1	698	0	20
1	699	0	20
1	700	0	20
1	701	0	20
1	702	0	20
1	703	0	20
1	704	0	20
1	705	0	20
1	706	0	20
1	707	0	20
1	708	0	20
1	709	0	20
1	710	0	20
1	711	0	20
1	712	0	20
1	713	0	20
1	715	0	20
1	716	0	20
1	717	0	20
1	718	0	20
1	719	0	20
1	720	0	20
1	721	0	20
1	722	0	20
1	723	0	20
1	724	0	20
1	725	0	20
1	726	0	20
1	727	0	20
1	728	0	20
1	729	0	20
1	730	0	20
1	731	0	20
1	732	0	20
1	733	0	20
1	734	0	20
1	735	0	20
1	736	0	20
1	737	0	20
1	738	0	20
1	739	0	20
1	740	0	20
1	741	0	20
1	742	0	20
1	743	0	20
1	744	0	20
1	745	0	20
1	746	0	20
1	747	0	20
1	748	0	20
1	749	0	20
1	750	0	20
1	751	0	20
1	752	0	20
1	753	0	20
1	754	0	20
1	755	0	20
1	756	0	20
1	757	0	20
1	758	0	20
1	759	0	20
1	760	0	20
1	762	0	20
1	763	0	20
1	764	0	20
1	765	0	20
1	766	0	20
1	767	0	20
1	768	0	20
1	771	0	20
1	772	0	20
1	773	0	20
1	775	0	20
1	777	0	20
1	778	0	20
1	781	0	20
1	784	0	20
1	785	0	20
1	787	0	20
1	788	0	20
1	789	0	20
1	790	0	20
1	791	0	20
1	793	0	20
1	796	0	20
1	800	0	20
1	802	0	20
1	803	0	20
1	804	0	20
1	805	0	20
1	808	0	20
2	1	0	40
2	2	0	40
2	3	0	40
2	4	0	40
2	5	0	40
2	6	0	40
2	7	0	40
2	8	0	40
2	9	0	40
2	10	0	40
2	11	0	40
2	12	0	40
2	13	0	40
2	14	0	40
2	15	0	40
2	16	0	40
2	17	0	40
2	18	0	40
2	19	0	40
2	20	0	40
2	21	0	40
2	22	0	40
2	23	0	40
2	24	0	40
2	25	0	40
2	26	0	40
2	27	0	40
2	28	0	40
2	29	0	40
2	31	0	40
2	32	0	40
2	33	0	40
2	34	0	40
2	35	0	40
2	36	0	40
2	37	0	40
2	38	0	40
2	39	0	40
2	40	0	40
2	41	0	40
2	42	0	40
2	43	0	40
2	44	0	40
2	45	0	40
2	46	0	40
2	47	0	40
2	48	0	40
2	50	0	40
2	51	0	40
2	52	0	40
2	53	0	40
2	54	0	40
2	55	0	40
2	56	0	40
2	57	0	40
2	58	0	40
2	59	0	40
2	60	0	40
2	61	0	40
2	62	0	40
2	63	0	40
2	64	0	40
2	65	0	40
2	66	0	40
2	67	0	40
2	68	0	40
2	69	0	40
2	70	0	40
2	71	0	40
2	72	0	40
2	73	0	40
2	74	0	40
2	76	0	40
2	77	0	40
2	78	0	40
2	79	0	40
2	80	0	40
2	81	0	40
2	82	0	40
2	83	0	40
2	84	0	40
2	85	0	40
2	86	0	40
2	87	0	40
2	88	0	40
2	89	0	40
2	90	0	40
2	91	0	40
2	92	0	40
2	94	0	40
2	95	0	40
2	96	0	40
2	97	0	40
2	98	0	40
2	99	0	40
2	100	0	40
2	101	0	40
2	102	0	40
2	103	0	40
2	104	0	40
2	105	0	40
2	106	0	40
2	107	0	40
2	108	0	40
2	109	0	40
2	110	0	40
2	111	0	40
2	112	0	40
2	113	0	40
2	114	0	40
2	115	0	40
2	116	0	40
2	117	0	40
2	118	0	40
2	119	0	40
2	120	0	40
2	121	0	40
2	122	0	40
2	123	0	40
2	124	0	40
2	125	0	40
2	126	0	40
2	127	0	40
2	128	0	40
2	129	0	40
2	130	0	40
2	131	0	40
2	132	0	40
2	133	0	40
2	134	0	40
2	135	0	40
2	136	0	40
2	137	0	40
2	138	0	40
2	139	0	40
2	140	0	40
2	141	0	40
2	142	0	40
2	143	0	40
2	144	0	40
2	145	0	40
2	146	0	40
2	147	0	40
2	148	0	40
2	149	0	40
2	150	0	40
2	151	0	40
2	152	0	40
2	153	0	40
2	154	0	40
2	155	0	40
2	156	0	40
2	157	0	40
2	158	0	40
2	159	0	40
2	160	0	40
2	161	0	40
2	162	0	40
2	163	0	40
2	164	0	40
2	165	0	40
2	166	0	40
2	167	0	40
2	168	0	40
2	169	0	40
2	170	0	40
2	171	0	40
2	172	0	40
2	173	0	40
2	174	0	40
2	175	0	40
2	176	0	40
2	177	0	40
2	178	0	40
2	179	0	40
2	180	0	40
2	181	0	40
2	182	0	40
2	183	0	40
2	184	0	40
2	185	0	40
2	186	0	40
2	187	0	40
2	188	0	40
2	189	0	40
2	190	0	40
2	191	0	40
2	192	0	40
2	193	0	40
2	194	0	40
2	195	0	40
2	196	0	40
2	197	0	40
2	198	0	40
2	199	0	40
2	200	0	40
2	201	0	40
2	202	0	40
2	203	0	40
2	204	0	40
2	205	0	40
2	206	0	40
2	207	0	40
2	208	0	40
2	209	0	40
2	210	0	40
2	211	0	40
2	212	0	40
2	213	0	40
2	214	0	40
2	215	0	40
2	216	0	40
2	217	0	40
2	218	0	40
2	219	0	40
2	220	0	40
2	221	0	40
2	222	0	40
2	223	0	40
2	224	0	40
2	225	0	40
2	226	0	40
2	227	0	40
2	228	0	40
2	229	0	40
2	230	0	40
2	231	0	40
2	232	0	40
2	233	0	40
2	234	0	40
2	235	0	40
2	236	0	40
2	237	0	40
2	238	0	40
2	239	0	40
2	240	0	40
2	241	0	40
2	242	0	40
2	243	0	40
2	244	0	40
2	245	0	40
2	246	0	40
2	247	0	40
2	248	0	40
2	249	0	40
2	250	0	40
2	251	0	40
2	252	0	40
2	253	0	40
2	254	0	40
2	255	0	40
2	256	0	40
2	257	0	40
2	258	0	40
2	259	0	40
2	260	0	40
2	261	0	40
2	262	0	40
2	263	0	40
2	264	0	40
2	265	0	40
2	266	0	40
2	267	0	40
2	269	0	40
2	270	0	40
2	271	0	40
2	272	0	40
2	273	0	40
2	274	0	40
2	275	0	40
2	276	0	40
2	277	0	40
2	278	0	40
2	279	0	40
2	281	0	40
2	282	0	40
2	283	0	40
2	284	0	40
2	285	0	40
2	286	0	40
2	287	0	40
2	288	0	40
2	289	0	40
2	290	0	40
2	291	0	40
2	292	0	40
2	293	0	40
2	294	0	40
2	295	0	40
2	297	0	40
2	298	0	40
2	299	0	40
2	300	0	40
2	301	0	40
2	302	0	40
2	303	0	40
2	304	0	40
2	305	0	40
2	306	0	40
2	307	0	40
2	308	0	40
2	309	0	40
2	310	0	40
2	311	0	40
2	313	0	40
2	314	0	40
2	315	0	40
2	316	0	40
2	317	0	40
2	318	0	40
2	319	0	40
2	320	0	40
2	321	0	40
2	322	0	40
2	323	0	40
2	324	0	40
2	325	0	40
2	326	0	40
2	327	0	40
2	328	0	40
2	329	0	40
2	330	0	40
2	331	0	40
2	332	0	40
2	333	0	40
2	334	0	40
2	335	0	40
2	336	0	40
2	337	0	40
2	338	0	40
2	339	0	40
2	340	0	40
2	341	0	40
2	342	0	40
2	343	0	40
2	344	0	40
2	345	0	40
2	346	0	40
2	347	0	40
2	348	0	40
2	349	0	40
2	350	0	40
2	351	0	40
2	352	0	40
2	353	0	40
2	354	0	40
2	356	0	40
2	357	0	40
2	358	0	40
2	359	0	40
2	360	0	40
2	361	0	40
2	362	0	40
2	363	0	40
2	364	0	40
2	365	0	40
2	366	0	40
2	367	0	40
2	368	0	40
2	370	0	40
2	371	0	40
2	372	0	40
2	373	0	40
2	374	0	40
2	375	0	40
2	376	0	40
2	377	0	40
2	378	0	40
2	379	0	40
2	380	0	40
2	381	0	40
2	382	0	40
2	383	0	40
2	384	0	40
2	385	0	40
2	386	0	40
2	387	0	40
2	388	0	40
2	389	0	40
2	390	0	40
2	391	0	40
2	392	0	40
2	393	0	40
2	394	0	40
2	395	0	40
2	396	0	40
2	397	0	40
2	398	0	40
2	399	0	40
2	400	0	40
2	401	0	40
2	403	0	40
2	404	0	40
2	405	0	40
2	406	0	40
2	407	0	40
2	408	0	40
2	409	0	40
2	410	0	40
2	412	0	40
2	414	0	40
2	415	0	40
2	416	0	40
2	417	0	40
2	418	0	40
2	419	0	40
2	420	0	40
2	421	0	40
2	422	0	40
2	423	0	40
2	424	0	40
2	425	0	40
2	426	0	40
2	427	0	40
2	428	0	40
2	429	0	40
2	430	0	40
2	431	0	40
2	432	0	40
2	433	0	40
2	434	0	40
2	435	0	40
2	436	0	40
2	437	0	40
2	438	0	40
2	439	0	40
2	440	0	40
2	441	0	40
2	442	0	40
2	444	0	40
2	445	0	40
2	446	0	40
2	447	0	40
2	448	0	40
2	449	0	40
2	450	0	40
2	451	0	40
2	452	0	40
2	453	0	40
2	454	0	40
2	455	0	40
2	456	0	40
2	457	0	40
2	458	0	40
2	459	0	40
2	460	0	40
2	461	0	40
2	462	0	40
2	463	0	40
2	464	0	40
2	465	0	40
2	466	0	40
2	467	0	40
2	468	0	40
2	469	0	40
2	470	0	40
2	472	0	40
2	473	0	40
2	474	0	40
2	475	0	40
2	476	0	40
2	478	0	40
2	479	0	40
2	480	0	40
2	481	0	40
2	482	0	40
2	483	0	40
2	484	0	40
2	485	0	40
2	486	0	40
2	487	0	40
2	488	0	40
2	489	0	40
2	490	0	40
2	491	0	40
2	492	0	40
2	493	0	40
2	494	0	40
2	495	0	40
2	496	0	40
2	497	0	40
2	498	0	40
2	499	0	40
2	500	0	40
2	501	0	40
2	502	0	40
2	503	0	40
2	504	0	40
2	505	0	40
2	506	0	40
2	507	0	40
2	508	0	40
2	509	0	40
2	510	0	40
2	511	0	40
2	512	0	40
2	513	0	40
2	514	0	40
2	515	0	40
2	516	0	40
2	517	0	40
2	518	0	40
2	519	0	40
2	520	0	40
2	521	0	40
2	522	0	40
2	523	0	40
2	524	0	40
2	525	0	40
2	527	0	40
2	528	0	40
2	529	0	40
2	530	0	40
2	531	0	40
2	532	0	40
2	533	0	40
2	534	0	40
2	536	0	40
2	537	0	40
2	538	0	40
2	539	0	40
2	540	0	40
2	541	0	40
2	542	0	40
2	543	0	40
2	544	0	40
2	545	0	40
2	546	0	40
2	547	0	40
2	548	0	40
2	549	0	40
2	550	0	40
2	551	0	40
2	552	0	40
2	553	0	40
2	554	0	40
2	555	0	40
2	556	0	40
2	557	0	40
2	558	0	40
2	559	0	40
2	560	0	40
2	561	0	40
2	562	0	40
2	563	0	40
2	564	0	40
2	565	0	40
2	566	0	40
2	567	0	40
2	568	0	40
2	569	0	40
2	570	0	40
2	571	0	40
2	572	0	40
2	573	0	40
2	574	0	40
2	575	0	40
2	576	0	40
2	577	0	40
2	578	0	40
2	580	0	40
2	581	0	40
2	582	0	40
2	583	0	40
2	584	0	40
2	585	0	40
2	586	0	40
2	587	0	40
2	588	0	40
2	589	0	40
2	590	0	40
2	591	0	40
2	592	0	40
2	593	0	40
2	594	0	40
2	596	0	40
2	597	0	40
2	598	0	40
2	599	0	40
2	600	0	40
2	601	0	40
2	602	0	40
2	603	0	40
2	604	0	40
2	605	0	40
2	606	0	40
2	607	0	40
2	608	0	40
2	609	0	40
2	610	0	40
2	611	0	40
2	612	0	40
2	613	0	40
2	614	0	40
2	615	0	40
2	616	0	40
2	617	0	40
2	618	0	40
2	619	0	40
2	620	0	40
2	621	0	40
2	622	0	40
2	623	0	40
2	624	0	40
2	625	0	40
2	626	0	40
2	627	0	40
2	628	0	40
2	629	0	40
2	630	0	40
2	631	0	40
2	632	0	40
2	633	0	40
2	634	0	40
2	635	0	40
2	636	0	40
2	637	0	40
2	638	0	40
2	639	0	40
2	640	0	40
2	641	0	40
2	642	0	40
2	643	0	40
2	644	0	40
2	645	0	40
2	646	0	40
2	647	0	40
2	648	0	40
2	649	0	40
2	650	0	40
2	651	0	40
2	652	0	40
2	653	0	40
2	654	0	40
2	655	0	40
2	656	0	40
2	657	0	40
2	658	0	40
2	659	0	40
2	660	0	40
2	661	0	40
2	662	0	40
2	663	0	40
2	664	0	40
2	665	0	40
2	667	0	40
2	668	0	40
2	669	0	40
2	670	0	40
2	671	0	40
2	672	0	40
2	673	0	40
2	674	0	40
2	675	0	40
2	676	0	40
2	677	0	40
2	678	0	40
2	679	0	40
2	680	0	40
2	681	0	40
2	682	0	40
2	683	0	40
2	684	0	40
2	685	0	40
2	686	0	40
2	687	0	40
2	688	0	40
2	689	0	40
2	690	0	40
2	691	0	40
2	692	0	40
2	693	0	40
2	694	0	40
2	695	0	40
2	696	0	40
2	697	0	40
2	698	0	40
2	699	0	40
2	700	0	40
2	701	0	40
2	702	0	40
2	703	0	40
2	704	0	40
2	705	0	40
2	706	0	40
2	707	0	40
2	708	0	40
2	709	0	40
2	710	0	40
2	711	0	40
2	712	0	40
2	713	0	40
2	714	0	40
2	715	0	40
2	716	0	40
2	717	0	40
2	719	0	40
2	720	0	40
2	721	0	40
2	722	0	40
2	723	0	40
2	724	0	40
2	725	0	40
2	726	0	40
2	727	0	40
2	728	0	40
2	729	0	40
2	730	0	40
2	731	0	40
2	732	0	40
2	733	0	40
2	734	0	40
2	735	0	40
2	736	0	40
2	737	0	40
2	738	0	40
2	739	0	40
2	740	0	40
2	741	0	40
2	742	0	40
2	743	0	40
2	744	0	40
2	745	0	40
2	746	0	40
2	747	0	40
2	748	0	40
2	750	0	40
2	751	0	40
2	752	0	40
2	753	0	40
2	754	0	40
2	755	0	40
2	756	0	40
2	757	0	40
2	758	0	40
2	759	0	40
2	760	0	40
2	761	0	40
2	762	0	40
2	763	0	40
2	764	0	40
2	765	0	40
2	766	0	40
2	767	0	40
2	768	0	40
2	769	0	40
2	771	0	40
2	772	0	40
2	773	0	40
2	775	0	40
2	777	0	40
2	778	0	40
2	781	0	40
2	782	0	40
2	784	0	40
2	785	0	40
2	787	0	40
2	788	0	40
2	789	0	40
2	790	0	40
2	791	0	40
2	793	0	40
2	796	0	40
2	800	0	40
2	802	0	40
2	803	0	40
2	804	0	40
2	805	0	40
2	808	0	40
3	1	0	40
3	2	0	40
3	4	0	40
3	5	0	40
3	6	0	40
3	7	0	40
3	8	0	40
3	9	0	40
3	10	0	40
3	11	0	40
3	12	0	40
3	13	0	40
3	14	0	40
3	15	0	40
3	16	0	40
3	17	0	40
3	18	0	40
3	19	0	40
3	20	0	40
3	21	0	40
3	22	0	40
3	23	0	40
3	24	0	40
3	25	0	40
3	26	0	40
3	27	0	40
3	28	0	40
3	29	0	40
3	30	0	40
3	31	0	40
3	32	0	40
3	33	0	40
3	34	0	40
3	35	0	40
3	36	0	40
3	37	0	40
3	38	0	40
3	39	0	40
3	40	0	40
3	41	0	40
3	42	0	40
3	43	0	40
3	44	0	40
3	45	0	40
3	46	0	40
3	47	0	40
3	48	0	40
3	49	0	40
3	50	0	40
3	51	0	40
3	52	0	40
3	53	0	40
3	54	0	40
3	55	0	40
3	56	0	40
3	57	0	40
3	58	0	40
3	59	0	40
3	60	0	40
3	61	0	40
3	63	0	40
3	64	0	40
3	65	0	40
3	66	0	40
3	67	0	40
3	68	0	40
3	69	0	40
3	70	0	40
3	71	0	40
3	72	0	40
3	73	0	40
3	74	0	40
3	75	0	40
3	76	0	40
3	77	0	40
3	78	0	40
3	79	0	40
3	80	0	40
3	82	0	40
3	83	0	40
3	84	0	40
3	85	0	40
3	86	0	40
3	87	0	40
3	88	0	40
3	89	0	40
3	90	0	40
3	91	0	40
3	92	0	40
3	93	0	40
3	94	0	40
3	95	0	40
3	96	0	40
3	98	0	40
3	99	0	40
3	100	0	40
3	101	0	40
3	102	0	40
3	103	0	40
3	104	0	40
3	105	0	40
3	106	0	40
3	107	0	40
3	108	0	40
3	109	0	40
3	110	0	40
3	111	0	40
3	112	0	40
3	113	0	40
3	114	0	40
3	115	0	40
3	116	0	40
3	117	0	40
3	118	0	40
3	119	0	40
3	120	0	40
3	121	0	40
3	122	0	40
3	123	0	40
3	124	0	40
3	125	0	40
3	126	0	40
3	127	0	40
3	128	0	40
3	129	0	40
3	130	0	40
3	131	0	40
3	132	0	40
3	133	0	40
3	134	0	40
3	135	0	40
3	136	0	40
3	137	0	40
3	138	0	40
3	139	0	40
3	140	0	40
3	141	0	40
3	142	0	40
3	143	0	40
3	144	0	40
3	145	0	40
3	146	0	40
3	147	0	40
3	148	0	40
3	149	0	40
3	150	0	40
3	151	0	40
3	152	0	40
3	153	0	40
3	154	0	40
3	155	0	40
3	156	0	40
3	157	0	40
3	158	0	40
3	159	0	40
3	160	0	40
3	161	0	40
3	162	0	40
3	163	0	40
3	164	0	40
3	165	0	40
3	166	0	40
3	167	0	40
3	169	0	40
3	170	0	40
3	172	0	40
3	173	0	40
3	174	0	40
3	175	0	40
3	176	0	40
3	177	0	40
3	178	0	40
3	179	0	40
3	180	0	40
3	181	0	40
3	182	0	40
3	183	0	40
3	184	0	40
3	185	0	40
3	186	0	40
3	187	0	40
3	188	0	40
3	189	0	40
3	190	0	40
3	191	0	40
3	192	0	40
3	193	0	40
3	194	0	40
3	195	0	40
3	196	0	40
3	197	0	40
3	198	0	40
3	199	0	40
3	200	0	40
3	201	0	40
3	202	0	40
3	203	0	40
3	204	0	40
3	205	0	40
3	206	0	40
3	207	0	40
3	208	0	40
3	210	0	40
3	211	0	40
3	212	0	40
3	213	0	40
3	214	0	40
3	215	0	40
3	216	0	40
3	217	0	40
3	218	0	40
3	219	0	40
3	220	0	40
3	221	0	40
3	222	0	40
3	223	0	40
3	224	0	40
3	225	0	40
3	226	0	40
3	227	0	40
3	228	0	40
3	229	0	40
3	230	0	40
3	231	0	40
3	232	0	40
3	233	0	40
3	234	0	40
3	235	0	40
3	236	0	40
3	237	0	40
3	238	0	40
3	239	0	40
3	240	0	40
3	241	0	40
3	242	0	40
3	243	0	40
3	244	0	40
3	245	0	40
3	246	0	40
3	247	0	40
3	248	0	40
3	249	0	40
3	250	0	40
3	251	0	40
3	252	0	40
3	253	0	40
3	254	0	40
3	255	0	40
3	256	0	40
3	257	0	40
3	258	0	40
3	259	0	40
3	260	0	40
3	261	0	40
3	262	0	40
3	263	0	40
3	264	0	40
3	265	0	40
3	266	0	40
3	267	0	40
3	268	0	40
3	269	0	40
3	270	0	40
3	271	0	40
3	272	0	40
3	273	0	40
3	274	0	40
3	275	0	40
3	276	0	40
3	277	0	40
3	278	0	40
3	279	0	40
3	280	0	40
3	281	0	40
3	282	0	40
3	283	0	40
3	284	0	40
3	285	0	40
3	286	0	40
3	287	0	40
3	288	0	40
3	289	0	40
3	290	0	40
3	291	0	40
3	292	0	40
3	293	0	40
3	294	0	40
3	295	0	40
3	296	0	40
3	297	0	40
3	298	0	40
3	300	0	40
3	301	0	40
3	302	0	40
3	303	0	40
3	304	0	40
3	305	0	40
3	306	0	40
3	307	0	40
3	308	0	40
3	309	0	40
3	310	0	40
3	311	0	40
3	312	0	40
3	313	0	40
3	314	0	40
3	315	0	40
3	316	0	40
3	317	0	40
3	318	0	40
3	319	0	40
3	320	0	40
3	321	0	40
3	322	0	40
3	324	0	40
3	325	0	40
3	326	0	40
3	327	0	40
3	328	0	40
3	329	0	40
3	330	0	40
3	331	0	40
3	332	0	40
3	333	0	40
3	334	0	40
3	335	0	40
3	336	0	40
3	337	0	40
3	338	0	40
3	339	0	40
3	340	0	40
3	341	0	40
3	342	0	40
3	343	0	40
3	344	0	40
3	345	0	40
3	346	0	40
3	347	0	40
3	348	0	40
3	349	0	40
3	350	0	40
3	351	0	40
3	352	0	40
3	353	0	40
3	354	0	40
3	355	0	40
3	356	0	40
3	357	0	40
3	358	0	40
3	359	0	40
3	360	0	40
3	361	0	40
3	362	0	40
3	363	0	40
3	364	0	40
3	365	0	40
3	366	0	40
3	367	0	40
3	368	0	40
3	369	0	40
3	370	0	40
3	371	0	40
3	372	0	40
3	373	0	40
3	374	0	40
3	375	0	40
3	377	0	40
3	378	0	40
3	379	0	40
3	380	0	40
3	381	0	40
3	382	0	40
3	383	0	40
3	384	0	40
3	385	0	40
3	386	0	40
3	387	0	40
3	388	0	40
3	389	0	40
3	390	0	40
3	391	0	40
3	392	0	40
3	393	0	40
3	394	0	40
3	395	0	40
3	396	0	40
3	397	0	40
3	398	0	40
3	399	0	40
3	400	0	40
3	401	0	40
3	402	0	40
3	403	0	40
3	404	0	40
3	405	0	40
3	406	0	40
3	407	0	40
3	408	0	40
3	409	0	40
3	410	0	40
3	411	0	40
3	412	0	40
3	413	0	40
3	414	0	40
3	415	0	40
3	416	0	40
3	417	0	40
3	418	0	40
3	419	0	40
3	420	0	40
3	421	0	40
3	422	0	40
3	423	0	40
3	424	0	40
3	425	0	40
3	426	0	40
3	427	0	40
3	428	0	40
3	429	0	40
3	430	0	40
3	431	0	40
3	432	0	40
3	433	0	40
3	434	0	40
3	435	0	40
3	436	0	40
3	438	0	40
3	439	0	40
3	440	0	40
3	441	0	40
3	442	0	40
3	443	0	40
3	444	0	40
3	445	0	40
3	446	0	40
3	447	0	40
3	448	0	40
3	449	0	40
3	450	0	40
3	451	0	40
3	452	0	40
3	453	0	40
3	454	0	40
3	455	0	40
3	456	0	40
3	457	0	40
3	458	0	40
3	459	0	40
3	460	0	40
3	461	0	40
3	462	0	40
3	463	0	40
3	464	0	40
3	465	0	40
3	466	0	40
3	467	0	40
3	468	0	40
3	469	0	40
3	470	0	40
3	471	0	40
3	472	0	40
3	473	0	40
3	474	0	40
3	475	0	40
3	476	0	40
3	477	0	40
3	478	0	40
3	479	0	40
3	480	0	40
3	481	0	40
3	483	0	40
3	484	0	40
3	485	0	40
3	486	0	40
3	487	0	40
3	488	0	40
3	489	0	40
3	490	0	40
3	491	0	40
3	492	0	40
3	493	0	40
3	494	0	40
3	495	0	40
3	496	0	40
3	497	0	40
3	498	0	40
3	499	0	40
3	500	0	40
3	501	0	40
3	502	0	40
3	503	0	40
3	504	0	40
3	505	0	40
3	506	0	40
3	507	0	40
3	508	0	40
3	509	0	40
3	510	0	40
3	511	0	40
3	512	0	40
3	513	0	40
3	514	0	40
3	515	0	40
3	516	0	40
3	517	0	40
3	518	0	40
3	519	0	40
3	520	0	40
3	521	0	40
3	522	0	40
3	523	0	40
3	524	0	40
3	525	0	40
3	526	0	40
3	527	0	40
3	528	0	40
3	529	0	40
3	530	0	40
3	532	0	40
3	533	0	40
3	534	0	40
3	535	0	40
3	536	0	40
3	537	0	40
3	538	0	40
3	539	0	40
3	540	0	40
3	541	0	40
3	542	0	40
3	543	0	40
3	544	0	40
3	545	0	40
3	546	0	40
3	547	0	40
3	548	0	40
3	549	0	40
3	550	0	40
3	551	0	40
3	552	0	40
3	553	0	40
3	554	0	40
3	555	0	40
3	556	0	40
3	557	0	40
3	558	0	40
3	559	0	40
3	560	0	40
3	561	0	40
3	563	0	40
3	564	0	40
3	565	0	40
3	566	0	40
3	568	0	40
3	569	0	40
3	570	0	40
3	571	0	40
3	572	0	40
3	573	0	40
3	574	0	40
3	575	0	40
3	576	0	40
3	577	0	40
3	578	0	40
3	579	0	40
3	580	0	40
3	581	0	40
3	582	0	40
3	583	0	40
3	584	0	40
3	585	0	40
3	586	0	40
3	587	0	40
3	588	0	40
3	589	0	40
3	590	0	40
3	591	0	40
3	592	0	40
3	593	0	40
3	594	0	40
3	595	0	40
3	596	0	40
3	597	0	40
3	598	0	40
3	599	0	40
3	600	0	40
3	601	0	40
3	602	0	40
3	603	0	40
3	604	0	40
3	605	0	40
3	606	0	40
3	607	0	40
3	608	0	40
3	609	0	40
3	610	0	40
3	611	0	40
3	612	0	40
3	613	0	40
3	614	0	40
3	615	0	40
3	616	0	40
3	617	0	40
3	618	0	40
3	619	0	40
3	620	0	40
3	621	0	40
3	622	0	40
3	623	0	40
3	624	0	40
3	625	0	40
3	626	0	40
3	627	0	40
3	628	0	40
3	629	0	40
3	630	0	40
3	631	0	40
3	632	0	40
3	633	0	40
3	634	0	40
3	635	0	40
3	636	0	40
3	637	0	40
3	638	0	40
3	639	0	40
3	640	0	40
3	641	0	40
3	642	0	40
3	643	0	40
3	644	0	40
3	645	0	40
3	646	0	40
3	647	0	40
3	648	0	40
3	649	0	40
3	650	0	40
3	651	0	40
3	652	0	40
3	653	0	40
3	654	0	40
3	655	0	40
3	656	0	40
3	657	0	40
3	658	0	40
3	659	0	40
3	660	0	40
3	661	0	40
3	662	0	40
3	663	0	40
3	664	0	40
3	665	0	40
3	666	0	40
3	667	0	40
3	668	0	40
3	669	0	40
3	670	0	40
3	671	0	40
3	672	0	40
3	673	0	40
3	674	0	40
3	675	0	40
3	676	0	40
3	677	0	40
3	678	0	40
3	679	0	40
3	681	0	40
3	682	0	40
3	683	0	40
3	684	0	40
3	685	0	40
3	686	0	40
3	687	0	40
3	688	0	40
3	689	0	40
3	690	0	40
3	691	0	40
3	692	0	40
3	693	0	40
3	695	0	40
3	696	0	40
3	697	0	40
3	698	0	40
3	699	0	40
3	700	0	40
3	701	0	40
3	702	0	40
3	703	0	40
3	704	0	40
3	705	0	40
3	708	0	40
3	709	0	40
3	710	0	40
3	711	0	40
3	712	0	40
3	713	0	40
3	714	0	40
3	715	0	40
3	716	0	40
3	717	0	40
3	718	0	40
3	719	0	40
3	720	0	40
3	721	0	40
3	722	0	40
3	723	0	40
3	724	0	40
3	725	0	40
3	726	0	40
3	727	0	40
3	728	0	40
3	730	0	40
3	731	0	40
3	732	0	40
3	733	0	40
3	734	0	40
3	735	0	40
3	736	0	40
3	737	0	40
3	738	0	40
3	739	0	40
3	740	0	40
3	741	0	40
3	742	0	40
3	743	0	40
3	744	0	40
3	745	0	40
3	746	0	40
3	747	0	40
3	748	0	40
3	749	0	40
3	750	0	40
3	751	0	40
3	752	0	40
3	753	0	40
3	754	0	40
3	755	0	40
3	756	0	40
3	757	0	40
3	758	0	40
3	759	0	40
3	760	0	40
3	761	0	40
3	762	0	40
3	763	0	40
3	764	0	40
3	765	0	40
3	766	0	40
3	767	0	40
3	768	0	40
3	769	0	40
3	771	0	40
3	772	0	40
3	773	0	40
3	775	0	40
3	777	0	40
3	778	0	40
3	781	0	40
3	782	0	40
3	784	0	40
3	785	0	40
3	787	0	40
3	788	0	40
3	789	0	40
3	790	0	40
3	791	0	40
3	793	0	40
3	796	0	40
3	800	0	40
3	802	0	40
3	803	0	40
3	804	0	40
3	805	0	40
3	808	0	40
4	1	0	100
4	2	0	100
4	3	0	100
4	4	0	100
4	5	0	100
4	6	0	100
4	7	0	100
4	8	0	100
4	9	0	100
4	10	0	100
4	11	0	100
4	12	0	100
4	14	0	100
4	15	0	100
4	16	0	100
4	17	0	100
4	18	0	100
4	19	0	100
4	20	0	100
4	21	0	100
4	22	0	100
4	23	0	100
4	24	0	100
4	25	0	100
4	26	0	100
4	27	0	100
4	28	0	100
4	29	0	100
4	30	0	100
4	31	0	100
4	32	0	100
4	33	0	100
4	34	0	100
4	35	0	100
4	36	0	100
4	37	0	100
4	38	0	100
4	39	0	100
4	40	0	100
4	41	0	100
4	42	0	100
4	43	0	100
4	44	0	100
4	45	0	100
4	46	0	100
4	48	0	100
4	49	0	100
4	50	0	100
4	51	0	100
4	52	0	100
4	53	0	100
4	54	0	100
4	55	0	100
4	56	0	100
4	57	0	100
4	58	0	100
4	59	0	100
4	61	0	100
4	62	0	100
4	63	0	100
4	64	0	100
4	65	0	100
4	66	0	100
4	67	0	100
4	68	0	100
4	69	0	100
4	70	0	100
4	71	0	100
4	72	0	100
4	73	0	100
4	74	0	100
4	75	0	100
4	76	0	100
4	77	0	100
4	78	0	100
4	79	0	100
4	80	0	100
4	81	0	100
4	82	0	100
4	83	0	100
4	84	0	100
4	85	0	100
4	86	0	100
4	87	0	100
4	88	0	100
4	89	0	100
4	91	0	100
4	92	0	100
4	93	0	100
4	94	0	100
4	95	0	100
4	96	0	100
4	97	0	100
4	98	0	100
4	99	0	100
4	100	0	100
4	101	0	100
4	102	0	100
4	103	0	100
4	104	0	100
4	105	0	100
4	106	0	100
4	107	0	100
4	108	0	100
4	109	0	100
4	110	0	100
4	111	0	100
4	112	0	100
4	113	0	100
4	114	0	100
4	115	0	100
4	116	0	100
4	117	0	100
4	118	0	100
4	119	0	100
4	120	0	100
4	121	0	100
4	122	0	100
4	123	0	100
4	124	0	100
4	125	0	100
4	126	0	100
4	127	0	100
4	128	0	100
4	129	0	100
4	130	0	100
4	131	0	100
4	132	0	100
4	133	0	100
4	134	0	100
4	135	0	100
4	136	0	100
4	137	0	100
4	138	0	100
4	139	0	100
4	140	0	100
4	141	0	100
4	142	0	100
4	143	0	100
4	144	0	100
4	145	0	100
4	146	0	100
4	147	0	100
4	148	0	100
4	149	0	100
4	150	0	100
4	151	0	100
4	152	0	100
4	153	0	100
4	154	0	100
4	155	0	100
4	156	0	100
4	157	0	100
4	158	0	100
4	159	0	100
4	160	0	100
4	161	0	100
4	162	0	100
4	163	0	100
4	164	0	100
4	165	0	100
4	166	0	100
4	167	0	100
4	168	0	100
4	169	0	100
4	170	0	100
4	171	0	100
4	172	0	100
4	173	0	100
4	174	0	100
4	175	0	100
4	176	0	100
4	177	0	100
4	178	0	100
4	179	0	100
4	180	0	100
4	181	0	100
4	183	0	100
4	184	0	100
4	185	0	100
4	186	0	100
4	188	0	100
4	189	0	100
4	190	0	100
4	191	0	100
4	192	0	100
4	193	0	100
4	194	0	100
4	195	0	100
4	196	0	100
4	197	0	100
4	198	0	100
4	199	0	100
4	200	0	100
4	201	0	100
4	202	0	100
4	203	0	100
4	204	0	100
4	205	0	100
4	206	0	100
4	207	0	100
4	208	0	100
4	209	0	100
4	210	0	100
4	211	0	100
4	212	0	100
4	214	0	100
4	215	0	100
4	216	0	100
4	217	0	100
4	218	0	100
4	219	0	100
4	220	0	100
4	221	0	100
4	222	0	100
4	223	0	100
4	224	0	100
4	225	0	100
4	226	0	100
4	227	0	100
4	228	0	100
4	229	0	100
4	230	0	100
4	231	0	100
4	232	0	100
4	233	0	100
4	234	0	100
4	235	0	100
4	236	0	100
4	237	0	100
4	238	0	100
4	239	0	100
4	240	0	100
4	241	0	100
4	242	0	100
4	243	0	100
4	244	0	100
4	245	0	100
4	246	0	100
4	247	0	100
4	249	0	100
4	250	0	100
4	251	0	100
4	253	0	100
4	254	0	100
4	255	0	100
4	256	0	100
4	257	0	100
4	258	0	100
4	259	0	100
4	261	0	100
4	262	0	100
4	263	0	100
4	264	0	100
4	265	0	100
4	266	0	100
4	267	0	100
4	268	0	100
4	269	0	100
4	270	0	100
4	271	0	100
4	272	0	100
4	273	0	100
4	274	0	100
4	275	0	100
4	276	0	100
4	277	0	100
4	278	0	100
4	279	0	100
4	280	0	100
4	281	0	100
4	282	0	100
4	283	0	100
4	284	0	100
4	285	0	100
4	286	0	100
4	287	0	100
4	288	0	100
4	290	0	100
4	291	0	100
4	292	0	100
4	293	0	100
4	294	0	100
4	295	0	100
4	296	0	100
4	297	0	100
4	298	0	100
4	299	0	100
4	300	0	100
4	301	0	100
4	302	0	100
4	303	0	100
4	304	0	100
4	306	0	100
4	307	0	100
4	308	0	100
4	309	0	100
4	310	0	100
4	311	0	100
4	312	0	100
4	313	0	100
4	314	0	100
4	315	0	100
4	316	0	100
4	317	0	100
4	318	0	100
4	319	0	100
4	320	0	100
4	322	0	100
4	323	0	100
4	324	0	100
4	325	0	100
4	326	0	100
4	327	0	100
4	328	0	100
4	329	0	100
4	330	0	100
4	331	0	100
4	332	0	100
4	333	0	100
4	334	0	100
4	335	0	100
4	336	0	100
4	337	0	100
4	338	0	100
4	339	0	100
4	340	0	100
4	341	0	100
4	342	0	100
4	343	0	100
4	344	0	100
4	345	0	100
4	346	0	100
4	347	0	100
4	348	0	100
4	349	0	100
4	350	0	100
4	351	0	100
4	352	0	100
4	353	0	100
4	354	0	100
4	355	0	100
4	356	0	100
4	357	0	100
4	358	0	100
4	359	0	100
4	360	0	100
4	361	0	100
4	362	0	100
4	363	0	100
4	364	0	100
4	366	0	100
4	367	0	100
4	368	0	100
4	369	0	100
4	370	0	100
4	371	0	100
4	372	0	100
4	373	0	100
4	374	0	100
4	375	0	100
4	376	0	100
4	377	0	100
4	378	0	100
4	379	0	100
4	380	0	100
4	381	0	100
4	382	0	100
4	383	0	100
4	384	0	100
4	385	0	100
4	386	0	100
4	387	0	100
4	388	0	100
4	389	0	100
4	390	0	100
4	391	0	100
4	392	0	100
4	393	0	100
4	394	0	100
4	395	0	100
4	396	0	100
4	397	0	100
4	398	0	100
4	399	0	100
4	400	0	100
4	401	0	100
4	402	0	100
4	403	0	100
4	404	0	100
4	405	0	100
4	406	0	100
4	407	0	100
4	408	0	100
4	409	0	100
4	410	0	100
4	411	0	100
4	412	0	100
4	413	0	100
4	414	0	100
4	415	0	100
4	416	0	100
4	417	0	100
4	418	0	100
4	419	0	100
4	420	0	100
4	421	0	100
4	422	0	100
4	423	0	100
4	424	0	100
4	425	0	100
4	426	0	100
4	427	0	100
4	428	0	100
4	429	0	100
4	430	0	100
4	431	0	100
4	432	0	100
4	433	0	100
4	434	0	100
4	435	0	100
4	436	0	100
4	437	0	100
4	438	0	100
4	439	0	100
4	440	0	100
4	441	0	100
4	442	0	100
4	443	0	100
4	444	0	100
4	445	0	100
4	446	0	100
4	447	0	100
4	448	0	100
4	449	0	100
4	450	0	100
4	451	0	100
4	452	0	100
4	453	0	100
4	454	0	100
4	455	0	100
4	456	0	100
4	457	0	100
4	458	0	100
4	459	0	100
4	460	0	100
4	461	0	100
4	462	0	100
4	463	0	100
4	464	0	100
4	465	0	100
4	466	0	100
4	467	0	100
4	468	0	100
4	469	0	100
4	470	0	100
4	471	0	100
4	472	0	100
4	473	0	100
4	474	0	100
4	475	0	100
4	476	0	100
4	477	0	100
4	478	0	100
4	479	0	100
4	480	0	100
4	481	0	100
4	482	0	100
4	483	0	100
4	484	0	100
4	485	0	100
4	486	0	100
4	487	0	100
4	488	0	100
4	489	0	100
4	490	0	100
4	491	0	100
4	492	0	100
4	493	0	100
4	494	0	100
4	495	0	100
4	496	0	100
4	497	0	100
4	498	0	100
4	499	0	100
4	500	0	100
4	501	0	100
4	504	0	100
4	505	0	100
4	506	0	100
4	507	0	100
4	508	0	100
4	509	0	100
4	510	0	100
4	511	0	100
4	512	0	100
4	513	0	100
4	514	0	100
4	515	0	100
4	516	0	100
4	517	0	100
4	518	0	100
4	519	0	100
4	520	0	100
4	521	0	100
4	522	0	100
4	523	0	100
4	524	0	100
4	525	0	100
4	526	0	100
4	527	0	100
4	528	0	100
4	529	0	100
4	530	0	100
4	531	0	100
4	532	0	100
4	533	0	100
4	534	0	100
4	535	0	100
4	536	0	100
4	537	0	100
4	538	0	100
4	539	0	100
4	540	0	100
4	541	0	100
4	542	0	100
4	543	0	100
4	544	0	100
4	546	0	100
4	547	0	100
4	548	0	100
4	549	0	100
4	550	0	100
4	551	0	100
4	552	0	100
4	553	0	100
4	554	0	100
4	555	0	100
4	556	0	100
4	557	0	100
4	558	0	100
4	559	0	100
4	560	0	100
4	561	0	100
4	562	0	100
4	563	0	100
4	564	0	100
4	565	0	100
4	566	0	100
4	567	0	100
4	568	0	100
4	569	0	100
4	570	0	100
4	571	0	100
4	572	0	100
4	573	0	100
4	574	0	100
4	575	0	100
4	576	0	100
4	577	0	100
4	578	0	100
4	579	0	100
4	580	0	100
4	581	0	100
4	582	0	100
4	583	0	100
4	584	0	100
4	585	0	100
4	586	0	100
4	587	0	100
4	588	0	100
4	589	0	100
4	590	0	100
4	591	0	100
4	592	0	100
4	593	0	100
4	595	0	100
4	596	0	100
4	597	0	100
4	598	0	100
4	599	0	100
4	600	0	100
4	601	0	100
4	602	0	100
4	603	0	100
4	604	0	100
4	605	0	100
4	606	0	100
4	607	0	100
4	608	0	100
4	609	0	100
4	610	0	100
4	611	0	100
4	612	0	100
4	613	0	100
4	614	0	100
4	615	0	100
4	616	0	100
4	617	0	100
4	618	0	100
4	619	0	100
4	620	0	100
4	621	0	100
4	622	0	100
4	623	0	100
4	624	0	100
4	625	0	100
4	626	0	100
4	627	0	100
4	628	0	100
4	629	0	100
4	630	0	100
4	631	0	100
4	632	0	100
4	633	0	100
4	634	0	100
4	635	0	100
4	636	0	100
4	637	0	100
4	638	0	100
4	639	0	100
4	640	0	100
4	641	0	100
4	642	0	100
4	643	0	100
4	645	0	100
4	646	0	100
4	647	0	100
4	648	0	100
4	649	0	100
4	650	0	100
4	651	0	100
4	652	0	100
4	653	0	100
4	654	0	100
4	655	0	100
4	656	0	100
4	657	0	100
4	658	0	100
4	659	0	100
4	660	0	100
4	661	0	100
4	662	0	100
4	663	0	100
4	664	0	100
4	665	0	100
4	666	0	100
4	667	0	100
4	668	0	100
4	669	0	100
4	670	0	100
4	671	0	100
4	672	0	100
4	673	0	100
4	674	0	100
4	675	0	100
4	676	0	100
4	677	0	100
4	678	0	100
4	679	0	100
4	681	0	100
4	682	0	100
4	684	0	100
4	685	0	100
4	686	0	100
4	687	0	100
4	688	0	100
4	689	0	100
4	690	0	100
4	691	0	100
4	692	0	100
4	693	0	100
4	694	0	100
4	695	0	100
4	696	0	100
4	697	0	100
4	698	0	100
4	699	0	100
4	700	0	100
4	701	0	100
4	702	0	100
4	703	0	100
4	704	0	100
4	705	0	100
4	706	0	100
4	707	0	100
4	708	0	100
4	709	0	100
4	710	0	100
4	711	0	100
4	712	0	100
4	713	0	100
4	714	0	100
4	715	0	100
4	716	0	100
4	717	0	100
4	718	0	100
4	719	0	100
4	720	0	100
4	721	0	100
4	722	0	100
4	723	0	100
4	724	0	100
4	725	0	100
4	726	0	100
4	727	0	100
4	728	0	100
4	729	0	100
4	730	0	100
4	731	0	100
4	732	0	100
4	733	0	100
4	735	0	100
4	736	0	100
4	737	0	100
4	738	0	100
4	739	0	100
4	740	0	100
4	741	0	100
4	742	0	100
4	743	0	100
4	744	0	100
4	745	0	100
4	746	0	100
4	747	0	100
4	748	0	100
4	750	0	100
4	751	0	100
4	752	0	100
4	753	0	100
4	754	0	100
4	755	0	100
4	756	0	100
4	757	0	100
4	758	0	100
4	759	0	100
4	760	0	100
4	761	0	100
4	762	0	100
4	763	0	100
4	764	0	100
4	765	0	100
4	766	0	100
4	767	0	100
4	768	0	100
4	769	0	100
4	771	0	100
4	772	0	100
4	773	0	100
4	775	0	100
4	777	0	100
4	778	0	100
4	781	0	100
4	782	0	100
4	784	0	100
4	785	0	100
4	787	0	100
4	788	0	100
4	789	0	100
4	790	0	100
4	791	0	100
4	793	0	100
4	796	0	100
4	800	0	100
4	802	0	100
4	803	0	100
4	804	0	100
4	805	0	100
4	808	0	100
5	1	0	50
5	2	0	50
5	3	0	50
5	4	0	50
5	5	0	50
5	6	0	50
5	7	0	50
5	8	0	50
5	9	0	50
5	10	0	50
5	11	0	50
5	12	0	50
5	13	0	50
5	14	0	50
5	15	0	50
5	16	0	50
5	17	0	50
5	18	0	50
5	19	0	50
5	20	0	50
5	21	0	50
5	22	0	50
5	23	0	50
5	24	0	50
5	25	0	50
5	26	0	50
5	27	0	50
5	28	0	50
5	29	0	50
5	30	0	50
5	31	0	50
5	32	0	50
5	33	0	50
5	34	0	50
5	35	0	50
5	36	0	50
5	37	0	50
5	38	0	50
5	39	0	50
5	40	0	50
5	41	0	50
5	42	0	50
5	43	0	50
5	44	0	50
5	45	0	50
5	46	0	50
5	47	0	50
5	48	0	50
5	49	0	50
5	50	0	50
5	51	0	50
5	52	0	50
5	53	0	50
5	54	0	50
5	55	0	50
5	56	0	50
5	57	0	50
5	58	0	50
5	59	0	50
5	60	0	50
5	61	0	50
5	62	0	50
5	63	0	50
5	64	0	50
5	65	0	50
5	66	0	50
5	67	0	50
5	68	0	50
5	69	0	50
5	70	0	50
5	71	0	50
5	72	0	50
5	73	0	50
5	74	0	50
5	75	0	50
5	76	0	50
5	77	0	50
5	78	0	50
5	79	0	50
5	80	0	50
5	81	0	50
5	83	0	50
5	84	0	50
5	85	0	50
5	86	0	50
5	87	0	50
5	88	0	50
5	89	0	50
5	90	0	50
5	91	0	50
5	92	0	50
5	93	0	50
5	94	0	50
5	95	0	50
5	96	0	50
5	97	0	50
5	98	0	50
5	99	0	50
5	100	0	50
5	101	0	50
5	102	0	50
5	103	0	50
5	104	0	50
5	105	0	50
5	106	0	50
5	107	0	50
5	108	0	50
5	109	0	50
5	110	0	50
5	111	0	50
5	112	0	50
5	113	0	50
5	114	0	50
5	115	0	50
5	116	0	50
5	117	0	50
5	118	0	50
5	119	0	50
5	120	0	50
5	121	0	50
5	122	0	50
5	123	0	50
5	124	0	50
5	125	0	50
5	126	0	50
5	127	0	50
5	128	0	50
5	129	0	50
5	130	0	50
5	131	0	50
5	132	0	50
5	133	0	50
5	134	0	50
5	135	0	50
5	136	0	50
5	137	0	50
5	138	0	50
5	139	0	50
5	140	0	50
5	141	0	50
5	142	0	50
5	143	0	50
5	144	0	50
5	145	0	50
5	146	0	50
5	147	0	50
5	148	0	50
5	149	0	50
5	150	0	50
5	151	0	50
5	152	0	50
5	153	0	50
5	154	0	50
5	155	0	50
5	156	0	50
5	157	0	50
5	158	0	50
5	159	0	50
5	160	0	50
5	161	0	50
5	162	0	50
5	163	0	50
5	164	0	50
5	165	0	50
5	166	0	50
5	167	0	50
5	168	0	50
5	169	0	50
5	170	0	50
5	171	0	50
5	172	0	50
5	173	0	50
5	174	0	50
5	175	0	50
5	176	0	50
5	177	0	50
5	178	0	50
5	179	0	50
5	180	0	50
5	181	0	50
5	182	0	50
5	183	0	50
5	184	0	50
5	185	0	50
5	186	0	50
5	187	0	50
5	188	0	50
5	189	0	50
5	190	0	50
5	191	0	50
5	192	0	50
5	193	0	50
5	194	0	50
5	195	0	50
5	196	0	50
5	197	0	50
5	198	0	50
5	199	0	50
5	200	0	50
5	201	0	50
5	202	0	50
5	203	0	50
5	204	0	50
5	205	0	50
5	206	0	50
5	207	0	50
5	208	0	50
5	209	0	50
5	210	0	50
5	211	0	50
5	212	0	50
5	213	0	50
5	214	0	50
5	215	0	50
5	216	0	50
5	217	0	50
5	218	0	50
5	219	0	50
5	220	0	50
5	221	0	50
5	222	0	50
5	223	0	50
5	224	0	50
5	225	0	50
5	226	0	50
5	227	0	50
5	228	0	50
5	229	0	50
5	230	0	50
5	231	0	50
5	232	0	50
5	233	0	50
5	234	0	50
5	235	0	50
5	236	0	50
5	237	0	50
5	238	0	50
5	239	0	50
5	240	0	50
5	241	0	50
5	243	0	50
5	244	0	50
5	245	0	50
5	246	0	50
5	247	0	50
5	248	0	50
5	249	0	50
5	250	0	50
5	251	0	50
5	252	0	50
5	253	0	50
5	254	0	50
5	255	0	50
5	256	0	50
5	257	0	50
5	258	0	50
5	259	0	50
5	260	0	50
5	261	0	50
5	262	0	50
5	263	0	50
5	264	0	50
5	265	0	50
5	266	0	50
5	267	0	50
5	268	0	50
5	269	0	50
5	270	0	50
5	271	0	50
5	272	0	50
5	273	0	50
5	274	0	50
5	275	0	50
5	276	0	50
5	277	0	50
5	278	0	50
5	279	0	50
5	280	0	50
5	281	0	50
5	282	0	50
5	283	0	50
5	284	0	50
5	285	0	50
5	286	0	50
5	287	0	50
5	288	0	50
5	289	0	50
5	290	0	50
5	291	0	50
5	292	0	50
5	294	0	50
5	295	0	50
5	296	0	50
5	297	0	50
5	298	0	50
5	300	0	50
5	301	0	50
5	302	0	50
5	303	0	50
5	304	0	50
5	305	0	50
5	306	0	50
5	307	0	50
5	308	0	50
5	310	0	50
5	311	0	50
5	312	0	50
5	313	0	50
5	314	0	50
5	315	0	50
5	316	0	50
5	317	0	50
5	318	0	50
5	319	0	50
5	320	0	50
5	321	0	50
5	322	0	50
5	323	0	50
5	324	0	50
5	326	0	50
5	327	0	50
5	328	0	50
5	329	0	50
5	330	0	50
5	331	0	50
5	332	0	50
5	333	0	50
5	334	0	50
5	335	0	50
5	336	0	50
5	337	0	50
5	338	0	50
5	339	0	50
5	340	0	50
5	341	0	50
5	342	0	50
5	343	0	50
5	344	0	50
5	345	0	50
5	346	0	50
5	347	0	50
5	348	0	50
5	349	0	50
5	350	0	50
5	351	0	50
5	352	0	50
5	353	0	50
5	354	0	50
5	355	0	50
5	356	0	50
5	357	0	50
5	358	0	50
5	359	0	50
5	360	0	50
5	361	0	50
5	362	0	50
5	363	0	50
5	364	0	50
5	365	0	50
5	366	0	50
5	367	0	50
5	368	0	50
5	369	0	50
5	370	0	50
5	371	0	50
5	372	0	50
5	373	0	50
5	374	0	50
5	375	0	50
5	376	0	50
5	377	0	50
5	378	0	50
5	379	0	50
5	380	0	50
5	381	0	50
5	382	0	50
5	383	0	50
5	385	0	50
5	386	0	50
5	387	0	50
5	388	0	50
5	389	0	50
5	390	0	50
5	391	0	50
5	392	0	50
5	393	0	50
5	394	0	50
5	395	0	50
5	396	0	50
5	397	0	50
5	398	0	50
5	399	0	50
5	400	0	50
5	401	0	50
5	403	0	50
5	404	0	50
5	405	0	50
5	406	0	50
5	407	0	50
5	408	0	50
5	409	0	50
5	410	0	50
5	411	0	50
5	412	0	50
5	413	0	50
5	414	0	50
5	415	0	50
5	416	0	50
5	417	0	50
5	418	0	50
5	419	0	50
5	420	0	50
5	421	0	50
5	422	0	50
5	423	0	50
5	424	0	50
5	425	0	50
5	428	0	50
5	429	0	50
5	430	0	50
5	431	0	50
5	432	0	50
5	433	0	50
5	434	0	50
5	435	0	50
5	436	0	50
5	437	0	50
5	438	0	50
5	439	0	50
5	440	0	50
5	441	0	50
5	442	0	50
5	443	0	50
5	444	0	50
5	445	0	50
5	446	0	50
5	447	0	50
5	448	0	50
5	449	0	50
5	450	0	50
5	451	0	50
5	452	0	50
5	453	0	50
5	454	0	50
5	455	0	50
5	456	0	50
5	457	0	50
5	458	0	50
5	459	0	50
5	460	0	50
5	461	0	50
5	462	0	50
5	463	0	50
5	464	0	50
5	465	0	50
5	466	0	50
5	467	0	50
5	468	0	50
5	469	0	50
5	470	0	50
5	471	0	50
5	472	0	50
5	473	0	50
5	474	0	50
5	475	0	50
5	476	0	50
5	477	0	50
5	478	0	50
5	479	0	50
5	480	0	50
5	481	0	50
5	482	0	50
5	483	0	50
5	484	0	50
5	485	0	50
5	487	0	50
5	488	0	50
5	489	0	50
5	490	0	50
5	491	0	50
5	492	0	50
5	493	0	50
5	494	0	50
5	495	0	50
5	496	0	50
5	497	0	50
5	498	0	50
5	499	0	50
5	500	0	50
5	501	0	50
5	502	0	50
5	503	0	50
5	504	0	50
5	505	0	50
5	506	0	50
5	508	0	50
5	509	0	50
5	510	0	50
5	511	0	50
5	512	0	50
5	513	0	50
5	514	0	50
5	515	0	50
5	516	0	50
5	517	0	50
5	518	0	50
5	519	0	50
5	520	0	50
5	521	0	50
5	522	0	50
5	523	0	50
5	524	0	50
5	525	0	50
5	526	0	50
5	527	0	50
5	528	0	50
5	529	0	50
5	530	0	50
5	531	0	50
5	532	0	50
5	533	0	50
5	534	0	50
5	535	0	50
5	536	0	50
5	537	0	50
5	538	0	50
5	539	0	50
5	540	0	50
5	541	0	50
5	542	0	50
5	543	0	50
5	544	0	50
5	545	0	50
5	546	0	50
5	547	0	50
5	548	0	50
5	549	0	50
5	550	0	50
5	551	0	50
5	552	0	50
5	553	0	50
5	554	0	50
5	555	0	50
5	556	0	50
5	557	0	50
5	558	0	50
5	559	0	50
5	560	0	50
5	561	0	50
5	562	0	50
5	563	0	50
5	564	0	50
5	566	0	50
5	567	0	50
5	568	0	50
5	569	0	50
5	570	0	50
5	571	0	50
5	572	0	50
5	573	0	50
5	574	0	50
5	575	0	50
5	576	0	50
5	577	0	50
5	578	0	50
5	579	0	50
5	580	0	50
5	581	0	50
5	582	0	50
5	583	0	50
5	584	0	50
5	585	0	50
5	587	0	50
5	588	0	50
5	589	0	50
5	590	0	50
5	591	0	50
5	592	0	50
5	593	0	50
5	594	0	50
5	595	0	50
5	596	0	50
5	597	0	50
5	598	0	50
5	599	0	50
5	600	0	50
5	601	0	50
5	602	0	50
5	603	0	50
5	604	0	50
5	605	0	50
5	606	0	50
5	607	0	50
5	608	0	50
5	609	0	50
5	610	0	50
5	611	0	50
5	612	0	50
5	613	0	50
5	614	0	50
5	615	0	50
5	616	0	50
5	617	0	50
5	618	0	50
5	619	0	50
5	620	0	50
5	621	0	50
5	622	0	50
5	623	0	50
5	624	0	50
5	625	0	50
5	626	0	50
5	627	0	50
5	628	0	50
5	629	0	50
5	630	0	50
5	631	0	50
5	632	0	50
5	633	0	50
5	634	0	50
5	635	0	50
5	636	0	50
5	637	0	50
5	638	0	50
5	639	0	50
5	640	0	50
5	641	0	50
5	642	0	50
5	643	0	50
5	644	0	50
5	645	0	50
5	646	0	50
5	647	0	50
5	649	0	50
5	650	0	50
5	651	0	50
5	652	0	50
5	653	0	50
5	654	0	50
5	655	0	50
5	656	0	50
5	657	0	50
5	658	0	50
5	659	0	50
5	660	0	50
5	661	0	50
5	662	0	50
5	663	0	50
5	664	0	50
5	665	0	50
5	666	0	50
5	667	0	50
5	668	0	50
5	669	0	50
5	670	0	50
5	671	0	50
5	672	0	50
5	673	0	50
5	674	0	50
5	675	0	50
5	676	0	50
5	678	0	50
5	679	0	50
5	680	0	50
5	682	0	50
5	683	0	50
5	684	0	50
5	685	0	50
5	686	0	50
5	687	0	50
5	688	0	50
5	689	0	50
5	690	0	50
5	691	0	50
5	692	0	50
5	693	0	50
5	694	0	50
5	695	0	50
5	696	0	50
5	697	0	50
5	698	0	50
5	699	0	50
5	700	0	50
5	701	0	50
5	702	0	50
5	703	0	50
5	704	0	50
5	706	0	50
5	707	0	50
5	708	0	50
5	709	0	50
5	710	0	50
5	711	0	50
5	712	0	50
5	714	0	50
5	715	0	50
5	716	0	50
5	717	0	50
5	718	0	50
5	719	0	50
5	721	0	50
5	722	0	50
5	723	0	50
5	724	0	50
5	725	0	50
5	726	0	50
5	727	0	50
5	729	0	50
5	730	0	50
5	731	0	50
5	732	0	50
5	733	0	50
5	734	0	50
5	735	0	50
5	736	0	50
5	737	0	50
5	738	0	50
5	739	0	50
5	740	0	50
5	741	0	50
5	742	0	50
5	743	0	50
5	744	0	50
5	745	0	50
5	746	0	50
5	747	0	50
5	748	0	50
5	749	0	50
5	750	0	50
5	751	0	50
5	752	0	50
5	753	0	50
5	754	0	50
5	755	0	50
5	757	0	50
5	758	0	50
5	759	0	50
5	760	0	50
5	761	0	50
5	762	0	50
5	763	0	50
5	764	0	50
5	765	0	50
5	766	0	50
5	767	0	50
5	768	0	50
5	769	0	50
5	771	0	50
5	772	0	50
5	773	0	50
5	775	0	50
5	777	0	50
5	778	0	50
5	781	0	50
5	782	0	50
5	784	0	50
5	785	0	50
5	787	0	50
5	788	0	50
5	789	0	50
5	790	0	50
5	791	0	50
5	793	0	50
5	796	0	50
5	800	0	50
5	802	0	50
5	803	0	50
5	804	0	50
5	805	0	50
5	808	0	50
6	1	0	6
6	2	0	6
6	3	0	6
6	4	0	6
6	5	0	6
6	6	0	6
6	7	0	6
6	8	0	6
6	9	0	6
6	10	0	6
6	11	0	6
6	12	0	6
6	13	0	6
6	14	0	6
6	15	0	6
6	16	0	6
6	17	0	6
6	19	0	6
6	20	0	6
6	21	0	6
6	22	0	6
6	23	0	6
6	24	0	6
6	25	0	6
6	26	0	6
6	27	0	6
6	28	0	6
6	29	0	6
6	30	0	6
6	31	0	6
6	32	0	6
6	33	0	6
6	34	0	6
6	35	0	6
6	36	0	6
6	37	0	6
6	38	0	6
6	39	0	6
6	40	0	6
6	41	0	6
6	42	0	6
6	43	0	6
6	44	0	6
6	45	0	6
6	46	0	6
6	47	0	6
6	48	0	6
6	49	0	6
6	50	0	6
6	51	0	6
6	52	0	6
6	53	0	6
6	54	0	6
6	55	0	6
6	56	0	6
6	57	0	6
6	58	0	6
6	59	0	6
6	60	0	6
6	61	0	6
6	62	0	6
6	63	0	6
6	64	0	6
6	65	0	6
6	66	0	6
6	67	0	6
6	68	0	6
6	69	0	6
6	70	0	6
6	71	0	6
6	72	0	6
6	73	0	6
6	74	0	6
6	75	0	6
6	76	0	6
6	77	0	6
6	78	0	6
6	79	0	6
6	80	0	6
6	81	0	6
6	82	0	6
6	83	0	6
6	84	0	6
6	85	0	6
6	86	0	6
6	88	0	6
6	89	0	6
6	90	0	6
6	91	0	6
6	92	0	6
6	93	0	6
6	94	0	6
6	95	0	6
6	96	0	6
6	97	0	6
6	98	0	6
6	99	0	6
6	100	0	6
6	101	0	6
6	102	0	6
6	103	0	6
6	104	0	6
6	105	0	6
6	106	0	6
6	107	0	6
6	108	0	6
6	109	0	6
6	110	0	6
6	111	0	6
6	112	0	6
6	113	0	6
6	114	0	6
6	115	0	6
6	116	0	6
6	117	0	6
6	118	0	6
6	119	0	6
6	120	0	6
6	121	0	6
6	122	0	6
6	123	0	6
6	124	0	6
6	125	0	6
6	126	0	6
6	127	0	6
6	128	0	6
6	129	0	6
6	130	0	6
6	131	0	6
6	132	0	6
6	133	0	6
6	134	0	6
6	135	0	6
6	136	0	6
6	138	0	6
6	139	0	6
6	140	0	6
6	141	0	6
6	142	0	6
6	143	0	6
6	144	0	6
6	145	0	6
6	146	0	6
6	147	0	6
6	148	0	6
6	149	0	6
6	150	0	6
6	151	0	6
6	152	0	6
6	153	0	6
6	154	0	6
6	155	0	6
6	156	0	6
6	157	0	6
6	158	0	6
6	159	0	6
6	160	0	6
6	161	0	6
6	162	0	6
6	163	0	6
6	164	0	6
6	165	0	6
6	166	0	6
6	167	0	6
6	168	0	6
6	169	0	6
6	170	0	6
6	171	0	6
6	172	0	6
6	173	0	6
6	174	0	6
6	175	0	6
6	176	0	6
6	177	0	6
6	178	0	6
6	179	0	6
6	180	0	6
6	181	0	6
6	182	0	6
6	183	0	6
6	184	0	6
6	185	0	6
6	186	0	6
6	188	0	6
6	189	0	6
6	190	0	6
6	191	0	6
6	192	0	6
6	193	0	6
6	194	0	6
6	195	0	6
6	196	0	6
6	197	0	6
6	198	0	6
6	199	0	6
6	200	0	6
6	201	0	6
6	202	0	6
6	203	0	6
6	204	0	6
6	205	0	6
6	206	0	6
6	207	0	6
6	208	0	6
6	209	0	6
6	210	0	6
6	211	0	6
6	212	0	6
6	213	0	6
6	214	0	6
6	215	0	6
6	216	0	6
6	217	0	6
6	218	0	6
6	219	0	6
6	220	0	6
6	221	0	6
6	222	0	6
6	223	0	6
6	224	0	6
6	225	0	6
6	226	0	6
6	227	0	6
6	228	0	6
6	229	0	6
6	230	0	6
6	231	0	6
6	232	0	6
6	233	0	6
6	234	0	6
6	235	0	6
6	236	0	6
6	237	0	6
6	238	0	6
6	240	0	6
6	241	0	6
6	242	0	6
6	243	0	6
6	244	0	6
6	245	0	6
6	246	0	6
6	247	0	6
6	248	0	6
6	249	0	6
6	250	0	6
6	251	0	6
6	252	0	6
6	253	0	6
6	254	0	6
6	255	0	6
6	256	0	6
6	257	0	6
6	258	0	6
6	259	0	6
6	260	0	6
6	261	0	6
6	262	0	6
6	263	0	6
6	264	0	6
6	265	0	6
6	266	0	6
6	268	0	6
6	269	0	6
6	270	0	6
6	271	0	6
6	272	0	6
6	273	0	6
6	274	0	6
6	275	0	6
6	276	0	6
6	277	0	6
6	278	0	6
6	279	0	6
6	280	0	6
6	281	0	6
6	282	0	6
6	283	0	6
6	284	0	6
6	285	0	6
6	286	0	6
6	288	0	6
6	289	0	6
6	290	0	6
6	291	0	6
6	292	0	6
6	293	0	6
6	294	0	6
6	295	0	6
6	296	0	6
6	298	0	6
6	299	0	6
6	300	0	6
6	301	0	6
6	302	0	6
6	303	0	6
6	304	0	6
6	305	0	6
6	306	0	6
6	307	0	6
6	308	0	6
6	309	0	6
6	310	0	6
6	311	0	6
6	312	0	6
6	314	0	6
6	315	0	6
6	316	0	6
6	317	0	6
6	318	0	6
6	319	0	6
6	321	0	6
6	322	0	6
6	323	0	6
6	324	0	6
6	325	0	6
6	326	0	6
6	328	0	6
6	330	0	6
6	331	0	6
6	332	0	6
6	333	0	6
6	334	0	6
6	335	0	6
6	336	0	6
6	337	0	6
6	338	0	6
6	339	0	6
6	340	0	6
6	341	0	6
6	342	0	6
6	343	0	6
6	344	0	6
6	346	0	6
6	347	0	6
6	348	0	6
6	349	0	6
6	350	0	6
6	351	0	6
6	352	0	6
6	353	0	6
6	354	0	6
6	355	0	6
6	356	0	6
6	357	0	6
6	358	0	6
6	359	0	6
6	360	0	6
6	361	0	6
6	362	0	6
6	363	0	6
6	364	0	6
6	365	0	6
6	366	0	6
6	367	0	6
6	368	0	6
6	369	0	6
6	370	0	6
6	371	0	6
6	373	0	6
6	374	0	6
6	375	0	6
6	376	0	6
6	377	0	6
6	378	0	6
6	379	0	6
6	380	0	6
6	381	0	6
6	382	0	6
6	383	0	6
6	384	0	6
6	385	0	6
6	387	0	6
6	388	0	6
6	389	0	6
6	390	0	6
6	391	0	6
6	392	0	6
6	393	0	6
6	394	0	6
6	396	0	6
6	397	0	6
6	398	0	6
6	399	0	6
6	400	0	6
6	401	0	6
6	402	0	6
6	403	0	6
6	404	0	6
6	405	0	6
6	406	0	6
6	407	0	6
6	408	0	6
6	409	0	6
6	410	0	6
6	411	0	6
6	412	0	6
6	413	0	6
6	414	0	6
6	415	0	6
6	416	0	6
6	417	0	6
6	418	0	6
6	419	0	6
6	420	0	6
6	421	0	6
6	422	0	6
6	423	0	6
6	425	0	6
6	426	0	6
6	427	0	6
6	428	0	6
6	429	0	6
6	430	0	6
6	431	0	6
6	432	0	6
6	433	0	6
6	434	0	6
6	435	0	6
6	436	0	6
6	437	0	6
6	438	0	6
6	439	0	6
6	440	0	6
6	441	0	6
6	442	0	6
6	443	0	6
6	444	0	6
6	445	0	6
6	446	0	6
6	447	0	6
6	448	0	6
6	449	0	6
6	450	0	6
6	451	0	6
6	452	0	6
6	454	0	6
6	455	0	6
6	456	0	6
6	457	0	6
6	458	0	6
6	459	0	6
6	461	0	6
6	462	0	6
6	463	0	6
6	464	0	6
6	465	0	6
6	466	0	6
6	467	0	6
6	468	0	6
6	470	0	6
6	471	0	6
6	473	0	6
6	474	0	6
6	475	0	6
6	477	0	6
6	478	0	6
6	479	0	6
6	480	0	6
6	481	0	6
6	482	0	6
6	483	0	6
6	484	0	6
6	486	0	6
6	487	0	6
6	488	0	6
6	489	0	6
6	490	0	6
6	491	0	6
6	492	0	6
6	493	0	6
6	494	0	6
6	495	0	6
6	496	0	6
6	497	0	6
6	498	0	6
6	499	0	6
6	500	0	6
6	502	0	6
6	503	0	6
6	504	0	6
6	505	0	6
6	506	0	6
6	507	0	6
6	508	0	6
6	509	0	6
6	510	0	6
6	511	0	6
6	512	0	6
6	513	0	6
6	514	0	6
6	515	0	6
6	516	0	6
6	517	0	6
6	518	0	6
6	519	0	6
6	520	0	6
6	521	0	6
6	522	0	6
6	523	0	6
6	524	0	6
6	525	0	6
6	526	0	6
6	527	0	6
6	528	0	6
6	529	0	6
6	530	0	6
6	531	0	6
6	532	0	6
6	533	0	6
6	535	0	6
6	536	0	6
6	537	0	6
6	538	0	6
6	539	0	6
6	540	0	6
6	541	0	6
6	542	0	6
6	543	0	6
6	544	0	6
6	545	0	6
6	546	0	6
6	547	0	6
6	548	0	6
6	549	0	6
6	550	0	6
6	551	0	6
6	552	0	6
6	553	0	6
6	554	0	6
6	555	0	6
6	556	0	6
6	557	0	6
6	558	0	6
6	559	0	6
6	560	0	6
6	561	0	6
6	562	0	6
6	563	0	6
6	564	0	6
6	565	0	6
6	566	0	6
6	567	0	6
6	568	0	6
6	569	0	6
6	570	0	6
6	571	0	6
6	572	0	6
6	573	0	6
6	574	0	6
6	575	0	6
6	576	0	6
6	577	0	6
6	578	0	6
6	579	0	6
6	580	0	6
6	581	0	6
6	582	0	6
6	583	0	6
6	584	0	6
6	585	0	6
6	586	0	6
6	587	0	6
6	588	0	6
6	589	0	6
6	590	0	6
6	592	0	6
6	593	0	6
6	594	0	6
6	595	0	6
6	596	0	6
6	597	0	6
6	598	0	6
6	599	0	6
6	600	0	6
6	601	0	6
6	602	0	6
6	603	0	6
6	604	0	6
6	605	0	6
6	606	0	6
6	607	0	6
6	608	0	6
6	609	0	6
6	610	0	6
6	611	0	6
6	612	0	6
6	613	0	6
6	614	0	6
6	615	0	6
6	616	0	6
6	617	0	6
6	618	0	6
6	619	0	6
6	620	0	6
6	621	0	6
6	622	0	6
6	623	0	6
6	624	0	6
6	625	0	6
6	626	0	6
6	627	0	6
6	628	0	6
6	629	0	6
6	630	0	6
6	631	0	6
6	632	0	6
6	633	0	6
6	634	0	6
6	635	0	6
6	636	0	6
6	637	0	6
6	638	0	6
6	639	0	6
6	640	0	6
6	641	0	6
6	642	0	6
6	643	0	6
6	644	0	6
6	645	0	6
6	646	0	6
6	647	0	6
6	648	0	6
6	649	0	6
6	650	0	6
6	651	0	6
6	652	0	6
6	653	0	6
6	654	0	6
6	655	0	6
6	656	0	6
6	657	0	6
6	658	0	6
6	659	0	6
6	660	0	6
6	661	0	6
6	662	0	6
6	663	0	6
6	664	0	6
6	665	0	6
6	666	0	6
6	667	0	6
6	669	0	6
6	670	0	6
6	671	0	6
6	672	0	6
6	673	0	6
6	674	0	6
6	675	0	6
6	677	0	6
6	678	0	6
6	679	0	6
6	680	0	6
6	681	0	6
6	682	0	6
6	683	0	6
6	684	0	6
6	685	0	6
6	686	0	6
6	687	0	6
6	688	0	6
6	689	0	6
6	690	0	6
6	691	0	6
6	692	0	6
6	693	0	6
6	694	0	6
6	695	0	6
6	696	0	6
6	697	0	6
6	698	0	6
6	699	0	6
6	700	0	6
6	701	0	6
6	702	0	6
6	703	0	6
6	704	0	6
6	705	0	6
6	706	0	6
6	707	0	6
6	708	0	6
6	709	0	6
6	710	0	6
6	711	0	6
6	712	0	6
6	713	0	6
6	714	0	6
6	715	0	6
6	717	0	6
6	718	0	6
6	719	0	6
6	720	0	6
6	721	0	6
6	722	0	6
6	723	0	6
6	724	0	6
6	725	0	6
6	726	0	6
6	727	0	6
6	728	0	6
6	729	0	6
6	730	0	6
6	731	0	6
6	732	0	6
6	733	0	6
6	734	0	6
6	735	0	6
6	736	0	6
6	737	0	6
6	738	0	6
6	739	0	6
6	740	0	6
6	741	0	6
6	742	0	6
6	743	0	6
6	744	0	6
6	745	0	6
6	746	0	6
6	747	0	6
6	748	0	6
6	749	0	6
6	750	0	6
6	751	0	6
6	752	0	6
6	753	0	6
6	754	0	6
6	755	0	6
6	756	0	6
6	757	0	6
6	758	0	6
6	759	0	6
6	760	0	6
6	761	0	6
6	762	0	6
6	763	0	6
6	764	0	6
6	765	0	6
6	766	0	6
6	767	0	6
6	768	0	6
6	769	0	6
6	772	0	6
6	773	0	6
6	775	0	6
6	777	0	6
6	778	0	6
6	781	0	6
6	782	0	6
6	784	0	6
6	785	0	6
6	787	0	6
6	788	0	6
6	789	0	6
6	790	0	6
6	791	0	6
6	793	0	6
6	796	0	6
6	800	0	6
6	802	0	6
6	803	0	6
6	804	0	6
6	805	0	6
6	808	0	6
7	1	0	4
7	2	0	4
7	3	0	4
7	4	0	4
7	5	0	4
7	6	0	4
7	7	0	4
7	8	0	4
7	9	0	4
7	10	0	4
7	11	0	4
7	12	0	4
7	13	0	4
7	14	0	4
7	15	0	4
7	16	0	4
7	17	0	4
7	18	0	4
7	19	0	4
7	20	0	4
7	21	0	4
7	22	0	4
7	23	0	4
7	24	0	4
7	25	0	4
7	26	0	4
7	27	0	4
7	28	0	4
7	29	0	4
7	30	0	4
7	31	0	4
7	32	0	4
7	33	0	4
7	34	0	4
7	35	0	4
7	36	0	4
7	37	0	4
7	38	0	4
7	39	0	4
7	40	0	4
7	41	0	4
7	42	0	4
7	43	0	4
7	45	0	4
7	46	0	4
7	47	0	4
7	48	0	4
7	49	0	4
7	50	0	4
7	51	0	4
7	52	0	4
7	53	0	4
7	54	0	4
7	55	0	4
7	56	0	4
7	57	0	4
7	58	0	4
7	59	0	4
7	60	0	4
7	61	0	4
7	62	0	4
7	63	0	4
7	64	0	4
7	65	0	4
7	66	0	4
7	67	0	4
7	68	0	4
7	69	0	4
7	70	0	4
7	71	0	4
7	72	0	4
7	74	0	4
7	75	0	4
7	76	0	4
7	77	0	4
7	78	0	4
7	79	0	4
7	80	0	4
7	81	0	4
7	82	0	4
7	83	0	4
7	84	0	4
7	85	0	4
7	87	0	4
7	88	0	4
7	89	0	4
7	90	0	4
7	91	0	4
7	92	0	4
7	93	0	4
7	94	0	4
7	95	0	4
7	96	0	4
7	97	0	4
7	98	0	4
7	100	0	4
7	101	0	4
7	102	0	4
7	103	0	4
7	104	0	4
7	105	0	4
7	106	0	4
7	107	0	4
7	108	0	4
7	109	0	4
7	110	0	4
7	111	0	4
7	112	0	4
7	113	0	4
7	114	0	4
7	115	0	4
7	116	0	4
7	117	0	4
7	118	0	4
7	119	0	4
7	120	0	4
7	121	0	4
7	122	0	4
7	123	0	4
7	124	0	4
7	125	0	4
7	126	0	4
7	128	0	4
7	129	0	4
7	130	0	4
7	131	0	4
7	132	0	4
7	133	0	4
7	134	0	4
7	135	0	4
7	136	0	4
7	137	0	4
7	138	0	4
7	139	0	4
7	140	0	4
7	141	0	4
7	142	0	4
7	143	0	4
7	144	0	4
7	145	0	4
7	146	0	4
7	147	0	4
7	148	0	4
7	149	0	4
7	151	0	4
7	152	0	4
7	153	0	4
7	154	0	4
7	155	0	4
7	157	0	4
7	158	0	4
7	159	0	4
7	160	0	4
7	161	0	4
7	162	0	4
7	163	0	4
7	164	0	4
7	165	0	4
7	166	0	4
7	167	0	4
7	168	0	4
7	169	0	4
7	170	0	4
7	171	0	4
7	172	0	4
7	173	0	4
7	174	0	4
7	175	0	4
7	176	0	4
7	177	0	4
7	178	0	4
7	179	0	4
7	180	0	4
7	181	0	4
7	182	0	4
7	183	0	4
7	184	0	4
7	185	0	4
7	186	0	4
7	187	0	4
7	188	0	4
7	189	0	4
7	190	0	4
7	191	0	4
7	192	0	4
7	193	0	4
7	194	0	4
7	195	0	4
7	196	0	4
7	197	0	4
7	198	0	4
7	199	0	4
7	200	0	4
7	201	0	4
7	202	0	4
7	203	0	4
7	204	0	4
7	205	0	4
7	206	0	4
7	207	0	4
7	208	0	4
7	209	0	4
7	210	0	4
7	211	0	4
7	212	0	4
7	213	0	4
7	214	0	4
7	215	0	4
7	216	0	4
7	217	0	4
7	218	0	4
7	219	0	4
7	220	0	4
7	221	0	4
7	223	0	4
7	224	0	4
7	225	0	4
7	226	0	4
7	227	0	4
7	228	0	4
7	229	0	4
7	230	0	4
7	231	0	4
7	232	0	4
7	233	0	4
7	234	0	4
7	235	0	4
7	236	0	4
7	237	0	4
7	238	0	4
7	239	0	4
7	240	0	4
7	241	0	4
7	242	0	4
7	243	0	4
7	244	0	4
7	245	0	4
7	246	0	4
7	247	0	4
7	248	0	4
7	249	0	4
7	250	0	4
7	251	0	4
7	252	0	4
7	253	0	4
7	254	0	4
7	255	0	4
7	256	0	4
7	257	0	4
7	258	0	4
7	259	0	4
7	260	0	4
7	261	0	4
7	262	0	4
7	263	0	4
7	264	0	4
7	265	0	4
7	266	0	4
7	267	0	4
7	268	0	4
7	269	0	4
7	271	0	4
7	272	0	4
7	273	0	4
7	274	0	4
7	275	0	4
7	276	0	4
7	277	0	4
7	278	0	4
7	279	0	4
7	280	0	4
7	281	0	4
7	282	0	4
7	283	0	4
7	284	0	4
7	285	0	4
7	286	0	4
7	287	0	4
7	288	0	4
7	289	0	4
7	290	0	4
7	291	0	4
7	292	0	4
7	293	0	4
7	294	0	4
7	295	0	4
7	296	0	4
7	297	0	4
7	298	0	4
7	299	0	4
7	300	0	4
7	301	0	4
7	302	0	4
7	303	0	4
7	304	0	4
7	305	0	4
7	306	0	4
7	308	0	4
7	309	0	4
7	310	0	4
7	311	0	4
7	312	0	4
7	313	0	4
7	314	0	4
7	315	0	4
7	316	0	4
7	317	0	4
7	318	0	4
7	319	0	4
7	320	0	4
7	321	0	4
7	323	0	4
7	325	0	4
7	326	0	4
7	327	0	4
7	328	0	4
7	329	0	4
7	330	0	4
7	331	0	4
7	332	0	4
7	333	0	4
7	334	0	4
7	335	0	4
7	336	0	4
7	337	0	4
7	338	0	4
7	339	0	4
7	340	0	4
7	341	0	4
7	342	0	4
7	343	0	4
7	344	0	4
7	345	0	4
7	346	0	4
7	347	0	4
7	348	0	4
7	349	0	4
7	350	0	4
7	351	0	4
7	352	0	4
7	353	0	4
7	354	0	4
7	355	0	4
7	356	0	4
7	357	0	4
7	358	0	4
7	359	0	4
7	360	0	4
7	362	0	4
7	363	0	4
7	364	0	4
7	365	0	4
7	366	0	4
7	367	0	4
7	368	0	4
7	369	0	4
7	370	0	4
7	371	0	4
7	372	0	4
7	373	0	4
7	374	0	4
7	375	0	4
7	376	0	4
7	377	0	4
7	378	0	4
7	379	0	4
7	380	0	4
7	381	0	4
7	382	0	4
7	383	0	4
7	384	0	4
7	385	0	4
7	386	0	4
7	387	0	4
7	388	0	4
7	389	0	4
7	390	0	4
7	391	0	4
7	392	0	4
7	393	0	4
7	394	0	4
7	395	0	4
7	396	0	4
7	397	0	4
7	398	0	4
7	399	0	4
7	400	0	4
7	401	0	4
7	402	0	4
7	403	0	4
7	404	0	4
7	405	0	4
7	406	0	4
7	407	0	4
7	408	0	4
7	409	0	4
7	410	0	4
7	411	0	4
7	412	0	4
7	413	0	4
7	414	0	4
7	415	0	4
7	416	0	4
7	417	0	4
7	418	0	4
7	419	0	4
7	420	0	4
7	421	0	4
7	422	0	4
7	423	0	4
7	424	0	4
7	425	0	4
7	426	0	4
7	427	0	4
7	428	0	4
7	429	0	4
7	430	0	4
7	431	0	4
7	432	0	4
7	433	0	4
7	434	0	4
7	435	0	4
7	436	0	4
7	437	0	4
7	438	0	4
7	439	0	4
7	440	0	4
7	441	0	4
7	442	0	4
7	443	0	4
7	444	0	4
7	445	0	4
7	446	0	4
7	447	0	4
7	448	0	4
7	449	0	4
7	450	0	4
7	452	0	4
7	453	0	4
7	454	0	4
7	455	0	4
7	456	0	4
7	457	0	4
7	458	0	4
7	459	0	4
7	460	0	4
7	462	0	4
7	463	0	4
7	464	0	4
7	465	0	4
7	466	0	4
7	467	0	4
7	468	0	4
7	469	0	4
7	470	0	4
7	471	0	4
7	472	0	4
7	473	0	4
7	474	0	4
7	475	0	4
7	476	0	4
7	477	0	4
7	478	0	4
7	479	0	4
7	480	0	4
7	481	0	4
7	482	0	4
7	483	0	4
7	484	0	4
7	485	0	4
7	486	0	4
7	487	0	4
7	488	0	4
7	489	0	4
7	490	0	4
7	491	0	4
7	492	0	4
7	493	0	4
7	494	0	4
7	495	0	4
7	496	0	4
7	498	0	4
7	499	0	4
7	500	0	4
7	501	0	4
7	502	0	4
7	503	0	4
7	504	0	4
7	505	0	4
7	506	0	4
7	507	0	4
7	508	0	4
7	509	0	4
7	510	0	4
7	511	0	4
7	512	0	4
7	513	0	4
7	514	0	4
7	515	0	4
7	516	0	4
7	517	0	4
7	518	0	4
7	519	0	4
7	520	0	4
7	521	0	4
7	522	0	4
7	523	0	4
7	524	0	4
7	525	0	4
7	526	0	4
7	527	0	4
7	528	0	4
7	529	0	4
7	530	0	4
7	531	0	4
7	532	0	4
7	533	0	4
7	534	0	4
7	535	0	4
7	536	0	4
7	537	0	4
7	538	0	4
7	539	0	4
7	540	0	4
7	541	0	4
7	542	0	4
7	543	0	4
7	544	0	4
7	545	0	4
7	546	0	4
7	547	0	4
7	548	0	4
7	549	0	4
7	550	0	4
7	551	0	4
7	552	0	4
7	553	0	4
7	554	0	4
7	555	0	4
7	556	0	4
7	557	0	4
7	558	0	4
7	559	0	4
7	560	0	4
7	561	0	4
7	562	0	4
7	563	0	4
7	564	0	4
7	565	0	4
7	566	0	4
7	567	0	4
7	569	0	4
7	570	0	4
7	571	0	4
7	572	0	4
7	573	0	4
7	574	0	4
7	575	0	4
7	576	0	4
7	577	0	4
7	578	0	4
7	579	0	4
7	580	0	4
7	581	0	4
7	582	0	4
7	583	0	4
7	584	0	4
7	585	0	4
7	586	0	4
7	587	0	4
7	588	0	4
7	589	0	4
7	590	0	4
7	591	0	4
7	592	0	4
7	593	0	4
7	594	0	4
7	595	0	4
7	596	0	4
7	597	0	4
7	598	0	4
7	599	0	4
7	600	0	4
7	601	0	4
7	602	0	4
7	603	0	4
7	604	0	4
7	605	0	4
7	606	0	4
7	607	0	4
7	608	0	4
7	609	0	4
7	610	0	4
7	611	0	4
7	612	0	4
7	613	0	4
7	614	0	4
7	615	0	4
7	616	0	4
7	617	0	4
7	618	0	4
7	619	0	4
7	620	0	4
7	621	0	4
7	622	0	4
7	623	0	4
7	624	0	4
7	625	0	4
7	626	0	4
7	627	0	4
7	628	0	4
7	629	0	4
7	630	0	4
7	631	0	4
7	632	0	4
7	633	0	4
7	634	0	4
7	635	0	4
7	636	0	4
7	637	0	4
7	638	0	4
7	639	0	4
7	640	0	4
7	641	0	4
7	642	0	4
7	643	0	4
7	644	0	4
7	645	0	4
7	646	0	4
7	647	0	4
7	648	0	4
7	649	0	4
7	651	0	4
7	652	0	4
7	653	0	4
7	654	0	4
7	655	0	4
7	656	0	4
7	657	0	4
7	658	0	4
7	659	0	4
7	660	0	4
7	661	0	4
7	662	0	4
7	663	0	4
7	664	0	4
7	665	0	4
7	666	0	4
7	667	0	4
7	668	0	4
7	669	0	4
7	670	0	4
7	671	0	4
7	672	0	4
7	673	0	4
7	674	0	4
7	675	0	4
7	676	0	4
7	677	0	4
7	678	0	4
7	679	0	4
7	680	0	4
7	681	0	4
7	682	0	4
7	683	0	4
7	684	0	4
7	685	0	4
7	687	0	4
7	688	0	4
7	689	0	4
7	690	0	4
7	691	0	4
7	692	0	4
7	693	0	4
7	694	0	4
7	695	0	4
7	696	0	4
7	697	0	4
7	698	0	4
7	699	0	4
7	700	0	4
7	701	0	4
7	702	0	4
7	703	0	4
7	704	0	4
7	705	0	4
7	706	0	4
7	707	0	4
7	708	0	4
7	709	0	4
7	710	0	4
7	711	0	4
7	712	0	4
7	713	0	4
7	714	0	4
7	715	0	4
7	716	0	4
7	717	0	4
7	718	0	4
7	720	0	4
7	721	0	4
7	722	0	4
7	723	0	4
7	724	0	4
7	725	0	4
7	726	0	4
7	727	0	4
7	728	0	4
7	729	0	4
7	730	0	4
7	731	0	4
7	732	0	4
7	733	0	4
7	734	0	4
7	735	0	4
7	736	0	4
7	737	0	4
7	738	0	4
7	739	0	4
7	740	0	4
7	741	0	4
7	742	0	4
7	743	0	4
7	744	0	4
7	745	0	4
7	746	0	4
7	747	0	4
7	748	0	4
7	749	0	4
7	750	0	4
7	751	0	4
7	752	0	4
7	753	0	4
7	754	0	4
7	755	0	4
7	756	0	4
7	757	0	4
7	758	0	4
7	759	0	4
7	760	0	4
7	761	0	4
7	762	0	4
7	763	0	4
7	764	0	4
7	765	0	4
7	766	0	4
7	767	0	4
7	768	0	4
7	769	0	4
7	771	0	4
7	772	0	4
7	773	0	4
7	775	0	4
7	777	0	4
7	778	0	4
7	781	0	4
7	782	0	4
7	784	0	4
7	785	0	4
7	787	0	4
7	788	0	4
7	789	0	4
7	790	0	4
7	791	0	4
7	793	0	4
7	796	0	4
7	800	0	4
7	802	0	4
7	803	0	4
7	804	0	4
7	805	0	4
7	808	0	4
8	1	0	4
8	2	0	4
8	3	0	4
8	4	0	4
8	5	0	4
8	6	0	4
8	7	0	4
8	8	0	4
8	9	0	4
8	10	0	4
8	11	0	4
8	12	0	4
8	13	0	4
8	14	0	4
8	15	0	4
8	16	0	4
8	17	0	4
8	18	0	4
8	19	0	4
8	20	0	4
8	21	0	4
8	22	0	4
8	23	0	4
8	24	0	4
8	25	0	4
8	26	0	4
8	27	0	4
8	28	0	4
8	29	0	4
8	30	0	4
8	31	0	4
8	32	0	4
8	33	0	4
8	34	0	4
8	35	0	4
8	36	0	4
8	37	0	4
8	38	0	4
8	39	0	4
8	40	0	4
8	41	0	4
8	42	0	4
8	43	0	4
8	44	0	4
8	45	0	4
8	46	0	4
8	47	0	4
8	48	0	4
8	50	0	4
8	51	0	4
8	52	0	4
8	53	0	4
8	54	0	4
8	55	0	4
8	56	0	4
8	57	0	4
8	58	0	4
8	59	0	4
8	60	0	4
8	61	0	4
8	62	0	4
8	63	0	4
8	64	0	4
8	65	0	4
8	66	0	4
8	67	0	4
8	68	0	4
8	69	0	4
8	70	0	4
8	71	0	4
8	72	0	4
8	73	0	4
8	74	0	4
8	75	0	4
8	76	0	4
8	77	0	4
8	78	0	4
8	79	0	4
8	80	0	4
8	81	0	4
8	82	0	4
8	83	0	4
8	84	0	4
8	85	0	4
8	86	0	4
8	87	0	4
8	88	0	4
8	89	0	4
8	90	0	4
8	91	0	4
8	92	0	4
8	93	0	4
8	94	0	4
8	95	0	4
8	96	0	4
8	97	0	4
8	98	0	4
8	99	0	4
8	101	0	4
8	102	0	4
8	103	0	4
8	105	0	4
8	106	0	4
8	107	0	4
8	108	0	4
8	109	0	4
8	110	0	4
8	111	0	4
8	112	0	4
8	113	0	4
8	114	0	4
8	115	0	4
8	116	0	4
8	117	0	4
8	119	0	4
8	120	0	4
8	121	0	4
8	122	0	4
8	123	0	4
8	124	0	4
8	125	0	4
8	126	0	4
8	127	0	4
8	128	0	4
8	129	0	4
8	130	0	4
8	131	0	4
8	132	0	4
8	133	0	4
8	134	0	4
8	135	0	4
8	136	0	4
8	137	0	4
8	138	0	4
8	139	0	4
8	140	0	4
8	141	0	4
8	143	0	4
8	144	0	4
8	145	0	4
8	146	0	4
8	147	0	4
8	148	0	4
8	149	0	4
8	150	0	4
8	151	0	4
8	152	0	4
8	153	0	4
8	154	0	4
8	155	0	4
8	156	0	4
8	157	0	4
8	158	0	4
8	159	0	4
8	160	0	4
8	161	0	4
8	162	0	4
8	163	0	4
8	164	0	4
8	165	0	4
8	166	0	4
8	167	0	4
8	168	0	4
8	169	0	4
8	170	0	4
8	171	0	4
8	172	0	4
8	173	0	4
8	174	0	4
8	175	0	4
8	176	0	4
8	177	0	4
8	178	0	4
8	180	0	4
8	181	0	4
8	182	0	4
8	183	0	4
8	184	0	4
8	185	0	4
8	186	0	4
8	187	0	4
8	188	0	4
8	189	0	4
8	191	0	4
8	192	0	4
8	193	0	4
8	194	0	4
8	195	0	4
8	196	0	4
8	197	0	4
8	198	0	4
8	199	0	4
8	200	0	4
8	201	0	4
8	202	0	4
8	203	0	4
8	204	0	4
8	205	0	4
8	206	0	4
8	207	0	4
8	208	0	4
8	209	0	4
8	210	0	4
8	211	0	4
8	212	0	4
8	213	0	4
8	214	0	4
8	215	0	4
8	216	0	4
8	217	0	4
8	218	0	4
8	219	0	4
8	220	0	4
8	221	0	4
8	222	0	4
8	223	0	4
8	224	0	4
8	225	0	4
8	226	0	4
8	227	0	4
8	228	0	4
8	229	0	4
8	230	0	4
8	231	0	4
8	232	0	4
8	233	0	4
8	234	0	4
8	235	0	4
8	236	0	4
8	237	0	4
8	238	0	4
8	239	0	4
8	240	0	4
8	241	0	4
8	242	0	4
8	243	0	4
8	244	0	4
8	245	0	4
8	246	0	4
8	247	0	4
8	248	0	4
8	249	0	4
8	250	0	4
8	251	0	4
8	252	0	4
8	253	0	4
8	254	0	4
8	255	0	4
8	256	0	4
8	257	0	4
8	258	0	4
8	259	0	4
8	260	0	4
8	261	0	4
8	262	0	4
8	263	0	4
8	264	0	4
8	265	0	4
8	266	0	4
8	267	0	4
8	268	0	4
8	269	0	4
8	270	0	4
8	271	0	4
8	272	0	4
8	273	0	4
8	274	0	4
8	275	0	4
8	276	0	4
8	277	0	4
8	278	0	4
8	279	0	4
8	280	0	4
8	281	0	4
8	282	0	4
8	283	0	4
8	284	0	4
8	285	0	4
8	286	0	4
8	287	0	4
8	288	0	4
8	289	0	4
8	290	0	4
8	291	0	4
8	292	0	4
8	294	0	4
8	295	0	4
8	296	0	4
8	298	0	4
8	299	0	4
8	300	0	4
8	301	0	4
8	302	0	4
8	303	0	4
8	304	0	4
8	305	0	4
8	306	0	4
8	307	0	4
8	308	0	4
8	309	0	4
8	310	0	4
8	311	0	4
8	312	0	4
8	313	0	4
8	314	0	4
8	315	0	4
8	316	0	4
8	317	0	4
8	318	0	4
8	319	0	4
8	320	0	4
8	321	0	4
8	322	0	4
8	323	0	4
8	324	0	4
8	325	0	4
8	327	0	4
8	328	0	4
8	329	0	4
8	330	0	4
8	332	0	4
8	333	0	4
8	334	0	4
8	335	0	4
8	336	0	4
8	337	0	4
8	338	0	4
8	339	0	4
8	341	0	4
8	343	0	4
8	344	0	4
8	345	0	4
8	346	0	4
8	347	0	4
8	348	0	4
8	349	0	4
8	350	0	4
8	351	0	4
8	352	0	4
8	353	0	4
8	354	0	4
8	355	0	4
8	356	0	4
8	357	0	4
8	358	0	4
8	359	0	4
8	360	0	4
8	361	0	4
8	362	0	4
8	363	0	4
8	364	0	4
8	365	0	4
8	366	0	4
8	367	0	4
8	368	0	4
8	369	0	4
8	370	0	4
8	371	0	4
8	372	0	4
8	373	0	4
8	374	0	4
8	375	0	4
8	376	0	4
8	377	0	4
8	378	0	4
8	379	0	4
8	380	0	4
8	381	0	4
8	382	0	4
8	383	0	4
8	384	0	4
8	385	0	4
8	386	0	4
8	387	0	4
8	388	0	4
8	389	0	4
8	390	0	4
8	391	0	4
8	392	0	4
8	393	0	4
8	394	0	4
8	395	0	4
8	396	0	4
8	397	0	4
8	398	0	4
8	399	0	4
8	400	0	4
8	401	0	4
8	402	0	4
8	403	0	4
8	404	0	4
8	405	0	4
8	406	0	4
8	407	0	4
8	408	0	4
8	409	0	4
8	410	0	4
8	411	0	4
8	412	0	4
8	413	0	4
8	414	0	4
8	415	0	4
8	416	0	4
8	417	0	4
8	419	0	4
8	420	0	4
8	421	0	4
8	422	0	4
8	423	0	4
8	425	0	4
8	426	0	4
8	427	0	4
8	428	0	4
8	429	0	4
8	430	0	4
8	431	0	4
8	432	0	4
8	433	0	4
8	434	0	4
8	435	0	4
8	436	0	4
8	437	0	4
8	438	0	4
8	439	0	4
8	441	0	4
8	442	0	4
8	443	0	4
8	444	0	4
8	445	0	4
8	446	0	4
8	447	0	4
8	448	0	4
8	449	0	4
8	450	0	4
8	451	0	4
8	452	0	4
8	453	0	4
8	454	0	4
8	455	0	4
8	456	0	4
8	457	0	4
8	458	0	4
8	459	0	4
8	460	0	4
8	461	0	4
8	462	0	4
8	463	0	4
8	464	0	4
8	465	0	4
8	466	0	4
8	467	0	4
8	468	0	4
8	469	0	4
8	470	0	4
8	471	0	4
8	472	0	4
8	473	0	4
8	474	0	4
8	475	0	4
8	476	0	4
8	477	0	4
8	478	0	4
8	479	0	4
8	480	0	4
8	481	0	4
8	482	0	4
8	483	0	4
8	484	0	4
8	485	0	4
8	486	0	4
8	487	0	4
8	488	0	4
8	489	0	4
8	490	0	4
8	491	0	4
8	492	0	4
8	493	0	4
8	494	0	4
8	495	0	4
8	496	0	4
8	497	0	4
8	498	0	4
8	499	0	4
8	500	0	4
8	501	0	4
8	502	0	4
8	504	0	4
8	505	0	4
8	506	0	4
8	507	0	4
8	508	0	4
8	509	0	4
8	510	0	4
8	511	0	4
8	512	0	4
8	513	0	4
8	514	0	4
8	515	0	4
8	516	0	4
8	517	0	4
8	518	0	4
8	519	0	4
8	520	0	4
8	521	0	4
8	522	0	4
8	523	0	4
8	524	0	4
8	525	0	4
8	526	0	4
8	527	0	4
8	528	0	4
8	529	0	4
8	530	0	4
8	531	0	4
8	532	0	4
8	533	0	4
8	534	0	4
8	535	0	4
8	536	0	4
8	537	0	4
8	538	0	4
8	539	0	4
8	540	0	4
8	541	0	4
8	542	0	4
8	543	0	4
8	544	0	4
8	545	0	4
8	546	0	4
8	547	0	4
8	548	0	4
8	549	0	4
8	550	0	4
8	551	0	4
8	552	0	4
8	553	0	4
8	555	0	4
8	556	0	4
8	557	0	4
8	558	0	4
8	559	0	4
8	560	0	4
8	561	0	4
8	562	0	4
8	563	0	4
8	564	0	4
8	565	0	4
8	566	0	4
8	567	0	4
8	568	0	4
8	569	0	4
8	570	0	4
8	571	0	4
8	572	0	4
8	573	0	4
8	575	0	4
8	576	0	4
8	577	0	4
8	578	0	4
8	579	0	4
8	580	0	4
8	581	0	4
8	582	0	4
8	583	0	4
8	584	0	4
8	585	0	4
8	586	0	4
8	587	0	4
8	588	0	4
8	589	0	4
8	590	0	4
8	591	0	4
8	592	0	4
8	593	0	4
8	594	0	4
8	595	0	4
8	596	0	4
8	597	0	4
8	598	0	4
8	599	0	4
8	600	0	4
8	601	0	4
8	602	0	4
8	603	0	4
8	604	0	4
8	605	0	4
8	606	0	4
8	607	0	4
8	608	0	4
8	609	0	4
8	610	0	4
8	611	0	4
8	612	0	4
8	613	0	4
8	614	0	4
8	615	0	4
8	616	0	4
8	617	0	4
8	618	0	4
8	619	0	4
8	620	0	4
8	621	0	4
8	622	0	4
8	623	0	4
8	624	0	4
8	625	0	4
8	626	0	4
8	627	0	4
8	628	0	4
8	629	0	4
8	630	0	4
8	631	0	4
8	632	0	4
8	633	0	4
8	634	0	4
8	635	0	4
8	636	0	4
8	637	0	4
8	638	0	4
8	639	0	4
8	640	0	4
8	641	0	4
8	642	0	4
8	643	0	4
8	644	0	4
8	645	0	4
8	646	0	4
8	647	0	4
8	648	0	4
8	649	0	4
8	650	0	4
8	651	0	4
8	652	0	4
8	653	0	4
8	654	0	4
8	655	0	4
8	656	0	4
8	657	0	4
8	658	0	4
8	659	0	4
8	660	0	4
8	661	0	4
8	662	0	4
8	663	0	4
8	664	0	4
8	665	0	4
8	666	0	4
8	667	0	4
8	668	0	4
8	669	0	4
8	670	0	4
8	671	0	4
8	672	0	4
8	673	0	4
8	674	0	4
8	675	0	4
8	676	0	4
8	677	0	4
8	678	0	4
8	679	0	4
8	680	0	4
8	681	0	4
8	682	0	4
8	683	0	4
8	684	0	4
8	685	0	4
8	686	0	4
8	687	0	4
8	688	0	4
8	689	0	4
8	690	0	4
8	691	0	4
8	692	0	4
8	693	0	4
8	694	0	4
8	695	0	4
8	696	0	4
8	697	0	4
8	698	0	4
8	699	0	4
8	700	0	4
8	701	0	4
8	702	0	4
8	703	0	4
8	704	0	4
8	705	0	4
8	706	0	4
8	707	0	4
8	708	0	4
8	709	0	4
8	710	0	4
8	711	0	4
8	712	0	4
8	713	0	4
8	714	0	4
8	715	0	4
8	716	0	4
8	717	0	4
8	718	0	4
8	720	0	4
8	721	0	4
8	722	0	4
8	723	0	4
8	724	0	4
8	725	0	4
8	726	0	4
8	727	0	4
8	728	0	4
8	729	0	4
8	730	0	4
8	731	0	4
8	732	0	4
8	733	0	4
8	734	0	4
8	735	0	4
8	736	0	4
8	737	0	4
8	738	0	4
8	739	0	4
8	740	0	4
8	741	0	4
8	742	0	4
8	743	0	4
8	744	0	4
8	745	0	4
8	746	0	4
8	747	0	4
8	748	0	4
8	749	0	4
8	750	0	4
8	751	0	4
8	752	0	4
8	753	0	4
8	754	0	4
8	755	0	4
8	756	0	4
8	757	0	4
8	758	0	4
8	759	0	4
8	760	0	4
8	761	0	4
8	762	0	4
8	763	0	4
8	764	0	4
8	765	0	4
8	766	0	4
8	767	0	4
8	768	0	4
8	769	0	4
8	771	0	4
8	772	0	4
8	773	0	4
8	775	0	4
8	777	0	4
8	778	0	4
8	781	0	4
8	782	0	4
8	784	0	4
8	785	0	4
8	787	0	4
8	788	0	4
8	789	0	4
8	790	0	4
8	791	0	4
8	793	0	4
8	796	0	4
8	800	0	4
8	802	0	4
8	803	0	4
8	804	0	4
8	805	0	4
8	808	0	4
10	1	0	6
10	2	0	6
10	3	0	6
10	4	0	6
10	5	0	6
10	6	0	6
10	7	0	6
10	8	0	6
10	9	0	6
10	10	0	6
10	11	0	6
10	12	0	6
10	13	0	6
10	14	0	6
10	15	0	6
10	16	0	6
10	17	0	6
10	18	0	6
10	19	0	6
10	20	0	6
10	21	0	6
10	22	0	6
10	23	0	6
10	24	0	6
10	25	0	6
10	26	0	6
10	27	0	6
10	28	0	6
10	29	0	6
10	30	0	6
10	31	0	6
10	33	0	6
10	34	0	6
10	35	0	6
10	36	0	6
10	37	0	6
10	38	0	6
10	39	0	6
10	40	0	6
10	42	0	6
10	43	0	6
10	44	0	6
10	45	0	6
10	46	0	6
10	47	0	6
10	48	0	6
10	49	0	6
10	50	0	6
10	51	0	6
10	52	0	6
10	53	0	6
10	54	0	6
10	55	0	6
10	56	0	6
10	57	0	6
10	58	0	6
10	59	0	6
10	60	0	6
10	61	0	6
10	62	0	6
10	63	0	6
10	64	0	6
10	65	0	6
10	66	0	6
10	67	0	6
10	68	0	6
10	69	0	6
10	70	0	6
10	71	0	6
10	72	0	6
10	73	0	6
10	74	0	6
10	75	0	6
10	76	0	6
10	77	0	6
10	78	0	6
10	79	0	6
10	80	0	6
10	81	0	6
10	82	0	6
10	83	0	6
10	84	0	6
10	85	0	6
10	86	0	6
10	87	0	6
10	88	0	6
10	89	0	6
10	90	0	6
10	91	0	6
10	92	0	6
10	93	0	6
10	94	0	6
10	95	0	6
10	96	0	6
10	97	0	6
10	98	0	6
10	99	0	6
10	100	0	6
10	101	0	6
10	102	0	6
10	103	0	6
10	104	0	6
10	105	0	6
10	106	0	6
10	107	0	6
10	108	0	6
10	109	0	6
10	110	0	6
10	111	0	6
10	112	0	6
10	113	0	6
10	114	0	6
10	115	0	6
10	116	0	6
10	117	0	6
10	118	0	6
10	119	0	6
10	120	0	6
10	121	0	6
10	122	0	6
10	123	0	6
10	124	0	6
10	125	0	6
10	126	0	6
10	127	0	6
10	128	0	6
10	129	0	6
10	130	0	6
10	131	0	6
10	132	0	6
10	133	0	6
10	134	0	6
10	135	0	6
10	136	0	6
10	137	0	6
10	138	0	6
10	139	0	6
10	140	0	6
10	141	0	6
10	143	0	6
10	144	0	6
10	145	0	6
10	146	0	6
10	147	0	6
10	148	0	6
10	149	0	6
10	150	0	6
10	151	0	6
10	152	0	6
10	153	0	6
10	154	0	6
10	155	0	6
10	156	0	6
10	157	0	6
10	158	0	6
10	159	0	6
10	160	0	6
10	161	0	6
10	163	0	6
10	164	0	6
10	165	0	6
10	166	0	6
10	167	0	6
10	168	0	6
10	169	0	6
10	170	0	6
10	171	0	6
10	172	0	6
10	173	0	6
10	174	0	6
10	175	0	6
10	176	0	6
10	177	0	6
10	178	0	6
10	179	0	6
10	180	0	6
10	181	0	6
10	182	0	6
10	183	0	6
10	184	0	6
10	185	0	6
10	186	0	6
10	188	0	6
10	189	0	6
10	190	0	6
10	191	0	6
10	192	0	6
10	193	0	6
10	194	0	6
10	195	0	6
10	196	0	6
10	197	0	6
10	198	0	6
10	199	0	6
10	200	0	6
10	201	0	6
10	202	0	6
10	203	0	6
10	204	0	6
10	205	0	6
10	206	0	6
10	207	0	6
10	208	0	6
10	209	0	6
10	210	0	6
10	211	0	6
10	212	0	6
10	213	0	6
10	214	0	6
10	216	0	6
10	217	0	6
10	219	0	6
10	220	0	6
10	221	0	6
10	222	0	6
10	223	0	6
10	224	0	6
10	225	0	6
10	226	0	6
10	227	0	6
10	228	0	6
10	229	0	6
10	230	0	6
10	231	0	6
10	232	0	6
10	233	0	6
10	234	0	6
10	235	0	6
10	236	0	6
10	237	0	6
10	238	0	6
10	239	0	6
10	240	0	6
10	241	0	6
10	242	0	6
10	243	0	6
10	244	0	6
10	245	0	6
10	246	0	6
10	247	0	6
10	248	0	6
10	249	0	6
10	250	0	6
10	251	0	6
10	252	0	6
10	253	0	6
10	254	0	6
10	255	0	6
10	256	0	6
10	257	0	6
10	258	0	6
10	259	0	6
10	260	0	6
10	261	0	6
10	262	0	6
10	263	0	6
10	264	0	6
10	265	0	6
10	266	0	6
10	267	0	6
10	268	0	6
10	269	0	6
10	270	0	6
10	271	0	6
10	272	0	6
10	273	0	6
10	274	0	6
10	275	0	6
10	276	0	6
10	277	0	6
10	278	0	6
10	279	0	6
10	280	0	6
10	281	0	6
10	282	0	6
10	283	0	6
10	284	0	6
10	285	0	6
10	286	0	6
10	287	0	6
10	288	0	6
10	289	0	6
10	290	0	6
10	292	0	6
10	293	0	6
10	294	0	6
10	295	0	6
10	296	0	6
10	297	0	6
10	298	0	6
10	299	0	6
10	300	0	6
10	301	0	6
10	302	0	6
10	303	0	6
10	304	0	6
10	305	0	6
10	306	0	6
10	308	0	6
10	309	0	6
10	310	0	6
10	311	0	6
10	312	0	6
10	313	0	6
10	314	0	6
10	315	0	6
10	316	0	6
10	317	0	6
10	318	0	6
10	319	0	6
10	320	0	6
10	321	0	6
10	322	0	6
10	323	0	6
10	324	0	6
10	325	0	6
10	326	0	6
10	327	0	6
10	328	0	6
10	329	0	6
10	330	0	6
10	331	0	6
10	332	0	6
10	333	0	6
10	334	0	6
10	335	0	6
10	336	0	6
10	337	0	6
10	339	0	6
10	340	0	6
10	341	0	6
10	342	0	6
10	343	0	6
10	344	0	6
10	345	0	6
10	346	0	6
10	347	0	6
10	348	0	6
10	349	0	6
10	350	0	6
10	351	0	6
10	352	0	6
10	353	0	6
10	354	0	6
10	355	0	6
10	356	0	6
10	357	0	6
10	358	0	6
10	359	0	6
10	360	0	6
10	362	0	6
10	363	0	6
10	364	0	6
10	365	0	6
10	366	0	6
10	367	0	6
10	368	0	6
10	369	0	6
10	370	0	6
10	371	0	6
10	372	0	6
10	373	0	6
10	374	0	6
10	375	0	6
10	377	0	6
10	379	0	6
10	380	0	6
10	381	0	6
10	382	0	6
10	383	0	6
10	384	0	6
10	385	0	6
10	386	0	6
10	387	0	6
10	388	0	6
10	389	0	6
10	390	0	6
10	391	0	6
10	392	0	6
10	393	0	6
10	394	0	6
10	395	0	6
10	396	0	6
10	397	0	6
10	398	0	6
10	399	0	6
10	400	0	6
10	401	0	6
10	402	0	6
10	403	0	6
10	404	0	6
10	405	0	6
10	406	0	6
10	407	0	6
10	408	0	6
10	409	0	6
10	410	0	6
10	411	0	6
10	412	0	6
10	413	0	6
10	415	0	6
10	416	0	6
10	417	0	6
10	418	0	6
10	419	0	6
10	420	0	6
10	421	0	6
10	422	0	6
10	423	0	6
10	425	0	6
10	426	0	6
10	427	0	6
10	429	0	6
10	430	0	6
10	431	0	6
10	432	0	6
10	433	0	6
10	434	0	6
10	435	0	6
10	436	0	6
10	437	0	6
10	438	0	6
10	439	0	6
10	440	0	6
10	441	0	6
10	442	0	6
10	443	0	6
10	444	0	6
10	445	0	6
10	446	0	6
10	447	0	6
10	448	0	6
10	449	0	6
10	450	0	6
10	451	0	6
10	452	0	6
10	453	0	6
10	454	0	6
10	455	0	6
10	456	0	6
10	457	0	6
10	458	0	6
10	459	0	6
10	460	0	6
10	461	0	6
10	462	0	6
10	463	0	6
10	464	0	6
10	465	0	6
10	466	0	6
10	467	0	6
10	468	0	6
10	469	0	6
10	470	0	6
10	471	0	6
10	472	0	6
10	473	0	6
10	474	0	6
10	475	0	6
10	476	0	6
10	477	0	6
10	478	0	6
10	479	0	6
10	480	0	6
10	481	0	6
10	482	0	6
10	483	0	6
10	484	0	6
10	485	0	6
10	486	0	6
10	487	0	6
10	488	0	6
10	489	0	6
10	490	0	6
10	491	0	6
10	492	0	6
10	493	0	6
10	494	0	6
10	495	0	6
10	496	0	6
10	497	0	6
10	498	0	6
10	499	0	6
10	500	0	6
10	501	0	6
10	502	0	6
10	503	0	6
10	504	0	6
10	505	0	6
10	506	0	6
10	507	0	6
10	508	0	6
10	509	0	6
10	510	0	6
10	511	0	6
10	512	0	6
10	513	0	6
10	514	0	6
10	515	0	6
10	516	0	6
10	517	0	6
10	518	0	6
10	519	0	6
10	520	0	6
10	521	0	6
10	522	0	6
10	523	0	6
10	524	0	6
10	525	0	6
10	526	0	6
10	527	0	6
10	528	0	6
10	529	0	6
10	530	0	6
10	531	0	6
10	532	0	6
10	533	0	6
10	534	0	6
10	535	0	6
10	536	0	6
10	537	0	6
10	538	0	6
10	539	0	6
10	540	0	6
10	541	0	6
10	542	0	6
10	543	0	6
10	544	0	6
10	545	0	6
10	546	0	6
10	547	0	6
10	548	0	6
10	549	0	6
10	550	0	6
10	551	0	6
10	552	0	6
10	553	0	6
10	554	0	6
10	555	0	6
10	556	0	6
10	557	0	6
10	558	0	6
10	559	0	6
10	560	0	6
10	561	0	6
10	562	0	6
10	563	0	6
10	564	0	6
10	565	0	6
10	567	0	6
10	568	0	6
10	569	0	6
10	570	0	6
10	571	0	6
10	573	0	6
10	574	0	6
10	575	0	6
10	576	0	6
10	577	0	6
10	578	0	6
10	579	0	6
10	580	0	6
10	581	0	6
10	582	0	6
10	583	0	6
10	584	0	6
10	585	0	6
10	586	0	6
10	587	0	6
10	588	0	6
10	589	0	6
10	590	0	6
10	591	0	6
10	592	0	6
10	593	0	6
10	594	0	6
10	595	0	6
10	596	0	6
10	597	0	6
10	598	0	6
10	599	0	6
10	600	0	6
10	601	0	6
10	602	0	6
10	603	0	6
10	604	0	6
10	605	0	6
10	606	0	6
10	607	0	6
10	608	0	6
10	609	0	6
10	610	0	6
10	611	0	6
10	612	0	6
10	613	0	6
10	614	0	6
10	615	0	6
10	616	0	6
10	617	0	6
10	618	0	6
10	619	0	6
10	620	0	6
10	621	0	6
10	622	0	6
10	623	0	6
10	624	0	6
10	625	0	6
10	626	0	6
10	627	0	6
10	628	0	6
10	629	0	6
10	630	0	6
10	631	0	6
10	632	0	6
10	633	0	6
10	634	0	6
10	635	0	6
10	636	0	6
10	637	0	6
10	638	0	6
10	639	0	6
10	640	0	6
10	641	0	6
10	642	0	6
10	643	0	6
10	644	0	6
10	645	0	6
10	646	0	6
10	647	0	6
10	648	0	6
10	649	0	6
10	650	0	6
10	651	0	6
10	652	0	6
10	653	0	6
10	654	0	6
10	655	0	6
10	656	0	6
10	657	0	6
10	658	0	6
10	659	0	6
10	660	0	6
10	661	0	6
10	662	0	6
10	663	0	6
10	664	0	6
10	665	0	6
10	666	0	6
10	667	0	6
10	668	0	6
10	669	0	6
10	670	0	6
10	671	0	6
10	672	0	6
10	673	0	6
10	674	0	6
10	675	0	6
10	676	0	6
10	677	0	6
10	678	0	6
10	679	0	6
10	680	0	6
10	681	0	6
10	682	0	6
10	683	0	6
10	684	0	6
10	685	0	6
10	686	0	6
10	687	0	6
10	688	0	6
10	689	0	6
10	690	0	6
10	691	0	6
10	692	0	6
10	693	0	6
10	694	0	6
10	695	0	6
10	696	0	6
10	697	0	6
10	698	0	6
10	699	0	6
10	700	0	6
10	701	0	6
10	703	0	6
10	704	0	6
10	705	0	6
10	706	0	6
10	707	0	6
10	708	0	6
10	709	0	6
10	710	0	6
10	711	0	6
10	712	0	6
10	713	0	6
10	714	0	6
10	715	0	6
10	716	0	6
10	717	0	6
10	718	0	6
10	719	0	6
10	720	0	6
10	721	0	6
10	722	0	6
10	723	0	6
10	724	0	6
10	725	0	6
10	726	0	6
10	727	0	6
10	729	0	6
10	730	0	6
10	731	0	6
10	732	0	6
10	733	0	6
10	734	0	6
10	735	0	6
10	736	0	6
10	737	0	6
10	738	0	6
10	739	0	6
10	740	0	6
10	741	0	6
10	742	0	6
10	743	0	6
10	744	0	6
10	745	0	6
10	746	0	6
10	747	0	6
10	748	0	6
10	749	0	6
10	750	0	6
10	751	0	6
10	752	0	6
10	753	0	6
10	754	0	6
10	755	0	6
10	756	0	6
10	757	0	6
10	758	0	6
10	759	0	6
10	760	0	6
10	761	0	6
10	762	0	6
10	763	0	6
10	764	0	6
10	765	0	6
10	766	0	6
10	767	0	6
10	768	0	6
10	769	0	6
10	771	0	6
10	772	0	6
10	773	0	6
10	775	0	6
10	777	0	6
10	778	0	6
10	781	0	6
10	782	0	6
10	784	0	6
10	785	0	6
10	787	0	6
10	788	0	6
10	789	0	6
10	790	0	6
10	791	0	6
10	793	0	6
10	796	0	6
10	800	0	6
10	802	0	6
10	803	0	6
10	804	0	6
10	805	0	6
10	808	0	6
11	1	0	9
11	2	0	9
11	3	0	9
11	4	0	9
11	5	0	9
11	6	0	9
11	7	0	9
11	8	0	9
11	9	0	9
11	10	0	9
11	11	0	9
11	12	0	9
11	13	0	9
11	14	0	9
11	15	0	9
11	16	0	9
11	17	0	9
11	18	0	9
11	19	0	9
11	20	0	9
11	21	0	9
11	22	0	9
11	23	0	9
11	24	0	9
11	25	0	9
11	26	0	9
11	27	0	9
11	28	0	9
11	29	0	9
11	30	0	9
11	31	0	9
11	32	0	9
11	33	0	9
11	34	0	9
11	35	0	9
11	36	0	9
11	37	0	9
11	38	0	9
11	39	0	9
11	40	0	9
11	41	0	9
11	42	0	9
11	43	0	9
11	44	0	9
11	45	0	9
11	46	0	9
11	47	0	9
11	48	0	9
11	49	0	9
11	50	0	9
11	51	0	9
11	52	0	9
11	53	0	9
11	54	0	9
11	55	0	9
11	56	0	9
11	57	0	9
11	58	0	9
11	59	0	9
11	60	0	9
11	61	0	9
11	62	0	9
11	63	0	9
11	64	0	9
11	65	0	9
11	66	0	9
11	67	0	9
11	68	0	9
11	69	0	9
11	70	0	9
11	71	0	9
11	72	0	9
11	73	0	9
11	74	0	9
11	75	0	9
11	76	0	9
11	77	0	9
11	78	0	9
11	79	0	9
11	80	0	9
11	81	0	9
11	82	0	9
11	83	0	9
11	84	0	9
11	85	0	9
11	86	0	9
11	87	0	9
11	88	0	9
11	89	0	9
11	90	0	9
11	91	0	9
11	92	0	9
11	93	0	9
11	94	0	9
11	95	0	9
11	96	0	9
11	97	0	9
11	98	0	9
11	99	0	9
11	100	0	9
11	101	0	9
11	103	0	9
11	104	0	9
11	105	0	9
11	106	0	9
11	107	0	9
11	108	0	9
11	109	0	9
11	110	0	9
11	111	0	9
11	112	0	9
11	113	0	9
11	114	0	9
11	115	0	9
11	116	0	9
11	117	0	9
11	118	0	9
11	119	0	9
11	120	0	9
11	121	0	9
11	122	0	9
11	123	0	9
11	124	0	9
11	125	0	9
11	126	0	9
11	127	0	9
11	128	0	9
11	129	0	9
11	130	0	9
11	131	0	9
11	132	0	9
11	133	0	9
11	134	0	9
11	135	0	9
11	136	0	9
11	137	0	9
11	138	0	9
11	139	0	9
11	140	0	9
11	141	0	9
11	142	0	9
11	143	0	9
11	144	0	9
11	145	0	9
11	146	0	9
11	147	0	9
11	148	0	9
11	149	0	9
11	150	0	9
11	151	0	9
11	152	0	9
11	153	0	9
11	154	0	9
11	155	0	9
11	156	0	9
11	157	0	9
11	158	0	9
11	159	0	9
11	160	0	9
11	161	0	9
11	162	0	9
11	163	0	9
11	164	0	9
11	165	0	9
11	166	0	9
11	167	0	9
11	168	0	9
11	169	0	9
11	170	0	9
11	171	0	9
11	172	0	9
11	173	0	9
11	174	0	9
11	175	0	9
11	176	0	9
11	177	0	9
11	178	0	9
11	179	0	9
11	180	0	9
11	181	0	9
11	182	0	9
11	183	0	9
11	184	0	9
11	185	0	9
11	186	0	9
11	187	0	9
11	188	0	9
11	189	0	9
11	191	0	9
11	192	0	9
11	193	0	9
11	194	0	9
11	195	0	9
11	196	0	9
11	197	0	9
11	198	0	9
11	200	0	9
11	201	0	9
11	202	0	9
11	203	0	9
11	204	0	9
11	205	0	9
11	206	0	9
11	207	0	9
11	208	0	9
11	209	0	9
11	210	0	9
11	211	0	9
11	212	0	9
11	213	0	9
11	214	0	9
11	215	0	9
11	216	0	9
11	217	0	9
11	218	0	9
11	219	0	9
11	220	0	9
11	221	0	9
11	222	0	9
11	223	0	9
11	224	0	9
11	225	0	9
11	226	0	9
11	227	0	9
11	228	0	9
11	229	0	9
11	230	0	9
11	231	0	9
11	232	0	9
11	233	0	9
11	234	0	9
11	235	0	9
11	236	0	9
11	237	0	9
11	238	0	9
11	239	0	9
11	240	0	9
11	241	0	9
11	242	0	9
11	243	0	9
11	244	0	9
11	245	0	9
11	246	0	9
11	247	0	9
11	248	0	9
11	249	0	9
11	250	0	9
11	251	0	9
11	252	0	9
11	253	0	9
11	254	0	9
11	255	0	9
11	256	0	9
11	257	0	9
11	258	0	9
11	259	0	9
11	260	0	9
11	261	0	9
11	263	0	9
11	264	0	9
11	265	0	9
11	266	0	9
11	267	0	9
11	268	0	9
11	269	0	9
11	270	0	9
11	271	0	9
11	272	0	9
11	273	0	9
11	275	0	9
11	276	0	9
11	277	0	9
11	278	0	9
11	279	0	9
11	280	0	9
11	281	0	9
11	282	0	9
11	283	0	9
11	284	0	9
11	285	0	9
11	286	0	9
11	288	0	9
11	289	0	9
11	290	0	9
11	291	0	9
11	292	0	9
11	293	0	9
11	294	0	9
11	295	0	9
11	296	0	9
11	297	0	9
11	298	0	9
11	299	0	9
11	300	0	9
11	301	0	9
11	302	0	9
11	303	0	9
11	304	0	9
11	305	0	9
11	306	0	9
11	307	0	9
11	308	0	9
11	309	0	9
11	310	0	9
11	311	0	9
11	312	0	9
11	313	0	9
11	314	0	9
11	315	0	9
11	316	0	9
11	317	0	9
11	318	0	9
11	321	0	9
11	322	0	9
11	323	0	9
11	324	0	9
11	325	0	9
11	326	0	9
11	327	0	9
11	328	0	9
11	329	0	9
11	330	0	9
11	331	0	9
11	332	0	9
11	333	0	9
11	334	0	9
11	335	0	9
11	336	0	9
11	337	0	9
11	338	0	9
11	339	0	9
11	340	0	9
11	341	0	9
11	342	0	9
11	343	0	9
11	344	0	9
11	345	0	9
11	346	0	9
11	347	0	9
11	348	0	9
11	349	0	9
11	350	0	9
11	351	0	9
11	352	0	9
11	353	0	9
11	354	0	9
11	355	0	9
11	356	0	9
11	357	0	9
11	358	0	9
11	359	0	9
11	360	0	9
11	361	0	9
11	362	0	9
11	363	0	9
11	364	0	9
11	366	0	9
11	367	0	9
11	368	0	9
11	369	0	9
11	370	0	9
11	371	0	9
11	372	0	9
11	373	0	9
11	374	0	9
11	375	0	9
11	376	0	9
11	377	0	9
11	378	0	9
11	379	0	9
11	380	0	9
11	381	0	9
11	382	0	9
11	383	0	9
11	385	0	9
11	386	0	9
11	387	0	9
11	389	0	9
11	390	0	9
11	391	0	9
11	392	0	9
11	393	0	9
11	394	0	9
11	395	0	9
11	396	0	9
11	397	0	9
11	398	0	9
11	399	0	9
11	400	0	9
11	401	0	9
11	402	0	9
11	403	0	9
11	404	0	9
11	405	0	9
11	406	0	9
11	407	0	9
11	408	0	9
11	409	0	9
11	410	0	9
11	411	0	9
11	412	0	9
11	414	0	9
11	415	0	9
11	416	0	9
11	417	0	9
11	418	0	9
11	419	0	9
11	420	0	9
11	421	0	9
11	422	0	9
11	423	0	9
11	424	0	9
11	425	0	9
11	426	0	9
11	427	0	9
11	428	0	9
11	429	0	9
11	430	0	9
11	431	0	9
11	432	0	9
11	433	0	9
11	434	0	9
11	435	0	9
11	436	0	9
11	437	0	9
11	438	0	9
11	439	0	9
11	440	0	9
11	441	0	9
11	442	0	9
11	443	0	9
11	444	0	9
11	445	0	9
11	446	0	9
11	447	0	9
11	448	0	9
11	449	0	9
11	450	0	9
11	451	0	9
11	452	0	9
11	453	0	9
11	454	0	9
11	455	0	9
11	456	0	9
11	457	0	9
11	458	0	9
11	459	0	9
11	460	0	9
11	461	0	9
11	462	0	9
11	463	0	9
11	464	0	9
11	465	0	9
11	467	0	9
11	468	0	9
11	469	0	9
11	470	0	9
11	471	0	9
11	472	0	9
11	473	0	9
11	474	0	9
11	475	0	9
11	476	0	9
11	477	0	9
11	478	0	9
11	479	0	9
11	480	0	9
11	481	0	9
11	482	0	9
11	483	0	9
11	484	0	9
11	485	0	9
11	487	0	9
11	488	0	9
11	489	0	9
11	490	0	9
11	491	0	9
11	492	0	9
11	493	0	9
11	494	0	9
11	495	0	9
11	496	0	9
11	497	0	9
11	498	0	9
11	499	0	9
11	500	0	9
11	501	0	9
11	502	0	9
11	503	0	9
11	504	0	9
11	505	0	9
11	507	0	9
11	508	0	9
11	509	0	9
11	510	0	9
11	511	0	9
11	512	0	9
11	513	0	9
11	514	0	9
11	515	0	9
11	516	0	9
11	517	0	9
11	518	0	9
11	519	0	9
11	520	0	9
11	521	0	9
11	522	0	9
11	523	0	9
11	524	0	9
11	525	0	9
11	526	0	9
11	527	0	9
11	528	0	9
11	529	0	9
11	530	0	9
11	531	0	9
11	532	0	9
11	533	0	9
11	534	0	9
11	535	0	9
11	536	0	9
11	537	0	9
11	538	0	9
11	539	0	9
11	540	0	9
11	541	0	9
11	542	0	9
11	543	0	9
11	544	0	9
11	545	0	9
11	546	0	9
11	547	0	9
11	548	0	9
11	549	0	9
11	550	0	9
11	551	0	9
11	552	0	9
11	553	0	9
11	554	0	9
11	555	0	9
11	556	0	9
11	557	0	9
11	558	0	9
11	559	0	9
11	560	0	9
11	561	0	9
11	562	0	9
11	563	0	9
11	564	0	9
11	565	0	9
11	566	0	9
11	567	0	9
11	568	0	9
11	569	0	9
11	570	0	9
11	571	0	9
11	572	0	9
11	573	0	9
11	574	0	9
11	575	0	9
11	576	0	9
11	577	0	9
11	578	0	9
11	579	0	9
11	580	0	9
11	581	0	9
11	582	0	9
11	583	0	9
11	584	0	9
11	585	0	9
11	586	0	9
11	587	0	9
11	588	0	9
11	589	0	9
11	590	0	9
11	591	0	9
11	592	0	9
11	593	0	9
11	594	0	9
11	595	0	9
11	596	0	9
11	597	0	9
11	598	0	9
11	599	0	9
11	600	0	9
11	601	0	9
11	602	0	9
11	603	0	9
11	604	0	9
11	605	0	9
11	606	0	9
11	607	0	9
11	608	0	9
11	609	0	9
11	610	0	9
11	611	0	9
11	612	0	9
11	613	0	9
11	614	0	9
11	615	0	9
11	616	0	9
11	617	0	9
11	618	0	9
11	619	0	9
11	620	0	9
11	621	0	9
11	622	0	9
11	623	0	9
11	624	0	9
11	625	0	9
11	626	0	9
11	627	0	9
11	628	0	9
11	629	0	9
11	630	0	9
11	631	0	9
11	632	0	9
11	633	0	9
11	634	0	9
11	635	0	9
11	636	0	9
11	637	0	9
11	638	0	9
11	639	0	9
11	640	0	9
11	641	0	9
11	642	0	9
11	643	0	9
11	644	0	9
11	645	0	9
11	646	0	9
11	648	0	9
11	649	0	9
11	650	0	9
11	651	0	9
11	652	0	9
11	653	0	9
11	654	0	9
11	655	0	9
11	656	0	9
11	657	0	9
11	658	0	9
11	659	0	9
11	660	0	9
11	661	0	9
11	662	0	9
11	663	0	9
11	664	0	9
11	665	0	9
11	666	0	9
11	667	0	9
11	668	0	9
11	669	0	9
11	670	0	9
11	671	0	9
11	672	0	9
11	673	0	9
11	674	0	9
11	675	0	9
11	676	0	9
11	677	0	9
11	678	0	9
11	679	0	9
11	680	0	9
11	681	0	9
11	682	0	9
11	683	0	9
11	684	0	9
11	685	0	9
11	686	0	9
11	687	0	9
11	688	0	9
11	689	0	9
11	690	0	9
11	691	0	9
11	692	0	9
11	693	0	9
11	694	0	9
11	695	0	9
11	696	0	9
11	697	0	9
11	698	0	9
11	699	0	9
11	700	0	9
11	701	0	9
11	702	0	9
11	703	0	9
11	704	0	9
11	705	0	9
11	706	0	9
11	707	0	9
11	708	0	9
11	709	0	9
11	710	0	9
11	711	0	9
11	712	0	9
11	713	0	9
11	714	0	9
11	715	0	9
11	716	0	9
11	717	0	9
11	719	0	9
11	720	0	9
11	721	0	9
11	722	0	9
11	723	0	9
11	724	0	9
11	725	0	9
11	726	0	9
11	727	0	9
11	728	0	9
11	729	0	9
11	730	0	9
11	731	0	9
11	732	0	9
11	733	0	9
11	734	0	9
11	735	0	9
11	736	0	9
11	737	0	9
11	738	0	9
11	739	0	9
11	740	0	9
11	741	0	9
11	742	0	9
11	743	0	9
11	744	0	9
11	745	0	9
11	746	0	9
11	747	0	9
11	748	0	9
11	749	0	9
11	750	0	9
11	751	0	9
11	752	0	9
11	754	0	9
11	755	0	9
11	756	0	9
11	757	0	9
11	758	0	9
11	759	0	9
11	760	0	9
11	761	0	9
11	762	0	9
11	763	0	9
11	764	0	9
11	765	0	9
11	767	0	9
11	769	0	9
11	771	0	9
11	772	0	9
11	773	0	9
11	775	0	9
11	777	0	9
11	778	0	9
11	781	0	9
11	782	0	9
11	784	0	9
11	785	0	9
11	787	0	9
11	788	0	9
11	789	0	9
11	790	0	9
11	791	0	9
11	793	0	9
11	796	0	9
11	800	0	9
11	802	0	9
11	803	0	9
11	804	0	9
11	805	0	9
11	808	0	9
12	1	0	11
12	2	0	11
12	3	0	11
12	4	0	11
12	5	0	11
12	6	0	11
12	7	0	11
12	8	0	11
12	9	0	11
12	10	0	11
12	11	0	11
12	12	0	11
12	13	0	11
12	14	0	11
12	15	0	11
12	16	0	11
12	17	0	11
12	18	0	11
12	19	0	11
12	20	0	11
12	21	0	11
12	22	0	11
12	23	0	11
12	24	0	11
12	25	0	11
12	26	0	11
12	27	0	11
12	28	0	11
12	29	0	11
12	30	0	11
12	31	0	11
12	32	0	11
12	33	0	11
12	34	0	11
12	35	0	11
12	36	0	11
12	37	0	11
12	38	0	11
12	39	0	11
12	40	0	11
12	41	0	11
12	42	0	11
12	43	0	11
12	44	0	11
12	46	0	11
12	47	0	11
12	48	0	11
12	49	0	11
12	50	0	11
12	51	0	11
12	52	0	11
12	53	0	11
12	54	0	11
12	55	0	11
12	56	0	11
12	57	0	11
12	58	0	11
12	59	0	11
12	60	0	11
12	61	0	11
12	62	0	11
12	63	0	11
12	64	0	11
12	65	0	11
12	66	0	11
12	67	0	11
12	68	0	11
12	69	0	11
12	70	0	11
12	71	0	11
12	72	0	11
12	73	0	11
12	74	0	11
12	75	0	11
12	76	0	11
12	77	0	11
12	78	0	11
12	79	0	11
12	80	0	11
12	81	0	11
12	82	0	11
12	83	0	11
12	84	0	11
12	85	0	11
12	86	0	11
12	87	0	11
12	88	0	11
12	89	0	11
12	90	0	11
12	91	0	11
12	92	0	11
12	93	0	11
12	95	0	11
12	96	0	11
12	97	0	11
12	98	0	11
12	99	0	11
12	100	0	11
12	101	0	11
12	102	0	11
12	103	0	11
12	104	0	11
12	105	0	11
12	106	0	11
12	107	0	11
12	109	0	11
12	110	0	11
12	111	0	11
12	112	0	11
12	113	0	11
12	114	0	11
12	115	0	11
12	116	0	11
12	117	0	11
12	118	0	11
12	119	0	11
12	121	0	11
12	122	0	11
12	123	0	11
12	124	0	11
12	125	0	11
12	126	0	11
12	127	0	11
12	128	0	11
12	129	0	11
12	130	0	11
12	131	0	11
12	132	0	11
12	133	0	11
12	134	0	11
12	135	0	11
12	136	0	11
12	137	0	11
12	138	0	11
12	139	0	11
12	140	0	11
12	141	0	11
12	142	0	11
12	143	0	11
12	144	0	11
12	145	0	11
12	146	0	11
12	147	0	11
12	148	0	11
12	149	0	11
12	150	0	11
12	151	0	11
12	152	0	11
12	153	0	11
12	154	0	11
12	155	0	11
12	156	0	11
12	157	0	11
12	158	0	11
12	159	0	11
12	160	0	11
12	161	0	11
12	162	0	11
12	163	0	11
12	164	0	11
12	165	0	11
12	166	0	11
12	167	0	11
12	168	0	11
12	169	0	11
12	171	0	11
12	172	0	11
12	173	0	11
12	174	0	11
12	175	0	11
12	176	0	11
12	177	0	11
12	178	0	11
12	179	0	11
12	180	0	11
12	181	0	11
12	182	0	11
12	183	0	11
12	184	0	11
12	185	0	11
12	186	0	11
12	187	0	11
12	188	0	11
12	189	0	11
12	190	0	11
12	191	0	11
12	192	0	11
12	193	0	11
12	194	0	11
12	195	0	11
12	196	0	11
12	197	0	11
12	198	0	11
12	199	0	11
12	200	0	11
12	201	0	11
12	202	0	11
12	203	0	11
12	204	0	11
12	205	0	11
12	206	0	11
12	207	0	11
12	208	0	11
12	209	0	11
12	210	0	11
12	211	0	11
12	212	0	11
12	213	0	11
12	214	0	11
12	215	0	11
12	216	0	11
12	217	0	11
12	218	0	11
12	219	0	11
12	220	0	11
12	221	0	11
12	222	0	11
12	223	0	11
12	224	0	11
12	225	0	11
12	226	0	11
12	227	0	11
12	228	0	11
12	229	0	11
12	230	0	11
12	231	0	11
12	232	0	11
12	233	0	11
12	234	0	11
12	235	0	11
12	236	0	11
12	237	0	11
12	238	0	11
12	239	0	11
12	240	0	11
12	241	0	11
12	242	0	11
12	243	0	11
12	244	0	11
12	245	0	11
12	246	0	11
12	247	0	11
12	248	0	11
12	249	0	11
12	250	0	11
12	251	0	11
12	252	0	11
12	253	0	11
12	254	0	11
12	255	0	11
12	256	0	11
12	257	0	11
12	258	0	11
12	259	0	11
12	260	0	11
12	261	0	11
12	262	0	11
12	263	0	11
12	264	0	11
12	265	0	11
12	266	0	11
12	267	0	11
12	268	0	11
12	269	0	11
12	270	0	11
12	271	0	11
12	272	0	11
12	273	0	11
12	274	0	11
12	275	0	11
12	276	0	11
12	277	0	11
12	278	0	11
12	279	0	11
12	280	0	11
12	281	0	11
12	282	0	11
12	283	0	11
12	284	0	11
12	285	0	11
12	286	0	11
12	287	0	11
12	288	0	11
12	289	0	11
12	290	0	11
12	291	0	11
12	292	0	11
12	293	0	11
12	294	0	11
12	295	0	11
12	296	0	11
12	297	0	11
12	298	0	11
12	299	0	11
12	300	0	11
12	301	0	11
12	302	0	11
12	303	0	11
12	304	0	11
12	305	0	11
12	306	0	11
12	307	0	11
12	308	0	11
12	309	0	11
12	310	0	11
12	312	0	11
12	313	0	11
12	314	0	11
12	315	0	11
12	316	0	11
12	317	0	11
12	318	0	11
12	319	0	11
12	321	0	11
12	322	0	11
12	323	0	11
12	324	0	11
12	325	0	11
12	326	0	11
12	327	0	11
12	328	0	11
12	329	0	11
12	330	0	11
12	331	0	11
12	332	0	11
12	333	0	11
12	334	0	11
12	335	0	11
12	336	0	11
12	337	0	11
12	338	0	11
12	339	0	11
12	340	0	11
12	341	0	11
12	342	0	11
12	343	0	11
12	344	0	11
12	345	0	11
12	346	0	11
12	347	0	11
12	348	0	11
12	349	0	11
12	350	0	11
12	351	0	11
12	352	0	11
12	353	0	11
12	354	0	11
12	355	0	11
12	356	0	11
12	357	0	11
12	358	0	11
12	359	0	11
12	360	0	11
12	362	0	11
12	363	0	11
12	364	0	11
12	365	0	11
12	366	0	11
12	367	0	11
12	368	0	11
12	369	0	11
12	370	0	11
12	371	0	11
12	372	0	11
12	373	0	11
12	374	0	11
12	375	0	11
12	376	0	11
12	377	0	11
12	378	0	11
12	379	0	11
12	380	0	11
12	381	0	11
12	382	0	11
12	383	0	11
12	384	0	11
12	385	0	11
12	386	0	11
12	387	0	11
12	388	0	11
12	389	0	11
12	390	0	11
12	391	0	11
12	392	0	11
12	393	0	11
12	394	0	11
12	395	0	11
12	396	0	11
12	397	0	11
12	398	0	11
12	399	0	11
12	400	0	11
12	401	0	11
12	403	0	11
12	404	0	11
12	405	0	11
12	406	0	11
12	407	0	11
12	408	0	11
12	409	0	11
12	410	0	11
12	411	0	11
12	412	0	11
12	413	0	11
12	414	0	11
12	415	0	11
12	416	0	11
12	417	0	11
12	418	0	11
12	419	0	11
12	420	0	11
12	422	0	11
12	423	0	11
12	424	0	11
12	425	0	11
12	426	0	11
12	427	0	11
12	428	0	11
12	429	0	11
12	430	0	11
12	431	0	11
12	432	0	11
12	433	0	11
12	434	0	11
12	435	0	11
12	436	0	11
12	437	0	11
12	438	0	11
12	439	0	11
12	440	0	11
12	441	0	11
12	442	0	11
12	443	0	11
12	444	0	11
12	445	0	11
12	446	0	11
12	447	0	11
12	448	0	11
12	449	0	11
12	450	0	11
12	451	0	11
12	452	0	11
12	453	0	11
12	454	0	11
12	455	0	11
12	456	0	11
12	457	0	11
12	458	0	11
12	459	0	11
12	460	0	11
12	461	0	11
12	462	0	11
12	463	0	11
12	464	0	11
12	465	0	11
12	466	0	11
12	467	0	11
12	468	0	11
12	469	0	11
12	470	0	11
12	471	0	11
12	472	0	11
12	473	0	11
12	474	0	11
12	475	0	11
12	476	0	11
12	477	0	11
12	478	0	11
12	479	0	11
12	480	0	11
12	481	0	11
12	482	0	11
12	483	0	11
12	484	0	11
12	485	0	11
12	486	0	11
12	487	0	11
12	488	0	11
12	489	0	11
12	490	0	11
12	491	0	11
12	493	0	11
12	494	0	11
12	495	0	11
12	496	0	11
12	497	0	11
12	498	0	11
12	499	0	11
12	500	0	11
12	501	0	11
12	502	0	11
12	503	0	11
12	504	0	11
12	505	0	11
12	506	0	11
12	507	0	11
12	508	0	11
12	509	0	11
12	510	0	11
12	511	0	11
12	512	0	11
12	513	0	11
12	514	0	11
12	515	0	11
12	516	0	11
12	517	0	11
12	518	0	11
12	519	0	11
12	520	0	11
12	521	0	11
12	522	0	11
12	523	0	11
12	524	0	11
12	525	0	11
12	526	0	11
12	527	0	11
12	528	0	11
12	529	0	11
12	530	0	11
12	531	0	11
12	532	0	11
12	533	0	11
12	534	0	11
12	535	0	11
12	536	0	11
12	537	0	11
12	539	0	11
12	540	0	11
12	541	0	11
12	542	0	11
12	543	0	11
12	544	0	11
12	545	0	11
12	546	0	11
12	547	0	11
12	548	0	11
12	549	0	11
12	550	0	11
12	551	0	11
12	552	0	11
12	553	0	11
12	554	0	11
12	555	0	11
12	556	0	11
12	557	0	11
12	558	0	11
12	559	0	11
12	560	0	11
12	561	0	11
12	562	0	11
12	563	0	11
12	564	0	11
12	565	0	11
12	566	0	11
12	567	0	11
12	568	0	11
12	569	0	11
12	570	0	11
12	571	0	11
12	572	0	11
12	573	0	11
12	574	0	11
12	575	0	11
12	576	0	11
12	577	0	11
12	578	0	11
12	579	0	11
12	580	0	11
12	582	0	11
12	583	0	11
12	584	0	11
12	585	0	11
12	586	0	11
12	587	0	11
12	588	0	11
12	589	0	11
12	590	0	11
12	591	0	11
12	592	0	11
12	593	0	11
12	595	0	11
12	596	0	11
12	597	0	11
12	598	0	11
12	599	0	11
12	600	0	11
12	601	0	11
12	602	0	11
12	603	0	11
12	604	0	11
12	605	0	11
12	606	0	11
12	607	0	11
12	608	0	11
12	609	0	11
12	610	0	11
12	611	0	11
12	612	0	11
12	613	0	11
12	614	0	11
12	615	0	11
12	616	0	11
12	617	0	11
12	618	0	11
12	619	0	11
12	620	0	11
12	621	0	11
12	622	0	11
12	623	0	11
12	624	0	11
12	625	0	11
12	626	0	11
12	627	0	11
12	628	0	11
12	629	0	11
12	630	0	11
12	631	0	11
12	632	0	11
12	633	0	11
12	634	0	11
12	635	0	11
12	636	0	11
12	637	0	11
12	638	0	11
12	639	0	11
12	640	0	11
12	641	0	11
12	642	0	11
12	643	0	11
12	644	0	11
12	645	0	11
12	646	0	11
12	647	0	11
12	648	0	11
12	649	0	11
12	652	0	11
12	653	0	11
12	654	0	11
12	655	0	11
12	656	0	11
12	657	0	11
12	658	0	11
12	659	0	11
12	660	0	11
12	661	0	11
12	662	0	11
12	663	0	11
12	664	0	11
12	665	0	11
12	666	0	11
12	667	0	11
12	668	0	11
12	669	0	11
12	670	0	11
12	671	0	11
12	672	0	11
12	673	0	11
12	674	0	11
12	675	0	11
12	676	0	11
12	677	0	11
12	678	0	11
12	679	0	11
12	680	0	11
12	681	0	11
12	682	0	11
12	683	0	11
12	684	0	11
12	685	0	11
12	686	0	11
12	687	0	11
12	688	0	11
12	689	0	11
12	690	0	11
12	691	0	11
12	692	0	11
12	693	0	11
12	694	0	11
12	695	0	11
12	697	0	11
12	698	0	11
12	700	0	11
12	701	0	11
12	702	0	11
12	703	0	11
12	704	0	11
12	705	0	11
12	706	0	11
12	707	0	11
12	708	0	11
12	709	0	11
12	710	0	11
12	711	0	11
12	712	0	11
12	713	0	11
12	714	0	11
12	715	0	11
12	716	0	11
12	717	0	11
12	718	0	11
12	719	0	11
12	720	0	11
12	721	0	11
12	722	0	11
12	724	0	11
12	725	0	11
12	726	0	11
12	727	0	11
12	728	0	11
12	729	0	11
12	730	0	11
12	731	0	11
12	732	0	11
12	733	0	11
12	734	0	11
12	735	0	11
12	736	0	11
12	737	0	11
12	738	0	11
12	739	0	11
12	740	0	11
12	741	0	11
12	742	0	11
12	743	0	11
12	744	0	11
12	745	0	11
12	746	0	11
12	747	0	11
12	748	0	11
12	749	0	11
12	750	0	11
12	751	0	11
12	752	0	11
12	753	0	11
12	754	0	11
12	755	0	11
12	756	0	11
12	757	0	11
12	758	0	11
12	759	0	11
12	760	0	11
12	761	0	11
12	762	0	11
12	763	0	11
12	764	0	11
12	765	0	11
12	766	0	11
12	767	0	11
12	768	0	11
12	769	0	11
12	772	0	11
12	773	0	11
12	775	0	11
12	777	0	11
12	778	0	11
12	781	0	11
12	782	0	11
12	784	0	11
12	785	0	11
12	787	0	11
12	788	0	11
12	789	0	11
12	790	0	11
12	791	0	11
12	793	0	11
12	796	0	11
12	800	0	11
12	802	0	11
12	803	0	11
12	804	0	11
12	805	0	11
12	808	0	11
13	1	0	15
13	2	0	15
13	3	0	15
13	4	0	15
13	5	0	15
13	6	0	15
13	7	0	15
13	8	0	15
13	10	0	15
13	11	0	15
13	12	0	15
13	13	0	15
13	14	0	15
13	15	0	15
13	16	0	15
13	17	0	15
13	18	0	15
13	19	0	15
13	20	0	15
13	21	0	15
13	22	0	15
13	23	0	15
13	24	0	15
13	25	0	15
13	26	0	15
13	27	0	15
13	28	0	15
13	29	0	15
13	30	0	15
13	31	0	15
13	32	0	15
13	33	0	15
13	34	0	15
13	35	0	15
13	37	0	15
13	38	0	15
13	39	0	15
13	40	0	15
13	41	0	15
13	42	0	15
13	43	0	15
13	44	0	15
13	45	0	15
13	46	0	15
13	47	0	15
13	48	0	15
13	49	0	15
13	50	0	15
13	51	0	15
13	52	0	15
13	53	0	15
13	54	0	15
13	55	0	15
13	56	0	15
13	57	0	15
13	58	0	15
13	59	0	15
13	60	0	15
13	61	0	15
13	62	0	15
13	63	0	15
13	64	0	15
13	66	0	15
13	67	0	15
13	68	0	15
13	69	0	15
13	70	0	15
13	71	0	15
13	72	0	15
13	73	0	15
13	74	0	15
13	75	0	15
13	76	0	15
13	77	0	15
13	78	0	15
13	79	0	15
13	80	0	15
13	81	0	15
13	82	0	15
13	83	0	15
13	84	0	15
13	85	0	15
13	86	0	15
13	87	0	15
13	88	0	15
13	89	0	15
13	90	0	15
13	91	0	15
13	92	0	15
13	93	0	15
13	94	0	15
13	95	0	15
13	96	0	15
13	97	0	15
13	98	0	15
13	99	0	15
13	100	0	15
13	101	0	15
13	102	0	15
13	103	0	15
13	104	0	15
13	105	0	15
13	106	0	15
13	107	0	15
13	108	0	15
13	109	0	15
13	110	0	15
13	111	0	15
13	112	0	15
13	113	0	15
13	114	0	15
13	115	0	15
13	116	0	15
13	117	0	15
13	118	0	15
13	119	0	15
13	120	0	15
13	121	0	15
13	122	0	15
13	123	0	15
13	124	0	15
13	125	0	15
13	126	0	15
13	127	0	15
13	128	0	15
13	129	0	15
13	130	0	15
13	131	0	15
13	132	0	15
13	133	0	15
13	134	0	15
13	135	0	15
13	136	0	15
13	137	0	15
13	138	0	15
13	139	0	15
13	140	0	15
13	141	0	15
13	142	0	15
13	143	0	15
13	144	0	15
13	145	0	15
13	146	0	15
13	147	0	15
13	148	0	15
13	149	0	15
13	150	0	15
13	151	0	15
13	152	0	15
13	153	0	15
13	155	0	15
13	156	0	15
13	157	0	15
13	158	0	15
13	159	0	15
13	160	0	15
13	161	0	15
13	162	0	15
13	163	0	15
13	164	0	15
13	165	0	15
13	166	0	15
13	168	0	15
13	169	0	15
13	170	0	15
13	171	0	15
13	172	0	15
13	173	0	15
13	174	0	15
13	175	0	15
13	176	0	15
13	177	0	15
13	178	0	15
13	179	0	15
13	180	0	15
13	181	0	15
13	182	0	15
13	183	0	15
13	184	0	15
13	185	0	15
13	186	0	15
13	187	0	15
13	188	0	15
13	189	0	15
13	190	0	15
13	191	0	15
13	192	0	15
13	193	0	15
13	194	0	15
13	195	0	15
13	196	0	15
13	197	0	15
13	198	0	15
13	199	0	15
13	200	0	15
13	201	0	15
13	202	0	15
13	203	0	15
13	204	0	15
13	205	0	15
13	206	0	15
13	207	0	15
13	208	0	15
13	209	0	15
13	210	0	15
13	211	0	15
13	212	0	15
13	213	0	15
13	214	0	15
13	215	0	15
13	216	0	15
13	217	0	15
13	218	0	15
13	219	0	15
13	220	0	15
13	221	0	15
13	222	0	15
13	223	0	15
13	224	0	15
13	225	0	15
13	226	0	15
13	227	0	15
13	228	0	15
13	229	0	15
13	230	0	15
13	231	0	15
13	232	0	15
13	233	0	15
13	234	0	15
13	235	0	15
13	236	0	15
13	237	0	15
13	238	0	15
13	240	0	15
13	241	0	15
13	242	0	15
13	243	0	15
13	244	0	15
13	245	0	15
13	246	0	15
13	247	0	15
13	248	0	15
13	249	0	15
13	250	0	15
13	251	0	15
13	252	0	15
13	253	0	15
13	254	0	15
13	255	0	15
13	256	0	15
13	257	0	15
13	258	0	15
13	260	0	15
13	261	0	15
13	262	0	15
13	263	0	15
13	264	0	15
13	265	0	15
13	266	0	15
13	267	0	15
13	268	0	15
13	269	0	15
13	270	0	15
13	271	0	15
13	272	0	15
13	273	0	15
13	274	0	15
13	275	0	15
13	277	0	15
13	278	0	15
13	279	0	15
13	280	0	15
13	282	0	15
13	283	0	15
13	284	0	15
13	285	0	15
13	286	0	15
13	287	0	15
13	288	0	15
13	289	0	15
13	290	0	15
13	291	0	15
13	292	0	15
13	293	0	15
13	294	0	15
13	295	0	15
13	296	0	15
13	297	0	15
13	298	0	15
13	299	0	15
13	300	0	15
13	301	0	15
13	302	0	15
13	303	0	15
13	304	0	15
13	305	0	15
13	306	0	15
13	307	0	15
13	308	0	15
13	309	0	15
13	310	0	15
13	311	0	15
13	312	0	15
13	313	0	15
13	314	0	15
13	315	0	15
13	316	0	15
13	317	0	15
13	318	0	15
13	319	0	15
13	320	0	15
13	321	0	15
13	322	0	15
13	323	0	15
13	324	0	15
13	325	0	15
13	326	0	15
13	327	0	15
13	328	0	15
13	329	0	15
13	330	0	15
13	331	0	15
13	332	0	15
13	333	0	15
13	334	0	15
13	335	0	15
13	336	0	15
13	337	0	15
13	338	0	15
13	339	0	15
13	340	0	15
13	341	0	15
13	342	0	15
13	343	0	15
13	344	0	15
13	345	0	15
13	346	0	15
13	348	0	15
13	349	0	15
13	350	0	15
13	351	0	15
13	352	0	15
13	353	0	15
13	354	0	15
13	355	0	15
13	356	0	15
13	357	0	15
13	358	0	15
13	359	0	15
13	360	0	15
13	361	0	15
13	362	0	15
13	363	0	15
13	364	0	15
13	365	0	15
13	366	0	15
13	367	0	15
13	368	0	15
13	369	0	15
13	370	0	15
13	371	0	15
13	372	0	15
13	374	0	15
13	375	0	15
13	376	0	15
13	377	0	15
13	378	0	15
13	379	0	15
13	380	0	15
13	381	0	15
13	382	0	15
13	383	0	15
13	384	0	15
13	385	0	15
13	386	0	15
13	387	0	15
13	388	0	15
13	389	0	15
13	390	0	15
13	391	0	15
13	392	0	15
13	393	0	15
13	394	0	15
13	395	0	15
13	396	0	15
13	397	0	15
13	398	0	15
13	399	0	15
13	400	0	15
13	401	0	15
13	402	0	15
13	403	0	15
13	404	0	15
13	405	0	15
13	407	0	15
13	408	0	15
13	409	0	15
13	410	0	15
13	411	0	15
13	412	0	15
13	413	0	15
13	414	0	15
13	415	0	15
13	416	0	15
13	417	0	15
13	418	0	15
13	419	0	15
13	420	0	15
13	422	0	15
13	423	0	15
13	424	0	15
13	425	0	15
13	426	0	15
13	427	0	15
13	428	0	15
13	429	0	15
13	430	0	15
13	431	0	15
13	432	0	15
13	433	0	15
13	435	0	15
13	436	0	15
13	437	0	15
13	438	0	15
13	439	0	15
13	440	0	15
13	441	0	15
13	442	0	15
13	443	0	15
13	444	0	15
13	445	0	15
13	446	0	15
13	447	0	15
13	448	0	15
13	449	0	15
13	450	0	15
13	451	0	15
13	452	0	15
13	453	0	15
13	454	0	15
13	455	0	15
13	456	0	15
13	458	0	15
13	459	0	15
13	460	0	15
13	461	0	15
13	462	0	15
13	463	0	15
13	464	0	15
13	465	0	15
13	466	0	15
13	467	0	15
13	468	0	15
13	469	0	15
13	470	0	15
13	471	0	15
13	472	0	15
13	473	0	15
13	474	0	15
13	475	0	15
13	476	0	15
13	477	0	15
13	478	0	15
13	479	0	15
13	480	0	15
13	481	0	15
13	482	0	15
13	483	0	15
13	484	0	15
13	485	0	15
13	486	0	15
13	487	0	15
13	488	0	15
13	489	0	15
13	490	0	15
13	491	0	15
13	492	0	15
13	493	0	15
13	494	0	15
13	495	0	15
13	496	0	15
13	497	0	15
13	498	0	15
13	499	0	15
13	500	0	15
13	501	0	15
13	502	0	15
13	503	0	15
13	504	0	15
13	505	0	15
13	506	0	15
13	507	0	15
13	508	0	15
13	509	0	15
13	510	0	15
13	511	0	15
13	512	0	15
13	513	0	15
13	514	0	15
13	515	0	15
13	516	0	15
13	517	0	15
13	518	0	15
13	519	0	15
13	520	0	15
13	521	0	15
13	522	0	15
13	523	0	15
13	524	0	15
13	525	0	15
13	526	0	15
13	527	0	15
13	528	0	15
13	529	0	15
13	530	0	15
13	531	0	15
13	532	0	15
13	533	0	15
13	534	0	15
13	535	0	15
13	536	0	15
13	537	0	15
13	538	0	15
13	539	0	15
13	540	0	15
13	541	0	15
13	542	0	15
13	543	0	15
13	544	0	15
13	545	0	15
13	546	0	15
13	547	0	15
13	548	0	15
13	549	0	15
13	550	0	15
13	552	0	15
13	553	0	15
13	554	0	15
13	555	0	15
13	556	0	15
13	557	0	15
13	558	0	15
13	559	0	15
13	560	0	15
13	561	0	15
13	562	0	15
13	563	0	15
13	564	0	15
13	565	0	15
13	566	0	15
13	567	0	15
13	569	0	15
13	570	0	15
13	571	0	15
13	572	0	15
13	574	0	15
13	575	0	15
13	576	0	15
13	577	0	15
13	578	0	15
13	579	0	15
13	580	0	15
13	581	0	15
13	582	0	15
13	583	0	15
13	584	0	15
13	585	0	15
13	586	0	15
13	587	0	15
13	588	0	15
13	589	0	15
13	590	0	15
13	591	0	15
13	592	0	15
13	593	0	15
13	594	0	15
13	595	0	15
13	596	0	15
13	597	0	15
13	598	0	15
13	599	0	15
13	600	0	15
13	601	0	15
13	602	0	15
13	603	0	15
13	604	0	15
13	605	0	15
13	606	0	15
13	607	0	15
13	608	0	15
13	609	0	15
13	610	0	15
13	611	0	15
13	612	0	15
13	613	0	15
13	614	0	15
13	615	0	15
13	616	0	15
13	617	0	15
13	618	0	15
13	619	0	15
13	620	0	15
13	621	0	15
13	622	0	15
13	623	0	15
13	624	0	15
13	625	0	15
13	626	0	15
13	627	0	15
13	628	0	15
13	629	0	15
13	630	0	15
13	631	0	15
13	632	0	15
13	633	0	15
13	634	0	15
13	635	0	15
13	636	0	15
13	637	0	15
13	638	0	15
13	639	0	15
13	640	0	15
13	641	0	15
13	642	0	15
13	643	0	15
13	644	0	15
13	645	0	15
13	646	0	15
13	647	0	15
13	648	0	15
13	649	0	15
13	650	0	15
13	651	0	15
13	652	0	15
13	653	0	15
13	654	0	15
13	655	0	15
13	656	0	15
13	657	0	15
13	658	0	15
13	659	0	15
13	660	0	15
13	661	0	15
13	662	0	15
13	663	0	15
13	664	0	15
13	665	0	15
13	666	0	15
13	667	0	15
13	668	0	15
13	669	0	15
13	670	0	15
13	671	0	15
13	672	0	15
13	673	0	15
13	674	0	15
13	675	0	15
13	676	0	15
13	677	0	15
13	678	0	15
13	679	0	15
13	680	0	15
13	681	0	15
13	682	0	15
13	683	0	15
13	684	0	15
13	685	0	15
13	686	0	15
13	687	0	15
13	688	0	15
13	689	0	15
13	690	0	15
13	691	0	15
13	692	0	15
13	693	0	15
13	694	0	15
13	695	0	15
13	696	0	15
13	698	0	15
13	699	0	15
13	700	0	15
13	701	0	15
13	702	0	15
13	703	0	15
13	704	0	15
13	705	0	15
13	706	0	15
13	707	0	15
13	708	0	15
13	709	0	15
13	710	0	15
13	711	0	15
13	712	0	15
13	713	0	15
13	714	0	15
13	715	0	15
13	716	0	15
13	717	0	15
13	718	0	15
13	719	0	15
13	720	0	15
13	721	0	15
13	722	0	15
13	723	0	15
13	724	0	15
13	725	0	15
13	726	0	15
13	727	0	15
13	728	0	15
13	729	0	15
13	730	0	15
13	731	0	15
13	732	0	15
13	733	0	15
13	734	0	15
13	735	0	15
13	736	0	15
13	737	0	15
13	738	0	15
13	739	0	15
13	740	0	15
13	741	0	15
13	742	0	15
13	743	0	15
13	744	0	15
13	745	0	15
13	746	0	15
13	747	0	15
13	748	0	15
13	749	0	15
13	750	0	15
13	752	0	15
13	753	0	15
13	754	0	15
13	755	0	15
13	756	0	15
13	757	0	15
13	758	0	15
13	759	0	15
13	760	0	15
13	761	0	15
13	762	0	15
13	763	0	15
13	764	0	15
13	765	0	15
13	766	0	15
13	767	0	15
13	768	0	15
13	769	0	15
13	771	0	15
13	772	0	15
13	773	0	15
13	775	0	15
13	777	0	15
13	778	0	15
13	781	0	15
13	782	0	15
13	784	0	15
13	785	0	15
13	787	0	15
13	788	0	15
13	789	0	15
13	790	0	15
13	791	0	15
13	793	0	15
13	796	0	15
13	800	0	15
13	802	0	15
13	803	0	15
13	804	0	15
13	805	0	15
13	808	0	15
14	1	0	8
14	2	0	8
14	3	0	8
14	4	0	8
14	5	0	8
14	6	0	8
14	7	0	8
14	8	0	8
14	9	0	8
14	10	0	8
14	11	0	8
14	12	0	8
14	13	0	8
14	14	0	8
14	15	0	8
14	16	0	8
14	17	0	8
14	18	0	8
14	19	0	8
14	20	0	8
14	21	0	8
14	22	0	8
14	23	0	8
14	24	0	8
14	25	0	8
14	26	0	8
14	27	0	8
14	28	0	8
14	29	0	8
14	30	0	8
14	31	0	8
14	32	0	8
14	33	0	8
14	34	0	8
14	35	0	8
14	36	0	8
14	37	0	8
14	38	0	8
14	39	0	8
14	40	0	8
14	41	0	8
14	42	0	8
14	43	0	8
14	44	0	8
14	45	0	8
14	46	0	8
14	47	0	8
14	48	0	8
14	49	0	8
14	50	0	8
14	51	0	8
14	52	0	8
14	53	0	8
14	54	0	8
14	55	0	8
14	56	0	8
14	57	0	8
14	58	0	8
14	59	0	8
14	60	0	8
14	61	0	8
14	62	0	8
14	63	0	8
14	64	0	8
14	65	0	8
14	66	0	8
14	67	0	8
14	68	0	8
14	69	0	8
14	70	0	8
14	71	0	8
14	72	0	8
14	73	0	8
14	74	0	8
14	75	0	8
14	76	0	8
14	77	0	8
14	78	0	8
14	79	0	8
14	80	0	8
14	81	0	8
14	82	0	8
14	83	0	8
14	84	0	8
14	85	0	8
14	86	0	8
14	87	0	8
14	88	0	8
14	89	0	8
14	90	0	8
14	91	0	8
14	92	0	8
14	93	0	8
14	94	0	8
14	95	0	8
14	96	0	8
14	97	0	8
14	98	0	8
14	99	0	8
14	100	0	8
14	101	0	8
14	102	0	8
14	103	0	8
14	104	0	8
14	105	0	8
14	106	0	8
14	107	0	8
14	108	0	8
14	109	0	8
14	110	0	8
14	111	0	8
14	112	0	8
14	113	0	8
14	114	0	8
14	115	0	8
14	116	0	8
14	117	0	8
14	118	0	8
14	119	0	8
14	120	0	8
14	121	0	8
14	122	0	8
14	123	0	8
14	124	0	8
14	125	0	8
14	126	0	8
14	127	0	8
14	128	0	8
14	129	0	8
14	130	0	8
14	131	0	8
14	132	0	8
14	133	0	8
14	134	0	8
14	135	0	8
14	136	0	8
14	137	0	8
14	138	0	8
14	139	0	8
14	140	0	8
14	141	0	8
14	142	0	8
14	143	0	8
14	144	0	8
14	145	0	8
14	146	0	8
14	147	0	8
14	148	0	8
14	149	0	8
14	150	0	8
14	151	0	8
14	152	0	8
14	153	0	8
14	154	0	8
14	155	0	8
14	156	0	8
14	157	0	8
14	158	0	8
14	159	0	8
14	160	0	8
14	161	0	8
14	162	0	8
14	163	0	8
14	164	0	8
14	165	0	8
14	166	0	8
14	167	0	8
14	168	0	8
14	169	0	8
14	170	0	8
14	171	0	8
14	172	0	8
14	173	0	8
14	174	0	8
14	175	0	8
14	176	0	8
14	177	0	8
14	178	0	8
14	179	0	8
14	180	0	8
14	181	0	8
14	182	0	8
14	183	0	8
14	184	0	8
14	185	0	8
14	186	0	8
14	187	0	8
14	188	0	8
14	189	0	8
14	190	0	8
14	191	0	8
14	192	0	8
14	193	0	8
14	194	0	8
14	195	0	8
14	196	0	8
14	197	0	8
14	198	0	8
14	199	0	8
14	200	0	8
14	201	0	8
14	202	0	8
14	203	0	8
14	204	0	8
14	205	0	8
14	206	0	8
14	207	0	8
14	208	0	8
14	209	0	8
14	210	0	8
14	211	0	8
14	212	0	8
14	213	0	8
14	214	0	8
14	215	0	8
14	216	0	8
14	217	0	8
14	218	0	8
14	219	0	8
14	220	0	8
14	221	0	8
14	222	0	8
14	223	0	8
14	224	0	8
14	225	0	8
14	226	0	8
14	227	0	8
14	228	0	8
14	229	0	8
14	230	0	8
14	231	0	8
14	232	0	8
14	233	0	8
14	234	0	8
14	235	0	8
14	236	0	8
14	237	0	8
14	238	0	8
14	239	0	8
14	240	0	8
14	241	0	8
14	242	0	8
14	243	0	8
14	244	0	8
14	245	0	8
14	246	0	8
14	247	0	8
14	248	0	8
14	249	0	8
14	250	0	8
14	251	0	8
14	252	0	8
14	253	0	8
14	254	0	8
14	255	0	8
14	256	0	8
14	257	0	8
14	258	0	8
14	259	0	8
14	260	0	8
14	261	0	8
14	262	0	8
14	263	0	8
14	264	0	8
14	265	0	8
14	267	0	8
14	268	0	8
14	269	0	8
14	270	0	8
14	271	0	8
14	272	0	8
14	273	0	8
14	274	0	8
14	275	0	8
14	276	0	8
14	277	0	8
14	278	0	8
14	279	0	8
14	280	0	8
14	281	0	8
14	282	0	8
14	283	0	8
14	284	0	8
14	285	0	8
14	286	0	8
14	287	0	8
14	288	0	8
14	289	0	8
14	290	0	8
14	291	0	8
14	292	0	8
14	293	0	8
14	294	0	8
14	295	0	8
14	296	0	8
14	297	0	8
14	298	0	8
14	299	0	8
14	300	0	8
14	301	0	8
14	302	0	8
14	303	0	8
14	304	0	8
14	305	0	8
14	306	0	8
14	307	0	8
14	308	0	8
14	309	0	8
14	310	0	8
14	311	0	8
14	312	0	8
14	313	0	8
14	314	0	8
14	315	0	8
14	316	0	8
14	317	0	8
14	318	0	8
14	319	0	8
14	320	0	8
14	321	0	8
14	322	0	8
14	323	0	8
14	324	0	8
14	325	0	8
14	326	0	8
14	327	0	8
14	328	0	8
14	329	0	8
14	330	0	8
14	331	0	8
14	332	0	8
14	333	0	8
14	334	0	8
14	336	0	8
14	337	0	8
14	338	0	8
14	339	0	8
14	340	0	8
14	341	0	8
14	342	0	8
14	343	0	8
14	344	0	8
14	345	0	8
14	346	0	8
14	347	0	8
14	348	0	8
14	349	0	8
14	350	0	8
14	351	0	8
14	352	0	8
14	353	0	8
14	354	0	8
14	355	0	8
14	356	0	8
14	357	0	8
14	358	0	8
14	359	0	8
14	360	0	8
14	361	0	8
14	362	0	8
14	363	0	8
14	364	0	8
14	366	0	8
14	367	0	8
14	368	0	8
14	369	0	8
14	370	0	8
14	371	0	8
14	372	0	8
14	373	0	8
14	374	0	8
14	375	0	8
14	376	0	8
14	377	0	8
14	378	0	8
14	379	0	8
14	380	0	8
14	381	0	8
14	382	0	8
14	383	0	8
14	384	0	8
14	385	0	8
14	386	0	8
14	387	0	8
14	388	0	8
14	389	0	8
14	390	0	8
14	391	0	8
14	392	0	8
14	393	0	8
14	394	0	8
14	395	0	8
14	396	0	8
14	397	0	8
14	398	0	8
14	399	0	8
14	400	0	8
14	401	0	8
14	402	0	8
14	403	0	8
14	404	0	8
14	405	0	8
14	406	0	8
14	407	0	8
14	408	0	8
14	409	0	8
14	410	0	8
14	411	0	8
14	412	0	8
14	413	0	8
14	414	0	8
14	415	0	8
14	416	0	8
14	417	0	8
14	418	0	8
14	419	0	8
14	420	0	8
14	421	0	8
14	422	0	8
14	423	0	8
14	424	0	8
14	425	0	8
14	426	0	8
14	427	0	8
14	428	0	8
14	429	0	8
14	430	0	8
14	431	0	8
14	432	0	8
14	433	0	8
14	434	0	8
14	435	0	8
14	436	0	8
14	437	0	8
14	438	0	8
14	439	0	8
14	440	0	8
14	441	0	8
14	442	0	8
14	443	0	8
14	444	0	8
14	445	0	8
14	446	0	8
14	447	0	8
14	448	0	8
14	449	0	8
14	450	0	8
14	451	0	8
14	452	0	8
14	453	0	8
14	454	0	8
14	455	0	8
14	456	0	8
14	457	0	8
14	458	0	8
14	459	0	8
14	460	0	8
14	461	0	8
14	462	0	8
14	463	0	8
14	464	0	8
14	465	0	8
14	466	0	8
14	467	0	8
14	468	0	8
14	469	0	8
14	470	0	8
14	471	0	8
14	472	0	8
14	473	0	8
14	474	0	8
14	475	0	8
14	476	0	8
14	477	0	8
14	480	0	8
14	481	0	8
14	482	0	8
14	483	0	8
14	484	0	8
14	485	0	8
14	486	0	8
14	487	0	8
14	488	0	8
14	489	0	8
14	490	0	8
14	491	0	8
14	492	0	8
14	493	0	8
14	494	0	8
14	495	0	8
14	496	0	8
14	497	0	8
14	498	0	8
14	499	0	8
14	500	0	8
14	501	0	8
14	502	0	8
14	503	0	8
14	504	0	8
14	505	0	8
14	506	0	8
14	507	0	8
14	508	0	8
14	509	0	8
14	510	0	8
14	511	0	8
14	513	0	8
14	514	0	8
14	515	0	8
14	516	0	8
14	517	0	8
14	518	0	8
14	519	0	8
14	520	0	8
14	521	0	8
14	522	0	8
14	523	0	8
14	524	0	8
14	525	0	8
14	526	0	8
14	527	0	8
14	528	0	8
14	529	0	8
14	530	0	8
14	531	0	8
14	532	0	8
14	533	0	8
14	534	0	8
14	535	0	8
14	536	0	8
14	537	0	8
14	538	0	8
14	539	0	8
14	540	0	8
14	541	0	8
14	542	0	8
14	543	0	8
14	544	0	8
14	545	0	8
14	546	0	8
14	547	0	8
14	548	0	8
14	549	0	8
14	550	0	8
14	551	0	8
14	552	0	8
14	553	0	8
14	554	0	8
14	555	0	8
14	556	0	8
14	557	0	8
14	558	0	8
14	559	0	8
14	560	0	8
14	561	0	8
14	562	0	8
14	563	0	8
14	564	0	8
14	565	0	8
14	566	0	8
14	567	0	8
14	569	0	8
14	570	0	8
14	571	0	8
14	572	0	8
14	573	0	8
14	574	0	8
14	575	0	8
14	576	0	8
14	577	0	8
14	578	0	8
14	579	0	8
14	580	0	8
14	581	0	8
14	582	0	8
14	583	0	8
14	584	0	8
14	585	0	8
14	586	0	8
14	587	0	8
14	588	0	8
14	589	0	8
14	590	0	8
14	591	0	8
14	592	0	8
14	593	0	8
14	594	0	8
14	595	0	8
14	596	0	8
14	597	0	8
14	598	0	8
14	599	0	8
14	600	0	8
14	601	0	8
14	602	0	8
14	603	0	8
14	604	0	8
14	605	0	8
14	606	0	8
14	607	0	8
14	608	0	8
14	609	0	8
14	610	0	8
14	611	0	8
14	612	0	8
14	613	0	8
14	614	0	8
14	615	0	8
14	616	0	8
14	617	0	8
14	618	0	8
14	619	0	8
14	620	0	8
14	621	0	8
14	622	0	8
14	623	0	8
14	624	0	8
14	625	0	8
14	626	0	8
14	627	0	8
14	628	0	8
14	629	0	8
14	630	0	8
14	631	0	8
14	632	0	8
14	633	0	8
14	634	0	8
14	635	0	8
14	636	0	8
14	637	0	8
14	638	0	8
14	639	0	8
14	640	0	8
14	641	0	8
14	642	0	8
14	643	0	8
14	644	0	8
14	645	0	8
14	646	0	8
14	647	0	8
14	648	0	8
14	649	0	8
14	650	0	8
14	651	0	8
14	652	0	8
14	653	0	8
14	654	0	8
14	655	0	8
14	656	0	8
14	657	0	8
14	658	0	8
14	659	0	8
14	660	0	8
14	661	0	8
14	662	0	8
14	663	0	8
14	664	0	8
14	665	0	8
14	666	0	8
14	667	0	8
14	668	0	8
14	669	0	8
14	670	0	8
14	671	0	8
14	672	0	8
14	673	0	8
14	674	0	8
14	675	0	8
14	676	0	8
14	677	0	8
14	678	0	8
14	679	0	8
14	680	0	8
14	681	0	8
14	682	0	8
14	683	0	8
14	684	0	8
14	685	0	8
14	686	0	8
14	687	0	8
14	688	0	8
14	689	0	8
14	690	0	8
14	691	0	8
14	692	0	8
14	693	0	8
14	694	0	8
14	695	0	8
14	696	0	8
14	697	0	8
14	698	0	8
14	699	0	8
14	700	0	8
14	701	0	8
14	702	0	8
14	703	0	8
14	704	0	8
14	705	0	8
14	706	0	8
14	707	0	8
14	708	0	8
14	709	0	8
14	710	0	8
14	711	0	8
14	712	0	8
14	713	0	8
14	714	0	8
14	715	0	8
14	716	0	8
14	717	0	8
14	718	0	8
14	719	0	8
14	720	0	8
14	721	0	8
14	722	0	8
14	723	0	8
14	724	0	8
14	725	0	8
14	726	0	8
14	727	0	8
14	728	0	8
14	729	0	8
14	730	0	8
14	731	0	8
14	732	0	8
14	733	0	8
14	734	0	8
14	735	0	8
14	736	0	8
14	737	0	8
14	738	0	8
14	739	0	8
14	740	0	8
14	741	0	8
14	742	0	8
14	743	0	8
14	744	0	8
14	745	0	8
14	746	0	8
14	747	0	8
14	748	0	8
14	749	0	8
14	750	0	8
14	751	0	8
14	752	0	8
14	753	0	8
14	754	0	8
14	755	0	8
14	757	0	8
14	758	0	8
14	759	0	8
14	760	0	8
14	761	0	8
14	762	0	8
14	763	0	8
14	764	0	8
14	765	0	8
14	766	0	8
14	767	0	8
14	768	0	8
14	769	0	8
14	771	0	8
14	772	0	8
14	773	0	8
14	775	0	8
14	777	0	8
14	778	0	8
14	782	0	8
14	784	0	8
14	785	0	8
14	787	0	8
14	788	0	8
14	789	0	8
14	790	0	8
14	791	0	8
14	793	0	8
14	796	0	8
14	800	0	8
14	802	0	8
14	803	0	8
14	805	0	8
14	808	0	8
15	1	0	5
15	3	0	5
15	4	0	5
15	5	0	5
15	6	0	5
15	7	0	5
15	8	0	5
15	9	0	5
15	10	0	5
15	11	0	5
15	12	0	5
15	13	0	5
15	14	0	5
15	15	0	5
15	16	0	5
15	17	0	5
15	18	0	5
15	19	0	5
15	20	0	5
15	21	0	5
15	22	0	5
15	23	0	5
15	24	0	5
15	25	0	5
15	26	0	5
15	27	0	5
15	28	0	5
15	29	0	5
15	30	0	5
15	31	0	5
15	32	0	5
15	33	0	5
15	34	0	5
15	35	0	5
15	36	0	5
15	37	0	5
15	38	0	5
15	39	0	5
15	40	0	5
15	41	0	5
15	42	0	5
15	43	0	5
15	44	0	5
15	45	0	5
15	46	0	5
15	47	0	5
15	48	0	5
15	49	0	5
15	50	0	5
15	51	0	5
15	52	0	5
15	53	0	5
15	54	0	5
15	55	0	5
15	56	0	5
15	57	0	5
15	58	0	5
15	59	0	5
15	60	0	5
15	61	0	5
15	62	0	5
15	63	0	5
15	64	0	5
15	65	0	5
15	66	0	5
15	67	0	5
15	68	0	5
15	69	0	5
15	70	0	5
15	71	0	5
15	72	0	5
15	73	0	5
15	74	0	5
15	75	0	5
15	76	0	5
15	77	0	5
15	78	0	5
15	79	0	5
15	80	0	5
15	81	0	5
15	82	0	5
15	83	0	5
15	84	0	5
15	85	0	5
15	86	0	5
15	87	0	5
15	88	0	5
15	89	0	5
15	90	0	5
15	91	0	5
15	92	0	5
15	93	0	5
15	94	0	5
15	95	0	5
15	96	0	5
15	97	0	5
15	98	0	5
15	99	0	5
15	100	0	5
15	101	0	5
15	102	0	5
15	103	0	5
15	104	0	5
15	105	0	5
15	106	0	5
15	107	0	5
15	108	0	5
15	109	0	5
15	110	0	5
15	111	0	5
15	112	0	5
15	113	0	5
15	114	0	5
15	115	0	5
15	116	0	5
15	117	0	5
15	118	0	5
15	119	0	5
15	120	0	5
15	121	0	5
15	122	0	5
15	123	0	5
15	124	0	5
15	125	0	5
15	126	0	5
15	127	0	5
15	128	0	5
15	129	0	5
15	130	0	5
15	131	0	5
15	132	0	5
15	133	0	5
15	134	0	5
15	135	0	5
15	136	0	5
15	137	0	5
15	138	0	5
15	139	0	5
15	140	0	5
15	141	0	5
15	142	0	5
15	143	0	5
15	144	0	5
15	145	0	5
15	146	0	5
15	147	0	5
15	148	0	5
15	149	0	5
15	150	0	5
15	151	0	5
15	152	0	5
15	153	0	5
15	154	0	5
15	155	0	5
15	156	0	5
15	157	0	5
15	158	0	5
15	159	0	5
15	160	0	5
15	161	0	5
15	162	0	5
15	163	0	5
15	164	0	5
15	165	0	5
15	166	0	5
15	167	0	5
15	168	0	5
15	169	0	5
15	170	0	5
15	171	0	5
15	172	0	5
15	173	0	5
15	174	0	5
15	175	0	5
15	176	0	5
15	177	0	5
15	178	0	5
15	179	0	5
15	180	0	5
15	181	0	5
15	182	0	5
15	183	0	5
15	184	0	5
15	185	0	5
15	186	0	5
15	187	0	5
15	188	0	5
15	189	0	5
15	190	0	5
15	191	0	5
15	192	0	5
15	193	0	5
15	194	0	5
15	195	0	5
15	196	0	5
15	197	0	5
15	198	0	5
15	199	0	5
15	200	0	5
15	201	0	5
15	202	0	5
15	203	0	5
15	204	0	5
15	205	0	5
15	206	0	5
15	207	0	5
15	208	0	5
15	209	0	5
15	210	0	5
15	211	0	5
15	212	0	5
15	213	0	5
15	215	0	5
15	216	0	5
15	217	0	5
15	218	0	5
15	219	0	5
15	220	0	5
15	221	0	5
15	222	0	5
15	223	0	5
15	224	0	5
15	225	0	5
15	226	0	5
15	227	0	5
15	228	0	5
15	229	0	5
15	230	0	5
15	231	0	5
15	232	0	5
15	233	0	5
15	234	0	5
15	235	0	5
15	236	0	5
15	237	0	5
15	238	0	5
15	239	0	5
15	240	0	5
15	241	0	5
15	242	0	5
15	243	0	5
15	244	0	5
15	245	0	5
15	246	0	5
15	247	0	5
15	248	0	5
15	249	0	5
15	250	0	5
15	251	0	5
15	252	0	5
15	253	0	5
15	254	0	5
15	255	0	5
15	256	0	5
15	257	0	5
15	258	0	5
15	259	0	5
15	260	0	5
15	261	0	5
15	262	0	5
15	263	0	5
15	264	0	5
15	265	0	5
15	266	0	5
15	267	0	5
15	268	0	5
15	269	0	5
15	270	0	5
15	271	0	5
15	272	0	5
15	273	0	5
15	274	0	5
15	275	0	5
15	276	0	5
15	277	0	5
15	278	0	5
15	279	0	5
15	280	0	5
15	281	0	5
15	282	0	5
15	283	0	5
15	284	0	5
15	285	0	5
15	286	0	5
15	287	0	5
15	288	0	5
15	289	0	5
15	290	0	5
15	291	0	5
15	292	0	5
15	293	0	5
15	294	0	5
15	295	0	5
15	296	0	5
15	297	0	5
15	298	0	5
15	299	0	5
15	300	0	5
15	301	0	5
15	302	0	5
15	303	0	5
15	304	0	5
15	305	0	5
15	306	0	5
15	307	0	5
15	308	0	5
15	309	0	5
15	310	0	5
15	311	0	5
15	312	0	5
15	313	0	5
15	314	0	5
15	315	0	5
15	316	0	5
15	317	0	5
15	318	0	5
15	319	0	5
15	320	0	5
15	321	0	5
15	322	0	5
15	323	0	5
15	324	0	5
15	325	0	5
15	326	0	5
15	327	0	5
15	328	0	5
15	329	0	5
15	330	0	5
15	331	0	5
15	332	0	5
15	333	0	5
15	334	0	5
15	335	0	5
15	336	0	5
15	337	0	5
15	338	0	5
15	339	0	5
15	340	0	5
15	341	0	5
15	342	0	5
15	343	0	5
15	344	0	5
15	345	0	5
15	346	0	5
15	347	0	5
15	348	0	5
15	349	0	5
15	350	0	5
15	351	0	5
15	352	0	5
15	353	0	5
15	354	0	5
15	355	0	5
15	356	0	5
15	357	0	5
15	358	0	5
15	359	0	5
15	360	0	5
15	361	0	5
15	362	0	5
15	363	0	5
15	364	0	5
15	365	0	5
15	367	0	5
15	368	0	5
15	369	0	5
15	370	0	5
15	371	0	5
15	372	0	5
15	373	0	5
15	374	0	5
15	375	0	5
15	376	0	5
15	377	0	5
15	378	0	5
15	379	0	5
15	380	0	5
15	381	0	5
15	382	0	5
15	383	0	5
15	384	0	5
15	385	0	5
15	386	0	5
15	387	0	5
15	388	0	5
15	389	0	5
15	390	0	5
15	391	0	5
15	393	0	5
15	394	0	5
15	395	0	5
15	396	0	5
15	397	0	5
15	398	0	5
15	399	0	5
15	400	0	5
15	401	0	5
15	402	0	5
15	403	0	5
15	404	0	5
15	405	0	5
15	406	0	5
15	407	0	5
15	408	0	5
15	409	0	5
15	410	0	5
15	411	0	5
15	412	0	5
15	413	0	5
15	414	0	5
15	415	0	5
15	417	0	5
15	418	0	5
15	419	0	5
15	420	0	5
15	421	0	5
15	422	0	5
15	423	0	5
15	424	0	5
15	425	0	5
15	426	0	5
15	427	0	5
15	428	0	5
15	429	0	5
15	430	0	5
15	431	0	5
15	432	0	5
15	433	0	5
15	434	0	5
15	435	0	5
15	436	0	5
15	437	0	5
15	438	0	5
15	439	0	5
15	440	0	5
15	441	0	5
15	442	0	5
15	443	0	5
15	444	0	5
15	445	0	5
15	446	0	5
15	447	0	5
15	448	0	5
15	449	0	5
15	450	0	5
15	451	0	5
15	452	0	5
15	453	0	5
15	454	0	5
15	455	0	5
15	456	0	5
15	457	0	5
15	458	0	5
15	459	0	5
15	460	0	5
15	461	0	5
15	462	0	5
15	463	0	5
15	464	0	5
15	465	0	5
15	466	0	5
15	467	0	5
15	469	0	5
15	470	0	5
15	471	0	5
15	472	0	5
15	473	0	5
15	474	0	5
15	475	0	5
15	476	0	5
15	477	0	5
15	478	0	5
15	479	0	5
15	480	0	5
15	481	0	5
15	482	0	5
15	483	0	5
15	484	0	5
15	485	0	5
15	486	0	5
15	487	0	5
15	488	0	5
15	489	0	5
15	490	0	5
15	491	0	5
15	492	0	5
15	493	0	5
15	494	0	5
15	495	0	5
15	496	0	5
15	497	0	5
15	498	0	5
15	499	0	5
15	500	0	5
15	501	0	5
15	502	0	5
15	503	0	5
15	504	0	5
15	505	0	5
15	506	0	5
15	507	0	5
15	508	0	5
15	509	0	5
15	510	0	5
15	511	0	5
15	512	0	5
15	513	0	5
15	514	0	5
15	515	0	5
15	516	0	5
15	517	0	5
15	518	0	5
15	519	0	5
15	520	0	5
15	521	0	5
15	522	0	5
15	523	0	5
15	524	0	5
15	525	0	5
15	526	0	5
15	527	0	5
15	528	0	5
15	529	0	5
15	530	0	5
15	531	0	5
15	532	0	5
15	533	0	5
15	534	0	5
15	535	0	5
15	536	0	5
15	537	0	5
15	538	0	5
15	539	0	5
15	540	0	5
15	541	0	5
15	542	0	5
15	543	0	5
15	544	0	5
15	545	0	5
15	546	0	5
15	547	0	5
15	548	0	5
15	549	0	5
15	550	0	5
15	551	0	5
15	552	0	5
15	553	0	5
15	554	0	5
15	555	0	5
15	556	0	5
15	557	0	5
15	558	0	5
15	559	0	5
15	560	0	5
15	561	0	5
15	562	0	5
15	563	0	5
15	564	0	5
15	565	0	5
15	566	0	5
15	567	0	5
15	568	0	5
15	569	0	5
15	570	0	5
15	571	0	5
15	572	0	5
15	573	0	5
15	574	0	5
15	575	0	5
15	576	0	5
15	577	0	5
15	578	0	5
15	579	0	5
15	580	0	5
15	581	0	5
15	582	0	5
15	583	0	5
15	584	0	5
15	585	0	5
15	586	0	5
15	587	0	5
15	588	0	5
15	589	0	5
15	590	0	5
15	591	0	5
15	592	0	5
15	593	0	5
15	594	0	5
15	595	0	5
15	596	0	5
15	597	0	5
15	598	0	5
15	599	0	5
15	600	0	5
15	601	0	5
15	602	0	5
15	603	0	5
15	604	0	5
15	605	0	5
15	606	0	5
15	607	0	5
15	608	0	5
15	609	0	5
15	610	0	5
15	611	0	5
15	612	0	5
15	613	0	5
15	614	0	5
15	615	0	5
15	616	0	5
15	617	0	5
15	618	0	5
15	619	0	5
15	620	0	5
15	621	0	5
15	622	0	5
15	623	0	5
15	624	0	5
15	625	0	5
15	626	0	5
15	627	0	5
15	628	0	5
15	629	0	5
15	630	0	5
15	631	0	5
15	632	0	5
15	633	0	5
15	634	0	5
15	635	0	5
15	636	0	5
15	637	0	5
15	638	0	5
15	639	0	5
15	640	0	5
15	641	0	5
15	642	0	5
15	643	0	5
15	644	0	5
15	645	0	5
15	646	0	5
15	647	0	5
15	648	0	5
15	649	0	5
15	650	0	5
15	651	0	5
15	652	0	5
15	653	0	5
15	654	0	5
15	655	0	5
15	656	0	5
15	657	0	5
15	658	0	5
15	659	0	5
15	660	0	5
15	661	0	5
15	662	0	5
15	663	0	5
15	664	0	5
15	665	0	5
15	666	0	5
15	668	0	5
15	669	0	5
15	670	0	5
15	671	0	5
15	672	0	5
15	673	0	5
15	674	0	5
15	675	0	5
15	676	0	5
15	677	0	5
15	678	0	5
15	679	0	5
15	680	0	5
15	681	0	5
15	682	0	5
15	683	0	5
15	684	0	5
15	685	0	5
15	686	0	5
15	687	0	5
15	688	0	5
15	689	0	5
15	690	0	5
15	691	0	5
15	692	0	5
15	693	0	5
15	694	0	5
15	695	0	5
15	696	0	5
15	697	0	5
15	698	0	5
15	699	0	5
15	700	0	5
15	701	0	5
15	702	0	5
15	703	0	5
15	704	0	5
15	705	0	5
15	706	0	5
15	707	0	5
15	708	0	5
15	709	0	5
15	710	0	5
15	711	0	5
15	712	0	5
15	713	0	5
15	714	0	5
15	715	0	5
15	716	0	5
15	717	0	5
15	718	0	5
15	719	0	5
15	720	0	5
15	721	0	5
15	722	0	5
15	723	0	5
15	724	0	5
15	725	0	5
15	726	0	5
15	727	0	5
15	728	0	5
15	729	0	5
15	730	0	5
15	731	0	5
15	732	0	5
15	733	0	5
15	734	0	5
15	735	0	5
15	736	0	5
15	737	0	5
15	738	0	5
15	739	0	5
15	740	0	5
15	741	0	5
15	742	0	5
15	743	0	5
15	744	0	5
15	745	0	5
15	747	0	5
15	748	0	5
15	749	0	5
15	750	0	5
15	751	0	5
15	752	0	5
15	753	0	5
15	755	0	5
15	756	0	5
15	757	0	5
15	758	0	5
15	759	0	5
15	760	0	5
15	761	0	5
15	762	0	5
15	763	0	5
15	764	0	5
15	765	0	5
15	766	0	5
15	767	0	5
15	768	0	5
15	769	0	5
15	771	0	5
15	772	0	5
15	773	0	5
15	775	0	5
15	777	0	5
15	778	0	5
15	781	0	5
15	784	0	5
15	785	0	5
15	787	0	5
15	788	0	5
15	789	0	5
15	790	0	5
15	791	0	5
15	793	0	5
15	796	0	5
15	800	0	5
15	802	0	5
15	803	0	5
15	804	0	5
15	805	0	5
15	808	0	5
16	1	0	11
16	2	0	11
16	3	0	11
16	4	0	11
16	5	0	11
16	6	0	11
16	7	0	11
16	8	0	11
16	9	0	11
16	10	0	11
16	11	0	11
16	12	0	11
16	13	0	11
16	14	0	11
16	16	0	11
16	17	0	11
16	18	0	11
16	19	0	11
16	20	0	11
16	21	0	11
16	22	0	11
16	23	0	11
16	24	0	11
16	25	0	11
16	26	0	11
16	27	0	11
16	28	0	11
16	29	0	11
16	30	0	11
16	31	0	11
16	32	0	11
16	33	0	11
16	34	0	11
16	35	0	11
16	36	0	11
16	37	0	11
16	38	0	11
16	39	0	11
16	40	0	11
16	41	0	11
16	42	0	11
16	43	0	11
16	44	0	11
16	45	0	11
16	46	0	11
16	47	0	11
16	48	0	11
16	49	0	11
16	50	0	11
16	51	0	11
16	52	0	11
16	53	0	11
16	54	0	11
16	55	0	11
16	56	0	11
16	57	0	11
16	58	0	11
16	59	0	11
16	60	0	11
16	61	0	11
16	62	0	11
16	63	0	11
16	64	0	11
16	65	0	11
16	66	0	11
16	67	0	11
16	68	0	11
16	69	0	11
16	70	0	11
16	71	0	11
16	72	0	11
16	73	0	11
16	74	0	11
16	75	0	11
16	76	0	11
16	77	0	11
16	78	0	11
16	79	0	11
16	80	0	11
16	81	0	11
16	82	0	11
16	83	0	11
16	84	0	11
16	85	0	11
16	86	0	11
16	87	0	11
16	88	0	11
16	89	0	11
16	90	0	11
16	91	0	11
16	92	0	11
16	93	0	11
16	94	0	11
16	95	0	11
16	96	0	11
16	97	0	11
16	98	0	11
16	99	0	11
16	100	0	11
16	101	0	11
16	102	0	11
16	103	0	11
16	104	0	11
16	105	0	11
16	106	0	11
16	107	0	11
16	108	0	11
16	109	0	11
16	110	0	11
16	111	0	11
16	112	0	11
16	113	0	11
16	114	0	11
16	115	0	11
16	116	0	11
16	117	0	11
16	118	0	11
16	119	0	11
16	120	0	11
16	121	0	11
16	122	0	11
16	123	0	11
16	124	0	11
16	125	0	11
16	126	0	11
16	127	0	11
16	128	0	11
16	129	0	11
16	130	0	11
16	131	0	11
16	132	0	11
16	133	0	11
16	134	0	11
16	135	0	11
16	136	0	11
16	137	0	11
16	138	0	11
16	139	0	11
16	140	0	11
16	141	0	11
16	142	0	11
16	143	0	11
16	144	0	11
16	145	0	11
16	146	0	11
16	147	0	11
16	148	0	11
16	149	0	11
16	150	0	11
16	151	0	11
16	152	0	11
16	153	0	11
16	154	0	11
16	155	0	11
16	156	0	11
16	157	0	11
16	158	0	11
16	159	0	11
16	160	0	11
16	161	0	11
16	162	0	11
16	163	0	11
16	164	0	11
16	165	0	11
16	166	0	11
16	167	0	11
16	168	0	11
16	169	0	11
16	170	0	11
16	171	0	11
16	172	0	11
16	173	0	11
16	174	0	11
16	175	0	11
16	176	0	11
16	177	0	11
16	178	0	11
16	179	0	11
16	180	0	11
16	181	0	11
16	182	0	11
16	183	0	11
16	184	0	11
16	185	0	11
16	186	0	11
16	187	0	11
16	188	0	11
16	189	0	11
16	190	0	11
16	191	0	11
16	192	0	11
16	193	0	11
16	194	0	11
16	195	0	11
16	196	0	11
16	197	0	11
16	198	0	11
16	199	0	11
16	200	0	11
16	201	0	11
16	202	0	11
16	203	0	11
16	204	0	11
16	205	0	11
16	206	0	11
16	207	0	11
16	208	0	11
16	209	0	11
16	210	0	11
16	211	0	11
16	212	0	11
16	213	0	11
16	214	0	11
16	215	0	11
16	216	0	11
16	217	0	11
16	218	0	11
16	219	0	11
16	220	0	11
16	221	0	11
16	222	0	11
16	223	0	11
16	224	0	11
16	225	0	11
16	226	0	11
16	227	0	11
16	228	0	11
16	229	0	11
16	230	0	11
16	231	0	11
16	232	0	11
16	233	0	11
16	234	0	11
16	235	0	11
16	236	0	11
16	237	0	11
16	238	0	11
16	239	0	11
16	240	0	11
16	241	0	11
16	242	0	11
16	243	0	11
16	244	0	11
16	245	0	11
16	246	0	11
16	247	0	11
16	248	0	11
16	249	0	11
16	250	0	11
16	251	0	11
16	252	0	11
16	253	0	11
16	254	0	11
16	255	0	11
16	256	0	11
16	257	0	11
16	258	0	11
16	259	0	11
16	260	0	11
16	261	0	11
16	262	0	11
16	263	0	11
16	264	0	11
16	265	0	11
16	266	0	11
16	267	0	11
16	270	0	11
16	271	0	11
16	272	0	11
16	273	0	11
16	274	0	11
16	275	0	11
16	276	0	11
16	277	0	11
16	278	0	11
16	279	0	11
16	280	0	11
16	281	0	11
16	283	0	11
16	284	0	11
16	285	0	11
16	286	0	11
16	287	0	11
16	288	0	11
16	289	0	11
16	290	0	11
16	291	0	11
16	292	0	11
16	293	0	11
16	294	0	11
16	295	0	11
16	296	0	11
16	297	0	11
16	298	0	11
16	299	0	11
16	300	0	11
16	301	0	11
16	302	0	11
16	303	0	11
16	304	0	11
16	305	0	11
16	306	0	11
16	307	0	11
16	308	0	11
16	309	0	11
16	310	0	11
16	311	0	11
16	312	0	11
16	313	0	11
16	314	0	11
16	315	0	11
16	316	0	11
16	317	0	11
16	318	0	11
16	319	0	11
16	320	0	11
16	321	0	11
16	322	0	11
16	323	0	11
16	324	0	11
16	325	0	11
16	326	0	11
16	327	0	11
16	328	0	11
16	329	0	11
16	330	0	11
16	331	0	11
16	332	0	11
16	333	0	11
16	334	0	11
16	335	0	11
16	336	0	11
16	337	0	11
16	338	0	11
16	339	0	11
16	340	0	11
16	341	0	11
16	342	0	11
16	343	0	11
16	344	0	11
16	345	0	11
16	346	0	11
16	347	0	11
16	348	0	11
16	349	0	11
16	350	0	11
16	352	0	11
16	353	0	11
16	354	0	11
16	355	0	11
16	356	0	11
16	357	0	11
16	358	0	11
16	359	0	11
16	360	0	11
16	361	0	11
16	362	0	11
16	363	0	11
16	364	0	11
16	365	0	11
16	366	0	11
16	367	0	11
16	368	0	11
16	369	0	11
16	370	0	11
16	371	0	11
16	372	0	11
16	373	0	11
16	374	0	11
16	375	0	11
16	376	0	11
16	377	0	11
16	378	0	11
16	379	0	11
16	380	0	11
16	381	0	11
16	382	0	11
16	383	0	11
16	384	0	11
16	385	0	11
16	386	0	11
16	387	0	11
16	388	0	11
16	389	0	11
16	390	0	11
16	391	0	11
16	392	0	11
16	394	0	11
16	395	0	11
16	396	0	11
16	397	0	11
16	398	0	11
16	399	0	11
16	400	0	11
16	401	0	11
16	402	0	11
16	403	0	11
16	404	0	11
16	405	0	11
16	406	0	11
16	407	0	11
16	408	0	11
16	409	0	11
16	410	0	11
16	411	0	11
16	412	0	11
16	413	0	11
16	414	0	11
16	415	0	11
16	416	0	11
16	417	0	11
16	418	0	11
16	419	0	11
16	420	0	11
16	421	0	11
16	422	0	11
16	423	0	11
16	424	0	11
16	425	0	11
16	426	0	11
16	427	0	11
16	428	0	11
16	429	0	11
16	430	0	11
16	431	0	11
16	432	0	11
16	433	0	11
16	434	0	11
16	435	0	11
16	436	0	11
16	437	0	11
16	438	0	11
16	439	0	11
16	440	0	11
16	441	0	11
16	442	0	11
16	443	0	11
16	444	0	11
16	445	0	11
16	446	0	11
16	447	0	11
16	448	0	11
16	449	0	11
16	450	0	11
16	451	0	11
16	452	0	11
16	453	0	11
16	454	0	11
16	455	0	11
16	456	0	11
16	457	0	11
16	458	0	11
16	459	0	11
16	460	0	11
16	461	0	11
16	462	0	11
16	463	0	11
16	464	0	11
16	465	0	11
16	466	0	11
16	467	0	11
16	469	0	11
16	470	0	11
16	471	0	11
16	472	0	11
16	473	0	11
16	474	0	11
16	475	0	11
16	476	0	11
16	477	0	11
16	478	0	11
16	479	0	11
16	480	0	11
16	481	0	11
16	482	0	11
16	483	0	11
16	484	0	11
16	485	0	11
16	486	0	11
16	487	0	11
16	488	0	11
16	489	0	11
16	490	0	11
16	491	0	11
16	492	0	11
16	493	0	11
16	494	0	11
16	495	0	11
16	496	0	11
16	497	0	11
16	498	0	11
16	499	0	11
16	500	0	11
16	501	0	11
16	502	0	11
16	503	0	11
16	504	0	11
16	505	0	11
16	506	0	11
16	507	0	11
16	508	0	11
16	509	0	11
16	510	0	11
16	512	0	11
16	513	0	11
16	514	0	11
16	515	0	11
16	516	0	11
16	517	0	11
16	518	0	11
16	519	0	11
16	520	0	11
16	521	0	11
16	522	0	11
16	523	0	11
16	524	0	11
16	525	0	11
16	526	0	11
16	527	0	11
16	528	0	11
16	529	0	11
16	530	0	11
16	531	0	11
16	532	0	11
16	533	0	11
16	534	0	11
16	535	0	11
16	536	0	11
16	537	0	11
16	538	0	11
16	539	0	11
16	540	0	11
16	541	0	11
16	542	0	11
16	543	0	11
16	544	0	11
16	545	0	11
16	546	0	11
16	547	0	11
16	548	0	11
16	549	0	11
16	550	0	11
16	551	0	11
16	552	0	11
16	553	0	11
16	554	0	11
16	555	0	11
16	556	0	11
16	557	0	11
16	558	0	11
16	559	0	11
16	560	0	11
16	561	0	11
16	562	0	11
16	563	0	11
16	564	0	11
16	565	0	11
16	566	0	11
16	567	0	11
16	568	0	11
16	569	0	11
16	570	0	11
16	571	0	11
16	572	0	11
16	573	0	11
16	574	0	11
16	575	0	11
16	576	0	11
16	577	0	11
16	578	0	11
16	579	0	11
16	580	0	11
16	581	0	11
16	582	0	11
16	583	0	11
16	584	0	11
16	585	0	11
16	586	0	11
16	587	0	11
16	588	0	11
16	589	0	11
16	590	0	11
16	591	0	11
16	592	0	11
16	593	0	11
16	594	0	11
16	595	0	11
16	596	0	11
16	597	0	11
16	598	0	11
16	599	0	11
16	600	0	11
16	601	0	11
16	602	0	11
16	603	0	11
16	604	0	11
16	605	0	11
16	606	0	11
16	607	0	11
16	608	0	11
16	609	0	11
16	610	0	11
16	611	0	11
16	612	0	11
16	613	0	11
16	614	0	11
16	615	0	11
16	616	0	11
16	617	0	11
16	618	0	11
16	619	0	11
16	620	0	11
16	621	0	11
16	622	0	11
16	623	0	11
16	624	0	11
16	625	0	11
16	626	0	11
16	627	0	11
16	628	0	11
16	629	0	11
16	630	0	11
16	631	0	11
16	632	0	11
16	633	0	11
16	634	0	11
16	635	0	11
16	636	0	11
16	637	0	11
16	638	0	11
16	639	0	11
16	640	0	11
16	641	0	11
16	642	0	11
16	643	0	11
16	644	0	11
16	645	0	11
16	646	0	11
16	647	0	11
16	648	0	11
16	649	0	11
16	650	0	11
16	651	0	11
16	652	0	11
16	653	0	11
16	654	0	11
16	655	0	11
16	656	0	11
16	657	0	11
16	658	0	11
16	659	0	11
16	660	0	11
16	661	0	11
16	662	0	11
16	663	0	11
16	664	0	11
16	665	0	11
16	666	0	11
16	667	0	11
16	668	0	11
16	669	0	11
16	670	0	11
16	671	0	11
16	672	0	11
16	673	0	11
16	674	0	11
16	675	0	11
16	676	0	11
16	677	0	11
16	678	0	11
16	679	0	11
16	680	0	11
16	681	0	11
16	682	0	11
16	683	0	11
16	684	0	11
16	685	0	11
16	686	0	11
16	687	0	11
16	688	0	11
16	689	0	11
16	690	0	11
16	691	0	11
16	692	0	11
16	693	0	11
16	694	0	11
16	695	0	11
16	696	0	11
16	697	0	11
16	698	0	11
16	699	0	11
16	700	0	11
16	701	0	11
16	702	0	11
16	703	0	11
16	704	0	11
16	705	0	11
16	706	0	11
16	707	0	11
16	708	0	11
16	709	0	11
16	710	0	11
16	711	0	11
16	712	0	11
16	713	0	11
16	714	0	11
16	715	0	11
16	716	0	11
16	717	0	11
16	718	0	11
16	719	0	11
16	720	0	11
16	721	0	11
16	722	0	11
16	723	0	11
16	724	0	11
16	725	0	11
16	726	0	11
16	727	0	11
16	728	0	11
16	729	0	11
16	730	0	11
16	731	0	11
16	732	0	11
16	733	0	11
16	734	0	11
16	735	0	11
16	736	0	11
16	737	0	11
16	738	0	11
16	739	0	11
16	740	0	11
16	741	0	11
16	743	0	11
16	744	0	11
16	745	0	11
16	746	0	11
16	747	0	11
16	748	0	11
16	749	0	11
16	750	0	11
16	751	0	11
16	752	0	11
16	753	0	11
16	754	0	11
16	755	0	11
16	756	0	11
16	757	0	11
16	758	0	11
16	759	0	11
16	760	0	11
16	762	0	11
16	763	0	11
16	764	0	11
16	765	0	11
16	766	0	11
16	767	0	11
16	768	0	11
16	769	0	11
16	771	0	11
16	772	0	11
16	773	0	11
16	775	0	11
16	777	0	11
16	778	0	11
16	781	0	11
16	782	0	11
16	784	0	11
16	785	0	11
16	787	0	11
16	788	0	11
16	789	0	11
16	790	0	11
16	791	0	11
16	793	0	11
16	796	0	11
16	800	0	11
16	802	0	11
16	803	0	11
16	804	0	11
16	805	0	11
16	808	0	11
17	1	0	8
17	2	0	8
17	3	0	8
17	4	0	8
17	5	0	8
17	6	0	8
17	7	0	8
17	8	0	8
17	9	0	8
17	10	0	8
17	11	0	8
17	12	0	8
17	13	0	8
17	14	0	8
17	15	0	8
17	16	0	8
17	17	0	8
17	18	0	8
17	19	0	8
17	20	0	8
17	21	0	8
17	22	0	8
17	23	0	8
17	24	0	8
17	25	0	8
17	26	0	8
17	27	0	8
17	28	0	8
17	29	0	8
17	30	0	8
17	31	0	8
17	32	0	8
17	33	0	8
17	34	0	8
17	35	0	8
17	36	0	8
17	37	0	8
17	38	0	8
17	39	0	8
17	40	0	8
17	41	0	8
17	42	0	8
17	43	0	8
17	44	0	8
17	45	0	8
17	46	0	8
17	47	0	8
17	48	0	8
17	49	0	8
17	51	0	8
17	52	0	8
17	53	0	8
17	54	0	8
17	55	0	8
17	56	0	8
17	57	0	8
17	58	0	8
17	59	0	8
17	60	0	8
17	61	0	8
17	62	0	8
17	63	0	8
17	64	0	8
17	65	0	8
17	66	0	8
17	67	0	8
17	68	0	8
17	70	0	8
17	71	0	8
17	72	0	8
17	73	0	8
17	74	0	8
17	75	0	8
17	76	0	8
17	77	0	8
17	78	0	8
17	79	0	8
17	80	0	8
17	81	0	8
17	82	0	8
17	83	0	8
17	84	0	8
17	85	0	8
17	86	0	8
17	87	0	8
17	88	0	8
17	89	0	8
17	90	0	8
17	91	0	8
17	92	0	8
17	93	0	8
17	94	0	8
17	95	0	8
17	96	0	8
17	97	0	8
17	98	0	8
17	99	0	8
17	100	0	8
17	101	0	8
17	102	0	8
17	103	0	8
17	104	0	8
17	105	0	8
17	106	0	8
17	107	0	8
17	108	0	8
17	109	0	8
17	110	0	8
17	111	0	8
17	112	0	8
17	113	0	8
17	114	0	8
17	115	0	8
17	116	0	8
17	117	0	8
17	118	0	8
17	119	0	8
17	120	0	8
17	121	0	8
17	122	0	8
17	123	0	8
17	124	0	8
17	125	0	8
17	126	0	8
17	127	0	8
17	128	0	8
17	129	0	8
17	130	0	8
17	131	0	8
17	132	0	8
17	133	0	8
17	134	0	8
17	135	0	8
17	136	0	8
17	137	0	8
17	138	0	8
17	139	0	8
17	140	0	8
17	141	0	8
17	142	0	8
17	143	0	8
17	144	0	8
17	145	0	8
17	146	0	8
17	147	0	8
17	148	0	8
17	149	0	8
17	150	0	8
17	151	0	8
17	152	0	8
17	153	0	8
17	154	0	8
17	155	0	8
17	156	0	8
17	157	0	8
17	158	0	8
17	159	0	8
17	160	0	8
17	161	0	8
17	162	0	8
17	163	0	8
17	164	0	8
17	165	0	8
17	166	0	8
17	167	0	8
17	168	0	8
17	169	0	8
17	170	0	8
17	171	0	8
17	172	0	8
17	173	0	8
17	174	0	8
17	175	0	8
17	176	0	8
17	177	0	8
17	178	0	8
17	179	0	8
17	180	0	8
17	181	0	8
17	182	0	8
17	183	0	8
17	184	0	8
17	185	0	8
17	186	0	8
17	187	0	8
17	188	0	8
17	189	0	8
17	190	0	8
17	191	0	8
17	192	0	8
17	193	0	8
17	194	0	8
17	195	0	8
17	196	0	8
17	197	0	8
17	198	0	8
17	199	0	8
17	200	0	8
17	201	0	8
17	202	0	8
17	203	0	8
17	204	0	8
17	205	0	8
17	206	0	8
17	207	0	8
17	208	0	8
17	209	0	8
17	210	0	8
17	211	0	8
17	212	0	8
17	213	0	8
17	214	0	8
17	215	0	8
17	216	0	8
17	217	0	8
17	218	0	8
17	219	0	8
17	221	0	8
17	222	0	8
17	223	0	8
17	224	0	8
17	225	0	8
17	226	0	8
17	227	0	8
17	228	0	8
17	229	0	8
17	230	0	8
17	231	0	8
17	232	0	8
17	233	0	8
17	234	0	8
17	235	0	8
17	236	0	8
17	237	0	8
17	238	0	8
17	239	0	8
17	240	0	8
17	241	0	8
17	242	0	8
17	243	0	8
17	244	0	8
17	245	0	8
17	246	0	8
17	247	0	8
17	248	0	8
17	249	0	8
17	250	0	8
17	251	0	8
17	252	0	8
17	253	0	8
17	254	0	8
17	255	0	8
17	256	0	8
17	257	0	8
17	258	0	8
17	259	0	8
17	260	0	8
17	261	0	8
17	262	0	8
17	263	0	8
17	264	0	8
17	265	0	8
17	266	0	8
17	267	0	8
17	268	0	8
17	269	0	8
17	270	0	8
17	271	0	8
17	272	0	8
17	273	0	8
17	274	0	8
17	275	0	8
17	276	0	8
17	277	0	8
17	278	0	8
17	279	0	8
17	280	0	8
17	281	0	8
17	282	0	8
17	283	0	8
17	284	0	8
17	285	0	8
17	286	0	8
17	287	0	8
17	289	0	8
17	290	0	8
17	291	0	8
17	292	0	8
17	293	0	8
17	294	0	8
17	295	0	8
17	296	0	8
17	297	0	8
17	298	0	8
17	299	0	8
17	300	0	8
17	301	0	8
17	302	0	8
17	303	0	8
17	304	0	8
17	305	0	8
17	306	0	8
17	307	0	8
17	308	0	8
17	309	0	8
17	310	0	8
17	311	0	8
17	312	0	8
17	313	0	8
17	314	0	8
17	315	0	8
17	316	0	8
17	317	0	8
17	318	0	8
17	319	0	8
17	320	0	8
17	321	0	8
17	322	0	8
17	323	0	8
17	324	0	8
17	325	0	8
17	326	0	8
17	327	0	8
17	328	0	8
17	329	0	8
17	330	0	8
17	331	0	8
17	332	0	8
17	333	0	8
17	334	0	8
17	335	0	8
17	336	0	8
17	337	0	8
17	338	0	8
17	339	0	8
17	340	0	8
17	342	0	8
17	343	0	8
38	1	0	10
17	345	0	8
17	346	0	8
17	347	0	8
17	348	0	8
17	349	0	8
17	350	0	8
17	351	0	8
17	353	0	8
17	354	0	8
17	355	0	8
17	356	0	8
17	357	0	8
17	358	0	8
17	359	0	8
38	2	0	10
17	361	0	8
17	362	0	8
17	363	0	8
17	364	0	8
17	365	0	8
17	366	0	8
17	367	0	8
17	368	0	8
17	369	0	8
17	370	0	8
17	371	0	8
17	373	0	8
17	374	0	8
17	375	0	8
38	3	0	10
17	378	0	8
17	379	0	8
17	380	0	8
17	381	0	8
17	382	0	8
17	383	0	8
17	384	0	8
17	385	0	8
17	386	0	8
17	387	0	8
17	388	0	8
17	389	0	8
17	390	0	8
17	391	0	8
38	4	0	10
17	393	0	8
17	394	0	8
17	395	0	8
17	396	0	8
17	397	0	8
17	398	0	8
17	399	0	8
17	400	0	8
17	401	0	8
17	402	0	8
17	403	0	8
17	404	0	8
17	405	0	8
17	406	0	8
17	407	0	8
38	5	0	10
17	409	0	8
17	410	0	8
17	411	0	8
17	412	0	8
17	413	0	8
17	414	0	8
17	415	0	8
17	416	0	8
17	417	0	8
17	418	0	8
17	419	0	8
17	420	0	8
17	421	0	8
17	422	0	8
17	423	0	8
38	6	0	10
17	425	0	8
17	426	0	8
17	427	0	8
17	428	0	8
17	429	0	8
17	430	0	8
17	431	0	8
17	432	0	8
17	433	0	8
17	434	0	8
17	435	0	8
17	436	0	8
17	437	0	8
17	438	0	8
17	439	0	8
17	440	0	8
17	441	0	8
17	442	0	8
17	443	0	8
17	444	0	8
17	445	0	8
17	446	0	8
17	447	0	8
17	448	0	8
17	449	0	8
17	450	0	8
17	451	0	8
17	452	0	8
17	453	0	8
17	454	0	8
17	455	0	8
17	456	0	8
17	457	0	8
17	458	0	8
17	459	0	8
17	460	0	8
17	461	0	8
17	462	0	8
17	463	0	8
17	464	0	8
17	465	0	8
17	466	0	8
17	467	0	8
17	468	0	8
17	469	0	8
17	470	0	8
17	471	0	8
17	472	0	8
17	473	0	8
17	475	0	8
17	476	0	8
17	477	0	8
17	478	0	8
17	479	0	8
17	480	0	8
17	481	0	8
17	482	0	8
17	483	0	8
17	484	0	8
17	485	0	8
17	486	0	8
17	487	0	8
17	488	0	8
17	489	0	8
17	490	0	8
17	491	0	8
17	492	0	8
17	493	0	8
17	494	0	8
17	495	0	8
17	496	0	8
17	497	0	8
17	498	0	8
17	499	0	8
17	500	0	8
17	501	0	8
17	502	0	8
17	503	0	8
17	504	0	8
17	505	0	8
17	506	0	8
17	507	0	8
17	508	0	8
17	509	0	8
17	510	0	8
17	511	0	8
17	512	0	8
17	513	0	8
17	514	0	8
17	515	0	8
17	516	0	8
17	517	0	8
17	518	0	8
17	519	0	8
17	520	0	8
17	521	0	8
17	522	0	8
17	523	0	8
17	524	0	8
17	525	0	8
17	526	0	8
17	527	0	8
17	528	0	8
17	529	0	8
17	530	0	8
17	531	0	8
17	533	0	8
17	534	0	8
17	535	0	8
17	536	0	8
17	537	0	8
17	538	0	8
17	539	0	8
17	540	0	8
17	541	0	8
17	542	0	8
17	543	0	8
17	544	0	8
17	545	0	8
17	546	0	8
17	547	0	8
17	548	0	8
17	549	0	8
17	550	0	8
17	551	0	8
17	552	0	8
17	553	0	8
17	554	0	8
17	555	0	8
17	556	0	8
17	557	0	8
17	558	0	8
17	559	0	8
17	560	0	8
17	561	0	8
17	562	0	8
17	563	0	8
17	564	0	8
17	565	0	8
17	566	0	8
17	567	0	8
17	568	0	8
17	569	0	8
17	570	0	8
17	571	0	8
17	572	0	8
17	573	0	8
17	574	0	8
17	575	0	8
17	576	0	8
17	577	0	8
17	578	0	8
17	579	0	8
17	580	0	8
17	581	0	8
17	582	0	8
17	583	0	8
17	584	0	8
17	585	0	8
17	586	0	8
17	587	0	8
17	588	0	8
17	589	0	8
17	590	0	8
17	591	0	8
17	592	0	8
17	593	0	8
17	594	0	8
17	595	0	8
17	596	0	8
17	597	0	8
17	598	0	8
17	599	0	8
17	600	0	8
17	601	0	8
17	602	0	8
17	603	0	8
17	604	0	8
17	605	0	8
17	606	0	8
17	607	0	8
17	608	0	8
17	609	0	8
17	610	0	8
17	611	0	8
17	612	0	8
17	613	0	8
17	614	0	8
17	615	0	8
17	616	0	8
17	617	0	8
17	618	0	8
17	619	0	8
17	620	0	8
17	621	0	8
17	622	0	8
17	623	0	8
17	624	0	8
17	625	0	8
17	626	0	8
17	627	0	8
17	628	0	8
17	629	0	8
17	630	0	8
17	631	0	8
17	632	0	8
17	633	0	8
17	634	0	8
17	635	0	8
17	636	0	8
17	637	0	8
17	638	0	8
17	639	0	8
17	640	0	8
17	641	0	8
17	642	0	8
17	643	0	8
17	644	0	8
17	645	0	8
17	646	0	8
17	647	0	8
17	648	0	8
17	649	0	8
17	650	0	8
17	651	0	8
17	652	0	8
17	653	0	8
17	654	0	8
17	655	0	8
17	656	0	8
17	657	0	8
17	658	0	8
17	659	0	8
17	660	0	8
17	661	0	8
17	662	0	8
17	663	0	8
17	664	0	8
17	665	0	8
17	666	0	8
17	667	0	8
17	668	0	8
17	669	0	8
17	670	0	8
17	671	0	8
17	672	0	8
17	673	0	8
17	674	0	8
17	675	0	8
17	676	0	8
17	677	0	8
17	678	0	8
17	679	0	8
17	680	0	8
17	681	0	8
17	682	0	8
17	683	0	8
17	684	0	8
17	685	0	8
17	686	0	8
17	687	0	8
17	688	0	8
17	689	0	8
17	690	0	8
17	691	0	8
17	692	0	8
17	693	0	8
17	694	0	8
17	695	0	8
17	696	0	8
17	697	0	8
17	698	0	8
17	699	0	8
17	700	0	8
17	701	0	8
17	702	0	8
17	703	0	8
17	704	0	8
17	705	0	8
17	706	0	8
17	707	0	8
17	708	0	8
17	709	0	8
17	710	0	8
17	711	0	8
17	712	0	8
17	713	0	8
17	714	0	8
17	715	0	8
17	716	0	8
17	717	0	8
17	718	0	8
17	719	0	8
17	720	0	8
17	721	0	8
17	722	0	8
17	723	0	8
17	724	0	8
17	725	0	8
17	726	0	8
17	727	0	8
17	728	0	8
17	729	0	8
17	730	0	8
17	731	0	8
17	732	0	8
17	733	0	8
17	734	0	8
17	735	0	8
17	736	0	8
17	737	0	8
17	738	0	8
17	739	0	8
17	740	0	8
17	741	0	8
17	742	0	8
17	743	0	8
17	744	0	8
17	745	0	8
17	746	0	8
17	747	0	8
17	748	0	8
17	749	0	8
17	750	0	8
17	751	0	8
17	752	0	8
17	753	0	8
17	754	0	8
17	755	0	8
17	756	0	8
17	757	0	8
17	758	0	8
17	759	0	8
17	760	0	8
17	761	0	8
17	762	0	8
17	763	0	8
17	764	0	8
17	765	0	8
17	766	0	8
17	767	0	8
17	768	0	8
17	769	0	8
17	771	0	8
17	772	0	8
17	773	0	8
17	775	0	8
17	777	0	8
17	778	0	8
17	781	0	8
17	782	0	8
17	784	0	8
17	785	0	8
17	787	0	8
17	788	0	8
17	789	0	8
17	790	0	8
17	791	0	8
17	793	0	8
17	796	0	8
17	800	0	8
17	802	0	8
17	803	0	8
17	804	0	8
17	805	0	8
17	808	0	8
18	1	0	12
18	2	0	12
18	3	0	12
18	4	0	12
18	5	0	12
18	6	0	12
18	7	0	12
18	8	0	12
18	9	0	12
18	10	0	12
18	11	0	12
18	12	0	12
18	13	0	12
18	14	0	12
18	15	0	12
18	16	0	12
18	17	0	12
18	18	0	12
18	19	0	12
18	20	0	12
18	21	0	12
18	22	0	12
18	23	0	12
18	24	0	12
18	25	0	12
18	26	0	12
18	27	0	12
18	28	0	12
18	29	0	12
18	30	0	12
18	31	0	12
18	32	0	12
18	33	0	12
18	34	0	12
18	35	0	12
18	36	0	12
18	37	0	12
18	38	0	12
18	39	0	12
18	40	0	12
18	41	0	12
18	42	0	12
18	43	0	12
18	44	0	12
18	45	0	12
18	46	0	12
18	47	0	12
18	48	0	12
18	49	0	12
18	50	0	12
18	51	0	12
18	52	0	12
18	53	0	12
18	54	0	12
18	55	0	12
18	56	0	12
18	57	0	12
18	58	0	12
18	59	0	12
18	60	0	12
18	61	0	12
18	62	0	12
18	63	0	12
18	64	0	12
18	65	0	12
18	66	0	12
18	67	0	12
18	68	0	12
18	69	0	12
18	70	0	12
18	71	0	12
18	72	0	12
18	73	0	12
18	74	0	12
18	75	0	12
18	76	0	12
18	77	0	12
18	78	0	12
18	79	0	12
18	80	0	12
18	81	0	12
18	82	0	12
18	83	0	12
18	84	0	12
18	85	0	12
18	86	0	12
18	87	0	12
18	88	0	12
18	89	0	12
18	90	0	12
18	91	0	12
18	92	0	12
18	93	0	12
18	94	0	12
18	95	0	12
18	96	0	12
18	97	0	12
18	98	0	12
18	99	0	12
18	100	0	12
18	101	0	12
18	102	0	12
18	103	0	12
18	104	0	12
18	105	0	12
18	106	0	12
18	107	0	12
18	108	0	12
18	109	0	12
18	110	0	12
18	111	0	12
18	112	0	12
18	113	0	12
18	114	0	12
18	115	0	12
18	116	0	12
18	117	0	12
18	118	0	12
18	119	0	12
18	120	0	12
18	121	0	12
18	122	0	12
18	123	0	12
18	124	0	12
18	125	0	12
18	126	0	12
18	127	0	12
18	128	0	12
18	129	0	12
18	130	0	12
18	131	0	12
18	132	0	12
18	133	0	12
18	134	0	12
18	135	0	12
18	136	0	12
18	137	0	12
18	138	0	12
18	139	0	12
18	140	0	12
18	141	0	12
18	142	0	12
18	143	0	12
18	144	0	12
18	145	0	12
18	146	0	12
18	147	0	12
18	148	0	12
18	149	0	12
18	150	0	12
18	151	0	12
18	152	0	12
18	153	0	12
18	154	0	12
18	155	0	12
18	156	0	12
18	157	0	12
18	158	0	12
18	159	0	12
18	160	0	12
18	161	0	12
18	162	0	12
18	163	0	12
18	164	0	12
18	165	0	12
18	166	0	12
18	167	0	12
18	168	0	12
18	169	0	12
18	170	0	12
18	171	0	12
18	172	0	12
18	173	0	12
18	174	0	12
18	175	0	12
18	176	0	12
18	177	0	12
18	178	0	12
18	179	0	12
18	180	0	12
18	181	0	12
18	182	0	12
18	183	0	12
18	184	0	12
18	185	0	12
18	186	0	12
18	187	0	12
18	188	0	12
18	189	0	12
18	190	0	12
18	191	0	12
18	192	0	12
18	193	0	12
18	194	0	12
18	195	0	12
18	196	0	12
18	197	0	12
18	198	0	12
18	199	0	12
18	200	0	12
18	201	0	12
18	202	0	12
18	203	0	12
18	204	0	12
18	205	0	12
18	206	0	12
18	207	0	12
18	208	0	12
18	209	0	12
18	210	0	12
18	211	0	12
18	212	0	12
18	213	0	12
18	214	0	12
18	215	0	12
18	216	0	12
18	217	0	12
18	218	0	12
18	219	0	12
18	220	0	12
18	221	0	12
18	222	0	12
18	223	0	12
18	224	0	12
18	225	0	12
18	226	0	12
18	227	0	12
18	228	0	12
18	229	0	12
18	230	0	12
18	231	0	12
18	232	0	12
18	233	0	12
18	234	0	12
18	235	0	12
18	236	0	12
18	237	0	12
18	238	0	12
18	239	0	12
18	240	0	12
18	241	0	12
18	242	0	12
18	243	0	12
18	244	0	12
18	245	0	12
18	246	0	12
18	247	0	12
18	248	0	12
18	249	0	12
18	250	0	12
18	251	0	12
18	252	0	12
18	253	0	12
18	254	0	12
18	255	0	12
18	256	0	12
18	257	0	12
18	258	0	12
18	259	0	12
18	260	0	12
18	261	0	12
18	262	0	12
18	263	0	12
18	264	0	12
18	265	0	12
18	266	0	12
18	267	0	12
18	268	0	12
18	269	0	12
18	270	0	12
18	271	0	12
18	272	0	12
18	273	0	12
18	274	0	12
18	275	0	12
18	276	0	12
18	277	0	12
18	278	0	12
18	279	0	12
18	280	0	12
18	281	0	12
18	282	0	12
18	283	0	12
18	284	0	12
18	285	0	12
18	286	0	12
18	287	0	12
18	288	0	12
18	289	0	12
18	290	0	12
18	291	0	12
18	292	0	12
18	293	0	12
18	294	0	12
18	295	0	12
18	296	0	12
18	297	0	12
18	298	0	12
18	299	0	12
18	300	0	12
18	301	0	12
18	302	0	12
18	303	0	12
18	304	0	12
18	305	0	12
18	306	0	12
18	307	0	12
18	308	0	12
18	309	0	12
18	310	0	12
18	311	0	12
18	312	0	12
18	313	0	12
18	314	0	12
18	315	0	12
18	316	0	12
18	317	0	12
18	318	0	12
18	319	0	12
18	320	0	12
18	321	0	12
18	322	0	12
18	323	0	12
18	324	0	12
18	325	0	12
18	326	0	12
18	327	0	12
18	328	0	12
18	329	0	12
18	330	0	12
18	331	0	12
18	332	0	12
18	333	0	12
18	334	0	12
18	335	0	12
18	336	0	12
18	337	0	12
18	338	0	12
18	339	0	12
18	340	0	12
18	341	0	12
18	342	0	12
18	343	0	12
18	344	0	12
18	345	0	12
18	346	0	12
18	347	0	12
18	348	0	12
18	349	0	12
18	350	0	12
18	351	0	12
18	352	0	12
18	353	0	12
18	354	0	12
18	355	0	12
18	356	0	12
18	357	0	12
18	358	0	12
18	359	0	12
18	360	0	12
18	361	0	12
18	362	0	12
18	363	0	12
18	364	0	12
18	365	0	12
18	366	0	12
18	367	0	12
18	368	0	12
18	369	0	12
18	370	0	12
18	371	0	12
18	372	0	12
18	373	0	12
18	374	0	12
18	375	0	12
18	376	0	12
18	377	0	12
18	378	0	12
18	379	0	12
18	380	0	12
18	381	0	12
18	382	0	12
18	383	0	12
18	384	0	12
18	385	0	12
18	386	0	12
18	387	0	12
18	388	0	12
18	389	0	12
18	390	0	12
18	391	0	12
18	392	0	12
18	393	0	12
18	394	0	12
18	395	0	12
18	396	0	12
18	397	0	12
18	398	0	12
18	399	0	12
18	400	0	12
18	401	0	12
18	402	0	12
18	403	0	12
18	404	0	12
18	405	0	12
18	406	0	12
18	407	0	12
18	408	0	12
18	409	0	12
18	410	0	12
18	411	0	12
18	412	0	12
18	413	0	12
18	414	0	12
18	415	0	12
18	416	0	12
18	417	0	12
18	418	0	12
18	419	0	12
18	420	0	12
18	421	0	12
18	422	0	12
18	423	0	12
18	424	0	12
18	425	0	12
18	426	0	12
18	427	0	12
18	428	0	12
18	429	0	12
18	430	0	12
18	431	0	12
18	432	0	12
18	433	0	12
18	434	0	12
18	435	0	12
18	436	0	12
18	437	0	12
18	438	0	12
18	439	0	12
18	440	0	12
18	441	0	12
18	442	0	12
18	443	0	12
18	444	0	12
18	445	0	12
18	446	0	12
18	447	0	12
18	448	0	12
18	449	0	12
18	450	0	12
18	451	0	12
18	452	0	12
18	453	0	12
18	454	0	12
18	455	0	12
18	456	0	12
18	457	0	12
18	458	0	12
18	459	0	12
18	460	0	12
18	461	0	12
18	462	0	12
18	463	0	12
18	464	0	12
18	465	0	12
18	466	0	12
18	467	0	12
18	468	0	12
18	469	0	12
18	470	0	12
18	471	0	12
18	472	0	12
18	473	0	12
18	474	0	12
18	475	0	12
18	476	0	12
18	477	0	12
18	478	0	12
18	479	0	12
18	480	0	12
18	481	0	12
18	482	0	12
18	483	0	12
18	484	0	12
18	485	0	12
18	486	0	12
18	487	0	12
18	488	0	12
18	489	0	12
18	490	0	12
18	491	0	12
18	492	0	12
18	493	0	12
18	494	0	12
18	495	0	12
18	496	0	12
18	497	0	12
18	498	0	12
18	499	0	12
18	500	0	12
18	501	0	12
18	502	0	12
18	503	0	12
18	504	0	12
18	505	0	12
18	506	0	12
18	507	0	12
18	508	0	12
18	509	0	12
18	510	0	12
18	511	0	12
18	512	0	12
18	513	0	12
18	514	0	12
18	515	0	12
18	516	0	12
18	517	0	12
18	518	0	12
18	519	0	12
18	520	0	12
18	521	0	12
18	522	0	12
18	523	0	12
18	524	0	12
18	525	0	12
18	526	0	12
18	527	0	12
18	528	0	12
18	529	0	12
18	530	0	12
18	531	0	12
18	532	0	12
18	533	0	12
18	534	0	12
18	535	0	12
18	536	0	12
18	537	0	12
18	538	0	12
18	539	0	12
18	540	0	12
18	541	0	12
18	542	0	12
18	543	0	12
18	544	0	12
18	545	0	12
18	546	0	12
18	547	0	12
18	548	0	12
18	549	0	12
18	550	0	12
18	551	0	12
18	552	0	12
18	553	0	12
18	554	0	12
18	555	0	12
18	556	0	12
18	557	0	12
18	558	0	12
18	559	0	12
18	560	0	12
18	561	0	12
18	562	0	12
18	563	0	12
18	564	0	12
18	565	0	12
18	566	0	12
18	567	0	12
18	568	0	12
18	569	0	12
18	570	0	12
18	571	0	12
18	572	0	12
18	573	0	12
18	574	0	12
18	575	0	12
18	576	0	12
18	577	0	12
18	578	0	12
18	579	0	12
18	580	0	12
18	581	0	12
18	582	0	12
18	583	0	12
18	584	0	12
18	585	0	12
18	586	0	12
18	587	0	12
18	588	0	12
18	589	0	12
18	590	0	12
18	591	0	12
18	592	0	12
18	593	0	12
18	594	0	12
18	595	0	12
18	596	0	12
18	597	0	12
18	598	0	12
18	599	0	12
18	600	0	12
18	601	0	12
18	602	0	12
18	603	0	12
18	604	0	12
18	605	0	12
18	606	0	12
18	607	0	12
18	608	0	12
18	609	0	12
18	610	0	12
18	611	0	12
18	612	0	12
18	613	0	12
18	614	0	12
18	615	0	12
18	616	0	12
18	617	0	12
18	618	0	12
18	619	0	12
18	620	0	12
18	621	0	12
18	622	0	12
18	623	0	12
18	624	0	12
18	625	0	12
18	626	0	12
18	627	0	12
18	628	0	12
18	629	0	12
18	630	0	12
18	631	0	12
18	632	0	12
18	633	0	12
18	634	0	12
18	635	0	12
18	636	0	12
18	637	0	12
18	638	0	12
18	639	0	12
18	640	0	12
18	641	0	12
18	642	0	12
18	643	0	12
18	644	0	12
18	645	0	12
18	646	0	12
18	647	0	12
18	648	0	12
18	649	0	12
18	650	0	12
18	651	0	12
18	652	0	12
18	653	0	12
18	654	0	12
18	655	0	12
18	656	0	12
18	657	0	12
18	658	0	12
18	659	0	12
18	660	0	12
18	661	0	12
18	662	0	12
18	663	0	12
18	664	0	12
18	665	0	12
18	666	0	12
18	667	0	12
18	668	0	12
18	669	0	12
18	670	0	12
18	671	0	12
18	672	0	12
18	673	0	12
18	674	0	12
18	675	0	12
18	676	0	12
18	677	0	12
18	678	0	12
18	679	0	12
18	680	0	12
18	681	0	12
18	682	0	12
18	683	0	12
18	684	0	12
18	685	0	12
18	686	0	12
18	687	0	12
18	688	0	12
18	689	0	12
18	690	0	12
18	691	0	12
18	692	0	12
18	693	0	12
18	694	0	12
18	695	0	12
18	696	0	12
18	697	0	12
18	698	0	12
18	699	0	12
18	700	0	12
18	701	0	12
18	702	0	12
18	703	0	12
18	704	0	12
18	705	0	12
18	706	0	12
18	707	0	12
18	708	0	12
18	709	0	12
18	710	0	12
18	711	0	12
18	712	0	12
18	713	0	12
18	714	0	12
18	715	0	12
18	716	0	12
18	717	0	12
18	718	0	12
18	719	0	12
18	720	0	12
18	721	0	12
18	722	0	12
18	723	0	12
18	724	0	12
18	725	0	12
18	726	0	12
18	727	0	12
18	728	0	12
18	729	0	12
18	730	0	12
18	731	0	12
18	732	0	12
18	733	0	12
18	734	0	12
18	735	0	12
18	736	0	12
18	737	0	12
18	738	0	12
18	739	0	12
18	740	0	12
18	741	0	12
18	742	0	12
18	743	0	12
18	744	0	12
18	745	0	12
18	746	0	12
18	747	0	12
18	748	0	12
18	749	0	12
18	750	0	12
18	751	0	12
18	752	0	12
18	753	0	12
18	754	0	12
18	755	0	12
18	756	0	12
18	757	0	12
18	758	0	12
18	759	0	12
18	760	0	12
18	761	0	12
18	762	0	12
18	763	0	12
18	764	0	12
18	765	0	12
18	766	0	12
18	767	0	12
18	768	0	12
18	769	0	12
18	771	0	12
18	772	0	12
18	773	0	12
18	775	0	12
18	777	0	12
18	778	0	12
18	781	0	12
18	782	0	12
18	784	0	12
18	785	0	12
18	787	0	12
18	788	0	12
18	789	0	12
18	790	0	12
18	791	0	12
18	793	0	12
18	796	0	12
18	800	0	12
18	802	0	12
18	803	0	12
18	804	0	12
18	805	0	12
18	808	0	12
19	1	0	18
19	2	0	18
19	3	0	18
19	4	0	18
19	5	0	18
19	6	0	18
19	7	0	18
19	8	0	18
19	9	0	18
19	10	0	18
19	11	0	18
19	12	0	18
19	13	0	18
19	14	0	18
19	15	0	18
19	16	0	18
19	17	0	18
19	18	0	18
19	19	0	18
19	20	0	18
19	21	0	18
19	22	0	18
19	23	0	18
19	24	0	18
19	25	0	18
19	26	0	18
19	27	0	18
19	28	0	18
19	29	0	18
19	30	0	18
19	31	0	18
19	32	0	18
19	33	0	18
19	34	0	18
19	35	0	18
19	36	0	18
19	37	0	18
19	38	0	18
19	39	0	18
19	40	0	18
19	41	0	18
19	42	0	18
19	43	0	18
19	44	0	18
19	45	0	18
19	46	0	18
19	47	0	18
19	48	0	18
19	49	0	18
19	50	0	18
19	51	0	18
19	52	0	18
19	53	0	18
19	54	0	18
19	55	0	18
19	56	0	18
19	57	0	18
19	58	0	18
19	59	0	18
19	60	0	18
19	61	0	18
19	62	0	18
19	63	0	18
19	64	0	18
19	65	0	18
19	66	0	18
19	67	0	18
19	68	0	18
19	69	0	18
19	70	0	18
19	71	0	18
19	72	0	18
19	73	0	18
19	74	0	18
19	75	0	18
19	76	0	18
19	77	0	18
19	78	0	18
19	79	0	18
19	80	0	18
19	81	0	18
19	82	0	18
19	83	0	18
19	84	0	18
19	85	0	18
19	86	0	18
19	87	0	18
19	88	0	18
19	89	0	18
19	90	0	18
19	91	0	18
19	92	0	18
19	93	0	18
19	94	0	18
19	95	0	18
19	96	0	18
19	97	0	18
19	98	0	18
19	99	0	18
19	100	0	18
19	101	0	18
19	102	0	18
19	103	0	18
19	104	0	18
19	105	0	18
19	106	0	18
19	107	0	18
19	108	0	18
19	109	0	18
19	110	0	18
19	111	0	18
19	112	0	18
19	113	0	18
19	114	0	18
19	115	0	18
19	116	0	18
19	117	0	18
19	118	0	18
19	119	0	18
19	120	0	18
19	121	0	18
19	122	0	18
19	123	0	18
19	124	0	18
19	125	0	18
19	126	0	18
19	127	0	18
19	128	0	18
19	129	0	18
19	130	0	18
19	131	0	18
19	132	0	18
19	133	0	18
19	134	0	18
19	135	0	18
19	136	0	18
19	137	0	18
19	138	0	18
19	139	0	18
19	140	0	18
19	141	0	18
19	142	0	18
19	143	0	18
19	144	0	18
19	145	0	18
19	146	0	18
19	147	0	18
19	148	0	18
19	149	0	18
19	150	0	18
19	151	0	18
19	152	0	18
19	153	0	18
19	154	0	18
19	155	0	18
19	156	0	18
19	157	0	18
19	158	0	18
19	159	0	18
19	160	0	18
19	161	0	18
19	162	0	18
19	163	0	18
19	164	0	18
19	165	0	18
19	166	0	18
19	167	0	18
19	168	0	18
19	169	0	18
19	170	0	18
19	171	0	18
19	172	0	18
19	173	0	18
19	174	0	18
19	175	0	18
19	176	0	18
19	177	0	18
19	178	0	18
19	179	0	18
19	180	0	18
19	181	0	18
19	182	0	18
19	183	0	18
19	184	0	18
19	185	0	18
19	186	0	18
19	187	0	18
19	188	0	18
19	189	0	18
19	190	0	18
19	191	0	18
19	192	0	18
19	193	0	18
19	194	0	18
19	195	0	18
19	196	0	18
19	197	0	18
19	198	0	18
19	199	0	18
19	200	0	18
19	201	0	18
19	202	0	18
19	203	0	18
19	204	0	18
19	205	0	18
19	206	0	18
19	207	0	18
19	208	0	18
19	209	0	18
19	210	0	18
19	211	0	18
19	212	0	18
19	213	0	18
19	214	0	18
19	215	0	18
19	216	0	18
19	217	0	18
19	218	0	18
19	219	0	18
19	220	0	18
19	221	0	18
19	222	0	18
19	223	0	18
19	224	0	18
19	225	0	18
19	226	0	18
19	227	0	18
19	228	0	18
19	229	0	18
19	230	0	18
19	231	0	18
19	232	0	18
19	233	0	18
19	234	0	18
19	235	0	18
19	236	0	18
19	237	0	18
19	238	0	18
19	239	0	18
19	240	0	18
19	241	0	18
19	242	0	18
19	243	0	18
19	244	0	18
19	245	0	18
19	246	0	18
19	247	0	18
19	248	0	18
19	249	0	18
19	250	0	18
19	251	0	18
19	252	0	18
19	253	0	18
19	254	0	18
19	255	0	18
19	256	0	18
19	257	0	18
19	258	0	18
19	259	0	18
19	260	0	18
19	261	0	18
19	262	0	18
19	263	0	18
19	264	0	18
19	265	0	18
19	266	0	18
19	267	0	18
19	268	0	18
19	269	0	18
19	270	0	18
19	271	0	18
19	272	0	18
19	273	0	18
19	274	0	18
19	275	0	18
19	276	0	18
19	277	0	18
19	278	0	18
19	279	0	18
19	280	0	18
19	281	0	18
19	282	0	18
19	283	0	18
19	284	0	18
19	285	0	18
19	286	0	18
19	287	0	18
19	288	0	18
19	289	0	18
19	290	0	18
19	291	0	18
19	292	0	18
19	293	0	18
19	294	0	18
19	295	0	18
19	296	0	18
19	297	0	18
19	298	0	18
19	299	0	18
19	300	0	18
19	301	0	18
19	302	0	18
19	303	0	18
19	304	0	18
19	305	0	18
19	306	0	18
19	307	0	18
19	308	0	18
19	309	0	18
19	310	0	18
19	311	0	18
19	312	0	18
19	313	0	18
19	314	0	18
19	315	0	18
19	316	0	18
19	317	0	18
19	318	0	18
19	319	0	18
19	320	0	18
19	321	0	18
19	322	0	18
19	323	0	18
19	324	0	18
19	325	0	18
19	326	0	18
19	327	0	18
19	328	0	18
19	329	0	18
19	330	0	18
19	331	0	18
19	332	0	18
19	333	0	18
19	334	0	18
19	335	0	18
19	336	0	18
19	337	0	18
19	338	0	18
19	339	0	18
19	340	0	18
19	341	0	18
19	342	0	18
19	343	0	18
19	344	0	18
19	345	0	18
19	346	0	18
19	347	0	18
19	348	0	18
19	349	0	18
19	350	0	18
19	351	0	18
19	352	0	18
19	353	0	18
19	354	0	18
19	355	0	18
19	356	0	18
19	357	0	18
19	358	0	18
19	359	0	18
19	360	0	18
19	361	0	18
19	362	0	18
19	363	0	18
19	364	0	18
19	365	0	18
19	366	0	18
19	367	0	18
19	368	0	18
19	369	0	18
19	370	0	18
19	371	0	18
19	372	0	18
19	373	0	18
19	374	0	18
19	375	0	18
19	376	0	18
19	377	0	18
19	378	0	18
19	379	0	18
19	380	0	18
19	381	0	18
19	382	0	18
19	383	0	18
19	384	0	18
19	385	0	18
19	386	0	18
19	387	0	18
19	388	0	18
19	389	0	18
19	390	0	18
19	391	0	18
19	392	0	18
19	393	0	18
19	394	0	18
19	395	0	18
19	396	0	18
19	397	0	18
19	398	0	18
19	399	0	18
19	400	0	18
19	401	0	18
19	402	0	18
19	403	0	18
19	404	0	18
19	405	0	18
19	406	0	18
19	407	0	18
19	408	0	18
19	409	0	18
19	410	0	18
19	411	0	18
19	412	0	18
19	413	0	18
19	414	0	18
19	415	0	18
19	416	0	18
19	417	0	18
19	418	0	18
19	419	0	18
19	420	0	18
19	421	0	18
19	422	0	18
19	423	0	18
19	424	0	18
19	425	0	18
19	426	0	18
19	427	0	18
19	428	0	18
19	429	0	18
19	430	0	18
19	431	0	18
19	432	0	18
19	433	0	18
19	434	0	18
19	435	0	18
19	436	0	18
19	437	0	18
19	438	0	18
19	439	0	18
19	440	0	18
19	441	0	18
19	442	0	18
19	443	0	18
19	444	0	18
19	445	0	18
19	446	0	18
19	447	0	18
19	448	0	18
19	449	0	18
19	450	0	18
19	451	0	18
19	452	0	18
19	453	0	18
19	454	0	18
19	455	0	18
19	456	0	18
19	457	0	18
19	458	0	18
19	459	0	18
19	460	0	18
19	461	0	18
19	462	0	18
19	463	0	18
19	464	0	18
19	465	0	18
19	466	0	18
19	467	0	18
19	468	0	18
19	469	0	18
19	470	0	18
19	471	0	18
19	472	0	18
19	473	0	18
19	474	0	18
19	475	0	18
19	476	0	18
19	477	0	18
19	478	0	18
19	479	0	18
19	480	0	18
19	481	0	18
19	482	0	18
19	483	0	18
19	484	0	18
19	485	0	18
19	486	0	18
19	487	0	18
19	488	0	18
19	489	0	18
19	490	0	18
19	491	0	18
19	492	0	18
19	493	0	18
19	494	0	18
19	495	0	18
19	496	0	18
19	497	0	18
19	498	0	18
19	499	0	18
19	500	0	18
19	501	0	18
19	502	0	18
19	503	0	18
19	504	0	18
19	505	0	18
19	506	0	18
19	507	0	18
19	508	0	18
19	509	0	18
19	510	0	18
19	511	0	18
19	512	0	18
19	513	0	18
19	514	0	18
19	515	0	18
19	516	0	18
19	517	0	18
19	518	0	18
19	519	0	18
19	520	0	18
19	521	0	18
19	522	0	18
19	523	0	18
19	524	0	18
19	525	0	18
19	526	0	18
19	527	0	18
19	528	0	18
19	529	0	18
19	530	0	18
19	531	0	18
19	532	0	18
19	533	0	18
19	534	0	18
19	535	0	18
19	536	0	18
19	537	0	18
19	538	0	18
19	539	0	18
19	540	0	18
19	541	0	18
19	542	0	18
19	543	0	18
19	544	0	18
19	545	0	18
19	546	0	18
19	547	0	18
19	548	0	18
19	549	0	18
19	550	0	18
19	551	0	18
19	552	0	18
19	553	0	18
19	554	0	18
19	555	0	18
19	556	0	18
19	557	0	18
19	558	0	18
19	559	0	18
19	560	0	18
19	561	0	18
19	562	0	18
19	563	0	18
19	564	0	18
19	565	0	18
19	566	0	18
19	567	0	18
19	568	0	18
19	569	0	18
19	570	0	18
19	571	0	18
19	572	0	18
19	573	0	18
19	574	0	18
19	575	0	18
19	576	0	18
19	577	0	18
19	578	0	18
19	579	0	18
19	580	0	18
19	581	0	18
19	582	0	18
19	583	0	18
19	584	0	18
19	585	0	18
19	586	0	18
19	587	0	18
19	588	0	18
19	589	0	18
19	590	0	18
19	591	0	18
19	592	0	18
19	593	0	18
19	594	0	18
19	595	0	18
19	596	0	18
19	597	0	18
19	598	0	18
19	599	0	18
19	600	0	18
19	601	0	18
19	602	0	18
19	603	0	18
19	604	0	18
19	605	0	18
19	606	0	18
19	607	0	18
19	608	0	18
19	609	0	18
19	610	0	18
19	611	0	18
19	612	0	18
19	613	0	18
19	614	0	18
19	615	0	18
19	616	0	18
19	617	0	18
19	618	0	18
19	619	0	18
19	620	0	18
19	621	0	18
19	622	0	18
19	623	0	18
19	624	0	18
19	625	0	18
19	626	0	18
19	627	0	18
19	628	0	18
19	629	0	18
19	630	0	18
19	631	0	18
19	632	0	18
19	633	0	18
19	634	0	18
19	635	0	18
19	636	0	18
19	637	0	18
19	638	0	18
19	639	0	18
19	640	0	18
19	641	0	18
19	642	0	18
19	643	0	18
19	644	0	18
19	645	0	18
19	646	0	18
19	647	0	18
19	648	0	18
19	649	0	18
19	650	0	18
19	651	0	18
19	652	0	18
19	653	0	18
19	654	0	18
19	655	0	18
19	656	0	18
19	657	0	18
19	658	0	18
19	659	0	18
19	660	0	18
19	661	0	18
19	662	0	18
19	663	0	18
19	664	0	18
19	665	0	18
19	666	0	18
19	667	0	18
19	668	0	18
19	669	0	18
19	670	0	18
19	671	0	18
19	672	0	18
19	673	0	18
19	674	0	18
19	675	0	18
19	676	0	18
19	677	0	18
19	678	0	18
19	679	0	18
19	680	0	18
19	681	0	18
19	682	0	18
19	683	0	18
19	684	0	18
19	685	0	18
19	686	0	18
19	687	0	18
19	688	0	18
19	689	0	18
19	690	0	18
19	691	0	18
19	692	0	18
19	693	0	18
19	694	0	18
19	695	0	18
19	696	0	18
19	697	0	18
19	698	0	18
19	699	0	18
19	700	0	18
19	701	0	18
19	702	0	18
19	703	0	18
19	704	0	18
19	705	0	18
19	706	0	18
19	707	0	18
19	708	0	18
19	709	0	18
19	710	0	18
19	711	0	18
19	712	0	18
19	713	0	18
19	714	0	18
19	715	0	18
19	716	0	18
19	717	0	18
19	718	0	18
19	719	0	18
19	720	0	18
19	721	0	18
19	722	0	18
19	723	0	18
19	724	0	18
19	725	0	18
19	726	0	18
19	727	0	18
19	728	0	18
19	729	0	18
19	730	0	18
19	731	0	18
19	732	0	18
19	733	0	18
19	734	0	18
19	735	0	18
19	736	0	18
19	737	0	18
19	738	0	18
19	739	0	18
19	740	0	18
19	741	0	18
19	742	0	18
19	743	0	18
19	744	0	18
19	745	0	18
19	746	0	18
19	747	0	18
19	748	0	18
19	749	0	18
19	750	0	18
19	751	0	18
19	752	0	18
19	753	0	18
19	754	0	18
19	755	0	18
19	756	0	18
19	757	0	18
19	758	0	18
19	759	0	18
19	760	0	18
19	761	0	18
19	762	0	18
19	763	0	18
19	764	0	18
19	765	0	18
19	766	0	18
19	767	0	18
19	768	0	18
19	769	0	18
19	771	0	18
19	772	0	18
19	773	0	18
19	775	0	18
19	777	0	18
19	778	0	18
19	781	0	18
19	782	0	18
19	784	0	18
19	785	0	18
19	787	0	18
19	788	0	18
19	789	0	18
19	790	0	18
19	791	0	18
19	793	0	18
19	796	0	18
19	800	0	18
19	802	0	18
19	803	0	18
19	804	0	18
19	805	0	18
19	808	0	18
20	1	0	6
20	2	0	6
20	3	0	6
20	4	0	6
20	5	0	6
20	6	0	6
20	7	0	6
20	8	0	6
20	9	0	6
20	10	0	6
20	11	0	6
20	12	0	6
20	13	0	6
20	14	0	6
20	15	0	6
20	16	0	6
20	17	0	6
20	18	0	6
20	19	0	6
20	20	0	6
20	21	0	6
20	22	0	6
20	23	0	6
20	24	0	6
20	25	0	6
20	26	0	6
20	27	0	6
20	28	0	6
20	29	0	6
20	30	0	6
20	31	0	6
20	32	0	6
20	33	0	6
20	34	0	6
20	35	0	6
20	36	0	6
20	37	0	6
20	38	0	6
20	39	0	6
20	40	0	6
20	41	0	6
20	42	0	6
20	43	0	6
20	44	0	6
20	45	0	6
20	46	0	6
20	47	0	6
20	48	0	6
20	49	0	6
20	50	0	6
20	51	0	6
20	52	0	6
20	53	0	6
20	54	0	6
20	55	0	6
20	56	0	6
20	57	0	6
20	58	0	6
20	59	0	6
20	60	0	6
20	61	0	6
20	62	0	6
20	63	0	6
20	64	0	6
20	65	0	6
20	66	0	6
20	67	0	6
20	68	0	6
20	69	0	6
20	70	0	6
20	71	0	6
20	72	0	6
20	73	0	6
20	74	0	6
20	75	0	6
20	76	0	6
20	77	0	6
20	78	0	6
20	79	0	6
20	80	0	6
20	81	0	6
20	82	0	6
20	83	0	6
20	84	0	6
20	85	0	6
20	86	0	6
20	87	0	6
20	88	0	6
20	89	0	6
20	90	0	6
20	91	0	6
20	92	0	6
20	93	0	6
20	94	0	6
20	95	0	6
20	96	0	6
20	97	0	6
20	98	0	6
20	99	0	6
20	100	0	6
20	101	0	6
20	102	0	6
20	103	0	6
20	104	0	6
20	105	0	6
20	106	0	6
20	107	0	6
20	108	0	6
20	109	0	6
20	110	0	6
20	111	0	6
20	112	0	6
20	113	0	6
20	114	0	6
20	115	0	6
20	116	0	6
20	117	0	6
20	118	0	6
20	119	0	6
20	120	0	6
20	121	0	6
20	122	0	6
20	123	0	6
20	124	0	6
20	125	0	6
20	126	0	6
20	127	0	6
20	128	0	6
20	129	0	6
20	130	0	6
20	131	0	6
20	132	0	6
20	133	0	6
20	134	0	6
20	135	0	6
20	136	0	6
20	137	0	6
20	138	0	6
20	139	0	6
20	140	0	6
20	141	0	6
20	142	0	6
20	143	0	6
20	144	0	6
20	145	0	6
20	146	0	6
20	147	0	6
20	148	0	6
20	149	0	6
20	150	0	6
20	151	0	6
20	152	0	6
20	153	0	6
20	154	0	6
20	155	0	6
20	156	0	6
20	157	0	6
20	158	0	6
20	159	0	6
20	160	0	6
20	161	0	6
20	162	0	6
20	163	0	6
20	164	0	6
20	165	0	6
20	166	0	6
20	167	0	6
20	168	0	6
20	169	0	6
20	170	0	6
20	171	0	6
20	172	0	6
20	173	0	6
20	174	0	6
20	175	0	6
20	176	0	6
20	177	0	6
20	178	0	6
20	179	0	6
20	180	0	6
20	181	0	6
20	182	0	6
20	183	0	6
20	184	0	6
20	185	0	6
20	186	0	6
20	187	0	6
20	188	0	6
20	189	0	6
20	190	0	6
20	191	0	6
20	192	0	6
20	193	0	6
20	194	0	6
20	195	0	6
20	196	0	6
20	197	0	6
20	198	0	6
20	199	0	6
20	200	0	6
20	201	0	6
20	202	0	6
20	203	0	6
20	204	0	6
20	205	0	6
20	206	0	6
20	207	0	6
20	208	0	6
20	209	0	6
20	210	0	6
20	211	0	6
20	212	0	6
20	213	0	6
20	214	0	6
20	215	0	6
20	216	0	6
20	217	0	6
20	218	0	6
20	219	0	6
20	220	0	6
20	221	0	6
20	222	0	6
20	223	0	6
20	224	0	6
20	225	0	6
20	226	0	6
20	227	0	6
20	228	0	6
20	229	0	6
20	230	0	6
20	231	0	6
20	232	0	6
20	233	0	6
20	234	0	6
20	235	0	6
20	236	0	6
20	237	0	6
20	238	0	6
20	239	0	6
20	240	0	6
20	241	0	6
20	242	0	6
20	243	0	6
20	244	0	6
20	245	0	6
20	246	0	6
20	247	0	6
20	248	0	6
20	249	0	6
20	250	0	6
20	251	0	6
20	252	0	6
20	253	0	6
20	254	0	6
20	255	0	6
20	256	0	6
20	257	0	6
20	258	0	6
20	259	0	6
20	260	0	6
20	261	0	6
20	262	0	6
20	263	0	6
20	264	0	6
20	265	0	6
20	266	0	6
20	267	0	6
20	268	0	6
20	269	0	6
20	270	0	6
20	271	0	6
20	272	0	6
20	273	0	6
20	274	0	6
20	275	0	6
20	276	0	6
20	277	0	6
20	278	0	6
20	279	0	6
20	280	0	6
20	281	0	6
20	282	0	6
20	283	0	6
20	284	0	6
20	285	0	6
20	286	0	6
20	287	0	6
20	288	0	6
20	289	0	6
20	290	0	6
20	291	0	6
20	292	0	6
20	293	0	6
20	294	0	6
20	295	0	6
20	296	0	6
20	297	0	6
20	298	0	6
20	299	0	6
20	300	0	6
20	301	0	6
20	302	0	6
20	303	0	6
20	304	0	6
20	305	0	6
20	306	0	6
20	307	0	6
20	308	0	6
20	309	0	6
20	310	0	6
20	311	0	6
20	312	0	6
20	313	0	6
20	314	0	6
20	315	0	6
20	316	0	6
20	317	0	6
20	318	0	6
20	319	0	6
20	320	0	6
20	321	0	6
20	322	0	6
20	323	0	6
20	324	0	6
20	325	0	6
20	326	0	6
20	327	0	6
20	328	0	6
20	329	0	6
20	330	0	6
20	331	0	6
20	332	0	6
20	333	0	6
20	334	0	6
20	335	0	6
20	336	0	6
20	337	0	6
20	338	0	6
20	339	0	6
20	340	0	6
20	341	0	6
20	342	0	6
20	343	0	6
20	344	0	6
20	345	0	6
20	346	0	6
20	347	0	6
20	348	0	6
20	349	0	6
20	350	0	6
20	351	0	6
20	352	0	6
20	353	0	6
20	354	0	6
20	355	0	6
20	356	0	6
20	357	0	6
20	358	0	6
20	359	0	6
20	360	0	6
20	361	0	6
20	362	0	6
20	363	0	6
20	364	0	6
20	365	0	6
20	366	0	6
20	367	0	6
20	368	0	6
20	369	0	6
20	370	0	6
20	371	0	6
20	372	0	6
20	373	0	6
20	374	0	6
20	375	0	6
20	376	0	6
20	377	0	6
20	378	0	6
20	379	0	6
20	380	0	6
20	381	0	6
20	382	0	6
20	383	0	6
20	384	0	6
20	385	0	6
20	386	0	6
20	387	0	6
20	388	0	6
20	389	0	6
20	390	0	6
20	391	0	6
20	392	0	6
20	393	0	6
20	394	0	6
20	395	0	6
20	396	0	6
20	397	0	6
20	398	0	6
20	399	0	6
20	400	0	6
20	401	0	6
20	402	0	6
20	403	0	6
20	404	0	6
20	405	0	6
20	406	0	6
20	407	0	6
20	408	0	6
20	409	0	6
20	410	0	6
20	411	0	6
20	412	0	6
20	413	0	6
20	414	0	6
20	415	0	6
20	416	0	6
20	417	0	6
20	418	0	6
20	419	0	6
20	420	0	6
20	421	0	6
20	422	0	6
20	423	0	6
20	424	0	6
20	425	0	6
20	426	0	6
20	427	0	6
20	428	0	6
20	429	0	6
20	430	0	6
20	431	0	6
20	432	0	6
20	433	0	6
20	434	0	6
20	435	0	6
20	436	0	6
20	437	0	6
20	438	0	6
20	439	0	6
20	440	0	6
20	441	0	6
20	442	0	6
20	443	0	6
20	444	0	6
20	445	0	6
20	446	0	6
20	447	0	6
20	448	0	6
20	449	0	6
20	450	0	6
20	451	0	6
20	452	0	6
20	453	0	6
20	454	0	6
20	455	0	6
20	456	0	6
20	457	0	6
20	458	0	6
20	459	0	6
20	460	0	6
20	461	0	6
20	462	0	6
20	463	0	6
20	464	0	6
20	465	0	6
20	466	0	6
20	467	0	6
20	468	0	6
20	469	0	6
20	470	0	6
20	471	0	6
20	472	0	6
20	473	0	6
20	474	0	6
20	475	0	6
20	476	0	6
20	477	0	6
20	478	0	6
20	479	0	6
20	480	0	6
20	481	0	6
20	482	0	6
20	483	0	6
20	484	0	6
20	485	0	6
20	486	0	6
20	487	0	6
20	488	0	6
20	489	0	6
20	490	0	6
20	491	0	6
20	492	0	6
20	493	0	6
20	494	0	6
20	495	0	6
20	496	0	6
20	497	0	6
20	498	0	6
20	499	0	6
20	500	0	6
20	501	0	6
20	502	0	6
20	503	0	6
20	504	0	6
20	505	0	6
20	506	0	6
20	507	0	6
20	508	0	6
20	509	0	6
20	510	0	6
20	511	0	6
20	512	0	6
20	513	0	6
20	514	0	6
20	515	0	6
20	516	0	6
20	517	0	6
20	518	0	6
20	519	0	6
20	520	0	6
20	521	0	6
20	522	0	6
20	523	0	6
20	524	0	6
20	525	0	6
20	526	0	6
20	527	0	6
20	528	0	6
20	529	0	6
20	530	0	6
20	531	0	6
20	532	0	6
20	533	0	6
20	534	0	6
20	535	0	6
20	536	0	6
20	537	0	6
20	538	0	6
20	539	0	6
20	540	0	6
20	541	0	6
20	542	0	6
20	543	0	6
20	544	0	6
20	545	0	6
20	546	0	6
20	547	0	6
20	548	0	6
20	549	0	6
20	550	0	6
20	551	0	6
20	552	0	6
20	553	0	6
20	554	0	6
20	555	0	6
20	556	0	6
20	557	0	6
20	558	0	6
20	559	0	6
20	560	0	6
20	561	0	6
20	562	0	6
20	563	0	6
20	564	0	6
20	565	0	6
20	566	0	6
20	567	0	6
20	568	0	6
20	569	0	6
20	570	0	6
20	571	0	6
20	572	0	6
20	573	0	6
20	574	0	6
20	575	0	6
20	576	0	6
20	577	0	6
20	578	0	6
20	579	0	6
20	580	0	6
20	581	0	6
20	582	0	6
20	583	0	6
20	584	0	6
20	585	0	6
20	586	0	6
20	587	0	6
20	588	0	6
20	589	0	6
20	590	0	6
20	591	0	6
20	592	0	6
20	593	0	6
20	594	0	6
20	595	0	6
20	596	0	6
20	597	0	6
20	598	0	6
20	599	0	6
20	600	0	6
20	601	0	6
20	602	0	6
20	603	0	6
20	604	0	6
20	605	0	6
20	606	0	6
20	607	0	6
20	608	0	6
20	609	0	6
20	610	0	6
20	611	0	6
20	612	0	6
20	613	0	6
20	614	0	6
20	615	0	6
20	616	0	6
20	617	0	6
20	618	0	6
20	619	0	6
20	620	0	6
20	621	0	6
20	622	0	6
20	623	0	6
20	624	0	6
20	625	0	6
20	626	0	6
20	627	0	6
20	628	0	6
20	629	0	6
20	630	0	6
20	631	0	6
20	632	0	6
20	633	0	6
20	634	0	6
20	635	0	6
20	636	0	6
20	637	0	6
20	638	0	6
20	639	0	6
20	640	0	6
20	641	0	6
20	642	0	6
20	643	0	6
20	644	0	6
20	645	0	6
20	646	0	6
20	647	0	6
20	648	0	6
20	649	0	6
20	650	0	6
20	651	0	6
20	652	0	6
20	653	0	6
20	654	0	6
20	655	0	6
20	656	0	6
20	657	0	6
20	658	0	6
20	659	0	6
20	660	0	6
20	661	0	6
20	662	0	6
20	663	0	6
20	664	0	6
20	665	0	6
20	666	0	6
20	667	0	6
20	668	0	6
20	669	0	6
20	670	0	6
20	671	0	6
20	672	0	6
20	673	0	6
20	674	0	6
20	675	0	6
20	676	0	6
20	677	0	6
20	678	0	6
20	679	0	6
20	680	0	6
20	681	0	6
20	682	0	6
20	683	0	6
20	684	0	6
20	685	0	6
20	686	0	6
20	687	0	6
20	688	0	6
20	689	0	6
20	690	0	6
20	691	0	6
20	692	0	6
20	693	0	6
20	694	0	6
20	695	0	6
20	696	0	6
20	697	0	6
20	698	0	6
20	699	0	6
20	700	0	6
20	701	0	6
20	702	0	6
20	703	0	6
20	704	0	6
20	705	0	6
20	706	0	6
20	707	0	6
20	708	0	6
20	709	0	6
20	710	0	6
20	711	0	6
20	712	0	6
20	713	0	6
20	714	0	6
20	715	0	6
20	716	0	6
20	717	0	6
20	718	0	6
20	719	0	6
20	720	0	6
20	721	0	6
20	722	0	6
20	723	0	6
20	724	0	6
20	725	0	6
20	726	0	6
20	727	0	6
20	728	0	6
20	729	0	6
20	730	0	6
20	731	0	6
20	732	0	6
20	733	0	6
20	734	0	6
20	735	0	6
20	736	0	6
20	737	0	6
20	738	0	6
20	739	0	6
20	740	0	6
20	741	0	6
20	742	0	6
20	743	0	6
20	744	0	6
20	745	0	6
20	746	0	6
20	747	0	6
20	748	0	6
20	749	0	6
20	750	0	6
20	751	0	6
20	752	0	6
20	753	0	6
20	754	0	6
20	755	0	6
20	756	0	6
20	757	0	6
20	758	0	6
20	759	0	6
20	760	0	6
20	761	0	6
20	762	0	6
20	763	0	6
20	764	0	6
20	765	0	6
20	766	0	6
20	767	0	6
20	768	0	6
20	769	0	6
20	771	0	6
20	772	0	6
20	773	0	6
20	775	0	6
20	777	0	6
20	778	0	6
20	781	0	6
20	782	0	6
20	784	0	6
20	785	0	6
20	787	0	6
20	788	0	6
20	789	0	6
20	790	0	6
20	791	0	6
20	793	0	6
20	796	0	6
20	800	0	6
20	802	0	6
20	803	0	6
20	804	0	6
20	805	0	6
20	808	0	6
21	1	0	11
21	2	0	11
21	3	0	11
21	4	0	11
21	5	0	11
21	6	0	11
21	7	0	11
21	8	0	11
21	9	0	11
21	10	0	11
21	11	0	11
21	12	0	11
21	13	0	11
21	14	0	11
21	15	0	11
21	16	0	11
21	17	0	11
21	18	0	11
21	19	0	11
21	20	0	11
21	21	0	11
21	22	0	11
21	23	0	11
21	24	0	11
21	25	0	11
21	26	0	11
21	27	0	11
21	28	0	11
21	29	0	11
21	30	0	11
21	31	0	11
21	32	0	11
21	33	0	11
21	34	0	11
21	35	0	11
21	36	0	11
21	37	0	11
21	38	0	11
21	39	0	11
21	40	0	11
21	41	0	11
21	42	0	11
21	43	0	11
21	44	0	11
21	45	0	11
21	46	0	11
21	47	0	11
21	48	0	11
21	49	0	11
21	50	0	11
21	51	0	11
21	52	0	11
21	53	0	11
21	54	0	11
21	55	0	11
21	56	0	11
21	57	0	11
21	58	0	11
21	59	0	11
21	60	0	11
21	61	0	11
21	62	0	11
21	63	0	11
21	64	0	11
21	65	0	11
21	66	0	11
21	67	0	11
21	68	0	11
21	69	0	11
21	70	0	11
21	71	0	11
21	72	0	11
21	73	0	11
21	74	0	11
21	75	0	11
21	76	0	11
21	77	0	11
21	78	0	11
21	79	0	11
21	80	0	11
21	81	0	11
21	82	0	11
21	83	0	11
21	84	0	11
21	85	0	11
21	86	0	11
21	87	0	11
21	88	0	11
21	89	0	11
21	90	0	11
21	91	0	11
21	92	0	11
21	93	0	11
21	94	0	11
21	95	0	11
21	96	0	11
21	97	0	11
21	98	0	11
21	99	0	11
21	100	0	11
21	101	0	11
21	102	0	11
21	103	0	11
21	104	0	11
21	105	0	11
21	106	0	11
21	107	0	11
21	108	0	11
21	109	0	11
21	110	0	11
21	111	0	11
21	112	0	11
21	113	0	11
21	114	0	11
21	115	0	11
21	116	0	11
21	117	0	11
21	118	0	11
21	119	0	11
21	120	0	11
21	121	0	11
21	122	0	11
21	123	0	11
21	124	0	11
21	125	0	11
21	126	0	11
21	127	0	11
21	128	0	11
21	129	0	11
21	130	0	11
21	131	0	11
21	132	0	11
21	133	0	11
21	134	0	11
21	135	0	11
21	136	0	11
21	137	0	11
21	138	0	11
21	139	0	11
21	140	0	11
21	141	0	11
21	142	0	11
21	143	0	11
21	144	0	11
21	145	0	11
21	146	0	11
21	147	0	11
21	148	0	11
21	149	0	11
21	150	0	11
21	151	0	11
21	152	0	11
21	153	0	11
21	154	0	11
21	155	0	11
21	156	0	11
21	157	0	11
21	158	0	11
21	159	0	11
21	160	0	11
21	161	0	11
21	162	0	11
21	163	0	11
21	164	0	11
21	165	0	11
21	166	0	11
21	167	0	11
21	168	0	11
21	169	0	11
21	170	0	11
21	171	0	11
21	172	0	11
21	173	0	11
21	174	0	11
21	175	0	11
21	176	0	11
21	177	0	11
21	178	0	11
21	179	0	11
21	180	0	11
21	181	0	11
21	182	0	11
21	183	0	11
21	184	0	11
21	185	0	11
21	186	0	11
21	187	0	11
21	188	0	11
21	189	0	11
21	190	0	11
21	191	0	11
21	192	0	11
21	193	0	11
21	194	0	11
21	195	0	11
21	196	0	11
21	197	0	11
21	198	0	11
21	199	0	11
21	200	0	11
21	201	0	11
21	202	0	11
21	203	0	11
21	204	0	11
21	205	0	11
21	206	0	11
21	207	0	11
21	208	0	11
21	209	0	11
21	210	0	11
21	211	0	11
21	212	0	11
21	213	0	11
21	214	0	11
21	215	0	11
21	216	0	11
21	217	0	11
21	218	0	11
21	219	0	11
21	220	0	11
21	221	0	11
21	222	0	11
21	223	0	11
21	224	0	11
21	225	0	11
21	226	0	11
21	227	0	11
21	228	0	11
21	229	0	11
21	230	0	11
21	231	0	11
21	232	0	11
21	233	0	11
21	234	0	11
21	235	0	11
21	236	0	11
21	237	0	11
21	238	0	11
21	239	0	11
21	240	0	11
21	241	0	11
21	242	0	11
21	243	0	11
21	244	0	11
21	245	0	11
21	246	0	11
21	247	0	11
21	248	0	11
21	249	0	11
21	250	0	11
21	251	0	11
21	252	0	11
21	253	0	11
21	254	0	11
21	255	0	11
21	256	0	11
21	257	0	11
21	258	0	11
21	259	0	11
21	260	0	11
21	261	0	11
21	262	0	11
21	263	0	11
21	264	0	11
21	265	0	11
21	266	0	11
21	267	0	11
21	268	0	11
21	269	0	11
21	270	0	11
21	271	0	11
21	272	0	11
21	273	0	11
21	274	0	11
21	275	0	11
21	276	0	11
21	277	0	11
21	278	0	11
21	279	0	11
21	280	0	11
21	281	0	11
21	282	0	11
21	283	0	11
21	284	0	11
21	285	0	11
21	286	0	11
21	287	0	11
21	288	0	11
21	289	0	11
21	290	0	11
21	291	0	11
21	292	0	11
21	293	0	11
21	294	0	11
21	295	0	11
21	296	0	11
21	297	0	11
21	298	0	11
21	299	0	11
21	300	0	11
21	301	0	11
21	302	0	11
21	303	0	11
21	304	0	11
21	305	0	11
21	306	0	11
21	307	0	11
21	308	0	11
21	309	0	11
21	310	0	11
21	311	0	11
21	312	0	11
21	313	0	11
21	314	0	11
21	315	0	11
21	316	0	11
21	317	0	11
21	318	0	11
21	319	0	11
21	320	0	11
21	321	0	11
21	322	0	11
21	323	0	11
21	324	0	11
21	325	0	11
21	326	0	11
21	327	0	11
21	328	0	11
21	329	0	11
21	330	0	11
21	331	0	11
21	332	0	11
21	333	0	11
21	334	0	11
21	335	0	11
21	336	0	11
21	337	0	11
21	338	0	11
21	339	0	11
21	340	0	11
21	341	0	11
21	342	0	11
21	343	0	11
21	344	0	11
21	345	0	11
21	346	0	11
21	347	0	11
21	348	0	11
21	349	0	11
21	350	0	11
21	351	0	11
21	352	0	11
21	353	0	11
21	354	0	11
21	355	0	11
21	356	0	11
21	357	0	11
21	358	0	11
21	359	0	11
21	360	0	11
21	361	0	11
21	362	0	11
21	363	0	11
21	364	0	11
21	365	0	11
21	366	0	11
21	367	0	11
21	368	0	11
21	369	0	11
21	370	0	11
21	371	0	11
21	372	0	11
21	373	0	11
21	374	0	11
21	375	0	11
21	376	0	11
21	377	0	11
21	378	0	11
21	379	0	11
21	380	0	11
21	381	0	11
21	382	0	11
21	383	0	11
21	384	0	11
21	385	0	11
21	386	0	11
21	387	0	11
21	388	0	11
21	389	0	11
21	390	0	11
21	391	0	11
21	392	0	11
21	393	0	11
21	394	0	11
21	395	0	11
21	396	0	11
21	397	0	11
21	398	0	11
21	399	0	11
21	400	0	11
21	401	0	11
21	402	0	11
21	403	0	11
21	404	0	11
21	405	0	11
21	406	0	11
21	407	0	11
21	408	0	11
21	409	0	11
21	410	0	11
21	411	0	11
21	412	0	11
21	413	0	11
21	414	0	11
21	415	0	11
21	416	0	11
21	417	0	11
21	418	0	11
21	419	0	11
21	420	0	11
21	421	0	11
21	422	0	11
21	423	0	11
21	424	0	11
21	425	0	11
21	426	0	11
21	427	0	11
21	428	0	11
21	429	0	11
21	430	0	11
21	431	0	11
21	432	0	11
21	433	0	11
21	434	0	11
21	435	0	11
21	436	0	11
21	437	0	11
21	438	0	11
21	439	0	11
21	440	0	11
21	441	0	11
21	442	0	11
21	443	0	11
21	444	0	11
21	445	0	11
21	446	0	11
21	447	0	11
21	448	0	11
21	449	0	11
21	450	0	11
21	451	0	11
21	452	0	11
21	453	0	11
21	454	0	11
21	455	0	11
21	456	0	11
21	457	0	11
21	458	0	11
21	459	0	11
21	460	0	11
21	461	0	11
21	462	0	11
21	463	0	11
21	464	0	11
21	465	0	11
21	466	0	11
21	467	0	11
21	468	0	11
21	469	0	11
21	470	0	11
21	471	0	11
21	472	0	11
21	473	0	11
21	474	0	11
21	475	0	11
21	476	0	11
21	477	0	11
21	478	0	11
21	479	0	11
21	480	0	11
21	481	0	11
21	482	0	11
21	483	0	11
21	484	0	11
21	485	0	11
21	486	0	11
21	487	0	11
21	488	0	11
21	489	0	11
21	490	0	11
21	491	0	11
21	492	0	11
21	493	0	11
21	494	0	11
21	495	0	11
21	496	0	11
21	497	0	11
21	498	0	11
21	499	0	11
21	500	0	11
21	501	0	11
21	502	0	11
21	503	0	11
21	504	0	11
21	505	0	11
21	506	0	11
21	507	0	11
21	508	0	11
21	509	0	11
21	510	0	11
21	511	0	11
21	512	0	11
21	513	0	11
21	514	0	11
21	515	0	11
21	516	0	11
21	517	0	11
21	518	0	11
21	519	0	11
21	520	0	11
21	521	0	11
21	522	0	11
21	523	0	11
21	524	0	11
21	525	0	11
21	526	0	11
21	527	0	11
21	528	0	11
21	529	0	11
21	530	0	11
21	531	0	11
21	532	0	11
21	533	0	11
21	534	0	11
21	535	0	11
21	536	0	11
21	537	0	11
21	538	0	11
21	539	0	11
21	540	0	11
21	541	0	11
21	542	0	11
21	543	0	11
21	544	0	11
21	545	0	11
21	546	0	11
21	547	0	11
21	548	0	11
21	549	0	11
21	550	0	11
21	551	0	11
21	552	0	11
21	553	0	11
21	554	0	11
21	555	0	11
21	556	0	11
21	557	0	11
21	558	0	11
21	559	0	11
21	560	0	11
21	561	0	11
21	562	0	11
21	563	0	11
21	564	0	11
21	565	0	11
21	566	0	11
21	567	0	11
21	568	0	11
21	569	0	11
21	570	0	11
21	571	0	11
21	572	0	11
21	573	0	11
21	574	0	11
21	575	0	11
21	576	0	11
21	577	0	11
21	578	0	11
21	579	0	11
21	580	0	11
21	581	0	11
21	582	0	11
21	583	0	11
21	584	0	11
21	585	0	11
21	586	0	11
21	587	0	11
21	588	0	11
21	589	0	11
21	590	0	11
21	591	0	11
21	592	0	11
21	593	0	11
21	594	0	11
21	595	0	11
21	596	0	11
21	597	0	11
21	598	0	11
21	599	0	11
21	600	0	11
21	601	0	11
21	602	0	11
21	603	0	11
21	604	0	11
21	605	0	11
21	606	0	11
21	607	0	11
21	608	0	11
21	609	0	11
21	610	0	11
21	611	0	11
21	612	0	11
21	613	0	11
21	614	0	11
21	615	0	11
21	616	0	11
21	617	0	11
21	618	0	11
21	619	0	11
21	620	0	11
21	621	0	11
21	622	0	11
21	623	0	11
21	624	0	11
21	625	0	11
21	626	0	11
21	627	0	11
21	628	0	11
21	629	0	11
21	630	0	11
21	631	0	11
21	632	0	11
21	633	0	11
21	634	0	11
21	635	0	11
21	636	0	11
21	637	0	11
21	638	0	11
21	639	0	11
21	640	0	11
21	641	0	11
21	642	0	11
21	643	0	11
21	644	0	11
21	645	0	11
21	646	0	11
21	647	0	11
21	648	0	11
21	649	0	11
21	650	0	11
21	651	0	11
21	652	0	11
21	653	0	11
21	654	0	11
21	655	0	11
21	656	0	11
21	657	0	11
21	658	0	11
21	659	0	11
21	660	0	11
21	661	0	11
21	662	0	11
21	663	0	11
21	664	0	11
21	665	0	11
21	666	0	11
21	667	0	11
21	668	0	11
21	669	0	11
21	670	0	11
21	671	0	11
21	672	0	11
21	673	0	11
21	674	0	11
21	675	0	11
21	676	0	11
21	677	0	11
21	678	0	11
21	679	0	11
21	680	0	11
21	681	0	11
21	682	0	11
21	683	0	11
21	684	0	11
21	685	0	11
21	686	0	11
21	687	0	11
21	688	0	11
21	689	0	11
21	690	0	11
21	691	0	11
21	692	0	11
21	693	0	11
21	694	0	11
21	695	0	11
21	696	0	11
21	697	0	11
21	698	0	11
21	699	0	11
21	700	0	11
21	701	0	11
21	702	0	11
21	703	0	11
21	704	0	11
21	705	0	11
21	706	0	11
21	707	0	11
21	708	0	11
21	709	0	11
21	710	0	11
21	711	0	11
21	712	0	11
21	713	0	11
21	714	0	11
21	715	0	11
21	716	0	11
21	717	0	11
21	718	0	11
21	719	0	11
21	720	0	11
21	721	0	11
21	722	0	11
21	723	0	11
21	724	0	11
21	725	0	11
21	726	0	11
21	727	0	11
21	728	0	11
21	729	0	11
21	730	0	11
21	731	0	11
21	732	0	11
21	733	0	11
21	734	0	11
21	735	0	11
21	736	0	11
21	737	0	11
21	738	0	11
21	739	0	11
21	740	0	11
21	741	0	11
21	742	0	11
21	743	0	11
21	744	0	11
21	745	0	11
21	746	0	11
21	747	0	11
21	748	0	11
21	749	0	11
21	750	0	11
21	751	0	11
21	752	0	11
21	753	0	11
21	754	0	11
21	755	0	11
21	756	0	11
21	757	0	11
21	758	0	11
21	759	0	11
21	760	0	11
21	761	0	11
21	762	0	11
21	763	0	11
21	764	0	11
21	765	0	11
21	766	0	11
21	767	0	11
21	768	0	11
21	769	0	11
21	771	0	11
21	772	0	11
21	773	0	11
21	775	0	11
21	777	0	11
21	778	0	11
21	781	0	11
21	782	0	11
21	784	0	11
21	785	0	11
21	787	0	11
21	788	0	11
21	789	0	11
21	790	0	11
21	791	0	11
21	793	0	11
21	796	0	11
21	800	0	11
21	802	0	11
21	803	0	11
21	804	0	11
21	805	0	11
21	808	0	11
22	11	0	12
22	12	0	12
22	13	0	12
22	14	0	12
22	15	0	12
22	16	0	12
22	17	0	12
22	18	0	12
22	19	0	12
22	20	0	12
22	21	0	12
22	22	0	12
22	23	0	12
22	24	0	12
22	25	0	12
22	26	0	12
22	27	0	12
22	28	0	12
22	29	0	12
22	30	0	12
22	31	0	12
22	32	0	12
22	33	0	12
22	34	0	12
22	35	0	12
22	36	0	12
22	37	0	12
22	38	0	12
22	39	0	12
22	40	0	12
22	41	0	12
22	42	0	12
22	43	0	12
22	44	0	12
22	45	0	12
22	46	0	12
22	47	0	12
22	48	0	12
22	49	0	12
22	50	0	12
22	51	0	12
22	52	0	12
22	53	0	12
22	54	0	12
22	55	0	12
22	56	0	12
22	57	0	12
22	58	0	12
22	59	0	12
22	60	0	12
22	61	0	12
22	62	0	12
22	63	0	12
22	64	0	12
22	65	0	12
22	66	0	12
22	67	0	12
22	68	0	12
22	69	0	12
22	70	0	12
22	71	0	12
22	72	0	12
22	73	0	12
22	74	0	12
22	75	0	12
22	76	0	12
22	77	0	12
22	78	0	12
22	79	0	12
22	80	0	12
22	81	0	12
22	82	0	12
22	83	0	12
22	84	0	12
22	85	0	12
22	86	0	12
22	87	0	12
22	88	0	12
22	89	0	12
22	90	0	12
22	91	0	12
22	92	0	12
22	93	0	12
22	94	0	12
22	95	0	12
22	96	0	12
22	97	0	12
22	98	0	12
22	99	0	12
22	100	0	12
22	101	0	12
22	102	0	12
22	103	0	12
22	104	0	12
22	105	0	12
22	106	0	12
22	107	0	12
22	108	0	12
22	109	0	12
22	110	0	12
22	111	0	12
22	112	0	12
22	113	0	12
22	114	0	12
22	115	0	12
22	116	0	12
22	117	0	12
22	118	0	12
22	119	0	12
22	120	0	12
22	121	0	12
22	122	0	12
22	123	0	12
22	124	0	12
22	125	0	12
22	126	0	12
22	127	0	12
22	128	0	12
22	129	0	12
22	130	0	12
22	131	0	12
22	132	0	12
22	133	0	12
22	134	0	12
22	135	0	12
22	136	0	12
22	137	0	12
22	138	0	12
22	139	0	12
22	140	0	12
22	141	0	12
22	142	0	12
22	143	0	12
22	144	0	12
22	145	0	12
22	146	0	12
22	147	0	12
22	148	0	12
22	149	0	12
22	150	0	12
22	151	0	12
22	152	0	12
22	153	0	12
22	154	0	12
22	155	0	12
22	156	0	12
22	157	0	12
22	158	0	12
22	159	0	12
22	160	0	12
22	161	0	12
22	162	0	12
22	163	0	12
22	164	0	12
22	165	0	12
22	166	0	12
22	167	0	12
22	168	0	12
22	169	0	12
22	170	0	12
22	171	0	12
22	172	0	12
22	173	0	12
22	174	0	12
22	175	0	12
22	176	0	12
22	177	0	12
22	178	0	12
22	179	0	12
22	180	0	12
22	181	0	12
22	182	0	12
22	183	0	12
22	184	0	12
22	185	0	12
22	186	0	12
22	187	0	12
22	188	0	12
22	189	0	12
22	190	0	12
22	191	0	12
22	192	0	12
22	193	0	12
22	194	0	12
22	195	0	12
22	196	0	12
22	197	0	12
22	198	0	12
22	199	0	12
22	200	0	12
22	201	0	12
22	202	0	12
22	203	0	12
22	204	0	12
22	205	0	12
22	206	0	12
22	207	0	12
22	208	0	12
22	209	0	12
22	210	0	12
22	211	0	12
22	212	0	12
22	213	0	12
22	214	0	12
22	215	0	12
22	216	0	12
22	217	0	12
22	218	0	12
22	219	0	12
22	220	0	12
22	221	0	12
22	222	0	12
22	223	0	12
22	224	0	12
22	225	0	12
22	226	0	12
22	227	0	12
22	228	0	12
22	229	0	12
22	230	0	12
22	231	0	12
22	232	0	12
22	233	0	12
22	234	0	12
22	235	0	12
22	236	0	12
22	237	0	12
22	238	0	12
22	239	0	12
22	240	0	12
22	241	0	12
22	242	0	12
22	243	0	12
22	244	0	12
22	245	0	12
22	246	0	12
22	247	0	12
22	248	0	12
22	249	0	12
22	250	0	12
22	251	0	12
22	252	0	12
22	253	0	12
22	254	0	12
22	255	0	12
22	256	0	12
22	257	0	12
22	258	0	12
22	259	0	12
22	260	0	12
22	261	0	12
22	262	0	12
22	263	0	12
22	264	0	12
22	265	0	12
22	266	0	12
22	267	0	12
22	268	0	12
22	269	0	12
22	270	0	12
22	271	0	12
22	272	0	12
22	273	0	12
22	274	0	12
22	275	0	12
22	276	0	12
22	277	0	12
22	278	0	12
22	279	0	12
22	280	0	12
22	281	0	12
22	282	0	12
22	283	0	12
22	284	0	12
22	285	0	12
22	286	0	12
22	287	0	12
22	288	0	12
22	289	0	12
22	290	0	12
22	291	0	12
22	292	0	12
22	293	0	12
22	294	0	12
22	295	0	12
22	296	0	12
22	297	0	12
22	298	0	12
22	299	0	12
22	300	0	12
22	301	0	12
22	302	0	12
22	303	0	12
22	304	0	12
22	305	0	12
22	306	0	12
22	307	0	12
22	308	0	12
22	309	0	12
22	310	0	12
22	311	0	12
22	312	0	12
22	313	0	12
22	314	0	12
22	315	0	12
22	316	0	12
22	317	0	12
22	318	0	12
22	319	0	12
22	320	0	12
22	321	0	12
22	322	0	12
22	323	0	12
22	324	0	12
22	325	0	12
22	326	0	12
22	327	0	12
22	328	0	12
22	329	0	12
22	330	0	12
22	331	0	12
22	332	0	12
22	333	0	12
22	334	0	12
22	335	0	12
22	336	0	12
22	337	0	12
22	338	0	12
22	339	0	12
22	340	0	12
22	341	0	12
22	342	0	12
22	343	0	12
22	344	0	12
22	345	0	12
22	346	0	12
22	347	0	12
22	348	0	12
22	349	0	12
22	350	0	12
22	351	0	12
22	352	0	12
22	353	0	12
22	354	0	12
22	355	0	12
22	356	0	12
22	357	0	12
22	358	0	12
22	359	0	12
22	360	0	12
22	361	0	12
22	362	0	12
22	363	0	12
22	364	0	12
22	365	0	12
22	366	0	12
22	367	0	12
22	368	0	12
22	369	0	12
22	370	0	12
22	371	0	12
22	372	0	12
22	373	0	12
22	374	0	12
22	375	0	12
22	376	0	12
22	377	0	12
22	378	0	12
22	379	0	12
22	380	0	12
22	381	0	12
22	382	0	12
22	383	0	12
22	384	0	12
22	385	0	12
22	386	0	12
22	387	0	12
22	388	0	12
22	389	0	12
22	390	0	12
22	391	0	12
22	392	0	12
22	393	0	12
22	394	0	12
22	395	0	12
22	396	0	12
22	397	0	12
22	398	0	12
22	399	0	12
22	400	0	12
22	401	0	12
22	402	0	12
22	403	0	12
22	404	0	12
22	405	0	12
38	7	0	10
22	407	0	12
22	408	0	12
22	409	0	12
22	410	0	12
22	411	0	12
22	412	0	12
22	413	0	12
22	414	0	12
22	415	0	12
22	416	0	12
22	417	0	12
22	418	0	12
22	419	0	12
22	420	0	12
22	421	0	12
38	8	0	10
22	423	0	12
22	424	0	12
22	425	0	12
22	426	0	12
22	427	0	12
22	428	0	12
22	429	0	12
22	430	0	12
22	431	0	12
22	432	0	12
22	433	0	12
22	434	0	12
22	435	0	12
22	436	0	12
22	437	0	12
38	9	0	10
22	439	0	12
22	440	0	12
22	441	0	12
22	442	0	12
22	443	0	12
22	444	0	12
22	445	0	12
22	446	0	12
22	447	0	12
22	448	0	12
22	449	0	12
22	450	0	12
22	451	0	12
22	452	0	12
22	453	0	12
22	454	0	12
22	455	0	12
22	456	0	12
22	457	0	12
22	458	0	12
22	459	0	12
22	460	0	12
22	461	0	12
22	462	0	12
22	463	0	12
22	464	0	12
22	465	0	12
22	466	0	12
22	467	0	12
22	468	0	12
22	469	0	12
22	470	0	12
22	471	0	12
22	472	0	12
22	473	0	12
22	474	0	12
22	475	0	12
22	476	0	12
22	477	0	12
22	478	0	12
22	479	0	12
22	480	0	12
22	481	0	12
22	482	0	12
22	483	0	12
22	484	0	12
22	485	0	12
22	486	0	12
22	487	0	12
22	488	0	12
22	489	0	12
22	490	0	12
22	491	0	12
22	492	0	12
22	493	0	12
22	494	0	12
22	495	0	12
22	496	0	12
22	497	0	12
22	498	0	12
22	499	0	12
22	500	0	12
22	501	0	12
22	502	0	12
22	503	0	12
22	504	0	12
22	505	0	12
22	506	0	12
22	507	0	12
22	508	0	12
22	509	0	12
22	510	0	12
22	511	0	12
22	512	0	12
22	513	0	12
22	514	0	12
22	515	0	12
22	516	0	12
22	517	0	12
22	518	0	12
22	519	0	12
22	520	0	12
22	521	0	12
22	522	0	12
22	523	0	12
22	524	0	12
22	525	0	12
22	526	0	12
22	527	0	12
22	528	0	12
22	529	0	12
22	530	0	12
22	531	0	12
22	532	0	12
22	533	0	12
22	534	0	12
22	535	0	12
22	536	0	12
22	537	0	12
22	538	0	12
22	539	0	12
22	540	0	12
22	541	0	12
22	542	0	12
22	543	0	12
22	544	0	12
22	545	0	12
22	546	0	12
22	547	0	12
22	548	0	12
22	549	0	12
22	550	0	12
22	551	0	12
22	552	0	12
22	553	0	12
22	554	0	12
22	555	0	12
22	556	0	12
22	557	0	12
22	558	0	12
22	559	0	12
22	560	0	12
22	561	0	12
22	562	0	12
22	563	0	12
22	564	0	12
22	565	0	12
22	566	0	12
22	567	0	12
22	568	0	12
22	569	0	12
22	570	0	12
22	571	0	12
22	572	0	12
22	573	0	12
22	574	0	12
22	575	0	12
22	576	0	12
22	577	0	12
22	578	0	12
22	579	0	12
22	580	0	12
22	581	0	12
22	582	0	12
22	583	0	12
22	584	0	12
22	585	0	12
22	586	0	12
22	587	0	12
22	588	0	12
22	589	0	12
22	590	0	12
22	591	0	12
22	592	0	12
22	593	0	12
22	594	0	12
22	595	0	12
22	596	0	12
22	597	0	12
22	598	0	12
22	599	0	12
22	600	0	12
22	601	0	12
22	602	0	12
22	603	0	12
22	604	0	12
22	605	0	12
22	606	0	12
22	607	0	12
22	608	0	12
22	609	0	12
22	610	0	12
22	611	0	12
22	612	0	12
22	613	0	12
22	614	0	12
22	615	0	12
22	616	0	12
22	617	0	12
22	618	0	12
22	619	0	12
22	620	0	12
22	621	0	12
22	622	0	12
22	623	0	12
22	624	0	12
22	625	0	12
22	626	0	12
22	627	0	12
22	628	0	12
22	629	0	12
22	630	0	12
22	631	0	12
22	632	0	12
22	633	0	12
22	634	0	12
22	635	0	12
22	636	0	12
22	637	0	12
22	638	0	12
22	639	0	12
22	640	0	12
22	641	0	12
22	642	0	12
22	643	0	12
22	644	0	12
22	645	0	12
22	646	0	12
22	647	0	12
22	648	0	12
22	649	0	12
22	650	0	12
22	651	0	12
22	652	0	12
22	653	0	12
22	654	0	12
22	655	0	12
22	656	0	12
22	657	0	12
22	658	0	12
22	659	0	12
22	660	0	12
22	661	0	12
22	662	0	12
22	663	0	12
22	664	0	12
22	665	0	12
22	666	0	12
22	667	0	12
22	668	0	12
22	669	0	12
22	670	0	12
22	671	0	12
22	672	0	12
22	673	0	12
22	674	0	12
22	675	0	12
22	676	0	12
22	677	0	12
22	678	0	12
22	679	0	12
22	680	0	12
22	681	0	12
22	682	0	12
22	683	0	12
22	684	0	12
22	685	0	12
22	686	0	12
22	687	0	12
22	688	0	12
22	689	0	12
22	690	0	12
22	691	0	12
22	692	0	12
22	693	0	12
22	694	0	12
22	695	0	12
22	696	0	12
22	697	0	12
22	698	0	12
22	699	0	12
22	700	0	12
22	701	0	12
22	702	0	12
22	703	0	12
22	704	0	12
22	705	0	12
22	706	0	12
22	707	0	12
22	708	0	12
22	709	0	12
22	710	0	12
22	711	0	12
22	712	0	12
22	713	0	12
22	714	0	12
22	715	0	12
22	716	0	12
22	717	0	12
22	718	0	12
22	719	0	12
22	720	0	12
22	721	0	12
22	722	0	12
22	723	0	12
22	724	0	12
22	725	0	12
22	726	0	12
22	727	0	12
22	728	0	12
22	729	0	12
22	730	0	12
22	731	0	12
22	732	0	12
22	733	0	12
22	734	0	12
22	735	0	12
22	736	0	12
22	737	0	12
22	738	0	12
22	739	0	12
22	740	0	12
22	741	0	12
22	742	0	12
22	743	0	12
22	744	0	12
22	745	0	12
22	746	0	12
22	747	0	12
22	748	0	12
22	749	0	12
22	750	0	12
22	751	0	12
22	752	0	12
22	753	0	12
22	754	0	12
22	755	0	12
22	756	0	12
22	757	0	12
22	758	0	12
22	759	0	12
22	760	0	12
22	761	0	12
22	762	0	12
22	763	0	12
22	764	0	12
22	765	0	12
22	766	0	12
22	767	0	12
22	768	0	12
22	769	0	12
22	771	0	12
22	772	0	12
22	773	0	12
22	775	0	12
22	777	0	12
22	778	0	12
22	781	0	12
22	782	0	12
22	784	0	12
22	785	0	12
22	787	0	12
22	788	0	12
22	789	0	12
22	790	0	12
22	791	0	12
22	793	0	12
22	796	0	12
22	800	0	12
22	802	0	12
22	803	0	12
22	804	0	12
22	805	0	12
22	808	0	12
23	1	0	10
23	2	0	10
23	3	0	10
23	4	0	10
23	5	0	10
23	6	0	10
23	7	0	10
23	8	0	10
23	9	0	10
23	10	0	10
23	11	0	10
23	12	0	10
23	13	0	10
23	14	0	10
23	15	0	10
23	16	0	10
23	17	0	10
23	18	0	10
23	19	0	10
23	20	0	10
23	21	0	10
23	22	0	10
23	23	0	10
23	24	0	10
23	25	0	10
23	26	0	10
23	27	0	10
23	28	0	10
23	29	0	10
23	30	0	10
23	31	0	10
23	32	0	10
23	33	0	10
23	34	0	10
23	35	0	10
23	36	0	10
23	37	0	10
23	38	0	10
23	39	0	10
23	40	0	10
23	41	0	10
23	42	0	10
23	43	0	10
23	44	0	10
23	45	0	10
23	46	0	10
23	47	0	10
23	48	0	10
23	49	0	10
23	50	0	10
23	51	0	10
23	52	0	10
23	53	0	10
23	54	0	10
23	55	0	10
23	56	0	10
23	57	0	10
23	58	0	10
23	59	0	10
23	60	0	10
23	61	0	10
23	62	0	10
23	63	0	10
23	64	0	10
23	65	0	10
23	66	0	10
23	67	0	10
23	68	0	10
23	69	0	10
23	70	0	10
23	71	0	10
23	72	0	10
23	73	0	10
23	74	0	10
23	75	0	10
23	76	0	10
23	77	0	10
23	78	0	10
23	79	0	10
23	80	0	10
23	81	0	10
23	82	0	10
23	83	0	10
23	84	0	10
23	85	0	10
23	86	0	10
23	87	0	10
23	88	0	10
23	89	0	10
23	90	0	10
23	91	0	10
23	92	0	10
23	93	0	10
23	94	0	10
23	95	0	10
23	96	0	10
23	97	0	10
23	98	0	10
23	99	0	10
23	100	0	10
23	101	0	10
23	102	0	10
23	103	0	10
23	104	0	10
23	105	0	10
23	106	0	10
23	107	0	10
23	108	0	10
23	109	0	10
23	110	0	10
23	111	0	10
23	112	0	10
23	113	0	10
23	114	0	10
23	115	0	10
23	116	0	10
23	117	0	10
23	118	0	10
23	119	0	10
23	120	0	10
23	121	0	10
23	122	0	10
23	123	0	10
23	124	0	10
23	125	0	10
23	126	0	10
23	127	0	10
23	128	0	10
23	129	0	10
23	130	0	10
23	131	0	10
23	132	0	10
23	133	0	10
23	134	0	10
23	135	0	10
23	136	0	10
23	137	0	10
23	138	0	10
23	139	0	10
23	140	0	10
23	141	0	10
23	142	0	10
23	143	0	10
23	144	0	10
23	145	0	10
23	146	0	10
23	147	0	10
23	148	0	10
23	149	0	10
23	150	0	10
23	151	0	10
23	152	0	10
23	153	0	10
23	154	0	10
23	155	0	10
23	156	0	10
23	157	0	10
23	158	0	10
23	159	0	10
23	160	0	10
23	161	0	10
23	162	0	10
23	163	0	10
23	164	0	10
23	165	0	10
23	166	0	10
23	167	0	10
23	168	0	10
23	169	0	10
23	170	0	10
23	171	0	10
23	172	0	10
23	173	0	10
23	174	0	10
23	175	0	10
23	176	0	10
23	177	0	10
23	178	0	10
23	179	0	10
23	180	0	10
23	181	0	10
23	182	0	10
23	183	0	10
23	184	0	10
23	185	0	10
23	186	0	10
23	187	0	10
23	188	0	10
23	189	0	10
23	190	0	10
23	191	0	10
23	192	0	10
23	193	0	10
23	194	0	10
23	195	0	10
23	196	0	10
23	197	0	10
23	198	0	10
23	199	0	10
23	200	0	10
23	201	0	10
23	202	0	10
23	203	0	10
23	204	0	10
23	205	0	10
23	206	0	10
23	207	0	10
23	208	0	10
23	209	0	10
23	210	0	10
23	211	0	10
23	212	0	10
23	213	0	10
23	214	0	10
23	215	0	10
23	216	0	10
23	217	0	10
23	218	0	10
23	219	0	10
23	220	0	10
23	221	0	10
23	222	0	10
23	223	0	10
23	224	0	10
23	225	0	10
23	226	0	10
23	227	0	10
23	228	0	10
23	229	0	10
23	230	0	10
23	231	0	10
23	232	0	10
23	233	0	10
23	234	0	10
23	235	0	10
23	236	0	10
23	237	0	10
23	238	0	10
23	239	0	10
23	240	0	10
23	241	0	10
23	242	0	10
23	243	0	10
23	244	0	10
23	245	0	10
23	246	0	10
23	247	0	10
23	248	0	10
23	249	0	10
23	250	0	10
23	251	0	10
23	252	0	10
23	253	0	10
23	254	0	10
23	255	0	10
23	256	0	10
23	257	0	10
23	258	0	10
23	259	0	10
23	260	0	10
23	261	0	10
23	262	0	10
23	263	0	10
23	264	0	10
23	265	0	10
23	266	0	10
23	267	0	10
23	268	0	10
23	269	0	10
23	270	0	10
23	271	0	10
23	272	0	10
23	273	0	10
23	274	0	10
23	275	0	10
23	276	0	10
23	277	0	10
23	278	0	10
23	279	0	10
23	280	0	10
23	281	0	10
23	282	0	10
23	283	0	10
23	284	0	10
23	285	0	10
23	286	0	10
23	287	0	10
23	288	0	10
23	289	0	10
23	290	0	10
23	291	0	10
23	292	0	10
23	293	0	10
23	294	0	10
23	295	0	10
23	296	0	10
23	297	0	10
23	298	0	10
23	299	0	10
23	300	0	10
23	301	0	10
23	302	0	10
23	303	0	10
23	304	0	10
23	305	0	10
23	306	0	10
23	307	0	10
23	308	0	10
23	309	0	10
23	310	0	10
23	311	0	10
23	312	0	10
23	313	0	10
23	314	0	10
23	315	0	10
23	316	0	10
23	317	0	10
23	318	0	10
23	319	0	10
23	320	0	10
23	321	0	10
23	322	0	10
23	323	0	10
23	324	0	10
23	325	0	10
23	326	0	10
23	327	0	10
23	328	0	10
23	329	0	10
23	330	0	10
23	331	0	10
23	332	0	10
23	333	0	10
23	334	0	10
23	335	0	10
23	336	0	10
23	337	0	10
23	338	0	10
23	339	0	10
23	340	0	10
23	341	0	10
23	342	0	10
23	343	0	10
23	344	0	10
23	345	0	10
23	346	0	10
23	347	0	10
23	348	0	10
23	349	0	10
23	350	0	10
23	351	0	10
23	352	0	10
23	353	0	10
23	354	0	10
23	355	0	10
23	356	0	10
23	357	0	10
23	358	0	10
23	359	0	10
23	360	0	10
23	361	0	10
23	362	0	10
23	363	0	10
23	364	0	10
23	365	0	10
23	366	0	10
23	367	0	10
23	368	0	10
23	369	0	10
23	370	0	10
23	371	0	10
23	372	0	10
23	373	0	10
23	374	0	10
23	375	0	10
23	376	0	10
23	377	0	10
23	378	0	10
23	379	0	10
23	380	0	10
23	381	0	10
23	382	0	10
23	383	0	10
23	384	0	10
23	385	0	10
23	386	0	10
23	387	0	10
23	388	0	10
23	389	0	10
23	390	0	10
23	391	0	10
23	392	0	10
23	393	0	10
23	394	0	10
23	395	0	10
23	396	0	10
23	397	0	10
23	398	0	10
23	399	0	10
23	400	0	10
23	401	0	10
23	402	0	10
23	403	0	10
23	404	0	10
23	405	0	10
23	406	0	10
23	407	0	10
23	408	0	10
23	409	0	10
23	410	0	10
23	411	0	10
23	412	0	10
23	413	0	10
23	414	0	10
23	415	0	10
23	416	0	10
23	417	0	10
23	418	0	10
23	419	0	10
23	420	0	10
23	421	0	10
23	422	0	10
23	423	0	10
23	424	0	10
23	425	0	10
23	426	0	10
23	427	0	10
23	428	0	10
23	429	0	10
23	430	0	10
23	431	0	10
23	432	0	10
23	433	0	10
23	434	0	10
23	435	0	10
23	436	0	10
23	437	0	10
23	438	0	10
23	439	0	10
23	440	0	10
23	441	0	10
23	442	0	10
23	443	0	10
23	444	0	10
23	445	0	10
23	446	0	10
23	447	0	10
23	448	0	10
23	449	0	10
23	450	0	10
23	451	0	10
23	452	0	10
23	453	0	10
23	454	0	10
23	455	0	10
23	456	0	10
23	457	0	10
23	458	0	10
23	459	0	10
23	460	0	10
23	461	0	10
23	462	0	10
23	463	0	10
23	464	0	10
23	465	0	10
23	466	0	10
23	467	0	10
23	468	0	10
23	469	0	10
23	470	0	10
23	471	0	10
23	472	0	10
23	473	0	10
23	474	0	10
23	475	0	10
23	476	0	10
23	477	0	10
23	478	0	10
23	479	0	10
23	480	0	10
23	481	0	10
23	482	0	10
23	483	0	10
23	484	0	10
23	485	0	10
23	486	0	10
23	487	0	10
23	488	0	10
23	489	0	10
23	490	0	10
23	491	0	10
23	492	0	10
23	493	0	10
23	494	0	10
23	495	0	10
23	496	0	10
23	497	0	10
23	498	0	10
23	499	0	10
23	500	0	10
23	501	0	10
23	502	0	10
23	503	0	10
23	504	0	10
23	505	0	10
23	506	0	10
23	507	0	10
23	508	0	10
23	509	0	10
23	510	0	10
23	511	0	10
23	512	0	10
23	513	0	10
23	514	0	10
23	515	0	10
23	516	0	10
23	517	0	10
23	518	0	10
23	519	0	10
23	520	0	10
23	521	0	10
23	522	0	10
23	523	0	10
23	524	0	10
23	525	0	10
23	526	0	10
23	527	0	10
23	528	0	10
23	529	0	10
23	530	0	10
23	531	0	10
23	532	0	10
23	533	0	10
23	534	0	10
23	535	0	10
23	536	0	10
23	537	0	10
23	538	0	10
23	539	0	10
23	540	0	10
23	541	0	10
23	542	0	10
23	543	0	10
23	544	0	10
23	545	0	10
23	546	0	10
23	547	0	10
23	548	0	10
23	549	0	10
23	550	0	10
23	551	0	10
23	552	0	10
23	553	0	10
23	554	0	10
23	555	0	10
23	556	0	10
23	557	0	10
23	558	0	10
23	559	0	10
23	560	0	10
23	561	0	10
23	562	0	10
23	563	0	10
23	564	0	10
23	565	0	10
23	566	0	10
23	567	0	10
23	568	0	10
23	569	0	10
23	570	0	10
23	571	0	10
23	572	0	10
23	573	0	10
23	574	0	10
23	575	0	10
23	576	0	10
23	577	0	10
23	578	0	10
23	579	0	10
23	580	0	10
23	581	0	10
23	582	0	10
23	583	0	10
23	584	0	10
23	585	0	10
23	586	0	10
23	587	0	10
23	588	0	10
23	589	0	10
23	590	0	10
23	591	0	10
23	592	0	10
23	593	0	10
23	594	0	10
23	595	0	10
23	596	0	10
23	597	0	10
23	598	0	10
23	599	0	10
23	600	0	10
23	601	0	10
23	602	0	10
23	603	0	10
23	604	0	10
23	605	0	10
23	606	0	10
23	607	0	10
23	608	0	10
23	609	0	10
23	610	0	10
23	611	0	10
23	612	0	10
23	613	0	10
23	614	0	10
23	615	0	10
23	616	0	10
23	617	0	10
23	618	0	10
23	619	0	10
23	620	0	10
23	621	0	10
23	622	0	10
23	623	0	10
23	624	0	10
23	625	0	10
23	626	0	10
23	627	0	10
23	628	0	10
23	629	0	10
23	630	0	10
23	631	0	10
23	632	0	10
23	633	0	10
23	634	0	10
23	635	0	10
23	636	0	10
23	637	0	10
23	638	0	10
23	639	0	10
23	640	0	10
23	641	0	10
23	642	0	10
23	643	0	10
23	644	0	10
23	645	0	10
23	646	0	10
23	647	0	10
23	648	0	10
23	649	0	10
23	650	0	10
23	651	0	10
23	652	0	10
23	653	0	10
23	654	0	10
23	655	0	10
23	656	0	10
23	657	0	10
23	658	0	10
23	659	0	10
23	660	0	10
23	661	0	10
23	662	0	10
23	663	0	10
23	664	0	10
23	665	0	10
23	666	0	10
23	667	0	10
23	668	0	10
23	669	0	10
23	670	0	10
23	671	0	10
23	672	0	10
23	673	0	10
23	674	0	10
23	675	0	10
23	676	0	10
23	677	0	10
23	678	0	10
23	679	0	10
23	680	0	10
23	681	0	10
23	682	0	10
23	683	0	10
23	684	0	10
23	685	0	10
23	686	0	10
23	687	0	10
23	688	0	10
23	689	0	10
23	690	0	10
23	691	0	10
23	692	0	10
23	693	0	10
23	694	0	10
23	695	0	10
23	696	0	10
23	697	0	10
23	698	0	10
23	699	0	10
23	700	0	10
23	701	0	10
23	702	0	10
23	703	0	10
23	704	0	10
23	705	0	10
23	706	0	10
23	707	0	10
23	708	0	10
23	709	0	10
23	710	0	10
23	711	0	10
23	712	0	10
23	713	0	10
23	714	0	10
23	715	0	10
23	716	0	10
23	717	0	10
23	718	0	10
23	719	0	10
23	720	0	10
23	721	0	10
23	722	0	10
23	723	0	10
23	724	0	10
23	725	0	10
23	726	0	10
23	727	0	10
23	728	0	10
23	729	0	10
23	730	0	10
23	731	0	10
23	732	0	10
23	733	0	10
23	734	0	10
23	735	0	10
23	736	0	10
23	737	0	10
23	738	0	10
23	739	0	10
23	740	0	10
23	741	0	10
23	742	0	10
23	743	0	10
23	744	0	10
23	745	0	10
23	746	0	10
23	747	0	10
23	748	0	10
23	749	0	10
23	750	0	10
23	751	0	10
23	752	0	10
23	753	0	10
23	754	0	10
23	755	0	10
23	756	0	10
23	757	0	10
23	758	0	10
23	759	0	10
23	760	0	10
23	761	0	10
23	762	0	10
23	763	0	10
23	764	0	10
23	765	0	10
23	766	0	10
23	767	0	10
23	768	0	10
23	769	0	10
23	771	0	10
23	772	0	10
23	773	0	10
23	775	0	10
23	777	0	10
23	778	0	10
23	781	0	10
23	782	0	10
23	784	0	10
23	785	0	10
23	787	0	10
23	788	0	10
23	789	0	10
23	790	0	10
23	791	0	10
23	793	0	10
23	796	0	10
23	800	0	10
23	802	0	10
23	803	0	10
23	804	0	10
23	805	0	10
23	808	0	10
24	1	0	17
24	2	0	17
24	3	0	17
24	4	0	17
24	5	0	17
24	6	0	17
24	7	0	17
24	8	0	17
24	9	0	17
24	10	0	17
24	11	0	17
24	12	0	17
24	13	0	17
24	14	0	17
24	15	0	17
24	16	0	17
24	17	0	17
24	18	0	17
24	19	0	17
24	20	0	17
24	21	0	17
24	22	0	17
24	23	0	17
24	24	0	17
24	25	0	17
24	26	0	17
24	27	0	17
24	28	0	17
24	29	0	17
24	30	0	17
24	31	0	17
24	32	0	17
24	33	0	17
24	34	0	17
24	35	0	17
24	36	0	17
24	37	0	17
24	38	0	17
24	39	0	17
24	40	0	17
24	41	0	17
24	42	0	17
24	43	0	17
24	44	0	17
24	45	0	17
24	46	0	17
24	47	0	17
24	48	0	17
24	49	0	17
24	50	0	17
24	51	0	17
24	52	0	17
24	53	0	17
24	54	0	17
24	55	0	17
24	56	0	17
24	57	0	17
24	58	0	17
24	59	0	17
24	60	0	17
24	61	0	17
24	62	0	17
24	63	0	17
24	64	0	17
24	65	0	17
24	66	0	17
24	67	0	17
24	68	0	17
24	69	0	17
24	70	0	17
24	71	0	17
24	72	0	17
24	73	0	17
24	74	0	17
24	75	0	17
24	76	0	17
24	77	0	17
24	78	0	17
24	79	0	17
24	80	0	17
24	81	0	17
24	82	0	17
24	83	0	17
24	84	0	17
24	85	0	17
24	86	0	17
24	87	0	17
24	88	0	17
24	89	0	17
24	90	0	17
24	91	0	17
24	92	0	17
24	93	0	17
24	94	0	17
24	95	0	17
24	96	0	17
24	97	0	17
24	98	0	17
24	99	0	17
24	100	0	17
24	101	0	17
24	102	0	17
24	103	0	17
24	104	0	17
24	105	0	17
24	106	0	17
24	107	0	17
24	108	0	17
24	109	0	17
24	110	0	17
24	111	0	17
24	112	0	17
24	113	0	17
24	114	0	17
24	115	0	17
24	116	0	17
24	117	0	17
24	118	0	17
24	119	0	17
24	120	0	17
24	121	0	17
24	122	0	17
24	123	0	17
24	124	0	17
24	125	0	17
24	126	0	17
24	127	0	17
24	128	0	17
24	129	0	17
24	130	0	17
24	131	0	17
24	132	0	17
24	133	0	17
24	134	0	17
24	135	0	17
24	136	0	17
24	137	0	17
24	138	0	17
24	139	0	17
24	140	0	17
24	141	0	17
24	142	0	17
24	143	0	17
24	144	0	17
24	145	0	17
24	146	0	17
24	147	0	17
24	148	0	17
24	149	0	17
24	150	0	17
24	151	0	17
24	152	0	17
24	153	0	17
24	154	0	17
24	155	0	17
24	156	0	17
24	157	0	17
24	158	0	17
24	159	0	17
24	160	0	17
24	161	0	17
24	162	0	17
24	163	0	17
24	164	0	17
24	165	0	17
24	166	0	17
24	167	0	17
24	168	0	17
24	169	0	17
24	170	0	17
24	171	0	17
24	172	0	17
24	173	0	17
24	174	0	17
24	175	0	17
24	176	0	17
24	177	0	17
24	178	0	17
24	179	0	17
24	180	0	17
24	181	0	17
24	182	0	17
24	183	0	17
24	184	0	17
24	185	0	17
24	186	0	17
24	187	0	17
24	188	0	17
24	189	0	17
24	190	0	17
24	191	0	17
24	192	0	17
24	193	0	17
24	194	0	17
24	195	0	17
24	196	0	17
24	197	0	17
24	198	0	17
24	199	0	17
24	200	0	17
24	201	0	17
24	202	0	17
24	203	0	17
24	204	0	17
24	205	0	17
24	206	0	17
24	207	0	17
24	208	0	17
24	209	0	17
24	210	0	17
24	211	0	17
24	212	0	17
24	213	0	17
24	214	0	17
24	215	0	17
24	216	0	17
24	217	0	17
24	218	0	17
24	219	0	17
24	220	0	17
24	221	0	17
24	222	0	17
24	223	0	17
24	224	0	17
24	225	0	17
24	226	0	17
24	227	0	17
24	228	0	17
24	229	0	17
24	230	0	17
24	231	0	17
24	232	0	17
24	233	0	17
24	234	0	17
24	235	0	17
24	236	0	17
24	237	0	17
24	238	0	17
24	239	0	17
24	240	0	17
24	241	0	17
24	242	0	17
24	243	0	17
24	244	0	17
24	245	0	17
24	246	0	17
24	247	0	17
24	248	0	17
24	249	0	17
24	250	0	17
24	251	0	17
24	252	0	17
24	253	0	17
24	254	0	17
24	255	0	17
24	256	0	17
24	257	0	17
24	258	0	17
24	259	0	17
24	260	0	17
24	261	0	17
24	262	0	17
24	263	0	17
24	264	0	17
24	265	0	17
24	266	0	17
24	267	0	17
24	268	0	17
24	269	0	17
24	270	0	17
24	271	0	17
24	272	0	17
24	273	0	17
24	274	0	17
24	275	0	17
24	276	0	17
24	277	0	17
24	278	0	17
24	279	0	17
24	280	0	17
24	281	0	17
24	282	0	17
24	283	0	17
24	284	0	17
24	285	0	17
24	286	0	17
24	287	0	17
24	288	0	17
24	289	0	17
24	290	0	17
24	291	0	17
24	292	0	17
24	293	0	17
24	294	0	17
24	295	0	17
24	296	0	17
24	297	0	17
24	298	0	17
24	299	0	17
24	300	0	17
24	301	0	17
24	302	0	17
24	303	0	17
24	304	0	17
24	305	0	17
24	306	0	17
24	307	0	17
24	308	0	17
24	309	0	17
24	310	0	17
24	311	0	17
24	312	0	17
24	313	0	17
24	314	0	17
24	315	0	17
24	316	0	17
24	317	0	17
24	318	0	17
24	319	0	17
24	320	0	17
24	321	0	17
24	322	0	17
24	323	0	17
24	324	0	17
24	325	0	17
24	326	0	17
24	327	0	17
24	328	0	17
24	329	0	17
24	330	0	17
24	331	0	17
24	332	0	17
24	333	0	17
24	334	0	17
24	335	0	17
24	336	0	17
24	337	0	17
24	338	0	17
24	339	0	17
24	340	0	17
24	341	0	17
24	342	0	17
24	343	0	17
24	344	0	17
24	345	0	17
24	346	0	17
24	347	0	17
24	348	0	17
24	349	0	17
24	350	0	17
24	351	0	17
24	352	0	17
24	353	0	17
24	354	0	17
24	355	0	17
24	356	0	17
24	357	0	17
24	358	0	17
24	359	0	17
24	360	0	17
24	361	0	17
24	362	0	17
24	363	0	17
24	364	0	17
24	365	0	17
24	366	0	17
24	367	0	17
24	368	0	17
24	369	0	17
24	370	0	17
24	371	0	17
24	372	0	17
24	373	0	17
24	374	0	17
24	375	0	17
24	376	0	17
24	377	0	17
24	378	0	17
24	379	0	17
24	380	0	17
24	381	0	17
24	382	0	17
24	383	0	17
24	384	0	17
24	385	0	17
24	386	0	17
24	387	0	17
24	388	0	17
24	389	0	17
24	390	0	17
24	391	0	17
24	392	0	17
24	393	0	17
24	394	0	17
24	395	0	17
24	396	0	17
24	397	0	17
24	398	0	17
24	399	0	17
24	400	0	17
24	401	0	17
24	402	0	17
24	403	0	17
24	404	0	17
24	405	0	17
24	406	0	17
24	407	0	17
24	408	0	17
24	409	0	17
24	410	0	17
24	411	0	17
24	412	0	17
24	413	0	17
24	414	0	17
24	415	0	17
24	416	0	17
24	417	0	17
24	418	0	17
24	419	0	17
24	420	0	17
24	421	0	17
24	422	0	17
24	423	0	17
24	424	0	17
24	425	0	17
24	426	0	17
24	427	0	17
24	428	0	17
24	429	0	17
24	430	0	17
24	431	0	17
24	432	0	17
24	433	0	17
24	434	0	17
24	435	0	17
24	436	0	17
24	437	0	17
24	438	0	17
24	439	0	17
24	440	0	17
24	441	0	17
24	442	0	17
24	443	0	17
24	444	0	17
24	445	0	17
24	446	0	17
24	447	0	17
24	448	0	17
24	449	0	17
24	450	0	17
24	451	0	17
24	452	0	17
24	453	0	17
24	454	0	17
24	455	0	17
24	456	0	17
24	457	0	17
24	458	0	17
24	459	0	17
24	460	0	17
24	461	0	17
24	462	0	17
24	463	0	17
24	464	0	17
24	465	0	17
24	466	0	17
24	467	0	17
24	468	0	17
24	469	0	17
24	470	0	17
24	471	0	17
24	472	0	17
24	473	0	17
24	474	0	17
24	475	0	17
24	476	0	17
24	477	0	17
24	478	0	17
24	479	0	17
24	480	0	17
24	481	0	17
24	482	0	17
24	483	0	17
24	484	0	17
24	485	0	17
24	486	0	17
24	487	0	17
24	488	0	17
24	489	0	17
24	490	0	17
24	491	0	17
24	492	0	17
24	493	0	17
24	494	0	17
24	495	0	17
24	496	0	17
24	497	0	17
24	498	0	17
24	499	0	17
24	500	0	17
24	501	0	17
24	502	0	17
24	503	0	17
24	504	0	17
24	505	0	17
24	506	0	17
24	507	0	17
24	508	0	17
24	509	0	17
24	510	0	17
24	511	0	17
24	512	0	17
24	513	0	17
24	514	0	17
24	515	0	17
24	516	0	17
24	517	0	17
24	518	0	17
24	519	0	17
24	520	0	17
24	521	0	17
24	522	0	17
24	523	0	17
24	524	0	17
24	525	0	17
24	526	0	17
24	527	0	17
24	528	0	17
24	529	0	17
24	530	0	17
24	531	0	17
24	532	0	17
24	533	0	17
24	534	0	17
24	535	0	17
24	536	0	17
24	537	0	17
24	538	0	17
24	539	0	17
24	540	0	17
24	541	0	17
24	542	0	17
24	543	0	17
24	544	0	17
24	545	0	17
24	546	0	17
24	547	0	17
24	548	0	17
24	549	0	17
24	550	0	17
24	551	0	17
24	552	0	17
24	553	0	17
24	554	0	17
24	555	0	17
24	556	0	17
24	557	0	17
24	558	0	17
24	559	0	17
24	560	0	17
24	561	0	17
24	562	0	17
24	563	0	17
24	564	0	17
24	565	0	17
24	566	0	17
24	567	0	17
24	568	0	17
24	569	0	17
24	570	0	17
24	571	0	17
24	572	0	17
24	573	0	17
24	574	0	17
24	575	0	17
24	576	0	17
24	577	0	17
24	578	0	17
24	579	0	17
24	580	0	17
24	581	0	17
24	582	0	17
24	583	0	17
24	584	0	17
24	585	0	17
24	586	0	17
24	587	0	17
24	588	0	17
24	589	0	17
24	590	0	17
24	591	0	17
24	592	0	17
24	593	0	17
24	594	0	17
24	595	0	17
24	596	0	17
24	597	0	17
24	598	0	17
24	599	0	17
24	600	0	17
24	601	0	17
24	602	0	17
24	603	0	17
24	604	0	17
24	605	0	17
24	606	0	17
24	607	0	17
24	608	0	17
24	609	0	17
24	610	0	17
24	611	0	17
24	612	0	17
24	613	0	17
24	614	0	17
24	615	0	17
24	616	0	17
24	617	0	17
24	618	0	17
24	619	0	17
24	620	0	17
24	621	0	17
24	622	0	17
24	623	0	17
24	624	0	17
24	625	0	17
24	626	0	17
24	627	0	17
24	628	0	17
24	629	0	17
24	630	0	17
24	631	0	17
24	632	0	17
24	633	0	17
24	634	0	17
24	635	0	17
24	636	0	17
24	637	0	17
24	638	0	17
24	639	0	17
24	640	0	17
24	641	0	17
24	642	0	17
24	643	0	17
24	644	0	17
24	645	0	17
24	646	0	17
24	647	0	17
24	648	0	17
24	649	0	17
24	650	0	17
24	651	0	17
24	652	0	17
24	653	0	17
24	654	0	17
24	655	0	17
24	656	0	17
24	657	0	17
24	658	0	17
24	659	0	17
24	660	0	17
24	661	0	17
24	662	0	17
24	663	0	17
24	664	0	17
24	665	0	17
24	666	0	17
24	667	0	17
24	668	0	17
24	669	0	17
24	670	0	17
24	671	0	17
24	672	0	17
24	673	0	17
24	674	0	17
24	675	0	17
24	676	0	17
24	677	0	17
24	678	0	17
24	679	0	17
24	680	0	17
24	681	0	17
24	682	0	17
24	683	0	17
24	684	0	17
24	685	0	17
24	686	0	17
24	687	0	17
24	688	0	17
24	689	0	17
24	690	0	17
24	691	0	17
24	692	0	17
24	693	0	17
24	694	0	17
24	695	0	17
24	696	0	17
24	697	0	17
24	698	0	17
24	699	0	17
24	700	0	17
24	701	0	17
24	702	0	17
24	703	0	17
24	704	0	17
24	705	0	17
24	706	0	17
24	707	0	17
24	708	0	17
24	709	0	17
24	710	0	17
24	711	0	17
24	712	0	17
24	713	0	17
24	714	0	17
24	715	0	17
24	716	0	17
24	717	0	17
24	718	0	17
24	719	0	17
24	720	0	17
24	721	0	17
24	722	0	17
24	723	0	17
24	724	0	17
24	725	0	17
24	726	0	17
24	727	0	17
24	728	0	17
24	729	0	17
24	730	0	17
24	731	0	17
24	732	0	17
24	733	0	17
24	734	0	17
24	735	0	17
24	736	0	17
24	737	0	17
24	738	0	17
24	739	0	17
24	740	0	17
24	741	0	17
24	742	0	17
24	743	0	17
24	744	0	17
24	745	0	17
24	746	0	17
24	747	0	17
24	748	0	17
24	749	0	17
24	750	0	17
24	751	0	17
24	752	0	17
24	753	0	17
24	754	0	17
24	755	0	17
24	756	0	17
24	757	0	17
24	758	0	17
24	759	0	17
24	760	0	17
24	761	0	17
24	762	0	17
24	763	0	17
24	764	0	17
24	765	0	17
24	766	0	17
24	767	0	17
24	768	0	17
24	769	0	17
24	771	0	17
24	772	0	17
24	773	0	17
24	775	0	17
24	777	0	17
24	778	0	17
24	781	0	17
24	782	0	17
24	784	0	17
24	785	0	17
24	787	0	17
24	788	0	17
24	789	0	17
24	790	0	17
24	791	0	17
24	793	0	17
24	796	0	17
24	800	0	17
24	802	0	17
24	803	0	17
24	804	0	17
24	805	0	17
24	808	0	17
25	1	0	16
25	2	0	16
25	3	0	16
25	4	0	16
25	5	0	16
25	6	0	16
25	7	0	16
25	8	0	16
25	9	0	16
25	10	0	16
25	11	0	16
25	12	0	16
25	13	0	16
25	14	0	16
25	15	0	16
25	16	0	16
25	17	0	16
25	18	0	16
25	19	0	16
25	20	0	16
25	21	0	16
25	22	0	16
25	23	0	16
25	24	0	16
25	25	0	16
25	26	0	16
25	27	0	16
25	28	0	16
25	29	0	16
25	30	0	16
25	31	0	16
25	32	0	16
25	33	0	16
25	34	0	16
25	35	0	16
25	36	0	16
25	37	0	16
25	38	0	16
25	39	0	16
25	40	0	16
25	41	0	16
25	42	0	16
25	43	0	16
25	44	0	16
25	45	0	16
25	46	0	16
25	47	0	16
25	48	0	16
25	49	0	16
25	50	0	16
25	51	0	16
25	52	0	16
25	53	0	16
25	54	0	16
25	55	0	16
25	56	0	16
25	57	0	16
25	58	0	16
25	59	0	16
25	60	0	16
25	61	0	16
25	62	0	16
25	63	0	16
25	64	0	16
25	65	0	16
25	66	0	16
25	67	0	16
25	68	0	16
25	69	0	16
25	70	0	16
25	71	0	16
25	72	0	16
25	73	0	16
25	74	0	16
25	75	0	16
25	76	0	16
25	77	0	16
25	78	0	16
25	79	0	16
25	80	0	16
25	81	0	16
25	82	0	16
25	83	0	16
25	84	0	16
25	85	0	16
25	86	0	16
25	87	0	16
25	88	0	16
25	89	0	16
25	90	0	16
25	91	0	16
25	92	0	16
25	93	0	16
25	94	0	16
25	95	0	16
25	96	0	16
25	97	0	16
25	98	0	16
25	99	0	16
25	100	0	16
25	101	0	16
25	102	0	16
25	103	0	16
25	104	0	16
25	105	0	16
25	106	0	16
25	107	0	16
25	108	0	16
25	109	0	16
25	110	0	16
25	111	0	16
25	112	0	16
25	113	0	16
25	114	0	16
25	115	0	16
25	116	0	16
25	117	0	16
25	118	0	16
25	119	0	16
25	120	0	16
25	121	0	16
25	122	0	16
25	123	0	16
25	124	0	16
25	125	0	16
25	126	0	16
25	127	0	16
25	128	0	16
25	129	0	16
25	130	0	16
25	131	0	16
25	132	0	16
25	133	0	16
25	134	0	16
25	135	0	16
25	136	0	16
25	137	0	16
25	138	0	16
25	139	0	16
25	140	0	16
25	141	0	16
25	142	0	16
25	143	0	16
25	144	0	16
25	145	0	16
25	146	0	16
25	147	0	16
25	148	0	16
25	149	0	16
25	150	0	16
25	151	0	16
25	152	0	16
25	153	0	16
25	154	0	16
25	155	0	16
25	156	0	16
25	157	0	16
25	158	0	16
25	159	0	16
25	160	0	16
25	161	0	16
25	162	0	16
25	163	0	16
25	164	0	16
25	165	0	16
25	166	0	16
25	167	0	16
25	168	0	16
25	169	0	16
25	170	0	16
25	171	0	16
25	172	0	16
25	173	0	16
25	174	0	16
25	175	0	16
25	176	0	16
25	177	0	16
25	178	0	16
25	179	0	16
25	180	0	16
25	181	0	16
25	182	0	16
25	183	0	16
25	184	0	16
25	185	0	16
25	186	0	16
25	187	0	16
25	188	0	16
25	189	0	16
25	190	0	16
25	191	0	16
25	192	0	16
25	193	0	16
25	194	0	16
25	195	0	16
25	196	0	16
25	197	0	16
25	198	0	16
25	199	0	16
25	200	0	16
25	201	0	16
25	202	0	16
25	203	0	16
25	204	0	16
25	205	0	16
25	206	0	16
25	207	0	16
25	208	0	16
25	209	0	16
25	210	0	16
25	211	0	16
25	212	0	16
25	213	0	16
25	214	0	16
25	215	0	16
25	216	0	16
25	217	0	16
25	218	0	16
25	219	0	16
25	220	0	16
25	221	0	16
25	222	0	16
25	223	0	16
25	224	0	16
25	225	0	16
25	226	0	16
25	227	0	16
25	228	0	16
25	229	0	16
25	230	0	16
25	231	0	16
25	232	0	16
25	233	0	16
25	234	0	16
25	235	0	16
25	236	0	16
25	237	0	16
25	238	0	16
25	239	0	16
25	240	0	16
25	241	0	16
25	242	0	16
25	243	0	16
25	244	0	16
25	245	0	16
25	246	0	16
25	247	0	16
25	248	0	16
25	249	0	16
25	250	0	16
25	251	0	16
25	252	0	16
25	253	0	16
25	254	0	16
25	255	0	16
25	256	0	16
25	257	0	16
25	258	0	16
25	259	0	16
25	260	0	16
25	261	0	16
25	262	0	16
25	263	0	16
25	264	0	16
25	265	0	16
25	266	0	16
25	267	0	16
25	268	0	16
25	269	0	16
25	270	0	16
25	271	0	16
25	272	0	16
25	273	0	16
25	274	0	16
25	275	0	16
25	276	0	16
25	277	0	16
25	278	0	16
25	279	0	16
25	280	0	16
25	281	0	16
25	282	0	16
25	283	0	16
25	284	0	16
25	285	0	16
25	286	0	16
25	287	0	16
25	288	0	16
25	289	0	16
25	290	0	16
25	291	0	16
25	292	0	16
25	293	0	16
25	294	0	16
25	295	0	16
25	296	0	16
25	297	0	16
25	298	0	16
25	299	0	16
25	300	0	16
25	301	0	16
25	302	0	16
25	303	0	16
25	304	0	16
25	305	0	16
25	306	0	16
25	307	0	16
25	308	0	16
25	309	0	16
25	310	0	16
25	311	0	16
25	312	0	16
25	313	0	16
25	314	0	16
25	315	0	16
25	316	0	16
25	317	0	16
25	318	0	16
25	319	0	16
25	320	0	16
25	321	0	16
25	322	0	16
25	323	0	16
25	324	0	16
25	325	0	16
25	326	0	16
25	327	0	16
25	328	0	16
25	329	0	16
25	330	0	16
25	331	0	16
25	332	0	16
25	333	0	16
25	334	0	16
25	335	0	16
25	336	0	16
25	337	0	16
25	338	0	16
25	339	0	16
25	340	0	16
25	341	0	16
25	342	0	16
25	343	0	16
25	344	0	16
25	345	0	16
25	346	0	16
25	347	0	16
25	348	0	16
25	349	0	16
25	350	0	16
25	351	0	16
25	352	0	16
25	353	0	16
25	354	0	16
25	355	0	16
25	356	0	16
25	357	0	16
25	358	0	16
25	359	0	16
25	360	0	16
25	361	0	16
25	362	0	16
25	363	0	16
25	364	0	16
25	365	0	16
25	366	0	16
25	367	0	16
25	368	0	16
25	369	0	16
25	370	0	16
25	371	0	16
25	372	0	16
25	373	0	16
25	374	0	16
25	375	0	16
25	376	0	16
25	377	0	16
25	378	0	16
25	379	0	16
25	380	0	16
25	381	0	16
25	382	0	16
25	383	0	16
25	384	0	16
25	385	0	16
25	386	0	16
25	387	0	16
25	388	0	16
25	389	0	16
25	390	0	16
25	391	0	16
25	392	0	16
25	393	0	16
25	394	0	16
25	395	0	16
25	396	0	16
25	397	0	16
25	398	0	16
25	399	0	16
25	400	0	16
25	401	0	16
25	402	0	16
25	403	0	16
25	404	0	16
25	405	0	16
25	406	0	16
25	407	0	16
25	408	0	16
25	409	0	16
25	410	0	16
25	411	0	16
25	412	0	16
25	413	0	16
25	414	0	16
25	415	0	16
25	416	0	16
25	417	0	16
25	418	0	16
25	419	0	16
25	420	0	16
25	421	0	16
25	422	0	16
25	423	0	16
25	424	0	16
25	425	0	16
25	426	0	16
25	427	0	16
25	428	0	16
25	429	0	16
25	430	0	16
25	431	0	16
25	432	0	16
25	433	0	16
25	434	0	16
25	435	0	16
25	436	0	16
25	437	0	16
25	438	0	16
25	439	0	16
25	440	0	16
25	441	0	16
25	442	0	16
25	443	0	16
25	444	0	16
25	445	0	16
25	446	0	16
25	447	0	16
25	448	0	16
25	449	0	16
25	450	0	16
25	451	0	16
25	452	0	16
25	453	0	16
25	454	0	16
25	455	0	16
25	456	0	16
25	457	0	16
25	458	0	16
25	459	0	16
25	460	0	16
25	461	0	16
25	462	0	16
25	463	0	16
25	464	0	16
25	465	0	16
25	466	0	16
25	467	0	16
25	468	0	16
25	469	0	16
25	470	0	16
25	471	0	16
25	472	0	16
25	473	0	16
25	474	0	16
25	475	0	16
25	476	0	16
25	477	0	16
25	478	0	16
25	479	0	16
25	480	0	16
25	481	0	16
25	482	0	16
25	483	0	16
25	484	0	16
25	485	0	16
25	486	0	16
25	487	0	16
25	488	0	16
25	489	0	16
25	490	0	16
25	491	0	16
25	492	0	16
25	493	0	16
25	494	0	16
25	495	0	16
25	496	0	16
25	497	0	16
25	498	0	16
25	499	0	16
25	500	0	16
25	501	0	16
25	502	0	16
25	503	0	16
25	504	0	16
25	505	0	16
25	506	0	16
25	507	0	16
25	508	0	16
25	509	0	16
25	510	0	16
25	511	0	16
25	512	0	16
25	513	0	16
25	514	0	16
25	515	0	16
25	516	0	16
25	517	0	16
25	518	0	16
25	519	0	16
25	520	0	16
25	521	0	16
25	522	0	16
25	523	0	16
25	524	0	16
25	525	0	16
25	526	0	16
25	527	0	16
25	528	0	16
25	529	0	16
25	530	0	16
25	531	0	16
25	532	0	16
25	533	0	16
25	534	0	16
25	535	0	16
25	536	0	16
25	537	0	16
25	538	0	16
25	539	0	16
25	540	0	16
25	541	0	16
25	542	0	16
25	543	0	16
25	544	0	16
25	545	0	16
25	546	0	16
25	547	0	16
25	548	0	16
25	549	0	16
25	550	0	16
25	551	0	16
25	552	0	16
25	553	0	16
25	554	0	16
25	555	0	16
25	556	0	16
25	557	0	16
25	558	0	16
25	559	0	16
25	560	0	16
25	561	0	16
25	562	0	16
25	563	0	16
25	564	0	16
25	565	0	16
25	566	0	16
25	567	0	16
25	568	0	16
25	569	0	16
25	570	0	16
25	571	0	16
25	572	0	16
25	573	0	16
25	574	0	16
25	575	0	16
25	576	0	16
25	577	0	16
25	578	0	16
25	579	0	16
25	580	0	16
25	581	0	16
25	582	0	16
25	583	0	16
25	584	0	16
25	585	0	16
25	586	0	16
25	587	0	16
25	588	0	16
25	589	0	16
25	590	0	16
25	591	0	16
25	592	0	16
25	593	0	16
25	594	0	16
25	595	0	16
25	596	0	16
25	597	0	16
25	598	0	16
25	599	0	16
38	10	0	10
25	601	0	16
25	602	0	16
25	603	0	16
25	604	0	16
25	605	0	16
25	606	0	16
25	607	0	16
25	608	0	16
25	609	0	16
25	610	0	16
25	611	0	16
25	612	0	16
25	613	0	16
25	614	0	16
25	615	0	16
38	11	0	10
25	617	0	16
25	618	0	16
25	619	0	16
25	620	0	16
25	621	0	16
25	622	0	16
25	623	0	16
25	624	0	16
25	625	0	16
25	626	0	16
25	627	0	16
25	628	0	16
25	629	0	16
25	630	0	16
25	631	0	16
25	632	0	16
25	633	0	16
25	634	0	16
25	635	0	16
25	636	0	16
25	637	0	16
25	638	0	16
25	639	0	16
25	640	0	16
25	641	0	16
25	642	0	16
25	643	0	16
25	644	0	16
25	645	0	16
25	646	0	16
25	647	0	16
25	648	0	16
25	649	0	16
25	650	0	16
25	651	0	16
25	652	0	16
25	653	0	16
25	654	0	16
25	655	0	16
25	656	0	16
25	657	0	16
25	658	0	16
25	659	0	16
25	660	0	16
25	661	0	16
25	662	0	16
25	663	0	16
25	664	0	16
25	665	0	16
25	666	0	16
25	667	0	16
25	668	0	16
25	669	0	16
25	670	0	16
25	671	0	16
25	672	0	16
25	673	0	16
25	674	0	16
25	675	0	16
25	676	0	16
25	677	0	16
25	678	0	16
25	679	0	16
25	680	0	16
25	681	0	16
25	682	0	16
25	683	0	16
25	684	0	16
25	685	0	16
25	686	0	16
25	687	0	16
25	688	0	16
25	689	0	16
25	690	0	16
25	691	0	16
25	692	0	16
25	693	0	16
25	694	0	16
25	695	0	16
25	696	0	16
25	697	0	16
25	698	0	16
25	699	0	16
25	700	0	16
25	701	0	16
25	702	0	16
25	703	0	16
25	704	0	16
25	705	0	16
25	706	0	16
25	707	0	16
25	708	0	16
25	709	0	16
25	710	0	16
25	711	0	16
25	712	0	16
25	713	0	16
25	714	0	16
25	715	0	16
25	716	0	16
25	717	0	16
25	718	0	16
25	719	0	16
25	720	0	16
25	721	0	16
25	722	0	16
25	723	0	16
25	724	0	16
25	725	0	16
25	726	0	16
25	727	0	16
25	728	0	16
25	729	0	16
25	730	0	16
25	731	0	16
25	732	0	16
25	733	0	16
25	734	0	16
25	735	0	16
25	736	0	16
25	737	0	16
25	738	0	16
25	739	0	16
25	740	0	16
25	741	0	16
25	742	0	16
25	743	0	16
25	744	0	16
25	745	0	16
25	746	0	16
25	747	0	16
25	748	0	16
25	749	0	16
25	750	0	16
25	751	0	16
25	752	0	16
25	753	0	16
25	754	0	16
25	755	0	16
25	756	0	16
25	757	0	16
25	758	0	16
25	759	0	16
25	760	0	16
25	761	0	16
25	762	0	16
25	763	0	16
25	764	0	16
25	765	0	16
25	766	0	16
25	767	0	16
25	768	0	16
25	769	0	16
25	771	0	16
25	772	0	16
25	773	0	16
25	775	0	16
25	777	0	16
25	778	0	16
25	781	0	16
25	782	0	16
25	784	0	16
25	785	0	16
25	787	0	16
25	788	0	16
25	789	0	16
25	790	0	16
25	791	0	16
25	793	0	16
25	796	0	16
25	800	0	16
25	802	0	16
25	803	0	16
25	804	0	16
25	805	0	16
25	808	0	16
38	12	0	10
38	13	0	10
38	14	0	10
38	15	0	10
38	16	0	10
38	17	0	10
26	1	0	5
26	2	0	5
26	3	0	5
26	4	0	5
26	5	0	5
26	6	0	5
26	7	0	5
26	8	0	5
26	9	0	5
26	10	0	5
26	11	0	5
26	12	0	5
26	13	0	5
26	14	0	5
26	15	0	5
26	16	0	5
26	17	0	5
26	18	0	5
26	19	0	5
26	20	0	5
26	21	0	5
26	22	0	5
26	23	0	5
26	24	0	5
26	25	0	5
26	26	0	5
26	27	0	5
26	28	0	5
26	29	0	5
26	30	0	5
26	31	0	5
26	32	0	5
26	33	0	5
26	34	0	5
26	35	0	5
26	36	0	5
26	37	0	5
26	38	0	5
26	39	0	5
26	40	0	5
26	41	0	5
26	42	0	5
26	43	0	5
26	44	0	5
26	45	0	5
26	46	0	5
26	47	0	5
26	48	0	5
26	49	0	5
26	50	0	5
26	51	0	5
26	52	0	5
26	53	0	5
26	54	0	5
26	55	0	5
26	56	0	5
26	57	0	5
26	58	0	5
26	59	0	5
26	60	0	5
26	61	0	5
26	62	0	5
26	63	0	5
26	64	0	5
26	65	0	5
26	66	0	5
26	67	0	5
26	68	0	5
26	69	0	5
26	70	0	5
26	71	0	5
26	72	0	5
26	73	0	5
26	74	0	5
26	75	0	5
26	76	0	5
26	77	0	5
26	78	0	5
26	79	0	5
26	80	0	5
26	81	0	5
26	82	0	5
26	83	0	5
26	84	0	5
26	85	0	5
26	86	0	5
26	87	0	5
26	88	0	5
26	89	0	5
26	90	0	5
26	91	0	5
26	92	0	5
26	93	0	5
26	94	0	5
26	95	0	5
26	96	0	5
26	97	0	5
26	98	0	5
26	99	0	5
26	100	0	5
26	101	0	5
26	102	0	5
26	103	0	5
26	104	0	5
26	105	0	5
26	106	0	5
26	107	0	5
26	108	0	5
26	109	0	5
26	110	0	5
26	111	0	5
26	112	0	5
26	113	0	5
26	114	0	5
26	115	0	5
26	116	0	5
26	117	0	5
26	118	0	5
26	119	0	5
26	120	0	5
26	121	0	5
26	122	0	5
26	123	0	5
26	124	0	5
26	125	0	5
26	126	0	5
26	127	0	5
26	128	0	5
26	129	0	5
26	130	0	5
26	131	0	5
26	132	0	5
26	133	0	5
26	134	0	5
26	135	0	5
26	136	0	5
26	137	0	5
26	138	0	5
26	139	0	5
26	140	0	5
26	141	0	5
26	142	0	5
26	143	0	5
26	144	0	5
26	145	0	5
26	146	0	5
26	147	0	5
26	148	0	5
26	149	0	5
26	150	0	5
26	151	0	5
26	152	0	5
26	153	0	5
26	154	0	5
26	155	0	5
26	156	0	5
26	157	0	5
26	158	0	5
26	159	0	5
26	160	0	5
26	161	0	5
26	162	0	5
26	163	0	5
26	164	0	5
26	165	0	5
26	166	0	5
26	167	0	5
26	168	0	5
26	169	0	5
26	170	0	5
26	171	0	5
26	172	0	5
26	173	0	5
26	174	0	5
26	175	0	5
26	176	0	5
26	177	0	5
26	178	0	5
26	179	0	5
26	180	0	5
26	181	0	5
26	182	0	5
26	183	0	5
26	184	0	5
26	185	0	5
26	186	0	5
26	187	0	5
26	188	0	5
26	189	0	5
26	190	0	5
26	191	0	5
26	192	0	5
26	193	0	5
26	194	0	5
26	195	0	5
26	196	0	5
26	197	0	5
26	198	0	5
26	199	0	5
26	200	0	5
26	201	0	5
26	202	0	5
26	203	0	5
26	204	0	5
26	205	0	5
26	206	0	5
26	207	0	5
26	208	0	5
26	209	0	5
26	210	0	5
26	211	0	5
26	212	0	5
26	213	0	5
26	214	0	5
26	215	0	5
26	216	0	5
26	217	0	5
26	218	0	5
26	219	0	5
26	220	0	5
26	221	0	5
26	222	0	5
26	223	0	5
26	224	0	5
26	225	0	5
26	226	0	5
26	227	0	5
26	228	0	5
26	229	0	5
26	230	0	5
26	231	0	5
26	232	0	5
26	233	0	5
26	234	0	5
26	235	0	5
26	236	0	5
26	237	0	5
26	238	0	5
26	239	0	5
26	240	0	5
26	241	0	5
26	242	0	5
26	243	0	5
26	244	0	5
26	245	0	5
26	246	0	5
26	247	0	5
26	248	0	5
26	249	0	5
26	250	0	5
26	251	0	5
26	252	0	5
26	253	0	5
26	254	0	5
26	255	0	5
26	256	0	5
26	257	0	5
26	258	0	5
26	259	0	5
26	260	0	5
26	261	0	5
26	262	0	5
26	263	0	5
26	264	0	5
26	265	0	5
26	266	0	5
26	267	0	5
26	268	0	5
26	269	0	5
26	270	0	5
26	271	0	5
26	272	0	5
26	273	0	5
26	274	0	5
26	275	0	5
26	276	0	5
26	277	0	5
26	278	0	5
26	279	0	5
26	280	0	5
26	281	0	5
26	282	0	5
26	283	0	5
26	284	0	5
26	285	0	5
26	286	0	5
26	287	0	5
26	288	0	5
26	289	0	5
26	290	0	5
26	291	0	5
26	292	0	5
26	293	0	5
26	294	0	5
26	295	0	5
26	296	0	5
26	297	0	5
26	298	0	5
26	299	0	5
26	300	0	5
26	301	0	5
26	302	0	5
26	303	0	5
26	304	0	5
26	305	0	5
26	306	0	5
26	307	0	5
26	308	0	5
26	309	0	5
26	310	0	5
26	311	0	5
26	312	0	5
26	313	0	5
26	314	0	5
26	315	0	5
26	316	0	5
26	317	0	5
26	318	0	5
26	319	0	5
26	320	0	5
26	321	0	5
26	322	0	5
26	323	0	5
26	324	0	5
26	325	0	5
26	326	0	5
26	327	0	5
26	328	0	5
26	329	0	5
26	330	0	5
26	331	0	5
26	332	0	5
26	333	0	5
26	334	0	5
26	335	0	5
26	336	0	5
26	337	0	5
26	338	0	5
26	339	0	5
26	340	0	5
26	341	0	5
26	342	0	5
26	343	0	5
26	344	0	5
26	345	0	5
26	346	0	5
26	347	0	5
26	348	0	5
26	349	0	5
26	350	0	5
26	351	0	5
26	352	0	5
26	353	0	5
26	354	0	5
26	355	0	5
26	356	0	5
26	357	0	5
26	358	0	5
26	359	0	5
26	360	0	5
26	361	0	5
26	362	0	5
26	363	0	5
26	364	0	5
26	365	0	5
26	366	0	5
26	367	0	5
26	368	0	5
26	369	0	5
26	370	0	5
26	371	0	5
26	372	0	5
26	373	0	5
26	374	0	5
26	375	0	5
26	376	0	5
26	377	0	5
26	378	0	5
26	379	0	5
26	380	0	5
26	381	0	5
26	382	0	5
26	383	0	5
26	384	0	5
26	385	0	5
26	386	0	5
26	387	0	5
26	388	0	5
26	389	0	5
26	390	0	5
26	391	0	5
26	392	0	5
26	393	0	5
26	394	0	5
26	395	0	5
26	396	0	5
26	397	0	5
26	398	0	5
26	399	0	5
26	400	0	5
26	401	0	5
26	402	0	5
26	403	0	5
26	404	0	5
26	405	0	5
26	406	0	5
26	407	0	5
26	408	0	5
26	409	0	5
26	410	0	5
26	411	0	5
26	412	0	5
26	413	0	5
26	414	0	5
26	415	0	5
26	416	0	5
26	417	0	5
26	418	0	5
26	419	0	5
26	420	0	5
26	421	0	5
26	422	0	5
26	423	0	5
26	424	0	5
26	425	0	5
26	426	0	5
26	427	0	5
26	428	0	5
26	429	0	5
26	430	0	5
26	431	0	5
26	432	0	5
26	433	0	5
26	434	0	5
26	435	0	5
26	436	0	5
26	437	0	5
26	438	0	5
26	439	0	5
26	440	0	5
26	441	0	5
26	442	0	5
26	443	0	5
26	444	0	5
26	445	0	5
26	446	0	5
26	447	0	5
26	448	0	5
26	449	0	5
26	450	0	5
26	451	0	5
26	452	0	5
26	453	0	5
26	454	0	5
26	455	0	5
26	456	0	5
26	457	0	5
26	458	0	5
26	459	0	5
26	460	0	5
26	461	0	5
26	462	0	5
26	463	0	5
26	464	0	5
26	465	0	5
26	466	0	5
26	467	0	5
26	468	0	5
26	469	0	5
26	470	0	5
26	471	0	5
26	472	0	5
26	473	0	5
26	474	0	5
26	475	0	5
26	476	0	5
26	477	0	5
26	478	0	5
26	479	0	5
26	480	0	5
26	481	0	5
26	482	0	5
26	483	0	5
26	484	0	5
26	485	0	5
26	486	0	5
26	487	0	5
26	488	0	5
26	489	0	5
26	490	0	5
26	491	0	5
26	492	0	5
26	493	0	5
26	494	0	5
26	495	0	5
26	496	0	5
26	497	0	5
26	498	0	5
26	499	0	5
26	500	0	5
26	501	0	5
26	502	0	5
26	503	0	5
26	504	0	5
26	505	0	5
26	506	0	5
26	507	0	5
26	508	0	5
26	509	0	5
26	510	0	5
26	511	0	5
26	512	0	5
26	513	0	5
26	514	0	5
26	515	0	5
26	516	0	5
26	517	0	5
26	518	0	5
26	519	0	5
26	520	0	5
26	521	0	5
26	522	0	5
26	523	0	5
26	524	0	5
26	525	0	5
26	526	0	5
26	527	0	5
26	528	0	5
26	529	0	5
26	530	0	5
26	531	0	5
26	532	0	5
26	533	0	5
26	534	0	5
26	535	0	5
26	536	0	5
26	537	0	5
26	538	0	5
26	539	0	5
26	540	0	5
26	541	0	5
26	542	0	5
26	543	0	5
26	544	0	5
26	545	0	5
26	546	0	5
26	547	0	5
26	548	0	5
26	549	0	5
26	550	0	5
26	551	0	5
26	552	0	5
26	553	0	5
26	554	0	5
26	555	0	5
26	556	0	5
26	557	0	5
26	558	0	5
26	559	0	5
26	560	0	5
26	561	0	5
26	562	0	5
26	563	0	5
26	564	0	5
26	565	0	5
26	566	0	5
26	567	0	5
26	568	0	5
26	569	0	5
26	570	0	5
26	571	0	5
26	572	0	5
26	573	0	5
26	574	0	5
26	575	0	5
26	576	0	5
26	577	0	5
26	578	0	5
26	579	0	5
26	580	0	5
26	581	0	5
26	582	0	5
26	583	0	5
26	584	0	5
26	585	0	5
26	586	0	5
26	587	0	5
26	588	0	5
26	589	0	5
26	590	0	5
26	591	0	5
26	592	0	5
26	593	0	5
26	594	0	5
26	595	0	5
26	596	0	5
26	597	0	5
26	598	0	5
26	599	0	5
26	600	0	5
26	601	0	5
26	602	0	5
26	603	0	5
26	604	0	5
26	605	0	5
26	606	0	5
26	607	0	5
26	608	0	5
26	609	0	5
26	610	0	5
26	611	0	5
26	612	0	5
26	613	0	5
26	614	0	5
26	615	0	5
26	616	0	5
26	617	0	5
26	618	0	5
26	619	0	5
26	620	0	5
26	621	0	5
26	622	0	5
26	623	0	5
26	624	0	5
26	625	0	5
26	626	0	5
26	627	0	5
26	628	0	5
26	629	0	5
26	630	0	5
26	631	0	5
26	632	0	5
26	633	0	5
26	634	0	5
26	635	0	5
26	636	0	5
26	637	0	5
26	638	0	5
26	639	0	5
26	640	0	5
26	641	0	5
26	642	0	5
26	643	0	5
26	644	0	5
26	645	0	5
26	646	0	5
26	647	0	5
26	648	0	5
26	649	0	5
26	650	0	5
26	651	0	5
26	652	0	5
26	653	0	5
26	654	0	5
26	655	0	5
26	656	0	5
26	657	0	5
26	658	0	5
26	659	0	5
26	660	0	5
26	661	0	5
26	662	0	5
26	663	0	5
26	664	0	5
26	665	0	5
26	666	0	5
26	667	0	5
26	668	0	5
26	669	0	5
26	670	0	5
26	671	0	5
26	672	0	5
26	673	0	5
26	674	0	5
26	675	0	5
26	676	0	5
26	677	0	5
26	678	0	5
26	679	0	5
26	680	0	5
26	681	0	5
26	682	0	5
26	683	0	5
26	684	0	5
26	685	0	5
26	686	0	5
26	687	0	5
26	688	0	5
26	689	0	5
26	690	0	5
26	691	0	5
26	692	0	5
26	693	0	5
26	694	0	5
26	695	0	5
26	696	0	5
26	697	0	5
26	698	0	5
26	699	0	5
26	700	0	5
26	701	0	5
26	702	0	5
26	703	0	5
26	704	0	5
26	705	0	5
26	706	0	5
26	707	0	5
26	708	0	5
26	709	0	5
26	710	0	5
26	711	0	5
26	712	0	5
26	713	0	5
26	714	0	5
26	715	0	5
26	716	0	5
26	717	0	5
26	718	0	5
26	719	0	5
26	720	0	5
26	721	0	5
26	722	0	5
26	723	0	5
26	724	0	5
26	725	0	5
26	726	0	5
26	727	0	5
26	728	0	5
26	729	0	5
26	730	0	5
26	731	0	5
26	732	0	5
26	733	0	5
26	734	0	5
26	735	0	5
26	736	0	5
26	737	0	5
26	738	0	5
26	739	0	5
26	740	0	5
26	741	0	5
26	742	0	5
26	743	0	5
26	744	0	5
26	745	0	5
26	746	0	5
26	747	0	5
26	748	0	5
26	749	0	5
26	750	0	5
26	751	0	5
26	752	0	5
26	753	0	5
26	754	0	5
26	755	0	5
26	756	0	5
26	757	0	5
26	758	0	5
26	759	0	5
26	760	0	5
26	761	0	5
26	762	0	5
26	763	0	5
26	764	0	5
26	765	0	5
26	766	0	5
26	767	0	5
26	768	0	5
26	769	0	5
26	771	0	5
26	772	0	5
26	773	0	5
26	775	0	5
26	777	0	5
26	778	0	5
26	781	0	5
26	782	0	5
26	784	0	5
26	785	0	5
26	787	0	5
26	788	0	5
26	789	0	5
26	790	0	5
26	791	0	5
26	793	0	5
26	796	0	5
26	800	0	5
26	802	0	5
26	803	0	5
26	804	0	5
26	805	0	5
26	808	0	5
27	1	0	5
27	2	0	5
27	3	0	5
27	4	0	5
27	5	0	5
27	6	0	5
27	7	0	5
27	8	0	5
27	9	0	5
27	10	0	5
27	11	0	5
27	12	0	5
27	13	0	5
27	14	0	5
27	15	0	5
27	16	0	5
27	17	0	5
27	18	0	5
27	19	0	5
27	20	0	5
27	21	0	5
27	22	0	5
27	23	0	5
27	24	0	5
27	25	0	5
27	26	0	5
27	27	0	5
27	28	0	5
27	29	0	5
27	30	0	5
27	31	0	5
27	32	0	5
27	33	0	5
27	34	0	5
27	35	0	5
27	36	0	5
27	37	0	5
27	38	0	5
27	39	0	5
27	40	0	5
27	41	0	5
27	42	0	5
27	43	0	5
27	44	0	5
27	45	0	5
27	46	0	5
27	47	0	5
27	48	0	5
27	49	0	5
27	50	0	5
27	51	0	5
27	52	0	5
27	53	0	5
27	54	0	5
27	55	0	5
27	56	0	5
27	57	0	5
27	58	0	5
27	59	0	5
27	60	0	5
27	61	0	5
27	62	0	5
27	63	0	5
27	64	0	5
27	65	0	5
27	66	0	5
27	67	0	5
27	68	0	5
27	69	0	5
27	70	0	5
27	71	0	5
27	72	0	5
27	73	0	5
27	74	0	5
27	75	0	5
27	76	0	5
27	77	0	5
27	78	0	5
27	79	0	5
27	80	0	5
27	81	0	5
27	82	0	5
27	83	0	5
27	84	0	5
27	85	0	5
27	86	0	5
27	87	0	5
27	88	0	5
27	89	0	5
27	90	0	5
27	91	0	5
27	92	0	5
27	93	0	5
27	94	0	5
27	95	0	5
27	96	0	5
27	97	0	5
27	98	0	5
27	99	0	5
27	100	0	5
27	101	0	5
27	102	0	5
27	103	0	5
27	104	0	5
27	105	0	5
27	106	0	5
27	107	0	5
27	108	0	5
27	109	0	5
27	110	0	5
27	111	0	5
27	112	0	5
27	113	0	5
27	114	0	5
27	115	0	5
27	116	0	5
27	117	0	5
27	118	0	5
27	119	0	5
27	120	0	5
27	121	0	5
27	122	0	5
27	123	0	5
27	124	0	5
27	125	0	5
27	126	0	5
27	127	0	5
27	128	0	5
27	129	0	5
27	130	0	5
27	131	0	5
27	132	0	5
27	133	0	5
27	134	0	5
27	135	0	5
27	136	0	5
27	137	0	5
27	138	0	5
27	139	0	5
27	140	0	5
27	141	0	5
27	142	0	5
27	143	0	5
27	144	0	5
27	145	0	5
27	146	0	5
27	147	0	5
27	148	0	5
27	149	0	5
27	150	0	5
27	151	0	5
27	152	0	5
27	153	0	5
27	154	0	5
27	155	0	5
27	156	0	5
27	157	0	5
27	158	0	5
27	159	0	5
27	160	0	5
27	161	0	5
27	162	0	5
27	163	0	5
27	164	0	5
27	165	0	5
27	166	0	5
27	167	0	5
27	168	0	5
27	169	0	5
27	170	0	5
27	171	0	5
27	172	0	5
27	173	0	5
27	174	0	5
27	175	0	5
27	176	0	5
27	177	0	5
27	178	0	5
27	179	0	5
27	180	0	5
27	181	0	5
27	182	0	5
27	183	0	5
27	184	0	5
27	185	0	5
27	186	0	5
27	187	0	5
27	188	0	5
27	189	0	5
27	190	0	5
27	191	0	5
27	192	0	5
27	193	0	5
27	194	0	5
27	195	0	5
27	196	0	5
27	197	0	5
27	198	0	5
27	199	0	5
27	200	0	5
27	201	0	5
27	202	0	5
27	203	0	5
27	204	0	5
27	205	0	5
27	206	0	5
27	207	0	5
27	208	0	5
27	209	0	5
27	210	0	5
27	211	0	5
27	212	0	5
27	213	0	5
27	214	0	5
27	215	0	5
27	216	0	5
27	217	0	5
27	218	0	5
27	219	0	5
27	220	0	5
27	221	0	5
27	222	0	5
27	223	0	5
27	224	0	5
27	225	0	5
27	226	0	5
27	227	0	5
27	228	0	5
27	229	0	5
27	230	0	5
27	231	0	5
27	232	0	5
27	233	0	5
27	234	0	5
27	235	0	5
27	236	0	5
27	237	0	5
27	238	0	5
27	239	0	5
27	240	0	5
27	241	0	5
27	242	0	5
27	243	0	5
27	244	0	5
27	245	0	5
27	246	0	5
27	247	0	5
27	248	0	5
27	249	0	5
27	250	0	5
27	251	0	5
27	252	0	5
27	253	0	5
27	254	0	5
27	255	0	5
27	256	0	5
27	257	0	5
27	258	0	5
27	259	0	5
27	260	0	5
27	261	0	5
27	262	0	5
27	263	0	5
27	264	0	5
27	265	0	5
27	266	0	5
27	267	0	5
27	268	0	5
27	269	0	5
27	270	0	5
27	271	0	5
27	272	0	5
27	273	0	5
27	274	0	5
27	275	0	5
27	276	0	5
27	277	0	5
27	278	0	5
27	279	0	5
27	280	0	5
27	281	0	5
27	282	0	5
27	283	0	5
27	284	0	5
27	285	0	5
27	286	0	5
27	287	0	5
27	288	0	5
27	289	0	5
27	290	0	5
27	291	0	5
27	292	0	5
27	293	0	5
27	294	0	5
27	295	0	5
27	296	0	5
27	297	0	5
27	298	0	5
27	299	0	5
27	300	0	5
27	301	0	5
27	302	0	5
27	303	0	5
27	304	0	5
27	305	0	5
27	306	0	5
27	307	0	5
27	308	0	5
27	309	0	5
27	310	0	5
27	311	0	5
27	312	0	5
27	313	0	5
27	314	0	5
27	315	0	5
27	316	0	5
27	317	0	5
27	318	0	5
27	319	0	5
27	320	0	5
27	321	0	5
27	322	0	5
27	323	0	5
27	324	0	5
27	325	0	5
27	326	0	5
27	327	0	5
27	328	0	5
27	329	0	5
27	330	0	5
27	331	0	5
27	332	0	5
27	333	0	5
27	334	0	5
27	335	0	5
27	336	0	5
27	337	0	5
27	338	0	5
27	339	0	5
27	340	0	5
27	341	0	5
27	342	0	5
27	343	0	5
27	344	0	5
27	345	0	5
27	346	0	5
27	347	0	5
27	348	0	5
27	349	0	5
27	350	0	5
27	351	0	5
27	352	0	5
27	353	0	5
27	354	0	5
27	355	0	5
27	356	0	5
27	357	0	5
27	358	0	5
27	359	0	5
27	360	0	5
27	361	0	5
27	362	0	5
27	363	0	5
27	364	0	5
27	365	0	5
27	366	0	5
27	367	0	5
27	368	0	5
27	369	0	5
27	370	0	5
27	371	0	5
27	372	0	5
27	373	0	5
27	374	0	5
27	375	0	5
27	376	0	5
27	377	0	5
27	378	0	5
27	379	0	5
27	380	0	5
27	381	0	5
27	382	0	5
27	383	0	5
27	384	0	5
27	385	0	5
27	386	0	5
27	387	0	5
27	388	0	5
27	389	0	5
27	390	0	5
27	391	0	5
27	392	0	5
27	393	0	5
27	394	0	5
27	395	0	5
27	396	0	5
27	397	0	5
27	398	0	5
27	399	0	5
27	400	0	5
27	401	0	5
27	402	0	5
27	403	0	5
27	404	0	5
27	405	0	5
27	406	0	5
27	407	0	5
27	408	0	5
27	409	0	5
27	410	0	5
27	411	0	5
27	412	0	5
27	413	0	5
27	414	0	5
27	415	0	5
27	416	0	5
27	417	0	5
27	418	0	5
27	419	0	5
27	420	0	5
27	421	0	5
27	422	0	5
27	423	0	5
27	424	0	5
27	425	0	5
27	426	0	5
27	427	0	5
27	428	0	5
27	429	0	5
27	430	0	5
27	431	0	5
27	432	0	5
27	433	0	5
27	434	0	5
27	435	0	5
27	436	0	5
27	437	0	5
27	438	0	5
27	439	0	5
27	440	0	5
27	441	0	5
27	442	0	5
27	443	0	5
27	444	0	5
27	445	0	5
27	446	0	5
27	447	0	5
27	448	0	5
27	449	0	5
27	450	0	5
27	451	0	5
27	452	0	5
27	453	0	5
27	454	0	5
27	455	0	5
27	456	0	5
27	457	0	5
27	458	0	5
27	459	0	5
27	460	0	5
27	461	0	5
27	462	0	5
27	463	0	5
27	464	0	5
27	465	0	5
27	466	0	5
27	467	0	5
27	468	0	5
27	469	0	5
27	470	0	5
27	471	0	5
27	472	0	5
27	473	0	5
27	474	0	5
27	475	0	5
27	476	0	5
27	477	0	5
27	478	0	5
27	479	0	5
27	480	0	5
27	481	0	5
27	482	0	5
27	483	0	5
27	484	0	5
27	485	0	5
27	486	0	5
27	487	0	5
27	488	0	5
27	489	0	5
27	490	0	5
27	491	0	5
27	492	0	5
27	493	0	5
27	494	0	5
27	495	0	5
27	496	0	5
27	497	0	5
27	498	0	5
27	499	0	5
27	500	0	5
27	501	0	5
27	502	0	5
27	503	0	5
27	504	0	5
27	505	0	5
27	506	0	5
27	507	0	5
27	508	0	5
27	509	0	5
27	510	0	5
27	511	0	5
27	512	0	5
27	513	0	5
27	514	0	5
27	515	0	5
27	516	0	5
27	517	0	5
27	518	0	5
27	519	0	5
27	520	0	5
27	521	0	5
27	522	0	5
27	523	0	5
27	524	0	5
27	525	0	5
27	526	0	5
27	527	0	5
27	528	0	5
27	529	0	5
27	530	0	5
27	531	0	5
27	532	0	5
27	533	0	5
27	534	0	5
27	535	0	5
27	536	0	5
27	537	0	5
27	538	0	5
27	539	0	5
27	540	0	5
27	541	0	5
27	542	0	5
27	543	0	5
27	544	0	5
27	545	0	5
27	546	0	5
27	547	0	5
27	548	0	5
27	549	0	5
27	550	0	5
27	551	0	5
27	552	0	5
27	553	0	5
27	554	0	5
27	555	0	5
27	556	0	5
27	557	0	5
27	558	0	5
27	559	0	5
27	560	0	5
27	561	0	5
27	562	0	5
27	563	0	5
27	564	0	5
27	565	0	5
27	566	0	5
27	567	0	5
27	568	0	5
27	569	0	5
27	570	0	5
27	571	0	5
27	572	0	5
27	573	0	5
27	574	0	5
27	575	0	5
27	576	0	5
27	577	0	5
27	578	0	5
27	579	0	5
27	580	0	5
27	581	0	5
27	582	0	5
27	583	0	5
27	584	0	5
27	585	0	5
27	586	0	5
27	587	0	5
27	588	0	5
27	589	0	5
27	590	0	5
27	591	0	5
27	592	0	5
27	593	0	5
27	594	0	5
27	595	0	5
27	596	0	5
27	597	0	5
27	598	0	5
27	599	0	5
27	600	0	5
27	601	0	5
27	602	0	5
27	603	0	5
27	604	0	5
27	605	0	5
27	606	0	5
27	607	0	5
27	608	0	5
27	609	0	5
27	610	0	5
27	611	0	5
27	612	0	5
27	613	0	5
27	614	0	5
27	615	0	5
27	616	0	5
27	617	0	5
27	618	0	5
27	619	0	5
27	620	0	5
27	621	0	5
27	622	0	5
27	623	0	5
27	624	0	5
27	625	0	5
27	626	0	5
27	627	0	5
27	628	0	5
27	629	0	5
27	630	0	5
27	631	0	5
27	632	0	5
27	633	0	5
27	634	0	5
27	635	0	5
27	636	0	5
27	637	0	5
27	638	0	5
27	639	0	5
27	640	0	5
27	641	0	5
27	642	0	5
27	643	0	5
27	644	0	5
27	645	0	5
27	646	0	5
27	647	0	5
27	648	0	5
27	649	0	5
27	650	0	5
27	651	0	5
27	652	0	5
27	653	0	5
27	654	0	5
27	655	0	5
27	656	0	5
27	657	0	5
27	658	0	5
27	659	0	5
27	660	0	5
27	661	0	5
27	662	0	5
27	663	0	5
27	664	0	5
27	665	0	5
27	666	0	5
27	667	0	5
27	668	0	5
27	669	0	5
27	670	0	5
27	671	0	5
27	672	0	5
27	673	0	5
27	674	0	5
27	675	0	5
27	676	0	5
27	677	0	5
27	678	0	5
27	679	0	5
27	680	0	5
27	681	0	5
27	682	0	5
27	683	0	5
27	684	0	5
27	685	0	5
27	686	0	5
27	687	0	5
27	688	0	5
27	689	0	5
27	690	0	5
27	691	0	5
27	692	0	5
27	693	0	5
27	694	0	5
27	695	0	5
27	696	0	5
27	697	0	5
27	698	0	5
27	699	0	5
27	700	0	5
27	701	0	5
27	702	0	5
27	703	0	5
27	704	0	5
27	705	0	5
27	706	0	5
27	707	0	5
27	708	0	5
27	709	0	5
27	710	0	5
27	711	0	5
27	712	0	5
27	713	0	5
27	714	0	5
27	715	0	5
27	716	0	5
27	717	0	5
27	718	0	5
27	719	0	5
27	720	0	5
27	721	0	5
27	722	0	5
27	723	0	5
27	724	0	5
27	725	0	5
27	726	0	5
27	727	0	5
27	728	0	5
27	729	0	5
27	730	0	5
27	731	0	5
27	732	0	5
27	733	0	5
27	734	0	5
27	735	0	5
27	736	0	5
27	737	0	5
27	738	0	5
27	739	0	5
27	740	0	5
27	741	0	5
27	742	0	5
27	743	0	5
27	744	0	5
27	745	0	5
27	746	0	5
27	747	0	5
27	748	0	5
27	749	0	5
27	750	0	5
27	751	0	5
27	752	0	5
27	753	0	5
27	754	0	5
27	755	0	5
27	756	0	5
27	757	0	5
27	758	0	5
27	759	0	5
27	760	0	5
27	761	0	5
27	762	0	5
27	763	0	5
27	764	0	5
27	765	0	5
27	766	0	5
27	767	0	5
27	768	0	5
27	769	0	5
27	771	0	5
27	772	0	5
27	773	0	5
27	775	0	5
27	777	0	5
27	778	0	5
27	781	0	5
27	782	0	5
27	784	0	5
27	785	0	5
27	787	0	5
27	788	0	5
27	789	0	5
27	790	0	5
27	791	0	5
27	793	0	5
27	796	0	5
27	800	0	5
27	802	0	5
27	803	0	5
27	804	0	5
27	805	0	5
27	808	0	5
28	1	0	12
28	2	0	12
28	3	0	12
28	4	0	12
28	5	0	12
28	6	0	12
28	7	0	12
28	8	0	12
28	9	0	12
28	10	0	12
28	11	0	12
28	12	0	12
28	13	0	12
28	14	0	12
28	15	0	12
28	16	0	12
28	17	0	12
28	18	0	12
28	19	0	12
28	20	0	12
28	21	0	12
28	22	0	12
28	23	0	12
28	24	0	12
28	25	0	12
28	26	0	12
28	27	0	12
28	28	0	12
28	29	0	12
28	30	0	12
28	31	0	12
28	32	0	12
28	33	0	12
28	34	0	12
28	35	0	12
28	36	0	12
28	37	0	12
28	38	0	12
28	39	0	12
28	40	0	12
28	41	0	12
28	42	0	12
28	43	0	12
28	44	0	12
28	45	0	12
28	46	0	12
28	47	0	12
28	48	0	12
28	49	0	12
28	50	0	12
28	51	0	12
28	52	0	12
28	53	0	12
28	54	0	12
28	55	0	12
28	56	0	12
28	57	0	12
28	58	0	12
28	59	0	12
28	60	0	12
28	61	0	12
28	62	0	12
28	63	0	12
28	64	0	12
28	65	0	12
28	66	0	12
28	67	0	12
28	68	0	12
28	69	0	12
28	70	0	12
28	71	0	12
28	72	0	12
28	73	0	12
28	74	0	12
28	75	0	12
28	76	0	12
28	77	0	12
28	78	0	12
28	79	0	12
28	80	0	12
28	81	0	12
28	82	0	12
28	83	0	12
28	84	0	12
28	85	0	12
28	86	0	12
28	87	0	12
28	88	0	12
28	89	0	12
28	90	0	12
28	91	0	12
28	92	0	12
28	93	0	12
28	94	0	12
28	95	0	12
28	96	0	12
28	97	0	12
28	98	0	12
28	99	0	12
28	100	0	12
28	101	0	12
28	102	0	12
28	103	0	12
28	104	0	12
28	105	0	12
28	106	0	12
28	107	0	12
28	108	0	12
28	109	0	12
28	110	0	12
28	111	0	12
28	112	0	12
28	113	0	12
28	114	0	12
28	115	0	12
28	116	0	12
28	117	0	12
28	118	0	12
28	119	0	12
28	120	0	12
28	121	0	12
28	122	0	12
28	123	0	12
28	124	0	12
28	125	0	12
28	126	0	12
28	127	0	12
28	128	0	12
28	129	0	12
28	130	0	12
28	131	0	12
28	132	0	12
28	133	0	12
28	134	0	12
28	135	0	12
28	136	0	12
28	137	0	12
28	138	0	12
28	139	0	12
28	140	0	12
28	141	0	12
28	142	0	12
28	143	0	12
28	144	0	12
28	145	0	12
28	146	0	12
28	147	0	12
28	148	0	12
28	149	0	12
28	150	0	12
28	151	0	12
28	152	0	12
28	153	0	12
28	154	0	12
28	155	0	12
28	156	0	12
28	157	0	12
28	158	0	12
28	159	0	12
28	160	0	12
28	161	0	12
28	162	0	12
28	163	0	12
28	164	0	12
28	165	0	12
28	166	0	12
28	167	0	12
28	168	0	12
28	169	0	12
28	170	0	12
28	171	0	12
28	172	0	12
28	173	0	12
28	174	0	12
28	175	0	12
28	176	0	12
28	177	0	12
28	178	0	12
28	179	0	12
28	180	0	12
28	181	0	12
28	182	0	12
28	183	0	12
28	184	0	12
28	185	0	12
28	186	0	12
28	187	0	12
28	188	0	12
28	189	0	12
28	190	0	12
28	191	0	12
28	192	0	12
28	193	0	12
28	194	0	12
28	195	0	12
28	196	0	12
28	197	0	12
28	198	0	12
28	199	0	12
28	200	0	12
28	201	0	12
28	202	0	12
28	203	0	12
28	204	0	12
28	205	0	12
28	206	0	12
28	207	0	12
28	208	0	12
28	209	0	12
28	210	0	12
28	211	0	12
28	212	0	12
28	213	0	12
28	214	0	12
28	215	0	12
28	216	0	12
28	217	0	12
28	218	0	12
28	219	0	12
28	220	0	12
28	221	0	12
28	222	0	12
28	223	0	12
28	224	0	12
28	225	0	12
28	226	0	12
28	227	0	12
28	228	0	12
28	229	0	12
28	230	0	12
28	231	0	12
28	232	0	12
28	233	0	12
28	234	0	12
28	235	0	12
28	236	0	12
28	237	0	12
28	238	0	12
28	239	0	12
28	240	0	12
28	241	0	12
28	242	0	12
28	243	0	12
28	244	0	12
28	245	0	12
28	246	0	12
28	247	0	12
28	248	0	12
28	249	0	12
28	250	0	12
28	251	0	12
28	252	0	12
28	253	0	12
28	254	0	12
28	255	0	12
28	256	0	12
28	257	0	12
28	258	0	12
28	259	0	12
28	260	0	12
28	261	0	12
28	262	0	12
28	263	0	12
28	264	0	12
28	265	0	12
28	266	0	12
28	267	0	12
28	268	0	12
28	269	0	12
28	270	0	12
28	271	0	12
28	272	0	12
28	273	0	12
28	274	0	12
28	275	0	12
28	276	0	12
28	277	0	12
28	278	0	12
28	279	0	12
28	280	0	12
28	281	0	12
28	282	0	12
28	283	0	12
28	284	0	12
28	285	0	12
28	286	0	12
28	287	0	12
28	288	0	12
28	289	0	12
28	290	0	12
28	291	0	12
28	292	0	12
28	293	0	12
28	294	0	12
28	295	0	12
28	296	0	12
28	297	0	12
28	298	0	12
28	299	0	12
28	300	0	12
28	301	0	12
28	302	0	12
28	303	0	12
28	304	0	12
28	305	0	12
28	306	0	12
28	307	0	12
28	308	0	12
28	309	0	12
28	310	0	12
28	311	0	12
28	312	0	12
28	314	0	12
28	315	0	12
28	316	0	12
28	317	0	12
28	318	0	12
28	319	0	12
28	320	0	12
28	321	0	12
28	322	0	12
28	323	0	12
28	324	0	12
28	325	0	12
28	326	0	12
28	327	0	12
28	328	0	12
28	329	0	12
28	330	0	12
28	331	0	12
28	332	0	12
28	333	0	12
28	334	0	12
28	335	0	12
28	336	0	12
28	337	0	12
28	338	0	12
28	339	0	12
28	340	0	12
28	341	0	12
28	342	0	12
28	343	0	12
28	344	0	12
28	345	0	12
28	346	0	12
28	347	0	12
28	348	0	12
28	349	0	12
28	350	0	12
28	351	0	12
28	352	0	12
28	353	0	12
28	354	0	12
28	355	0	12
28	356	0	12
28	357	0	12
28	358	0	12
28	359	0	12
28	360	0	12
28	361	0	12
28	362	0	12
28	363	0	12
28	364	0	12
28	365	0	12
28	366	0	12
28	367	0	12
28	368	0	12
28	369	0	12
28	370	0	12
28	371	0	12
28	372	0	12
28	373	0	12
28	374	0	12
28	375	0	12
28	376	0	12
28	377	0	12
28	378	0	12
28	379	0	12
28	380	0	12
28	381	0	12
28	382	0	12
28	383	0	12
28	384	0	12
28	385	0	12
28	386	0	12
28	387	0	12
28	388	0	12
28	389	0	12
28	390	0	12
28	391	0	12
28	392	0	12
28	393	0	12
28	394	0	12
28	395	0	12
28	396	0	12
28	397	0	12
28	398	0	12
28	399	0	12
28	400	0	12
28	401	0	12
28	402	0	12
28	403	0	12
28	404	0	12
28	405	0	12
28	406	0	12
28	407	0	12
28	408	0	12
28	409	0	12
28	410	0	12
28	411	0	12
28	412	0	12
28	413	0	12
28	414	0	12
28	415	0	12
28	416	0	12
28	417	0	12
28	418	0	12
28	419	0	12
28	420	0	12
28	421	0	12
28	422	0	12
28	423	0	12
28	424	0	12
28	425	0	12
28	426	0	12
28	427	0	12
28	428	0	12
28	429	0	12
28	430	0	12
28	431	0	12
28	432	0	12
28	433	0	12
28	434	0	12
28	435	0	12
28	436	0	12
28	437	0	12
28	438	0	12
28	439	0	12
28	440	0	12
28	441	0	12
28	442	0	12
28	443	0	12
28	444	0	12
28	445	0	12
28	446	0	12
28	447	0	12
28	448	0	12
28	449	0	12
28	450	0	12
28	451	0	12
28	452	0	12
28	453	0	12
28	454	0	12
28	455	0	12
28	456	0	12
28	457	0	12
28	458	0	12
28	459	0	12
28	460	0	12
28	461	0	12
28	462	0	12
28	463	0	12
28	464	0	12
28	465	0	12
28	466	0	12
28	467	0	12
28	468	0	12
28	469	0	12
28	470	0	12
28	471	0	12
28	472	0	12
28	473	0	12
28	474	0	12
28	475	0	12
28	476	0	12
28	477	0	12
28	478	0	12
28	479	0	12
28	480	0	12
28	481	0	12
28	482	0	12
28	483	0	12
28	484	0	12
28	485	0	12
28	486	0	12
28	487	0	12
28	488	0	12
28	489	0	12
28	490	0	12
28	491	0	12
28	492	0	12
28	493	0	12
28	494	0	12
28	495	0	12
28	496	0	12
28	497	0	12
28	498	0	12
28	499	0	12
28	500	0	12
28	501	0	12
28	502	0	12
28	503	0	12
28	504	0	12
28	505	0	12
28	506	0	12
28	507	0	12
28	508	0	12
28	509	0	12
28	510	0	12
28	511	0	12
28	512	0	12
28	513	0	12
28	514	0	12
28	515	0	12
28	516	0	12
28	517	0	12
28	518	0	12
28	519	0	12
28	520	0	12
28	521	0	12
28	522	0	12
28	523	0	12
28	524	0	12
28	525	0	12
28	526	0	12
28	527	0	12
28	528	0	12
28	529	0	12
28	530	0	12
28	531	0	12
28	532	0	12
28	533	0	12
28	534	0	12
28	535	0	12
28	536	0	12
28	537	0	12
28	538	0	12
28	539	0	12
28	540	0	12
28	541	0	12
28	542	0	12
28	543	0	12
28	544	0	12
28	545	0	12
28	546	0	12
28	547	0	12
28	548	0	12
28	549	0	12
28	550	0	12
28	551	0	12
28	552	0	12
28	553	0	12
28	554	0	12
28	555	0	12
28	556	0	12
28	557	0	12
28	558	0	12
28	559	0	12
28	560	0	12
28	561	0	12
28	562	0	12
28	563	0	12
28	564	0	12
28	565	0	12
28	566	0	12
28	567	0	12
28	568	0	12
28	569	0	12
28	570	0	12
28	571	0	12
28	572	0	12
28	573	0	12
28	574	0	12
28	575	0	12
28	576	0	12
28	577	0	12
28	578	0	12
28	579	0	12
28	580	0	12
28	581	0	12
28	582	0	12
28	583	0	12
28	584	0	12
28	585	0	12
28	586	0	12
28	587	0	12
28	588	0	12
28	589	0	12
28	590	0	12
28	591	0	12
28	592	0	12
28	593	0	12
28	594	0	12
28	595	0	12
28	596	0	12
28	597	0	12
28	598	0	12
28	599	0	12
28	600	0	12
28	601	0	12
28	602	0	12
28	603	0	12
28	604	0	12
28	605	0	12
28	606	0	12
28	607	0	12
28	608	0	12
28	609	0	12
28	610	0	12
28	611	0	12
28	612	0	12
28	613	0	12
28	614	0	12
28	615	0	12
28	616	0	12
28	617	0	12
28	618	0	12
28	619	0	12
28	620	0	12
28	621	0	12
28	622	0	12
28	623	0	12
28	624	0	12
28	625	0	12
28	626	0	12
28	627	0	12
28	628	0	12
28	629	0	12
28	630	0	12
28	631	0	12
28	632	0	12
28	633	0	12
28	634	0	12
28	635	0	12
28	636	0	12
28	637	0	12
28	638	0	12
28	639	0	12
28	640	0	12
28	641	0	12
28	642	0	12
28	643	0	12
28	644	0	12
28	645	0	12
28	646	0	12
28	647	0	12
28	648	0	12
28	649	0	12
28	650	0	12
28	651	0	12
28	652	0	12
28	653	0	12
28	654	0	12
28	655	0	12
28	656	0	12
28	657	0	12
28	658	0	12
28	659	0	12
28	660	0	12
28	661	0	12
28	662	0	12
28	663	0	12
28	664	0	12
28	665	0	12
28	666	0	12
28	667	0	12
28	668	0	12
28	669	0	12
28	670	0	12
28	671	0	12
28	672	0	12
28	673	0	12
28	674	0	12
28	675	0	12
28	676	0	12
28	677	0	12
28	678	0	12
28	679	0	12
28	680	0	12
28	681	0	12
28	682	0	12
28	683	0	12
28	684	0	12
28	685	0	12
28	686	0	12
28	687	0	12
28	688	0	12
28	689	0	12
28	690	0	12
28	691	0	12
28	692	0	12
28	693	0	12
28	694	0	12
28	695	0	12
28	696	0	12
28	697	0	12
28	698	0	12
28	699	0	12
28	700	0	12
28	701	0	12
28	702	0	12
28	703	0	12
28	704	0	12
28	705	0	12
28	706	0	12
28	707	0	12
28	708	0	12
28	709	0	12
28	710	0	12
28	711	0	12
28	712	0	12
28	713	0	12
28	714	0	12
28	715	0	12
28	716	0	12
28	717	0	12
28	718	0	12
28	719	0	12
28	720	0	12
28	721	0	12
28	722	0	12
28	723	0	12
28	724	0	12
28	725	0	12
28	726	0	12
28	727	0	12
28	728	0	12
28	729	0	12
28	730	0	12
28	731	0	12
28	732	0	12
28	733	0	12
28	734	0	12
28	735	0	12
28	736	0	12
28	737	0	12
28	738	0	12
28	739	0	12
28	740	0	12
28	741	0	12
28	742	0	12
28	743	0	12
28	744	0	12
28	745	0	12
28	746	0	12
28	747	0	12
28	748	0	12
28	749	0	12
28	750	0	12
28	751	0	12
28	752	0	12
28	753	0	12
28	754	0	12
28	755	0	12
28	756	0	12
28	757	0	12
28	758	0	12
28	759	0	12
28	760	0	12
28	761	0	12
28	762	0	12
28	763	0	12
28	764	0	12
28	765	0	12
28	766	0	12
28	767	0	12
28	768	0	12
28	769	0	12
28	771	0	12
28	772	0	12
28	773	0	12
28	775	0	12
28	777	0	12
28	778	0	12
28	781	0	12
28	782	0	12
28	784	0	12
28	785	0	12
28	787	0	12
28	788	0	12
28	789	0	12
28	790	0	12
28	791	0	12
28	793	0	12
28	796	0	12
28	800	0	12
28	802	0	12
28	803	0	12
28	804	0	12
28	805	0	12
28	808	0	12
29	1	0	6
29	2	0	6
29	3	0	6
29	4	0	6
29	5	0	6
29	6	0	6
29	7	0	6
29	8	0	6
29	9	0	6
29	10	0	6
29	11	0	6
29	12	0	6
29	13	0	6
29	14	0	6
29	15	0	6
29	16	0	6
29	17	0	6
29	18	0	6
29	19	0	6
29	20	0	6
29	21	0	6
29	22	0	6
29	23	0	6
29	24	0	6
29	25	0	6
29	26	0	6
29	27	0	6
29	28	0	6
29	29	0	6
29	30	0	6
29	31	0	6
29	32	0	6
29	33	0	6
29	34	0	6
29	35	0	6
29	36	0	6
29	37	0	6
29	38	0	6
29	39	0	6
29	40	0	6
29	41	0	6
29	42	0	6
29	43	0	6
29	44	0	6
29	45	0	6
29	46	0	6
29	47	0	6
29	48	0	6
29	49	0	6
29	50	0	6
29	51	0	6
29	52	0	6
29	53	0	6
29	54	0	6
29	55	0	6
29	56	0	6
29	57	0	6
29	58	0	6
29	59	0	6
29	60	0	6
29	61	0	6
29	62	0	6
29	63	0	6
29	64	0	6
29	65	0	6
29	66	0	6
29	67	0	6
29	68	0	6
29	69	0	6
29	70	0	6
29	71	0	6
29	72	0	6
29	73	0	6
29	74	0	6
29	75	0	6
29	76	0	6
29	77	0	6
29	78	0	6
29	79	0	6
29	80	0	6
29	81	0	6
29	82	0	6
29	83	0	6
29	84	0	6
29	85	0	6
29	86	0	6
29	87	0	6
29	88	0	6
29	89	0	6
29	90	0	6
29	91	0	6
29	92	0	6
29	93	0	6
29	94	0	6
29	95	0	6
29	96	0	6
29	97	0	6
29	98	0	6
29	99	0	6
29	100	0	6
29	101	0	6
29	102	0	6
29	103	0	6
29	104	0	6
29	105	0	6
29	106	0	6
29	107	0	6
29	108	0	6
29	109	0	6
29	110	0	6
29	111	0	6
29	112	0	6
29	113	0	6
29	114	0	6
29	115	0	6
29	116	0	6
29	117	0	6
29	118	0	6
29	119	0	6
29	120	0	6
29	121	0	6
29	122	0	6
29	123	0	6
29	124	0	6
29	125	0	6
29	126	0	6
29	127	0	6
29	128	0	6
29	129	0	6
29	130	0	6
29	131	0	6
29	132	0	6
29	133	0	6
29	134	0	6
29	135	0	6
29	136	0	6
29	137	0	6
29	138	0	6
29	139	0	6
29	140	0	6
29	141	0	6
29	142	0	6
29	143	0	6
29	144	0	6
29	145	0	6
29	146	0	6
29	147	0	6
29	148	0	6
29	149	0	6
29	150	0	6
29	151	0	6
29	152	0	6
29	153	0	6
29	154	0	6
29	155	0	6
29	156	0	6
29	157	0	6
29	158	0	6
29	159	0	6
29	160	0	6
29	161	0	6
29	162	0	6
29	163	0	6
29	164	0	6
29	165	0	6
29	166	0	6
29	167	0	6
29	168	0	6
29	169	0	6
29	170	0	6
29	171	0	6
29	172	0	6
29	173	0	6
29	174	0	6
29	175	0	6
29	176	0	6
29	177	0	6
29	178	0	6
29	179	0	6
29	180	0	6
29	181	0	6
29	182	0	6
29	183	0	6
29	184	0	6
29	185	0	6
29	186	0	6
29	187	0	6
29	188	0	6
29	189	0	6
29	190	0	6
29	191	0	6
29	192	0	6
29	193	0	6
29	194	0	6
29	195	0	6
29	196	0	6
29	197	0	6
29	198	0	6
29	199	0	6
29	200	0	6
29	201	0	6
29	202	0	6
29	203	0	6
29	204	0	6
29	205	0	6
29	206	0	6
29	207	0	6
29	208	0	6
29	209	0	6
29	210	0	6
29	211	0	6
29	212	0	6
29	213	0	6
29	214	0	6
29	215	0	6
29	216	0	6
29	217	0	6
29	218	0	6
29	219	0	6
29	220	0	6
29	221	0	6
29	222	0	6
29	223	0	6
29	224	0	6
29	225	0	6
29	226	0	6
29	227	0	6
29	228	0	6
29	229	0	6
29	230	0	6
29	231	0	6
29	232	0	6
29	233	0	6
29	234	0	6
29	235	0	6
29	236	0	6
29	237	0	6
29	238	0	6
29	239	0	6
29	240	0	6
29	241	0	6
29	242	0	6
29	243	0	6
29	244	0	6
29	245	0	6
29	246	0	6
29	247	0	6
29	248	0	6
29	249	0	6
29	250	0	6
29	251	0	6
29	252	0	6
29	253	0	6
29	254	0	6
29	255	0	6
29	256	0	6
29	257	0	6
29	258	0	6
29	259	0	6
29	260	0	6
29	261	0	6
29	262	0	6
29	263	0	6
29	264	0	6
29	265	0	6
29	266	0	6
29	267	0	6
29	268	0	6
29	269	0	6
29	270	0	6
29	271	0	6
29	272	0	6
29	273	0	6
29	274	0	6
29	275	0	6
29	276	0	6
29	277	0	6
29	278	0	6
29	279	0	6
29	280	0	6
29	281	0	6
29	282	0	6
29	283	0	6
29	284	0	6
29	285	0	6
29	286	0	6
29	287	0	6
29	288	0	6
29	289	0	6
29	290	0	6
29	291	0	6
29	292	0	6
29	293	0	6
29	294	0	6
29	295	0	6
29	296	0	6
29	297	0	6
29	298	0	6
29	299	0	6
29	300	0	6
29	301	0	6
29	302	0	6
29	303	0	6
29	304	0	6
29	305	0	6
29	306	0	6
29	307	0	6
29	308	0	6
29	309	0	6
29	310	0	6
29	311	0	6
29	312	0	6
29	313	0	6
29	314	0	6
29	315	0	6
29	316	0	6
29	317	0	6
29	318	0	6
29	319	0	6
29	320	0	6
29	321	0	6
29	322	0	6
29	323	0	6
29	324	0	6
29	325	0	6
29	326	0	6
29	327	0	6
29	328	0	6
29	329	0	6
29	330	0	6
29	331	0	6
29	332	0	6
29	333	0	6
29	334	0	6
29	335	0	6
29	336	0	6
29	337	0	6
29	338	0	6
29	339	0	6
29	340	0	6
29	341	0	6
29	342	0	6
29	343	0	6
29	344	0	6
29	345	0	6
29	346	0	6
29	347	0	6
29	348	0	6
29	349	0	6
29	350	0	6
29	351	0	6
29	352	0	6
29	353	0	6
29	354	0	6
29	355	0	6
29	356	0	6
29	357	0	6
29	358	0	6
29	359	0	6
29	360	0	6
29	361	0	6
29	362	0	6
29	363	0	6
29	364	0	6
29	365	0	6
29	366	0	6
29	367	0	6
29	368	0	6
29	369	0	6
29	370	0	6
29	371	0	6
29	372	0	6
29	373	0	6
29	374	0	6
29	375	0	6
29	376	0	6
29	377	0	6
29	378	0	6
29	379	0	6
29	380	0	6
29	381	0	6
29	382	0	6
29	383	0	6
29	384	0	6
29	385	0	6
29	386	0	6
29	387	0	6
29	388	0	6
29	389	0	6
29	390	0	6
29	391	0	6
29	392	0	6
29	393	0	6
29	394	0	6
29	395	0	6
29	396	0	6
29	397	0	6
29	398	0	6
29	399	0	6
29	400	0	6
29	401	0	6
29	402	0	6
29	403	0	6
29	404	0	6
29	405	0	6
29	406	0	6
29	407	0	6
29	408	0	6
29	409	0	6
29	410	0	6
29	411	0	6
29	412	0	6
29	413	0	6
29	414	0	6
29	415	0	6
29	416	0	6
29	417	0	6
29	418	0	6
29	419	0	6
29	420	0	6
29	421	0	6
29	422	0	6
29	423	0	6
29	424	0	6
29	425	0	6
29	426	0	6
29	427	0	6
29	428	0	6
29	429	0	6
29	430	0	6
29	431	0	6
29	432	0	6
29	433	0	6
29	434	0	6
29	435	0	6
29	436	0	6
29	437	0	6
29	438	0	6
29	439	0	6
29	440	0	6
29	441	0	6
29	442	0	6
29	443	0	6
29	444	0	6
29	445	0	6
29	446	0	6
29	447	0	6
29	448	0	6
29	449	0	6
29	450	0	6
29	451	0	6
29	452	0	6
29	453	0	6
29	454	0	6
29	455	0	6
29	456	0	6
29	457	0	6
29	458	0	6
29	459	0	6
29	460	0	6
29	461	0	6
29	462	0	6
29	463	0	6
29	464	0	6
29	465	0	6
29	466	0	6
29	467	0	6
29	468	0	6
29	469	0	6
29	470	0	6
29	471	0	6
29	472	0	6
29	473	0	6
29	474	0	6
29	475	0	6
29	476	0	6
29	477	0	6
29	478	0	6
29	479	0	6
29	480	0	6
29	481	0	6
29	482	0	6
29	483	0	6
29	484	0	6
29	485	0	6
29	486	0	6
29	487	0	6
29	488	0	6
29	489	0	6
29	490	0	6
29	491	0	6
29	492	0	6
29	493	0	6
29	494	0	6
29	495	0	6
29	496	0	6
29	497	0	6
29	498	0	6
29	499	0	6
29	500	0	6
29	501	0	6
29	502	0	6
29	503	0	6
29	504	0	6
29	505	0	6
29	506	0	6
29	507	0	6
29	508	0	6
29	509	0	6
29	510	0	6
29	511	0	6
29	512	0	6
29	513	0	6
29	514	0	6
29	515	0	6
29	516	0	6
29	517	0	6
29	518	0	6
29	519	0	6
29	520	0	6
29	521	0	6
29	522	0	6
29	523	0	6
29	524	0	6
29	525	0	6
29	526	0	6
29	527	0	6
29	528	0	6
29	529	0	6
29	530	0	6
29	531	0	6
29	532	0	6
29	533	0	6
29	534	0	6
29	535	0	6
29	536	0	6
29	537	0	6
29	538	0	6
29	539	0	6
29	540	0	6
29	541	0	6
29	542	0	6
29	543	0	6
29	544	0	6
29	545	0	6
29	546	0	6
29	547	0	6
29	548	0	6
29	549	0	6
29	550	0	6
29	551	0	6
29	552	0	6
29	553	0	6
29	554	0	6
29	555	0	6
29	556	0	6
29	557	0	6
29	558	0	6
29	559	0	6
29	560	0	6
29	561	0	6
29	562	0	6
29	563	0	6
29	564	0	6
29	565	0	6
29	566	0	6
29	567	0	6
29	568	0	6
29	569	0	6
29	570	0	6
29	571	0	6
29	572	0	6
29	573	0	6
29	574	0	6
29	575	0	6
29	576	0	6
29	577	0	6
29	578	0	6
29	579	0	6
29	580	0	6
29	581	0	6
29	582	0	6
29	583	0	6
29	584	0	6
29	585	0	6
29	586	0	6
29	587	0	6
29	588	0	6
29	589	0	6
29	590	0	6
29	591	0	6
29	592	0	6
29	593	0	6
29	594	0	6
29	595	0	6
29	596	0	6
29	597	0	6
29	598	0	6
29	599	0	6
29	600	0	6
29	601	0	6
29	602	0	6
29	603	0	6
29	604	0	6
29	605	0	6
29	606	0	6
29	607	0	6
29	608	0	6
29	609	0	6
29	610	0	6
29	611	0	6
29	612	0	6
29	613	0	6
29	614	0	6
29	615	0	6
29	616	0	6
29	617	0	6
29	618	0	6
29	619	0	6
29	620	0	6
29	621	0	6
29	622	0	6
29	623	0	6
29	624	0	6
29	625	0	6
29	626	0	6
29	627	0	6
29	628	0	6
29	629	0	6
29	630	0	6
29	631	0	6
29	632	0	6
29	633	0	6
29	634	0	6
29	635	0	6
29	636	0	6
29	637	0	6
29	638	0	6
29	639	0	6
29	640	0	6
29	641	0	6
29	642	0	6
29	643	0	6
29	644	0	6
29	645	0	6
29	646	0	6
29	647	0	6
29	648	0	6
29	649	0	6
29	650	0	6
29	651	0	6
29	652	0	6
29	653	0	6
29	654	0	6
29	655	0	6
29	656	0	6
29	657	0	6
29	658	0	6
29	659	0	6
29	660	0	6
29	661	0	6
29	662	0	6
29	663	0	6
29	664	0	6
29	665	0	6
29	666	0	6
29	667	0	6
29	668	0	6
29	669	0	6
29	670	0	6
29	671	0	6
29	672	0	6
29	673	0	6
29	674	0	6
29	675	0	6
29	676	0	6
29	677	0	6
29	678	0	6
29	679	0	6
29	680	0	6
29	681	0	6
29	682	0	6
29	683	0	6
29	684	0	6
29	685	0	6
29	686	0	6
29	687	0	6
29	688	0	6
29	689	0	6
29	690	0	6
29	691	0	6
29	692	0	6
29	693	0	6
29	694	0	6
29	695	0	6
29	696	0	6
29	697	0	6
29	698	0	6
29	699	0	6
29	700	0	6
29	701	0	6
29	702	0	6
29	703	0	6
29	704	0	6
29	705	0	6
29	706	0	6
29	707	0	6
29	708	0	6
29	709	0	6
29	710	0	6
29	711	0	6
29	712	0	6
29	713	0	6
29	714	0	6
29	715	0	6
29	716	0	6
29	717	0	6
29	718	0	6
29	719	0	6
29	720	0	6
29	721	0	6
29	722	0	6
29	723	0	6
29	724	0	6
29	725	0	6
29	726	0	6
29	727	0	6
29	728	0	6
29	729	0	6
29	730	0	6
29	731	0	6
29	732	0	6
29	733	0	6
29	734	0	6
29	735	0	6
29	736	0	6
29	737	0	6
29	738	0	6
29	739	0	6
29	740	0	6
29	741	0	6
29	742	0	6
29	743	0	6
29	744	0	6
29	745	0	6
29	746	0	6
29	747	0	6
29	748	0	6
29	749	0	6
29	750	0	6
29	751	0	6
29	752	0	6
29	753	0	6
29	754	0	6
29	755	0	6
29	756	0	6
29	757	0	6
29	758	0	6
29	759	0	6
29	760	0	6
29	761	0	6
29	762	0	6
29	763	0	6
29	764	0	6
29	765	0	6
29	766	0	6
29	767	0	6
29	768	0	6
29	769	0	6
29	771	0	6
29	772	0	6
29	773	0	6
29	775	0	6
29	777	0	6
29	778	0	6
29	781	0	6
29	782	0	6
29	784	0	6
29	785	0	6
29	787	0	6
29	788	0	6
29	789	0	6
29	790	0	6
29	791	0	6
29	793	0	6
29	796	0	6
29	800	0	6
29	802	0	6
29	803	0	6
29	804	0	6
29	805	0	6
29	808	0	6
30	1	0	16
30	2	0	16
30	3	0	16
30	4	0	16
30	5	0	16
30	6	0	16
30	7	0	16
30	8	0	16
30	9	0	16
30	10	0	16
30	11	0	16
30	12	0	16
30	13	0	16
30	14	0	16
30	15	0	16
30	16	0	16
30	17	0	16
30	18	0	16
30	19	0	16
30	20	0	16
30	21	0	16
30	22	0	16
30	23	0	16
30	24	0	16
30	25	0	16
30	26	0	16
30	27	0	16
30	28	0	16
30	29	0	16
30	30	0	16
30	31	0	16
30	32	0	16
30	33	0	16
30	34	0	16
30	35	0	16
30	36	0	16
30	37	0	16
30	38	0	16
30	39	0	16
30	40	0	16
30	41	0	16
30	42	0	16
30	43	0	16
30	44	0	16
30	45	0	16
30	46	0	16
30	47	0	16
30	48	0	16
30	49	0	16
30	50	0	16
30	51	0	16
30	52	0	16
30	53	0	16
30	54	0	16
30	55	0	16
30	56	0	16
30	57	0	16
30	58	0	16
30	59	0	16
30	60	0	16
30	61	0	16
30	62	0	16
30	63	0	16
30	64	0	16
30	65	0	16
30	66	0	16
30	67	0	16
30	68	0	16
30	69	0	16
30	70	0	16
30	71	0	16
30	72	0	16
30	73	0	16
30	74	0	16
30	75	0	16
30	76	0	16
30	77	0	16
30	78	0	16
30	79	0	16
30	80	0	16
30	81	0	16
30	82	0	16
30	83	0	16
30	84	0	16
30	85	0	16
30	86	0	16
30	87	0	16
30	88	0	16
30	89	0	16
30	90	0	16
30	91	0	16
30	92	0	16
30	93	0	16
30	94	0	16
30	95	0	16
30	96	0	16
30	97	0	16
30	98	0	16
30	99	0	16
30	100	0	16
30	101	0	16
30	102	0	16
30	103	0	16
30	104	0	16
30	105	0	16
30	106	0	16
30	107	0	16
30	108	0	16
30	109	0	16
30	110	0	16
30	111	0	16
30	112	0	16
30	113	0	16
30	114	0	16
30	115	0	16
30	116	0	16
30	117	0	16
30	118	0	16
30	119	0	16
30	120	0	16
30	121	0	16
30	122	0	16
30	123	0	16
30	124	0	16
30	125	0	16
30	126	0	16
30	127	0	16
30	128	0	16
30	129	0	16
30	130	0	16
30	131	0	16
30	132	0	16
30	133	0	16
30	134	0	16
30	135	0	16
30	136	0	16
30	137	0	16
30	138	0	16
30	139	0	16
30	140	0	16
30	141	0	16
30	142	0	16
30	143	0	16
30	144	0	16
30	145	0	16
30	146	0	16
30	147	0	16
30	148	0	16
30	149	0	16
30	150	0	16
30	151	0	16
30	152	0	16
30	153	0	16
30	154	0	16
30	155	0	16
30	156	0	16
30	157	0	16
30	158	0	16
30	159	0	16
30	160	0	16
30	161	0	16
30	162	0	16
30	163	0	16
30	164	0	16
30	165	0	16
30	166	0	16
30	167	0	16
30	168	0	16
30	169	0	16
30	170	0	16
30	171	0	16
30	172	0	16
30	173	0	16
30	174	0	16
30	175	0	16
30	176	0	16
30	177	0	16
30	178	0	16
30	179	0	16
30	180	0	16
30	181	0	16
30	182	0	16
30	183	0	16
30	184	0	16
30	185	0	16
30	186	0	16
30	187	0	16
30	188	0	16
30	189	0	16
30	190	0	16
30	191	0	16
30	192	0	16
30	193	0	16
30	194	0	16
30	195	0	16
30	196	0	16
30	197	0	16
30	198	0	16
30	199	0	16
30	200	0	16
30	201	0	16
30	202	0	16
30	203	0	16
30	204	0	16
30	205	0	16
30	206	0	16
30	207	0	16
30	208	0	16
30	209	0	16
30	210	0	16
30	211	0	16
30	212	0	16
30	213	0	16
30	214	0	16
30	215	0	16
30	216	0	16
30	217	0	16
30	218	0	16
30	219	0	16
30	220	0	16
30	221	0	16
30	222	0	16
30	223	0	16
30	224	0	16
30	225	0	16
30	226	0	16
30	227	0	16
30	228	0	16
30	229	0	16
30	230	0	16
30	231	0	16
30	232	0	16
30	233	0	16
30	234	0	16
30	235	0	16
30	236	0	16
30	237	0	16
30	238	0	16
30	239	0	16
30	240	0	16
30	241	0	16
30	242	0	16
30	243	0	16
30	244	0	16
30	245	0	16
30	246	0	16
30	247	0	16
30	248	0	16
30	249	0	16
30	250	0	16
30	251	0	16
30	252	0	16
30	253	0	16
30	254	0	16
30	255	0	16
30	256	0	16
30	257	0	16
30	258	0	16
30	259	0	16
30	260	0	16
30	261	0	16
30	262	0	16
30	263	0	16
30	264	0	16
30	265	0	16
30	266	0	16
30	267	0	16
30	268	0	16
30	269	0	16
30	270	0	16
30	271	0	16
30	272	0	16
30	273	0	16
30	274	0	16
30	275	0	16
30	276	0	16
30	277	0	16
30	278	0	16
30	279	0	16
30	280	0	16
30	281	0	16
30	282	0	16
30	283	0	16
30	284	0	16
30	285	0	16
30	286	0	16
30	287	0	16
30	288	0	16
30	289	0	16
30	290	0	16
30	291	0	16
30	292	0	16
30	293	0	16
30	294	0	16
30	295	0	16
30	296	0	16
30	297	0	16
30	298	0	16
30	299	0	16
30	300	0	16
30	301	0	16
30	302	0	16
30	303	0	16
30	304	0	16
30	305	0	16
30	306	0	16
30	307	0	16
30	308	0	16
30	309	0	16
30	310	0	16
30	311	0	16
30	312	0	16
30	313	0	16
30	314	0	16
30	315	0	16
30	316	0	16
30	317	0	16
30	318	0	16
30	319	0	16
30	320	0	16
30	321	0	16
30	322	0	16
30	323	0	16
30	324	0	16
30	325	0	16
30	326	0	16
30	327	0	16
30	328	0	16
30	329	0	16
30	330	0	16
30	331	0	16
30	332	0	16
30	333	0	16
30	334	0	16
30	335	0	16
30	336	0	16
30	337	0	16
30	338	0	16
30	339	0	16
30	340	0	16
30	341	0	16
30	342	0	16
30	343	0	16
30	344	0	16
30	345	0	16
30	346	0	16
30	347	0	16
30	348	0	16
30	349	0	16
30	350	0	16
30	351	0	16
30	352	0	16
30	353	0	16
30	354	0	16
30	355	0	16
30	356	0	16
30	357	0	16
30	358	0	16
30	359	0	16
30	360	0	16
30	361	0	16
30	362	0	16
30	363	0	16
30	364	0	16
30	365	0	16
30	366	0	16
30	367	0	16
30	368	0	16
30	369	0	16
30	370	0	16
30	371	0	16
30	372	0	16
30	373	0	16
30	374	0	16
30	375	0	16
30	376	0	16
30	377	0	16
30	378	0	16
30	379	0	16
30	380	0	16
30	381	0	16
30	382	0	16
30	383	0	16
30	384	0	16
30	385	0	16
30	386	0	16
30	387	0	16
30	388	0	16
30	389	0	16
30	390	0	16
30	391	0	16
30	392	0	16
30	393	0	16
30	394	0	16
30	395	0	16
30	396	0	16
30	397	0	16
30	398	0	16
30	399	0	16
30	400	0	16
30	401	0	16
30	402	0	16
30	403	0	16
30	404	0	16
30	405	0	16
30	406	0	16
30	407	0	16
30	408	0	16
30	409	0	16
30	410	0	16
30	411	0	16
30	412	0	16
30	413	0	16
30	414	0	16
30	415	0	16
30	416	0	16
30	417	0	16
30	418	0	16
30	419	0	16
30	420	0	16
30	421	0	16
30	422	0	16
30	423	0	16
30	424	0	16
30	425	0	16
30	426	0	16
30	427	0	16
30	428	0	16
30	429	0	16
30	430	0	16
30	431	0	16
30	432	0	16
30	433	0	16
30	434	0	16
30	435	0	16
30	436	0	16
30	437	0	16
30	438	0	16
30	439	0	16
30	440	0	16
30	441	0	16
30	442	0	16
30	443	0	16
30	444	0	16
30	445	0	16
30	446	0	16
30	447	0	16
30	448	0	16
30	449	0	16
30	450	0	16
30	451	0	16
30	452	0	16
30	453	0	16
30	454	0	16
30	455	0	16
30	456	0	16
30	457	0	16
30	458	0	16
30	459	0	16
30	460	0	16
30	461	0	16
30	462	0	16
30	463	0	16
30	464	0	16
30	465	0	16
30	466	0	16
30	467	0	16
30	468	0	16
30	469	0	16
30	470	0	16
30	471	0	16
30	472	0	16
30	473	0	16
30	474	0	16
30	475	0	16
30	476	0	16
30	477	0	16
30	478	0	16
30	479	0	16
30	480	0	16
30	481	0	16
30	482	0	16
30	483	0	16
30	484	0	16
30	485	0	16
30	486	0	16
30	487	0	16
30	488	0	16
30	489	0	16
30	490	0	16
30	491	0	16
30	492	0	16
30	493	0	16
30	494	0	16
30	495	0	16
30	496	0	16
30	497	0	16
30	498	0	16
30	499	0	16
30	500	0	16
30	501	0	16
30	502	0	16
30	503	0	16
30	504	0	16
30	505	0	16
30	506	0	16
30	507	0	16
30	508	0	16
30	509	0	16
30	510	0	16
30	511	0	16
30	512	0	16
30	513	0	16
30	514	0	16
30	515	0	16
30	516	0	16
30	517	0	16
30	518	0	16
30	519	0	16
30	520	0	16
30	521	0	16
30	522	0	16
30	523	0	16
30	524	0	16
30	525	0	16
30	526	0	16
30	527	0	16
30	528	0	16
30	529	0	16
30	530	0	16
30	531	0	16
30	532	0	16
30	533	0	16
30	534	0	16
30	535	0	16
30	536	0	16
30	537	0	16
30	538	0	16
30	539	0	16
30	540	0	16
30	541	0	16
30	542	0	16
30	543	0	16
30	544	0	16
30	545	0	16
30	546	0	16
30	547	0	16
30	548	0	16
30	549	0	16
30	550	0	16
30	551	0	16
30	552	0	16
30	553	0	16
30	554	0	16
30	555	0	16
30	556	0	16
30	557	0	16
30	558	0	16
30	559	0	16
30	560	0	16
30	561	0	16
30	562	0	16
30	563	0	16
30	564	0	16
30	565	0	16
30	566	0	16
30	567	0	16
30	568	0	16
30	569	0	16
30	570	0	16
30	571	0	16
30	572	0	16
30	573	0	16
30	574	0	16
30	575	0	16
30	576	0	16
30	577	0	16
30	578	0	16
30	579	0	16
30	580	0	16
30	581	0	16
30	582	0	16
30	583	0	16
30	584	0	16
30	585	0	16
30	586	0	16
30	587	0	16
30	588	0	16
30	589	0	16
30	590	0	16
30	591	0	16
30	592	0	16
30	593	0	16
30	594	0	16
30	595	0	16
30	596	0	16
30	597	0	16
30	598	0	16
30	599	0	16
30	600	0	16
30	601	0	16
30	602	0	16
30	603	0	16
30	604	0	16
30	605	0	16
30	606	0	16
30	607	0	16
30	608	0	16
30	609	0	16
30	610	0	16
30	611	0	16
30	612	0	16
30	613	0	16
30	614	0	16
30	615	0	16
30	616	0	16
30	617	0	16
30	618	0	16
30	619	0	16
30	620	0	16
30	621	0	16
30	622	0	16
30	623	0	16
30	624	0	16
30	625	0	16
30	626	0	16
30	627	0	16
30	628	0	16
30	629	0	16
30	630	0	16
30	631	0	16
30	632	0	16
30	633	0	16
30	634	0	16
30	635	0	16
30	636	0	16
30	637	0	16
30	638	0	16
30	639	0	16
30	640	0	16
30	641	0	16
30	642	0	16
30	643	0	16
30	644	0	16
30	645	0	16
30	646	0	16
30	647	0	16
30	648	0	16
30	649	0	16
30	650	0	16
30	651	0	16
30	652	0	16
30	653	0	16
30	654	0	16
30	655	0	16
30	656	0	16
30	657	0	16
30	658	0	16
30	659	0	16
30	660	0	16
30	661	0	16
30	662	0	16
30	663	0	16
30	664	0	16
30	665	0	16
30	666	0	16
30	667	0	16
30	668	0	16
30	669	0	16
30	670	0	16
30	671	0	16
30	672	0	16
30	673	0	16
30	674	0	16
30	675	0	16
30	676	0	16
30	677	0	16
30	678	0	16
30	679	0	16
30	680	0	16
30	681	0	16
30	682	0	16
30	683	0	16
30	684	0	16
30	685	0	16
30	686	0	16
30	687	0	16
30	688	0	16
30	689	0	16
30	690	0	16
30	691	0	16
30	692	0	16
30	693	0	16
30	694	0	16
30	695	0	16
30	696	0	16
30	697	0	16
30	698	0	16
30	699	0	16
30	700	0	16
30	701	0	16
30	702	0	16
30	703	0	16
30	704	0	16
30	705	0	16
30	706	0	16
30	707	0	16
30	708	0	16
30	709	0	16
30	710	0	16
30	711	0	16
30	712	0	16
30	713	0	16
30	714	0	16
30	715	0	16
30	716	0	16
30	717	0	16
30	718	0	16
30	719	0	16
30	720	0	16
30	721	0	16
30	722	0	16
30	723	0	16
30	724	0	16
30	725	0	16
30	726	0	16
30	727	0	16
30	728	0	16
30	729	0	16
30	730	0	16
30	731	0	16
30	732	0	16
30	733	0	16
30	734	0	16
30	735	0	16
30	736	0	16
30	737	0	16
30	738	0	16
30	739	0	16
30	740	0	16
30	741	0	16
30	742	0	16
30	743	0	16
30	744	0	16
30	745	0	16
30	746	0	16
30	747	0	16
30	748	0	16
30	749	0	16
30	750	0	16
30	751	0	16
30	752	0	16
30	753	0	16
30	754	0	16
30	755	0	16
30	756	0	16
30	757	0	16
30	758	0	16
30	759	0	16
30	760	0	16
30	761	0	16
30	762	0	16
30	763	0	16
30	764	0	16
30	765	0	16
30	766	0	16
30	767	0	16
30	768	0	16
30	769	0	16
30	771	0	16
30	772	0	16
30	773	0	16
30	775	0	16
30	777	0	16
30	778	0	16
30	781	0	16
30	782	0	16
30	784	0	16
30	785	0	16
30	787	0	16
30	788	0	16
30	789	0	16
30	790	0	16
30	791	0	16
30	793	0	16
30	796	0	16
30	800	0	16
30	802	0	16
30	803	0	16
30	804	0	16
30	805	0	16
30	808	0	16
31	1	0	11
31	2	0	11
31	3	0	11
31	4	0	11
31	5	0	11
31	6	0	11
31	7	0	11
31	8	0	11
31	9	0	11
31	10	0	11
31	11	0	11
31	12	0	11
31	13	0	11
31	14	0	11
31	15	0	11
31	16	0	11
31	17	0	11
31	18	0	11
31	19	0	11
31	20	0	11
31	21	0	11
31	22	0	11
31	23	0	11
31	24	0	11
31	25	0	11
31	26	0	11
31	27	0	11
31	28	0	11
31	29	0	11
31	30	0	11
31	31	0	11
31	32	0	11
31	33	0	11
31	34	0	11
31	35	0	11
31	36	0	11
31	37	0	11
31	38	0	11
31	39	0	11
31	40	0	11
31	41	0	11
31	42	0	11
31	43	0	11
31	44	0	11
31	45	0	11
31	46	0	11
31	47	0	11
31	48	0	11
31	49	0	11
31	50	0	11
31	51	0	11
31	52	0	11
31	53	0	11
31	54	0	11
31	55	0	11
31	56	0	11
31	57	0	11
31	58	0	11
31	59	0	11
31	60	0	11
31	61	0	11
31	62	0	11
31	63	0	11
31	64	0	11
31	65	0	11
31	66	0	11
31	67	0	11
31	68	0	11
31	69	0	11
31	70	0	11
31	71	0	11
31	72	0	11
31	73	0	11
31	74	0	11
31	75	0	11
31	76	0	11
31	77	0	11
31	78	0	11
31	79	0	11
31	80	0	11
31	81	0	11
31	82	0	11
31	83	0	11
31	84	0	11
31	85	0	11
31	86	0	11
31	87	0	11
31	88	0	11
31	89	0	11
31	90	0	11
31	91	0	11
31	92	0	11
31	93	0	11
31	94	0	11
31	95	0	11
31	96	0	11
31	97	0	11
31	98	0	11
31	99	0	11
31	100	0	11
31	101	0	11
31	102	0	11
31	103	0	11
31	104	0	11
31	105	0	11
31	106	0	11
31	107	0	11
31	108	0	11
31	109	0	11
31	110	0	11
31	111	0	11
31	112	0	11
31	113	0	11
31	114	0	11
31	115	0	11
31	116	0	11
31	117	0	11
31	118	0	11
31	119	0	11
31	120	0	11
31	121	0	11
31	122	0	11
31	123	0	11
31	124	0	11
31	125	0	11
31	126	0	11
31	127	0	11
31	128	0	11
31	129	0	11
31	130	0	11
31	131	0	11
31	132	0	11
31	133	0	11
31	134	0	11
31	135	0	11
31	136	0	11
31	137	0	11
31	138	0	11
31	139	0	11
31	140	0	11
31	141	0	11
31	142	0	11
31	143	0	11
31	144	0	11
31	145	0	11
31	146	0	11
31	147	0	11
31	148	0	11
31	149	0	11
31	150	0	11
31	151	0	11
31	152	0	11
31	153	0	11
31	154	0	11
31	155	0	11
31	156	0	11
31	157	0	11
31	158	0	11
31	159	0	11
31	160	0	11
31	161	0	11
31	162	0	11
31	163	0	11
31	164	0	11
31	165	0	11
31	166	0	11
31	167	0	11
31	168	0	11
31	169	0	11
31	170	0	11
31	171	0	11
31	172	0	11
31	173	0	11
31	174	0	11
31	175	0	11
31	176	0	11
31	177	0	11
31	178	0	11
31	179	0	11
31	180	0	11
31	181	0	11
31	182	0	11
31	183	0	11
31	184	0	11
31	185	0	11
31	186	0	11
31	187	0	11
31	188	0	11
31	189	0	11
31	190	0	11
31	191	0	11
31	192	0	11
31	193	0	11
31	194	0	11
31	195	0	11
31	196	0	11
31	197	0	11
31	198	0	11
31	199	0	11
31	200	0	11
31	201	0	11
31	202	0	11
31	203	0	11
31	204	0	11
31	205	0	11
31	206	0	11
31	207	0	11
31	208	0	11
31	209	0	11
31	210	0	11
31	211	0	11
31	212	0	11
31	213	0	11
31	214	0	11
31	215	0	11
31	216	0	11
31	217	0	11
31	218	0	11
31	219	0	11
31	220	0	11
31	221	0	11
31	222	0	11
31	223	0	11
31	224	0	11
31	225	0	11
31	226	0	11
31	227	0	11
31	228	0	11
31	229	0	11
31	230	0	11
31	231	0	11
31	232	0	11
31	233	0	11
31	234	0	11
31	235	0	11
31	236	0	11
31	237	0	11
31	238	0	11
31	239	0	11
31	240	0	11
31	241	0	11
31	242	0	11
31	243	0	11
31	244	0	11
31	245	0	11
31	246	0	11
31	247	0	11
31	248	0	11
31	249	0	11
31	250	0	11
31	251	0	11
31	252	0	11
31	253	0	11
31	254	0	11
31	255	0	11
31	256	0	11
31	257	0	11
31	258	0	11
31	259	0	11
31	260	0	11
31	261	0	11
31	262	0	11
31	263	0	11
31	264	0	11
31	265	0	11
31	266	0	11
31	267	0	11
31	268	0	11
31	269	0	11
31	270	0	11
31	271	0	11
31	272	0	11
31	273	0	11
31	274	0	11
31	275	0	11
31	276	0	11
31	277	0	11
31	278	0	11
31	279	0	11
31	280	0	11
31	281	0	11
31	282	0	11
31	283	0	11
31	284	0	11
31	285	0	11
31	286	0	11
31	287	0	11
31	288	0	11
31	289	0	11
31	290	0	11
31	291	0	11
31	292	0	11
31	293	0	11
31	294	0	11
31	295	0	11
31	296	0	11
31	297	0	11
31	298	0	11
31	299	0	11
31	300	0	11
31	301	0	11
31	302	0	11
31	303	0	11
31	304	0	11
31	305	0	11
31	306	0	11
31	307	0	11
31	308	0	11
31	309	0	11
31	310	0	11
31	311	0	11
31	312	0	11
31	313	0	11
31	314	0	11
31	315	0	11
31	316	0	11
31	317	0	11
31	318	0	11
31	319	0	11
31	320	0	11
31	321	0	11
31	322	0	11
31	323	0	11
31	324	0	11
31	325	0	11
31	326	0	11
31	327	0	11
31	328	0	11
31	329	0	11
31	330	0	11
31	331	0	11
31	332	0	11
31	333	0	11
31	334	0	11
31	335	0	11
31	336	0	11
31	337	0	11
31	338	0	11
31	339	0	11
31	340	0	11
31	341	0	11
31	342	0	11
31	343	0	11
31	344	0	11
31	345	0	11
31	346	0	11
31	347	0	11
31	348	0	11
31	349	0	11
31	350	0	11
31	351	0	11
31	352	0	11
31	353	0	11
31	354	0	11
31	355	0	11
31	356	0	11
31	357	0	11
31	358	0	11
31	359	0	11
31	360	0	11
31	361	0	11
31	362	0	11
31	363	0	11
31	364	0	11
31	365	0	11
31	366	0	11
31	367	0	11
31	368	0	11
31	369	0	11
31	370	0	11
31	371	0	11
31	372	0	11
31	373	0	11
31	374	0	11
31	375	0	11
31	376	0	11
31	377	0	11
31	378	0	11
31	379	0	11
31	380	0	11
31	381	0	11
31	382	0	11
31	383	0	11
31	384	0	11
31	385	0	11
31	386	0	11
31	387	0	11
31	388	0	11
31	389	0	11
31	390	0	11
31	391	0	11
31	392	0	11
31	393	0	11
31	394	0	11
31	395	0	11
31	396	0	11
31	397	0	11
31	398	0	11
31	399	0	11
31	400	0	11
31	401	0	11
31	402	0	11
31	403	0	11
31	404	0	11
31	405	0	11
31	406	0	11
31	407	0	11
31	408	0	11
31	409	0	11
31	410	0	11
31	411	0	11
31	412	0	11
31	413	0	11
31	414	0	11
31	415	0	11
31	416	0	11
31	417	0	11
31	418	0	11
31	419	0	11
31	420	0	11
31	421	0	11
31	422	0	11
31	423	0	11
31	424	0	11
31	425	0	11
31	426	0	11
31	427	0	11
31	428	0	11
31	429	0	11
31	430	0	11
31	431	0	11
31	432	0	11
31	433	0	11
31	434	0	11
31	435	0	11
31	436	0	11
31	437	0	11
31	438	0	11
31	439	0	11
31	440	0	11
31	441	0	11
31	442	0	11
31	443	0	11
31	444	0	11
31	445	0	11
31	446	0	11
31	447	0	11
31	448	0	11
31	449	0	11
31	450	0	11
31	451	0	11
31	452	0	11
31	453	0	11
31	454	0	11
31	455	0	11
31	456	0	11
31	457	0	11
31	458	0	11
31	459	0	11
31	460	0	11
31	461	0	11
31	462	0	11
31	463	0	11
31	464	0	11
31	465	0	11
31	466	0	11
31	467	0	11
31	468	0	11
31	469	0	11
31	470	0	11
31	471	0	11
31	472	0	11
31	473	0	11
31	474	0	11
31	475	0	11
31	476	0	11
31	477	0	11
31	478	0	11
31	479	0	11
31	480	0	11
31	481	0	11
31	482	0	11
31	483	0	11
31	484	0	11
31	485	0	11
31	486	0	11
31	487	0	11
31	488	0	11
31	489	0	11
31	490	0	11
31	491	0	11
31	492	0	11
31	493	0	11
31	494	0	11
31	495	0	11
31	496	0	11
31	497	0	11
31	498	0	11
31	499	0	11
31	500	0	11
31	501	0	11
31	502	0	11
31	503	0	11
31	504	0	11
31	505	0	11
31	506	0	11
31	507	0	11
31	508	0	11
31	509	0	11
31	510	0	11
31	511	0	11
31	512	0	11
31	513	0	11
31	514	0	11
31	515	0	11
31	516	0	11
31	517	0	11
31	518	0	11
31	519	0	11
31	520	0	11
31	521	0	11
31	522	0	11
31	523	0	11
31	524	0	11
31	525	0	11
31	526	0	11
31	527	0	11
31	528	0	11
31	529	0	11
31	530	0	11
31	531	0	11
31	532	0	11
31	533	0	11
31	534	0	11
31	535	0	11
31	536	0	11
31	537	0	11
31	538	0	11
31	539	0	11
31	540	0	11
31	541	0	11
31	542	0	11
31	543	0	11
31	544	0	11
31	545	0	11
31	546	0	11
31	547	0	11
31	548	0	11
31	549	0	11
31	550	0	11
31	551	0	11
31	552	0	11
31	553	0	11
31	554	0	11
31	555	0	11
31	556	0	11
31	557	0	11
31	558	0	11
31	559	0	11
31	560	0	11
31	561	0	11
31	562	0	11
31	563	0	11
31	564	0	11
31	565	0	11
31	566	0	11
31	567	0	11
31	568	0	11
31	569	0	11
31	570	0	11
31	571	0	11
31	572	0	11
31	573	0	11
31	574	0	11
31	575	0	11
31	576	0	11
31	577	0	11
31	578	0	11
31	579	0	11
31	580	0	11
31	581	0	11
31	582	0	11
31	583	0	11
31	584	0	11
31	585	0	11
31	586	0	11
31	587	0	11
31	588	0	11
31	589	0	11
31	590	0	11
31	591	0	11
31	592	0	11
31	593	0	11
31	594	0	11
31	595	0	11
31	596	0	11
31	597	0	11
31	598	0	11
31	599	0	11
31	600	0	11
31	601	0	11
31	602	0	11
31	603	0	11
31	604	0	11
31	605	0	11
31	606	0	11
31	607	0	11
31	608	0	11
31	609	0	11
31	610	0	11
31	611	0	11
31	612	0	11
31	613	0	11
31	614	0	11
31	615	0	11
31	616	0	11
31	617	0	11
31	618	0	11
31	619	0	11
31	620	0	11
31	621	0	11
31	622	0	11
31	623	0	11
31	624	0	11
31	625	0	11
31	626	0	11
31	627	0	11
31	628	0	11
31	629	0	11
31	630	0	11
31	631	0	11
31	632	0	11
31	633	0	11
31	634	0	11
31	635	0	11
31	636	0	11
31	637	0	11
31	638	0	11
31	639	0	11
31	640	0	11
31	641	0	11
31	642	0	11
31	643	0	11
31	644	0	11
31	645	0	11
31	646	0	11
31	647	0	11
31	648	0	11
31	649	0	11
31	650	0	11
31	651	0	11
31	652	0	11
31	653	0	11
31	654	0	11
31	655	0	11
31	656	0	11
31	657	0	11
31	658	0	11
31	659	0	11
31	660	0	11
31	661	0	11
31	662	0	11
31	663	0	11
31	664	0	11
31	665	0	11
31	666	0	11
31	667	0	11
31	668	0	11
31	669	0	11
31	670	0	11
31	671	0	11
31	672	0	11
31	673	0	11
31	674	0	11
31	675	0	11
31	676	0	11
31	677	0	11
31	678	0	11
31	679	0	11
31	680	0	11
31	681	0	11
31	682	0	11
31	683	0	11
31	684	0	11
31	685	0	11
31	686	0	11
31	687	0	11
31	688	0	11
31	689	0	11
31	690	0	11
31	691	0	11
31	692	0	11
31	693	0	11
31	694	0	11
31	695	0	11
31	696	0	11
31	697	0	11
31	698	0	11
31	699	0	11
31	700	0	11
31	701	0	11
31	702	0	11
31	703	0	11
31	704	0	11
31	705	0	11
31	706	0	11
31	707	0	11
31	708	0	11
31	709	0	11
31	710	0	11
31	711	0	11
31	712	0	11
31	713	0	11
31	714	0	11
31	715	0	11
31	716	0	11
31	717	0	11
31	718	0	11
31	719	0	11
31	720	0	11
31	721	0	11
31	722	0	11
31	723	0	11
31	724	0	11
31	725	0	11
31	726	0	11
31	727	0	11
31	728	0	11
31	729	0	11
31	730	0	11
31	731	0	11
31	732	0	11
31	733	0	11
31	734	0	11
31	735	0	11
31	736	0	11
31	737	0	11
31	738	0	11
31	739	0	11
31	740	0	11
31	741	0	11
31	742	0	11
31	743	0	11
31	744	0	11
31	745	0	11
31	746	0	11
31	747	0	11
31	748	0	11
31	749	0	11
31	750	0	11
31	751	0	11
31	752	0	11
31	753	0	11
31	754	0	11
31	755	0	11
31	756	0	11
31	757	0	11
31	758	0	11
31	759	0	11
31	760	0	11
31	761	0	11
31	762	0	11
31	763	0	11
31	764	0	11
31	765	0	11
31	766	0	11
31	767	0	11
31	768	0	11
31	769	0	11
31	771	0	11
31	772	0	11
31	773	0	11
31	775	0	11
31	777	0	11
31	778	0	11
31	781	0	11
31	782	0	11
31	784	0	11
31	785	0	11
31	787	0	11
31	788	0	11
31	789	0	11
31	790	0	11
31	791	0	11
31	793	0	11
31	796	0	11
31	800	0	11
31	802	0	11
31	803	0	11
31	804	0	11
31	805	0	11
31	808	0	11
32	1	0	15
32	2	0	15
32	3	0	15
32	4	0	15
32	5	0	15
32	6	0	15
32	7	0	15
32	8	0	15
32	9	0	15
32	10	0	15
32	11	0	15
32	12	0	15
32	13	0	15
32	14	0	15
32	15	0	15
32	16	0	15
32	17	0	15
32	18	0	15
32	19	0	15
32	20	0	15
32	21	0	15
32	22	0	15
32	23	0	15
32	24	0	15
32	25	0	15
32	26	0	15
32	27	0	15
32	28	0	15
32	29	0	15
32	30	0	15
32	31	0	15
32	32	0	15
32	33	0	15
32	34	0	15
32	35	0	15
32	36	0	15
32	37	0	15
32	38	0	15
32	39	0	15
32	40	0	15
32	41	0	15
32	42	0	15
32	43	0	15
32	44	0	15
32	45	0	15
32	46	0	15
32	47	0	15
32	48	0	15
32	49	0	15
32	50	0	15
32	51	0	15
32	52	0	15
32	53	0	15
32	54	0	15
32	55	0	15
32	56	0	15
32	57	0	15
32	58	0	15
32	59	0	15
32	60	0	15
32	61	0	15
32	62	0	15
32	63	0	15
32	64	0	15
32	65	0	15
32	66	0	15
32	67	0	15
32	68	0	15
32	69	0	15
32	70	0	15
32	71	0	15
32	72	0	15
32	73	0	15
32	74	0	15
32	75	0	15
32	76	0	15
32	77	0	15
32	78	0	15
32	79	0	15
32	80	0	15
32	81	0	15
32	82	0	15
32	83	0	15
32	84	0	15
32	85	0	15
32	86	0	15
32	87	0	15
32	88	0	15
32	89	0	15
32	90	0	15
32	91	0	15
32	92	0	15
32	93	0	15
32	94	0	15
32	95	0	15
32	96	0	15
32	97	0	15
32	98	0	15
32	99	0	15
32	100	0	15
32	101	0	15
32	102	0	15
32	103	0	15
32	104	0	15
32	105	0	15
32	106	0	15
32	107	0	15
32	108	0	15
32	109	0	15
32	110	0	15
32	111	0	15
32	112	0	15
32	113	0	15
32	114	0	15
32	115	0	15
32	116	0	15
32	117	0	15
32	118	0	15
32	119	0	15
32	120	0	15
32	121	0	15
32	122	0	15
32	123	0	15
32	124	0	15
32	125	0	15
32	126	0	15
32	127	0	15
32	128	0	15
32	129	0	15
32	130	0	15
32	131	0	15
32	132	0	15
32	133	0	15
32	134	0	15
32	135	0	15
32	136	0	15
32	137	0	15
32	138	0	15
32	139	0	15
32	140	0	15
32	141	0	15
32	142	0	15
32	143	0	15
32	144	0	15
32	145	0	15
32	146	0	15
32	147	0	15
32	148	0	15
32	149	0	15
32	150	0	15
32	151	0	15
32	152	0	15
32	153	0	15
32	154	0	15
32	155	0	15
32	156	0	15
32	157	0	15
32	158	0	15
32	159	0	15
32	160	0	15
32	161	0	15
32	162	0	15
32	163	0	15
32	164	0	15
32	165	0	15
32	166	0	15
32	167	0	15
32	168	0	15
32	169	0	15
32	170	0	15
32	171	0	15
32	172	0	15
32	173	0	15
32	174	0	15
32	175	0	15
32	176	0	15
32	177	0	15
32	178	0	15
32	179	0	15
32	180	0	15
32	181	0	15
32	182	0	15
32	183	0	15
32	184	0	15
32	185	0	15
32	186	0	15
32	187	0	15
32	188	0	15
32	189	0	15
32	190	0	15
32	191	0	15
32	192	0	15
32	193	0	15
32	194	0	15
32	195	0	15
32	196	0	15
32	197	0	15
32	198	0	15
32	199	0	15
32	200	0	15
32	201	0	15
32	202	0	15
32	203	0	15
32	204	0	15
32	205	0	15
32	206	0	15
32	207	0	15
32	208	0	15
32	209	0	15
32	210	0	15
32	211	0	15
32	212	0	15
32	213	0	15
32	214	0	15
32	215	0	15
32	216	0	15
32	217	0	15
32	218	0	15
32	219	0	15
32	220	0	15
32	221	0	15
32	222	0	15
32	223	0	15
32	224	0	15
32	225	0	15
32	226	0	15
32	227	0	15
32	228	0	15
32	229	0	15
32	230	0	15
32	231	0	15
32	232	0	15
32	233	0	15
32	234	0	15
32	235	0	15
32	236	0	15
32	237	0	15
32	238	0	15
32	239	0	15
32	240	0	15
32	241	0	15
32	242	0	15
32	243	0	15
32	244	0	15
32	245	0	15
32	246	0	15
32	247	0	15
32	248	0	15
32	249	0	15
32	250	0	15
32	251	0	15
32	252	0	15
32	253	0	15
32	254	0	15
32	255	0	15
32	256	0	15
32	257	0	15
32	258	0	15
32	259	0	15
32	260	0	15
32	261	0	15
32	262	0	15
32	263	0	15
32	264	0	15
32	265	0	15
32	266	0	15
32	267	0	15
32	268	0	15
32	269	0	15
32	270	0	15
32	271	0	15
32	272	0	15
32	273	0	15
32	274	0	15
32	275	0	15
32	276	0	15
32	277	0	15
32	278	0	15
32	279	0	15
32	280	0	15
32	281	0	15
32	282	0	15
32	283	0	15
32	284	0	15
32	285	0	15
32	286	0	15
32	287	0	15
32	288	0	15
32	289	0	15
32	290	0	15
32	291	0	15
32	292	0	15
32	293	0	15
32	294	0	15
32	295	0	15
32	296	0	15
32	297	0	15
32	298	0	15
32	299	0	15
32	300	0	15
32	301	0	15
32	302	0	15
32	303	0	15
32	304	0	15
32	305	0	15
32	306	0	15
32	307	0	15
32	308	0	15
32	309	0	15
32	310	0	15
32	311	0	15
32	312	0	15
32	313	0	15
32	314	0	15
32	315	0	15
32	316	0	15
32	317	0	15
32	318	0	15
32	319	0	15
32	320	0	15
32	321	0	15
32	322	0	15
32	323	0	15
32	324	0	15
32	325	0	15
32	326	0	15
32	327	0	15
32	328	0	15
32	329	0	15
32	330	0	15
32	331	0	15
32	332	0	15
32	333	0	15
32	334	0	15
32	335	0	15
32	336	0	15
32	337	0	15
32	338	0	15
32	339	0	15
32	340	0	15
32	341	0	15
32	342	0	15
32	343	0	15
32	344	0	15
32	345	0	15
32	346	0	15
32	347	0	15
32	348	0	15
32	349	0	15
32	350	0	15
32	351	0	15
32	352	0	15
32	353	0	15
32	354	0	15
32	355	0	15
32	356	0	15
32	357	0	15
32	358	0	15
32	359	0	15
32	360	0	15
32	361	0	15
32	362	0	15
32	363	0	15
32	364	0	15
32	365	0	15
32	366	0	15
32	367	0	15
32	368	0	15
32	369	0	15
32	370	0	15
32	371	0	15
32	372	0	15
32	373	0	15
32	374	0	15
32	375	0	15
32	376	0	15
32	377	0	15
32	378	0	15
32	379	0	15
32	380	0	15
32	381	0	15
32	382	0	15
32	383	0	15
32	384	0	15
32	385	0	15
32	386	0	15
32	387	0	15
32	388	0	15
32	389	0	15
32	390	0	15
32	391	0	15
32	392	0	15
32	393	0	15
32	394	0	15
32	395	0	15
32	396	0	15
32	397	0	15
32	398	0	15
32	399	0	15
32	400	0	15
32	401	0	15
32	402	0	15
32	403	0	15
32	404	0	15
32	405	0	15
32	406	0	15
32	407	0	15
32	408	0	15
32	409	0	15
32	410	0	15
32	411	0	15
32	412	0	15
32	413	0	15
32	414	0	15
32	415	0	15
32	416	0	15
32	417	0	15
32	418	0	15
32	419	0	15
32	420	0	15
32	421	0	15
32	422	0	15
32	423	0	15
32	424	0	15
32	425	0	15
32	426	0	15
32	427	0	15
32	428	0	15
32	429	0	15
32	430	0	15
32	431	0	15
32	432	0	15
32	433	0	15
32	434	0	15
32	435	0	15
32	436	0	15
32	437	0	15
32	438	0	15
32	439	0	15
32	440	0	15
32	441	0	15
32	442	0	15
32	443	0	15
32	444	0	15
32	445	0	15
32	446	0	15
32	447	0	15
32	448	0	15
32	449	0	15
32	450	0	15
32	451	0	15
32	452	0	15
32	453	0	15
32	454	0	15
32	455	0	15
32	456	0	15
32	457	0	15
32	458	0	15
32	459	0	15
32	460	0	15
32	461	0	15
32	462	0	15
32	463	0	15
32	464	0	15
32	465	0	15
32	466	0	15
32	467	0	15
32	468	0	15
32	469	0	15
32	470	0	15
32	471	0	15
32	472	0	15
32	473	0	15
32	474	0	15
32	475	0	15
32	476	0	15
32	477	0	15
32	478	0	15
32	479	0	15
32	480	0	15
32	481	0	15
32	482	0	15
32	483	0	15
32	484	0	15
32	485	0	15
32	486	0	15
32	487	0	15
32	488	0	15
32	489	0	15
32	490	0	15
32	491	0	15
32	492	0	15
32	493	0	15
32	494	0	15
32	495	0	15
32	496	0	15
32	497	0	15
32	498	0	15
32	499	0	15
32	500	0	15
32	501	0	15
32	502	0	15
32	503	0	15
32	504	0	15
32	505	0	15
32	506	0	15
32	507	0	15
32	508	0	15
32	509	0	15
32	510	0	15
32	511	0	15
32	512	0	15
32	513	0	15
32	514	0	15
32	515	0	15
32	516	0	15
32	517	0	15
32	518	0	15
32	519	0	15
32	520	0	15
32	521	0	15
32	522	0	15
32	523	0	15
32	524	0	15
32	525	0	15
32	526	0	15
32	527	0	15
32	528	0	15
32	529	0	15
32	530	0	15
32	531	0	15
32	532	0	15
32	533	0	15
32	534	0	15
32	535	0	15
32	536	0	15
32	537	0	15
32	538	0	15
32	539	0	15
32	540	0	15
32	541	0	15
32	542	0	15
32	543	0	15
32	544	0	15
32	545	0	15
32	546	0	15
32	547	0	15
32	548	0	15
32	549	0	15
32	550	0	15
32	551	0	15
32	552	0	15
32	553	0	15
32	554	0	15
32	555	0	15
32	556	0	15
32	557	0	15
32	558	0	15
32	559	0	15
32	560	0	15
32	561	0	15
32	562	0	15
32	563	0	15
32	564	0	15
32	565	0	15
32	566	0	15
32	567	0	15
32	568	0	15
32	569	0	15
32	570	0	15
32	571	0	15
32	572	0	15
32	573	0	15
32	574	0	15
32	575	0	15
32	576	0	15
32	577	0	15
32	578	0	15
32	579	0	15
32	580	0	15
32	581	0	15
32	582	0	15
32	583	0	15
32	584	0	15
32	585	0	15
32	586	0	15
32	587	0	15
32	588	0	15
32	589	0	15
32	590	0	15
32	591	0	15
32	592	0	15
32	593	0	15
32	594	0	15
32	595	0	15
32	596	0	15
32	597	0	15
32	598	0	15
32	599	0	15
32	600	0	15
32	601	0	15
32	602	0	15
32	603	0	15
32	604	0	15
32	605	0	15
32	606	0	15
32	607	0	15
32	608	0	15
32	609	0	15
32	610	0	15
32	611	0	15
32	612	0	15
32	613	0	15
32	614	0	15
32	615	0	15
32	616	0	15
32	617	0	15
32	618	0	15
32	619	0	15
32	620	0	15
32	621	0	15
32	622	0	15
32	623	0	15
32	624	0	15
32	625	0	15
32	626	0	15
32	627	0	15
32	628	0	15
32	629	0	15
32	630	0	15
32	631	0	15
32	632	0	15
32	633	0	15
32	634	0	15
32	635	0	15
32	636	0	15
32	637	0	15
32	638	0	15
32	639	0	15
32	640	0	15
32	641	0	15
32	642	0	15
32	643	0	15
32	644	0	15
32	645	0	15
32	646	0	15
32	647	0	15
32	648	0	15
32	649	0	15
32	650	0	15
32	651	0	15
32	652	0	15
32	653	0	15
32	654	0	15
32	655	0	15
32	656	0	15
32	657	0	15
32	658	0	15
32	659	0	15
32	660	0	15
32	661	0	15
32	662	0	15
32	663	0	15
32	664	0	15
32	665	0	15
32	666	0	15
32	667	0	15
32	668	0	15
32	669	0	15
32	670	0	15
32	671	0	15
32	672	0	15
32	673	0	15
32	674	0	15
32	675	0	15
32	676	0	15
32	677	0	15
32	678	0	15
32	679	0	15
32	680	0	15
32	681	0	15
32	682	0	15
32	683	0	15
32	684	0	15
32	685	0	15
32	686	0	15
32	687	0	15
32	688	0	15
32	689	0	15
32	690	0	15
32	691	0	15
32	692	0	15
32	693	0	15
32	694	0	15
32	695	0	15
32	696	0	15
32	697	0	15
32	698	0	15
32	699	0	15
32	700	0	15
32	701	0	15
32	702	0	15
32	703	0	15
32	704	0	15
32	705	0	15
32	706	0	15
32	707	0	15
32	708	0	15
32	709	0	15
32	710	0	15
32	711	0	15
32	712	0	15
32	713	0	15
32	714	0	15
32	715	0	15
32	716	0	15
32	717	0	15
32	718	0	15
32	719	0	15
32	720	0	15
32	721	0	15
32	722	0	15
32	723	0	15
32	724	0	15
32	725	0	15
32	726	0	15
32	727	0	15
32	728	0	15
32	729	0	15
32	730	0	15
32	731	0	15
32	732	0	15
32	733	0	15
32	734	0	15
32	735	0	15
32	736	0	15
32	737	0	15
32	738	0	15
32	739	0	15
32	740	0	15
32	741	0	15
32	742	0	15
32	743	0	15
32	744	0	15
32	745	0	15
32	746	0	15
32	747	0	15
32	748	0	15
32	749	0	15
32	750	0	15
32	751	0	15
32	752	0	15
32	753	0	15
32	754	0	15
32	755	0	15
32	756	0	15
32	757	0	15
32	758	0	15
32	759	0	15
32	760	0	15
32	761	0	15
32	762	0	15
32	763	0	15
32	764	0	15
32	765	0	15
32	766	0	15
32	767	0	15
32	768	0	15
32	769	0	15
32	771	0	15
32	772	0	15
32	773	0	15
32	775	0	15
32	777	0	15
32	778	0	15
32	781	0	15
32	782	0	15
32	784	0	15
32	785	0	15
32	787	0	15
32	788	0	15
32	789	0	15
32	790	0	15
32	791	0	15
32	793	0	15
32	796	0	15
32	800	0	15
32	802	0	15
32	803	0	15
32	804	0	15
32	805	0	15
32	808	0	15
33	1	0	8
33	2	0	8
33	3	0	8
33	4	0	8
33	5	0	8
33	6	0	8
33	7	0	8
33	8	0	8
33	9	0	8
33	10	0	8
33	11	0	8
33	12	0	8
33	13	0	8
33	14	0	8
33	15	0	8
33	16	0	8
33	17	0	8
33	18	0	8
33	19	0	8
33	20	0	8
33	21	0	8
33	22	0	8
33	23	0	8
33	24	0	8
33	25	0	8
33	26	0	8
33	27	0	8
33	28	0	8
33	29	0	8
33	30	0	8
33	31	0	8
33	32	0	8
33	33	0	8
33	34	0	8
33	35	0	8
33	36	0	8
33	37	0	8
33	38	0	8
33	39	0	8
33	40	0	8
33	41	0	8
33	42	0	8
33	43	0	8
33	44	0	8
33	45	0	8
33	46	0	8
33	47	0	8
33	48	0	8
33	49	0	8
33	50	0	8
33	51	0	8
33	52	0	8
33	53	0	8
33	54	0	8
33	55	0	8
33	56	0	8
33	57	0	8
33	58	0	8
33	59	0	8
33	60	0	8
33	61	0	8
33	62	0	8
33	63	0	8
33	64	0	8
33	65	0	8
33	66	0	8
33	67	0	8
33	68	0	8
33	69	0	8
33	70	0	8
33	71	0	8
33	72	0	8
33	73	0	8
33	74	0	8
33	75	0	8
33	76	0	8
33	77	0	8
33	78	0	8
33	79	0	8
33	80	0	8
33	81	0	8
33	82	0	8
33	83	0	8
33	84	0	8
33	85	0	8
33	86	0	8
33	87	0	8
33	88	0	8
33	89	0	8
33	90	0	8
33	91	0	8
33	92	0	8
33	93	0	8
33	94	0	8
33	95	0	8
33	96	0	8
33	97	0	8
33	98	0	8
33	99	0	8
33	100	0	8
33	101	0	8
33	102	0	8
33	103	0	8
33	104	0	8
33	105	0	8
33	106	0	8
33	107	0	8
33	108	0	8
33	109	0	8
33	110	0	8
33	111	0	8
33	112	0	8
33	113	0	8
33	114	0	8
33	115	0	8
33	116	0	8
33	117	0	8
33	118	0	8
33	119	0	8
33	120	0	8
33	121	0	8
33	122	0	8
33	123	0	8
33	124	0	8
33	125	0	8
33	126	0	8
33	127	0	8
33	128	0	8
33	129	0	8
33	130	0	8
33	131	0	8
33	132	0	8
33	133	0	8
33	134	0	8
33	135	0	8
33	136	0	8
33	137	0	8
33	138	0	8
33	139	0	8
33	140	0	8
33	141	0	8
33	142	0	8
33	143	0	8
33	144	0	8
33	145	0	8
33	146	0	8
33	147	0	8
33	148	0	8
33	149	0	8
33	150	0	8
33	151	0	8
33	152	0	8
33	153	0	8
33	154	0	8
33	155	0	8
33	156	0	8
33	157	0	8
33	158	0	8
33	159	0	8
33	160	0	8
33	161	0	8
33	162	0	8
33	163	0	8
33	164	0	8
33	165	0	8
33	166	0	8
33	167	0	8
33	168	0	8
33	169	0	8
33	170	0	8
33	171	0	8
33	172	0	8
33	173	0	8
33	174	0	8
33	175	0	8
33	176	0	8
33	177	0	8
33	178	0	8
33	179	0	8
33	180	0	8
33	181	0	8
33	182	0	8
33	183	0	8
33	184	0	8
33	185	0	8
33	186	0	8
33	187	0	8
33	188	0	8
33	189	0	8
33	190	0	8
33	191	0	8
33	192	0	8
33	193	0	8
33	194	0	8
33	195	0	8
33	196	0	8
33	197	0	8
33	198	0	8
33	199	0	8
33	200	0	8
33	201	0	8
33	202	0	8
33	203	0	8
33	204	0	8
33	205	0	8
33	206	0	8
33	207	0	8
33	208	0	8
33	209	0	8
33	210	0	8
33	211	0	8
33	212	0	8
33	213	0	8
33	214	0	8
33	215	0	8
33	216	0	8
33	217	0	8
33	218	0	8
33	219	0	8
33	220	0	8
33	221	0	8
33	222	0	8
33	223	0	8
33	224	0	8
33	225	0	8
33	226	0	8
33	227	0	8
33	228	0	8
33	229	0	8
33	230	0	8
33	231	0	8
33	232	0	8
33	233	0	8
33	234	0	8
33	235	0	8
33	236	0	8
33	237	0	8
33	238	0	8
33	239	0	8
33	240	0	8
33	241	0	8
33	242	0	8
33	243	0	8
33	244	0	8
33	245	0	8
33	246	0	8
33	247	0	8
33	248	0	8
33	249	0	8
33	250	0	8
33	251	0	8
33	252	0	8
33	253	0	8
33	254	0	8
33	255	0	8
33	256	0	8
33	257	0	8
33	258	0	8
33	259	0	8
33	260	0	8
33	261	0	8
33	262	0	8
33	263	0	8
33	264	0	8
33	265	0	8
33	266	0	8
33	267	0	8
33	268	0	8
33	269	0	8
33	270	0	8
33	271	0	8
33	272	0	8
33	273	0	8
33	274	0	8
33	275	0	8
33	276	0	8
33	277	0	8
33	278	0	8
33	279	0	8
33	280	0	8
33	281	0	8
33	282	0	8
33	283	0	8
33	284	0	8
33	285	0	8
33	286	0	8
33	287	0	8
33	288	0	8
33	289	0	8
33	290	0	8
33	291	0	8
33	292	0	8
33	293	0	8
33	294	0	8
33	295	0	8
33	296	0	8
33	297	0	8
33	298	0	8
33	299	0	8
33	300	0	8
33	301	0	8
33	302	0	8
33	303	0	8
33	304	0	8
33	305	0	8
33	306	0	8
33	307	0	8
33	308	0	8
33	309	0	8
33	310	0	8
33	311	0	8
33	312	0	8
33	313	0	8
33	314	0	8
33	315	0	8
33	316	0	8
33	317	0	8
33	318	0	8
33	319	0	8
33	320	0	8
33	321	0	8
33	322	0	8
33	323	0	8
33	324	0	8
33	325	0	8
33	326	0	8
33	327	0	8
33	328	0	8
33	329	0	8
33	330	0	8
33	331	0	8
33	332	0	8
33	333	0	8
33	334	0	8
33	335	0	8
33	336	0	8
33	337	0	8
33	338	0	8
33	339	0	8
33	340	0	8
33	341	0	8
33	342	0	8
33	343	0	8
33	344	0	8
33	345	0	8
33	346	0	8
33	347	0	8
33	348	0	8
33	349	0	8
33	350	0	8
33	351	0	8
33	352	0	8
33	353	0	8
33	354	0	8
33	355	0	8
33	356	0	8
33	357	0	8
33	358	0	8
33	359	0	8
33	360	0	8
33	361	0	8
33	362	0	8
33	363	0	8
33	364	0	8
33	365	0	8
33	366	0	8
33	367	0	8
33	368	0	8
33	369	0	8
33	370	0	8
33	371	0	8
33	372	0	8
33	373	0	8
33	374	0	8
33	375	0	8
33	376	0	8
33	377	0	8
33	378	0	8
33	379	0	8
33	380	0	8
33	381	0	8
33	382	0	8
33	383	0	8
33	384	0	8
33	385	0	8
33	386	0	8
33	387	0	8
33	388	0	8
33	389	0	8
33	390	0	8
33	391	0	8
33	392	0	8
33	393	0	8
33	394	0	8
33	395	0	8
33	396	0	8
33	397	0	8
33	398	0	8
33	399	0	8
33	400	0	8
33	401	0	8
33	402	0	8
33	403	0	8
33	404	0	8
33	405	0	8
33	406	0	8
33	407	0	8
33	408	0	8
33	409	0	8
33	410	0	8
33	411	0	8
33	412	0	8
33	413	0	8
33	414	0	8
33	415	0	8
33	416	0	8
33	417	0	8
33	418	0	8
33	419	0	8
33	420	0	8
33	421	0	8
33	422	0	8
33	423	0	8
33	424	0	8
33	425	0	8
33	426	0	8
33	427	0	8
33	428	0	8
33	429	0	8
33	430	0	8
33	431	0	8
33	432	0	8
33	433	0	8
33	434	0	8
33	435	0	8
33	436	0	8
33	437	0	8
33	438	0	8
33	439	0	8
33	440	0	8
33	441	0	8
33	442	0	8
33	443	0	8
33	444	0	8
33	445	0	8
33	446	0	8
33	447	0	8
33	448	0	8
33	449	0	8
33	450	0	8
33	451	0	8
33	452	0	8
33	453	0	8
33	454	0	8
33	455	0	8
33	456	0	8
33	457	0	8
33	458	0	8
33	459	0	8
33	460	0	8
33	461	0	8
33	462	0	8
33	463	0	8
33	464	0	8
33	465	0	8
33	466	0	8
33	467	0	8
33	468	0	8
33	469	0	8
33	470	0	8
33	471	0	8
33	472	0	8
33	473	0	8
33	474	0	8
33	475	0	8
33	476	0	8
33	477	0	8
33	478	0	8
33	479	0	8
33	480	0	8
33	481	0	8
33	482	0	8
33	483	0	8
33	484	0	8
33	485	0	8
33	486	0	8
33	487	0	8
33	488	0	8
33	489	0	8
33	490	0	8
33	491	0	8
33	492	0	8
33	493	0	8
33	494	0	8
33	495	0	8
33	496	0	8
33	497	0	8
33	498	0	8
33	499	0	8
33	500	0	8
33	501	0	8
33	502	0	8
33	503	0	8
33	504	0	8
33	505	0	8
33	506	0	8
33	507	0	8
33	508	0	8
33	509	0	8
33	510	0	8
33	511	0	8
33	512	0	8
33	513	0	8
33	514	0	8
33	515	0	8
33	516	0	8
33	517	0	8
33	518	0	8
33	519	0	8
33	520	0	8
33	521	0	8
33	522	0	8
33	523	0	8
33	524	0	8
33	525	0	8
33	526	0	8
33	527	0	8
33	528	0	8
33	529	0	8
33	530	0	8
33	531	0	8
33	532	0	8
33	533	0	8
33	534	0	8
33	535	0	8
33	536	0	8
33	537	0	8
33	538	0	8
33	539	0	8
33	540	0	8
33	541	0	8
33	542	0	8
33	543	0	8
33	544	0	8
33	545	0	8
33	546	0	8
33	547	0	8
33	548	0	8
33	549	0	8
33	550	0	8
33	551	0	8
33	552	0	8
33	553	0	8
33	554	0	8
33	555	0	8
33	556	0	8
33	557	0	8
33	558	0	8
33	559	0	8
33	560	0	8
33	561	0	8
33	562	0	8
33	563	0	8
33	564	0	8
33	565	0	8
33	566	0	8
33	567	0	8
33	568	0	8
33	569	0	8
33	570	0	8
33	571	0	8
33	572	0	8
33	573	0	8
33	574	0	8
33	575	0	8
33	576	0	8
33	577	0	8
33	578	0	8
33	579	0	8
33	580	0	8
33	581	0	8
33	582	0	8
33	583	0	8
33	584	0	8
33	585	0	8
33	586	0	8
33	587	0	8
33	588	0	8
33	589	0	8
33	590	0	8
33	591	0	8
33	592	0	8
33	593	0	8
33	594	0	8
33	595	0	8
33	596	0	8
33	597	0	8
33	598	0	8
33	599	0	8
33	600	0	8
33	601	0	8
33	602	0	8
33	603	0	8
33	604	0	8
33	605	0	8
33	606	0	8
33	607	0	8
33	608	0	8
33	609	0	8
33	610	0	8
33	611	0	8
33	612	0	8
33	613	0	8
33	614	0	8
33	615	0	8
33	616	0	8
33	617	0	8
33	618	0	8
33	619	0	8
33	620	0	8
33	621	0	8
33	622	0	8
33	623	0	8
33	624	0	8
33	625	0	8
33	626	0	8
33	627	0	8
33	628	0	8
33	629	0	8
33	630	0	8
33	631	0	8
33	632	0	8
33	633	0	8
33	634	0	8
33	635	0	8
33	636	0	8
33	637	0	8
33	638	0	8
33	639	0	8
33	640	0	8
33	641	0	8
33	642	0	8
33	643	0	8
33	644	0	8
33	645	0	8
33	646	0	8
33	647	0	8
33	648	0	8
33	649	0	8
33	650	0	8
33	651	0	8
33	652	0	8
33	653	0	8
33	654	0	8
33	655	0	8
33	656	0	8
33	657	0	8
33	658	0	8
33	659	0	8
33	660	0	8
33	661	0	8
33	662	0	8
33	663	0	8
33	664	0	8
33	665	0	8
33	666	0	8
33	667	0	8
33	668	0	8
33	669	0	8
33	670	0	8
33	671	0	8
33	672	0	8
33	673	0	8
33	674	0	8
33	675	0	8
33	676	0	8
33	677	0	8
33	678	0	8
33	679	0	8
33	680	0	8
33	681	0	8
33	682	0	8
33	683	0	8
33	684	0	8
33	685	0	8
33	686	0	8
33	687	0	8
33	688	0	8
33	689	0	8
33	690	0	8
33	691	0	8
33	692	0	8
33	693	0	8
33	694	0	8
33	695	0	8
33	696	0	8
33	697	0	8
33	698	0	8
33	699	0	8
33	700	0	8
33	701	0	8
33	702	0	8
33	703	0	8
33	704	0	8
33	705	0	8
33	706	0	8
33	707	0	8
33	708	0	8
33	709	0	8
33	710	0	8
33	711	0	8
33	712	0	8
33	713	0	8
33	714	0	8
33	715	0	8
33	716	0	8
33	717	0	8
33	718	0	8
33	719	0	8
33	720	0	8
33	721	0	8
33	722	0	8
33	723	0	8
33	724	0	8
33	725	0	8
33	726	0	8
33	727	0	8
33	728	0	8
33	729	0	8
33	730	0	8
33	731	0	8
33	732	0	8
33	733	0	8
33	734	0	8
33	735	0	8
33	736	0	8
33	737	0	8
33	738	0	8
33	739	0	8
33	740	0	8
33	741	0	8
33	742	0	8
33	743	0	8
33	744	0	8
33	745	0	8
33	746	0	8
33	747	0	8
33	748	0	8
33	749	0	8
33	750	0	8
33	751	0	8
33	752	0	8
33	753	0	8
33	754	0	8
33	755	0	8
33	756	0	8
33	757	0	8
33	758	0	8
33	759	0	8
33	760	0	8
33	761	0	8
33	762	0	8
33	763	0	8
33	764	0	8
33	765	0	8
33	766	0	8
33	767	0	8
33	768	0	8
33	769	0	8
33	771	0	8
33	772	0	8
33	773	0	8
33	775	0	8
33	777	0	8
33	778	0	8
33	781	0	8
33	782	0	8
33	784	0	8
33	785	0	8
33	787	0	8
33	788	0	8
33	789	0	8
33	790	0	8
33	791	0	8
33	793	0	8
33	796	0	8
33	800	0	8
33	802	0	8
33	803	0	8
33	804	0	8
33	805	0	8
33	808	0	8
38	18	0	10
38	19	0	10
38	20	0	10
38	21	0	10
38	22	0	10
38	23	0	10
38	24	0	10
38	25	0	10
38	26	0	10
38	27	0	10
38	28	0	10
38	29	0	10
38	30	0	10
38	31	0	10
38	32	0	10
38	33	0	10
38	34	0	10
38	35	0	10
38	36	0	10
38	37	0	10
38	38	0	10
38	39	0	10
38	40	0	10
38	41	0	10
38	42	0	10
38	43	0	10
38	44	0	10
38	45	0	10
38	46	0	10
38	47	0	10
38	48	0	10
38	49	0	10
38	50	0	10
38	51	0	10
38	52	0	10
38	53	0	10
38	54	0	10
38	55	0	10
38	56	0	10
38	57	0	10
38	58	0	10
38	59	0	10
38	60	0	10
38	61	0	10
38	62	0	10
38	63	0	10
38	64	0	10
38	65	0	10
38	66	0	10
38	67	0	10
38	68	0	10
38	69	0	10
38	70	0	10
38	71	0	10
34	1	0	7
34	2	0	7
34	3	0	7
34	4	0	7
34	5	0	7
34	6	0	7
34	7	0	7
34	8	0	7
34	9	0	7
34	10	0	7
34	11	0	7
34	12	0	7
34	13	0	7
34	14	0	7
34	15	0	7
34	16	0	7
34	17	0	7
34	18	0	7
34	19	0	7
34	20	0	7
34	21	0	7
34	22	0	7
34	23	0	7
34	24	0	7
34	25	0	7
34	26	0	7
34	27	0	7
34	28	0	7
34	29	0	7
34	30	0	7
34	31	0	7
34	32	0	7
34	33	0	7
34	34	0	7
34	35	0	7
34	36	0	7
34	37	0	7
34	38	0	7
34	39	0	7
34	40	0	7
34	41	0	7
34	42	0	7
34	43	0	7
34	44	0	7
34	45	0	7
34	46	0	7
34	47	0	7
34	48	0	7
34	49	0	7
34	50	0	7
34	51	0	7
34	52	0	7
34	53	0	7
34	54	0	7
34	55	0	7
34	56	0	7
34	57	0	7
34	58	0	7
34	59	0	7
34	60	0	7
34	61	0	7
34	62	0	7
34	63	0	7
34	64	0	7
34	65	0	7
34	66	0	7
34	67	0	7
34	68	0	7
34	69	0	7
34	70	0	7
34	71	0	7
34	72	0	7
34	73	0	7
34	74	0	7
34	75	0	7
34	76	0	7
34	77	0	7
34	78	0	7
34	79	0	7
34	80	0	7
34	81	0	7
34	82	0	7
34	83	0	7
34	84	0	7
34	85	0	7
34	86	0	7
34	87	0	7
34	88	0	7
34	89	0	7
34	90	0	7
34	91	0	7
34	92	0	7
34	93	0	7
34	94	0	7
34	95	0	7
34	96	0	7
34	97	0	7
34	98	0	7
34	99	0	7
34	100	0	7
34	101	0	7
34	102	0	7
34	103	0	7
34	104	0	7
34	105	0	7
34	106	0	7
34	107	0	7
34	108	0	7
34	109	0	7
34	110	0	7
34	111	0	7
34	112	0	7
34	113	0	7
34	114	0	7
34	115	0	7
34	116	0	7
34	117	0	7
34	118	0	7
34	119	0	7
34	120	0	7
34	121	0	7
34	122	0	7
34	123	0	7
34	124	0	7
34	125	0	7
34	126	0	7
34	127	0	7
34	128	0	7
34	129	0	7
34	130	0	7
34	131	0	7
34	132	0	7
34	133	0	7
34	134	0	7
34	135	0	7
34	136	0	7
34	137	0	7
34	138	0	7
34	139	0	7
34	140	0	7
34	141	0	7
34	142	0	7
34	143	0	7
34	144	0	7
34	145	0	7
34	146	0	7
34	147	0	7
34	148	0	7
34	149	0	7
34	150	0	7
34	151	0	7
34	152	0	7
34	153	0	7
34	154	0	7
34	155	0	7
34	156	0	7
34	157	0	7
34	158	0	7
34	159	0	7
34	160	0	7
34	161	0	7
34	162	0	7
34	163	0	7
34	164	0	7
34	165	0	7
34	166	0	7
34	167	0	7
34	168	0	7
34	169	0	7
34	170	0	7
34	171	0	7
34	172	0	7
34	173	0	7
34	174	0	7
34	175	0	7
34	176	0	7
34	177	0	7
34	178	0	7
34	179	0	7
34	180	0	7
34	181	0	7
34	182	0	7
34	183	0	7
34	184	0	7
34	185	0	7
34	186	0	7
34	187	0	7
34	188	0	7
34	189	0	7
34	190	0	7
34	191	0	7
34	192	0	7
34	193	0	7
34	194	0	7
34	195	0	7
34	196	0	7
34	197	0	7
34	198	0	7
34	199	0	7
34	200	0	7
34	201	0	7
34	202	0	7
34	203	0	7
34	204	0	7
34	205	0	7
34	206	0	7
34	207	0	7
34	208	0	7
34	209	0	7
34	210	0	7
34	211	0	7
34	212	0	7
34	213	0	7
34	214	0	7
34	215	0	7
34	216	0	7
34	217	0	7
34	218	0	7
34	219	0	7
34	220	0	7
34	221	0	7
34	222	0	7
34	223	0	7
34	224	0	7
34	225	0	7
34	226	0	7
34	227	0	7
34	228	0	7
34	229	0	7
34	230	0	7
34	231	0	7
34	232	0	7
34	233	0	7
34	234	0	7
34	235	0	7
34	236	0	7
34	237	0	7
34	238	0	7
34	239	0	7
34	240	0	7
34	241	0	7
34	242	0	7
34	243	0	7
34	244	0	7
34	245	0	7
34	246	0	7
34	247	0	7
34	248	0	7
34	249	0	7
34	250	0	7
34	251	0	7
34	252	0	7
34	253	0	7
34	254	0	7
34	255	0	7
34	256	0	7
34	257	0	7
34	258	0	7
34	259	0	7
34	260	0	7
34	261	0	7
34	262	0	7
34	263	0	7
34	264	0	7
34	265	0	7
34	266	0	7
34	267	0	7
34	268	0	7
34	269	0	7
34	270	0	7
34	271	0	7
34	272	0	7
34	273	0	7
34	274	0	7
34	275	0	7
34	276	0	7
34	277	0	7
34	278	0	7
34	279	0	7
34	280	0	7
34	281	0	7
34	282	0	7
34	283	0	7
34	284	0	7
34	285	0	7
34	286	0	7
34	287	0	7
34	288	0	7
34	289	0	7
34	290	0	7
34	291	0	7
34	292	0	7
34	293	0	7
34	294	0	7
34	295	0	7
34	296	0	7
34	297	0	7
34	298	0	7
34	299	0	7
34	300	0	7
34	301	0	7
34	302	0	7
34	303	0	7
34	304	0	7
34	305	0	7
34	306	0	7
34	307	0	7
34	308	0	7
34	309	0	7
34	310	0	7
34	311	0	7
34	312	0	7
34	313	0	7
34	314	0	7
34	315	0	7
34	316	0	7
34	317	0	7
34	318	0	7
34	319	0	7
34	320	0	7
34	321	0	7
34	322	0	7
34	323	0	7
34	324	0	7
34	325	0	7
34	326	0	7
34	327	0	7
34	328	0	7
34	329	0	7
34	330	0	7
34	331	0	7
34	332	0	7
34	333	0	7
34	334	0	7
34	335	0	7
34	336	0	7
34	337	0	7
34	338	0	7
34	339	0	7
34	340	0	7
34	341	0	7
34	342	0	7
34	343	0	7
34	344	0	7
34	345	0	7
34	346	0	7
34	347	0	7
34	348	0	7
34	349	0	7
34	350	0	7
34	351	0	7
34	352	0	7
34	353	0	7
34	354	0	7
34	355	0	7
34	356	0	7
34	357	0	7
34	358	0	7
34	359	0	7
34	360	0	7
34	361	0	7
34	362	0	7
34	363	0	7
34	364	0	7
34	365	0	7
34	366	0	7
34	367	0	7
34	368	0	7
34	369	0	7
34	370	0	7
34	371	0	7
34	372	0	7
34	373	0	7
34	374	0	7
34	375	0	7
34	376	0	7
34	377	0	7
34	378	0	7
34	379	0	7
34	380	0	7
34	381	0	7
34	382	0	7
34	383	0	7
34	384	0	7
34	385	0	7
34	386	0	7
34	387	0	7
34	388	0	7
34	389	0	7
34	390	0	7
34	391	0	7
34	392	0	7
34	393	0	7
34	394	0	7
34	395	0	7
34	396	0	7
34	397	0	7
34	398	0	7
34	399	0	7
34	400	0	7
34	401	0	7
34	402	0	7
34	403	0	7
34	404	0	7
34	405	0	7
34	406	0	7
34	407	0	7
34	408	0	7
34	409	0	7
34	410	0	7
34	411	0	7
34	412	0	7
34	413	0	7
34	414	0	7
34	415	0	7
34	416	0	7
34	417	0	7
34	418	0	7
34	419	0	7
34	420	0	7
34	421	0	7
34	422	0	7
34	423	0	7
34	424	0	7
34	425	0	7
34	426	0	7
34	427	0	7
34	428	0	7
34	429	0	7
34	430	0	7
34	431	0	7
34	432	0	7
34	433	0	7
34	434	0	7
34	435	0	7
34	436	0	7
34	437	0	7
34	438	0	7
34	439	0	7
34	440	0	7
34	441	0	7
34	442	0	7
34	443	0	7
34	444	0	7
34	445	0	7
34	446	0	7
34	447	0	7
34	448	0	7
34	449	0	7
34	450	0	7
34	451	0	7
34	452	0	7
34	453	0	7
34	454	0	7
34	455	0	7
34	456	0	7
34	457	0	7
34	458	0	7
34	459	0	7
34	460	0	7
34	461	0	7
34	462	0	7
34	463	0	7
34	464	0	7
34	465	0	7
34	466	0	7
34	467	0	7
34	468	0	7
34	469	0	7
34	470	0	7
34	471	0	7
34	472	0	7
34	473	0	7
34	474	0	7
34	475	0	7
34	476	0	7
34	477	0	7
34	478	0	7
34	479	0	7
34	480	0	7
34	481	0	7
34	482	0	7
34	483	0	7
34	484	0	7
34	485	0	7
34	486	0	7
34	487	0	7
34	488	0	7
34	489	0	7
34	490	0	7
34	491	0	7
34	492	0	7
34	493	0	7
34	494	0	7
34	495	0	7
34	496	0	7
34	497	0	7
34	498	0	7
34	499	0	7
34	500	0	7
34	501	0	7
34	502	0	7
34	503	0	7
34	504	0	7
34	505	0	7
34	506	0	7
34	507	0	7
34	508	0	7
34	509	0	7
34	510	0	7
34	511	0	7
34	512	0	7
34	513	0	7
34	514	0	7
34	515	0	7
34	516	0	7
34	517	0	7
34	518	0	7
34	519	0	7
34	520	0	7
34	521	0	7
34	522	0	7
34	523	0	7
34	524	0	7
34	525	0	7
34	526	0	7
34	527	0	7
34	528	0	7
34	529	0	7
34	530	0	7
34	531	0	7
34	532	0	7
34	533	0	7
34	534	0	7
34	535	0	7
34	536	0	7
34	537	0	7
34	538	0	7
34	539	0	7
34	540	0	7
34	541	0	7
34	542	0	7
34	543	0	7
34	544	0	7
34	545	0	7
34	546	0	7
34	547	0	7
34	548	0	7
34	549	0	7
34	550	0	7
34	551	0	7
34	552	0	7
34	553	0	7
34	554	0	7
34	555	0	7
34	556	0	7
34	557	0	7
34	558	0	7
34	559	0	7
34	560	0	7
34	561	0	7
34	562	0	7
34	563	0	7
34	564	0	7
34	565	0	7
34	566	0	7
34	567	0	7
34	568	0	7
34	569	0	7
34	570	0	7
34	571	0	7
34	572	0	7
34	573	0	7
34	574	0	7
34	575	0	7
34	576	0	7
34	577	0	7
34	578	0	7
34	579	0	7
34	580	0	7
34	581	0	7
34	582	0	7
34	583	0	7
34	584	0	7
34	585	0	7
34	586	0	7
34	587	0	7
34	588	0	7
34	589	0	7
34	590	0	7
34	591	0	7
34	592	0	7
34	593	0	7
34	594	0	7
34	595	0	7
34	596	0	7
34	597	0	7
34	598	0	7
34	599	0	7
34	600	0	7
34	601	0	7
34	602	0	7
34	603	0	7
34	604	0	7
34	605	0	7
34	606	0	7
34	607	0	7
34	608	0	7
34	609	0	7
34	610	0	7
34	611	0	7
34	612	0	7
34	613	0	7
34	614	0	7
34	615	0	7
34	616	0	7
34	617	0	7
34	618	0	7
34	619	0	7
34	620	0	7
34	621	0	7
34	622	0	7
34	623	0	7
34	624	0	7
34	625	0	7
34	626	0	7
34	627	0	7
34	628	0	7
34	629	0	7
34	630	0	7
34	631	0	7
34	632	0	7
34	633	0	7
34	634	0	7
34	635	0	7
34	636	0	7
34	637	0	7
34	638	0	7
34	639	0	7
34	640	0	7
34	641	0	7
34	642	0	7
34	643	0	7
34	644	0	7
34	645	0	7
34	646	0	7
34	647	0	7
34	648	0	7
34	649	0	7
34	650	0	7
34	651	0	7
34	652	0	7
34	653	0	7
34	654	0	7
34	655	0	7
34	656	0	7
34	657	0	7
34	658	0	7
34	659	0	7
34	660	0	7
34	661	0	7
34	662	0	7
34	663	0	7
34	664	0	7
34	665	0	7
34	666	0	7
34	667	0	7
34	668	0	7
34	669	0	7
34	670	0	7
34	671	0	7
34	672	0	7
34	673	0	7
34	674	0	7
34	675	0	7
34	676	0	7
34	677	0	7
34	678	0	7
34	679	0	7
34	680	0	7
34	681	0	7
34	682	0	7
34	683	0	7
34	684	0	7
34	685	0	7
34	686	0	7
34	687	0	7
34	688	0	7
34	689	0	7
34	690	0	7
34	691	0	7
34	692	0	7
34	693	0	7
34	694	0	7
34	695	0	7
34	696	0	7
34	697	0	7
34	698	0	7
34	699	0	7
34	700	0	7
34	701	0	7
34	702	0	7
34	703	0	7
34	704	0	7
34	705	0	7
34	706	0	7
34	707	0	7
34	708	0	7
34	709	0	7
34	710	0	7
34	711	0	7
34	712	0	7
34	713	0	7
34	714	0	7
34	715	0	7
34	716	0	7
34	717	0	7
34	718	0	7
34	719	0	7
34	720	0	7
34	721	0	7
34	722	0	7
34	723	0	7
34	724	0	7
34	725	0	7
34	726	0	7
34	727	0	7
34	728	0	7
34	729	0	7
34	730	0	7
34	731	0	7
34	732	0	7
34	733	0	7
34	734	0	7
34	735	0	7
34	736	0	7
34	737	0	7
34	738	0	7
34	739	0	7
34	740	0	7
34	741	0	7
34	742	0	7
34	743	0	7
34	744	0	7
34	745	0	7
34	746	0	7
34	747	0	7
34	748	0	7
34	749	0	7
34	750	0	7
34	751	0	7
34	752	0	7
34	753	0	7
34	754	0	7
34	755	0	7
34	756	0	7
34	757	0	7
34	758	0	7
34	759	0	7
34	760	0	7
34	761	0	7
34	762	0	7
34	763	0	7
34	764	0	7
34	765	0	7
34	766	0	7
34	767	0	7
34	768	0	7
34	769	0	7
34	771	0	7
34	772	0	7
34	773	0	7
34	775	0	7
34	777	0	7
34	778	0	7
34	781	0	7
34	782	0	7
34	784	0	7
34	785	0	7
34	787	0	7
34	788	0	7
34	789	0	7
34	790	0	7
34	791	0	7
34	793	0	7
34	796	0	7
34	800	0	7
34	802	0	7
34	803	0	7
34	804	0	7
34	805	0	7
34	808	0	7
35	1	0	17
35	2	0	17
35	3	0	17
35	4	0	17
35	5	0	17
35	6	0	17
35	7	0	17
35	8	0	17
35	9	0	17
35	10	0	17
35	11	0	17
35	12	0	17
35	13	0	17
35	14	0	17
35	15	0	17
35	16	0	17
35	17	0	17
35	18	0	17
35	19	0	17
35	20	0	17
35	21	0	17
35	22	0	17
35	23	0	17
35	24	0	17
35	25	0	17
35	26	0	17
35	27	0	17
35	28	0	17
35	29	0	17
35	30	0	17
35	31	0	17
35	32	0	17
35	33	0	17
35	34	0	17
35	35	0	17
35	36	0	17
35	37	0	17
35	38	0	17
35	39	0	17
35	40	0	17
35	41	0	17
35	42	0	17
35	43	0	17
35	44	0	17
35	45	0	17
35	46	0	17
35	47	0	17
35	48	0	17
35	49	0	17
35	50	0	17
35	51	0	17
35	52	0	17
35	53	0	17
35	54	0	17
35	55	0	17
35	56	0	17
35	57	0	17
35	58	0	17
35	59	0	17
35	60	0	17
35	61	0	17
35	62	0	17
35	63	0	17
35	64	0	17
35	65	0	17
35	66	0	17
35	67	0	17
35	68	0	17
35	69	0	17
35	70	0	17
35	71	0	17
35	72	0	17
35	73	0	17
35	74	0	17
35	75	0	17
35	76	0	17
35	77	0	17
35	78	0	17
35	79	0	17
35	80	0	17
35	81	0	17
35	82	0	17
35	83	0	17
35	84	0	17
35	85	0	17
35	86	0	17
35	87	0	17
35	88	0	17
35	89	0	17
35	90	0	17
35	91	0	17
35	92	0	17
35	93	0	17
35	94	0	17
35	95	0	17
35	96	0	17
35	97	0	17
35	98	0	17
35	99	0	17
35	100	0	17
35	101	0	17
35	102	0	17
35	103	0	17
35	104	0	17
35	105	0	17
35	106	0	17
35	107	0	17
35	108	0	17
35	109	0	17
35	110	0	17
35	111	0	17
35	112	0	17
35	113	0	17
35	114	0	17
35	115	0	17
35	116	0	17
35	117	0	17
35	118	0	17
35	119	0	17
35	120	0	17
35	121	0	17
35	122	0	17
35	123	0	17
35	124	0	17
35	125	0	17
35	126	0	17
35	127	0	17
35	128	0	17
35	129	0	17
35	130	0	17
35	131	0	17
35	132	0	17
35	133	0	17
35	134	0	17
35	135	0	17
35	136	0	17
35	137	0	17
35	138	0	17
35	139	0	17
35	140	0	17
35	141	0	17
35	142	0	17
35	143	0	17
35	144	0	17
35	145	0	17
35	146	0	17
35	147	0	17
35	148	0	17
35	149	0	17
35	150	0	17
35	151	0	17
35	152	0	17
35	153	0	17
35	154	0	17
35	155	0	17
35	156	0	17
35	157	0	17
35	158	0	17
35	159	0	17
35	160	0	17
35	161	0	17
35	162	0	17
35	163	0	17
35	164	0	17
35	165	0	17
35	166	0	17
35	167	0	17
35	168	0	17
35	169	0	17
35	170	0	17
35	171	0	17
35	172	0	17
35	173	0	17
35	174	0	17
35	175	0	17
35	176	0	17
35	177	0	17
35	178	0	17
35	179	0	17
35	180	0	17
35	181	0	17
35	182	0	17
35	183	0	17
35	184	0	17
35	185	0	17
35	186	0	17
35	187	0	17
35	188	0	17
35	189	0	17
35	190	0	17
35	191	0	17
35	192	0	17
35	193	0	17
35	194	0	17
35	195	0	17
35	196	0	17
35	197	0	17
35	198	0	17
35	199	0	17
35	200	0	17
35	201	0	17
35	202	0	17
35	203	0	17
35	204	0	17
35	205	0	17
35	206	0	17
35	207	0	17
35	208	0	17
35	209	0	17
35	210	0	17
35	211	0	17
35	212	0	17
35	213	0	17
35	214	0	17
35	215	0	17
35	216	0	17
35	217	0	17
35	218	0	17
35	219	0	17
35	220	0	17
35	221	0	17
35	222	0	17
35	223	0	17
35	224	0	17
35	225	0	17
35	226	0	17
35	227	0	17
35	228	0	17
35	229	0	17
35	230	0	17
35	231	0	17
35	232	0	17
35	233	0	17
35	234	0	17
35	235	0	17
35	236	0	17
35	237	0	17
35	238	0	17
35	239	0	17
35	240	0	17
35	241	0	17
35	242	0	17
35	243	0	17
35	244	0	17
35	245	0	17
35	246	0	17
35	247	0	17
35	248	0	17
35	249	0	17
35	250	0	17
35	251	0	17
35	252	0	17
35	253	0	17
35	254	0	17
35	255	0	17
35	256	0	17
35	257	0	17
35	258	0	17
35	259	0	17
35	260	0	17
35	261	0	17
35	262	0	17
35	263	0	17
35	264	0	17
35	265	0	17
35	266	0	17
35	267	0	17
35	268	0	17
35	269	0	17
35	270	0	17
35	271	0	17
35	272	0	17
35	273	0	17
35	274	0	17
35	275	0	17
35	276	0	17
35	277	0	17
35	278	0	17
35	279	0	17
35	280	0	17
35	281	0	17
35	282	0	17
35	283	0	17
35	284	0	17
35	285	0	17
35	286	0	17
35	287	0	17
35	288	0	17
35	289	0	17
35	290	0	17
35	291	0	17
35	292	0	17
35	293	0	17
35	294	0	17
35	295	0	17
35	296	0	17
35	297	0	17
35	298	0	17
35	299	0	17
35	300	0	17
35	301	0	17
35	302	0	17
35	303	0	17
35	304	0	17
35	305	0	17
35	306	0	17
35	307	0	17
35	308	0	17
35	309	0	17
35	310	0	17
35	311	0	17
35	312	0	17
35	313	0	17
35	314	0	17
35	315	0	17
35	316	0	17
35	317	0	17
35	318	0	17
35	319	0	17
35	320	0	17
35	321	0	17
35	322	0	17
35	323	0	17
35	324	0	17
35	325	0	17
35	326	0	17
35	327	0	17
35	328	0	17
35	329	0	17
35	330	0	17
35	331	0	17
35	332	0	17
35	333	0	17
35	334	0	17
35	335	0	17
35	336	0	17
35	337	0	17
35	338	0	17
35	339	0	17
35	340	0	17
35	341	0	17
35	342	0	17
35	343	0	17
35	344	0	17
35	345	0	17
35	346	0	17
35	347	0	17
35	348	0	17
35	349	0	17
35	350	0	17
35	351	0	17
35	352	0	17
35	353	0	17
35	354	0	17
35	355	0	17
35	356	0	17
35	357	0	17
35	358	0	17
35	359	0	17
35	360	0	17
35	361	0	17
35	362	0	17
35	363	0	17
35	364	0	17
35	365	0	17
35	366	0	17
35	367	0	17
35	368	0	17
35	369	0	17
35	370	0	17
35	371	0	17
35	372	0	17
35	373	0	17
35	374	0	17
35	375	0	17
35	376	0	17
35	377	0	17
35	378	0	17
35	379	0	17
35	380	0	17
35	381	0	17
35	382	0	17
35	383	0	17
35	384	0	17
35	385	0	17
35	386	0	17
35	387	0	17
35	388	0	17
35	389	0	17
35	390	0	17
35	391	0	17
35	392	0	17
35	393	0	17
35	394	0	17
35	395	0	17
35	396	0	17
35	397	0	17
35	398	0	17
35	399	0	17
35	400	0	17
35	401	0	17
35	402	0	17
35	403	0	17
35	404	0	17
35	405	0	17
35	406	0	17
35	407	0	17
35	408	0	17
35	409	0	17
35	410	0	17
35	411	0	17
35	412	0	17
35	413	0	17
35	414	0	17
35	415	0	17
35	416	0	17
35	417	0	17
35	418	0	17
35	419	0	17
35	420	0	17
35	421	0	17
35	422	0	17
35	423	0	17
35	424	0	17
35	425	0	17
35	426	0	17
35	427	0	17
35	428	0	17
35	429	0	17
35	430	0	17
35	431	0	17
35	432	0	17
35	433	0	17
35	434	0	17
35	435	0	17
35	436	0	17
35	437	0	17
35	438	0	17
35	439	0	17
35	440	0	17
35	441	0	17
35	442	0	17
35	443	0	17
35	444	0	17
35	445	0	17
35	446	0	17
35	447	0	17
35	448	0	17
35	449	0	17
35	450	0	17
35	451	0	17
35	452	0	17
35	453	0	17
35	454	0	17
35	455	0	17
35	456	0	17
35	457	0	17
35	458	0	17
35	459	0	17
35	460	0	17
35	461	0	17
35	462	0	17
35	463	0	17
35	464	0	17
35	465	0	17
35	466	0	17
35	467	0	17
35	468	0	17
35	469	0	17
35	470	0	17
35	471	0	17
35	472	0	17
35	473	0	17
35	474	0	17
35	475	0	17
35	476	0	17
35	477	0	17
35	478	0	17
35	479	0	17
35	480	0	17
35	481	0	17
35	482	0	17
35	483	0	17
35	484	0	17
35	485	0	17
35	486	0	17
35	487	0	17
35	488	0	17
35	489	0	17
35	490	0	17
35	491	0	17
35	492	0	17
35	493	0	17
35	494	0	17
35	495	0	17
35	496	0	17
35	497	0	17
35	498	0	17
35	499	0	17
35	500	0	17
35	501	0	17
35	502	0	17
35	503	0	17
35	504	0	17
35	505	0	17
35	506	0	17
35	507	0	17
35	508	0	17
35	509	0	17
35	510	0	17
35	511	0	17
35	512	0	17
35	513	0	17
35	514	0	17
35	515	0	17
35	516	0	17
35	517	0	17
35	518	0	17
35	519	0	17
35	520	0	17
35	521	0	17
35	522	0	17
35	523	0	17
35	524	0	17
35	525	0	17
35	526	0	17
35	527	0	17
35	528	0	17
35	529	0	17
35	530	0	17
35	531	0	17
35	532	0	17
35	533	0	17
35	534	0	17
35	535	0	17
35	536	0	17
35	537	0	17
35	538	0	17
35	539	0	17
35	540	0	17
35	541	0	17
35	542	0	17
35	543	0	17
35	544	0	17
35	545	0	17
35	546	0	17
35	547	0	17
35	548	0	17
35	549	0	17
35	550	0	17
35	551	0	17
35	552	0	17
35	553	0	17
35	554	0	17
35	555	0	17
35	556	0	17
35	557	0	17
35	558	0	17
35	559	0	17
35	560	0	17
35	561	0	17
35	562	0	17
35	563	0	17
35	564	0	17
35	565	0	17
35	566	0	17
35	567	0	17
35	568	0	17
35	569	0	17
35	570	0	17
35	571	0	17
35	572	0	17
35	573	0	17
35	574	0	17
35	575	0	17
35	576	0	17
35	577	0	17
35	578	0	17
35	579	0	17
35	580	0	17
35	581	0	17
35	582	0	17
35	583	0	17
35	584	0	17
35	585	0	17
35	586	0	17
35	587	0	17
35	588	0	17
35	589	0	17
35	590	0	17
35	591	0	17
35	592	0	17
35	593	0	17
35	594	0	17
35	595	0	17
35	596	0	17
35	597	0	17
35	598	0	17
35	599	0	17
35	600	0	17
35	602	0	17
35	603	0	17
35	604	0	17
35	605	0	17
35	606	0	17
35	607	0	17
35	608	0	17
35	609	0	17
35	610	0	17
35	611	0	17
35	612	0	17
35	613	0	17
35	614	0	17
35	615	0	17
35	616	0	17
35	618	0	17
35	619	0	17
35	620	0	17
35	621	0	17
35	622	0	17
35	623	0	17
35	624	0	17
35	625	0	17
35	626	0	17
35	627	0	17
35	628	0	17
35	629	0	17
35	630	0	17
35	631	0	17
35	632	0	17
35	634	0	17
35	635	0	17
35	636	0	17
35	637	0	17
35	638	0	17
35	639	0	17
35	640	0	17
35	641	0	17
35	642	0	17
35	643	0	17
35	644	0	17
35	645	0	17
35	646	0	17
35	647	0	17
35	648	0	17
35	650	0	17
35	651	0	17
35	652	0	17
35	653	0	17
35	654	0	17
35	655	0	17
35	656	0	17
35	657	0	17
35	658	0	17
35	659	0	17
35	660	0	17
35	661	0	17
35	662	0	17
35	663	0	17
35	664	0	17
35	665	0	17
35	666	0	17
35	667	0	17
35	668	0	17
35	669	0	17
35	670	0	17
35	671	0	17
35	672	0	17
35	673	0	17
35	674	0	17
35	675	0	17
35	676	0	17
35	677	0	17
35	678	0	17
35	679	0	17
35	680	0	17
35	681	0	17
35	682	0	17
35	683	0	17
35	684	0	17
35	685	0	17
35	686	0	17
35	687	0	17
35	688	0	17
35	689	0	17
35	690	0	17
35	691	0	17
35	692	0	17
35	693	0	17
35	694	0	17
35	695	0	17
35	696	0	17
35	697	0	17
35	698	0	17
35	699	0	17
35	700	0	17
35	701	0	17
35	702	0	17
35	703	0	17
35	704	0	17
35	705	0	17
35	706	0	17
35	707	0	17
35	708	0	17
35	709	0	17
35	710	0	17
35	711	0	17
35	712	0	17
35	713	0	17
35	714	0	17
35	715	0	17
35	716	0	17
35	717	0	17
35	718	0	17
35	719	0	17
35	720	0	17
35	721	0	17
35	722	0	17
35	723	0	17
35	724	0	17
35	725	0	17
35	726	0	17
35	727	0	17
35	728	0	17
35	729	0	17
35	730	0	17
35	731	0	17
35	732	0	17
35	733	0	17
35	734	0	17
35	735	0	17
35	736	0	17
35	737	0	17
35	738	0	17
35	739	0	17
35	740	0	17
35	741	0	17
35	742	0	17
35	743	0	17
35	744	0	17
35	745	0	17
35	746	0	17
35	747	0	17
35	748	0	17
35	749	0	17
35	750	0	17
35	751	0	17
35	752	0	17
35	753	0	17
35	754	0	17
35	755	0	17
35	756	0	17
35	757	0	17
35	758	0	17
35	759	0	17
35	760	0	17
35	761	0	17
35	762	0	17
35	763	0	17
35	764	0	17
35	765	0	17
35	766	0	17
35	767	0	17
35	768	0	17
35	769	0	17
35	771	0	17
35	772	0	17
35	773	0	17
35	775	0	17
35	777	0	17
35	778	0	17
35	781	0	17
35	782	0	17
35	784	0	17
35	785	0	17
35	787	0	17
35	788	0	17
35	789	0	17
35	790	0	17
35	791	0	17
35	793	0	17
35	796	0	17
35	800	0	17
35	802	0	17
35	803	0	17
35	804	0	17
35	805	0	17
35	808	0	17
36	1	0	7
36	2	0	7
36	3	0	7
36	4	0	7
36	5	0	7
36	6	0	7
36	7	0	7
36	8	0	7
36	9	0	7
36	10	0	7
36	11	0	7
36	12	0	7
36	13	0	7
36	14	0	7
36	15	0	7
36	16	0	7
36	17	0	7
36	18	0	7
36	19	0	7
36	20	0	7
36	21	0	7
36	22	0	7
36	23	0	7
36	24	0	7
36	25	0	7
36	26	0	7
36	27	0	7
36	28	0	7
36	29	0	7
36	30	0	7
36	31	0	7
36	32	0	7
36	33	0	7
36	34	0	7
36	35	0	7
36	36	0	7
36	37	0	7
36	38	0	7
36	39	0	7
36	40	0	7
36	41	0	7
36	42	0	7
36	43	0	7
36	44	0	7
36	45	0	7
36	46	0	7
36	47	0	7
36	48	0	7
36	49	0	7
36	50	0	7
36	51	0	7
36	52	0	7
36	53	0	7
36	54	0	7
36	55	0	7
36	56	0	7
36	57	0	7
36	58	0	7
36	59	0	7
36	60	0	7
36	61	0	7
36	62	0	7
36	63	0	7
36	64	0	7
36	65	0	7
36	66	0	7
36	67	0	7
36	68	0	7
36	69	0	7
36	70	0	7
36	71	0	7
36	72	0	7
36	73	0	7
36	74	0	7
36	75	0	7
36	76	0	7
36	77	0	7
36	78	0	7
36	79	0	7
36	80	0	7
36	81	0	7
36	82	0	7
36	83	0	7
36	84	0	7
36	85	0	7
36	86	0	7
36	87	0	7
36	88	0	7
36	89	0	7
36	90	0	7
36	91	0	7
36	92	0	7
36	93	0	7
36	94	0	7
36	95	0	7
36	96	0	7
36	97	0	7
36	98	0	7
36	99	0	7
36	100	0	7
36	101	0	7
36	102	0	7
36	103	0	7
36	104	0	7
36	105	0	7
36	106	0	7
36	107	0	7
36	108	0	7
36	109	0	7
36	110	0	7
36	111	0	7
36	112	0	7
36	113	0	7
36	114	0	7
36	115	0	7
36	116	0	7
36	117	0	7
36	118	0	7
36	119	0	7
36	120	0	7
36	121	0	7
36	122	0	7
36	123	0	7
36	124	0	7
36	125	0	7
36	126	0	7
36	127	0	7
36	128	0	7
36	129	0	7
36	130	0	7
36	131	0	7
36	132	0	7
36	133	0	7
36	134	0	7
36	135	0	7
36	136	0	7
36	137	0	7
36	138	0	7
36	139	0	7
36	140	0	7
36	141	0	7
36	142	0	7
36	143	0	7
36	144	0	7
36	145	0	7
36	146	0	7
36	147	0	7
36	148	0	7
36	149	0	7
36	150	0	7
36	151	0	7
36	152	0	7
36	153	0	7
36	154	0	7
36	155	0	7
36	156	0	7
36	157	0	7
36	158	0	7
36	159	0	7
36	160	0	7
36	161	0	7
36	162	0	7
36	163	0	7
36	164	0	7
36	165	0	7
36	166	0	7
36	167	0	7
36	168	0	7
36	169	0	7
36	170	0	7
36	171	0	7
36	172	0	7
36	173	0	7
36	174	0	7
36	175	0	7
36	176	0	7
36	177	0	7
36	178	0	7
36	179	0	7
36	180	0	7
36	181	0	7
36	182	0	7
36	183	0	7
36	184	0	7
36	185	0	7
36	186	0	7
36	187	0	7
36	188	0	7
36	189	0	7
36	190	0	7
36	191	0	7
36	192	0	7
36	193	0	7
36	194	0	7
36	195	0	7
36	196	0	7
36	197	0	7
36	198	0	7
36	199	0	7
36	200	0	7
36	201	0	7
36	202	0	7
36	203	0	7
36	204	0	7
36	205	0	7
36	206	0	7
36	207	0	7
36	208	0	7
36	209	0	7
36	210	0	7
36	211	0	7
36	212	0	7
36	213	0	7
36	214	0	7
36	215	0	7
36	216	0	7
36	217	0	7
36	218	0	7
36	219	0	7
36	220	0	7
36	221	0	7
36	222	0	7
36	223	0	7
36	224	0	7
36	225	0	7
36	226	0	7
36	227	0	7
36	228	0	7
36	229	0	7
36	230	0	7
36	231	0	7
36	232	0	7
36	233	0	7
36	234	0	7
36	235	0	7
36	236	0	7
36	237	0	7
36	238	0	7
36	239	0	7
36	240	0	7
36	241	0	7
36	242	0	7
36	243	0	7
36	244	0	7
36	245	0	7
36	246	0	7
36	247	0	7
36	248	0	7
36	249	0	7
36	250	0	7
36	251	0	7
36	252	0	7
36	253	0	7
36	254	0	7
36	255	0	7
36	256	0	7
36	257	0	7
36	258	0	7
36	259	0	7
36	260	0	7
36	261	0	7
36	262	0	7
36	263	0	7
36	264	0	7
36	265	0	7
36	266	0	7
36	267	0	7
36	268	0	7
36	269	0	7
36	270	0	7
36	271	0	7
36	272	0	7
36	273	0	7
36	274	0	7
36	275	0	7
36	276	0	7
36	277	0	7
36	278	0	7
36	279	0	7
36	280	0	7
36	281	0	7
36	282	0	7
36	283	0	7
36	284	0	7
36	285	0	7
36	286	0	7
36	287	0	7
36	288	0	7
36	289	0	7
36	290	0	7
36	291	0	7
36	292	0	7
36	293	0	7
36	294	0	7
36	295	0	7
36	296	0	7
36	297	0	7
36	298	0	7
36	299	0	7
36	300	0	7
36	301	0	7
36	302	0	7
36	303	0	7
36	304	0	7
36	305	0	7
36	306	0	7
36	307	0	7
36	308	0	7
36	309	0	7
36	310	0	7
36	311	0	7
36	312	0	7
36	313	0	7
36	314	0	7
36	315	0	7
36	316	0	7
36	317	0	7
36	318	0	7
36	319	0	7
36	320	0	7
36	321	0	7
36	322	0	7
36	323	0	7
36	324	0	7
36	325	0	7
36	326	0	7
36	327	0	7
36	328	0	7
36	329	0	7
36	330	0	7
36	331	0	7
36	332	0	7
36	333	0	7
36	334	0	7
36	335	0	7
36	336	0	7
36	337	0	7
36	338	0	7
36	339	0	7
36	340	0	7
36	341	0	7
36	342	0	7
36	343	0	7
36	344	0	7
36	345	0	7
36	346	0	7
36	347	0	7
36	348	0	7
36	349	0	7
36	350	0	7
36	351	0	7
36	352	0	7
36	353	0	7
36	354	0	7
36	355	0	7
36	356	0	7
36	357	0	7
36	358	0	7
36	359	0	7
36	360	0	7
36	361	0	7
36	362	0	7
36	363	0	7
36	364	0	7
36	365	0	7
36	366	0	7
36	367	0	7
36	368	0	7
36	369	0	7
36	370	0	7
36	371	0	7
36	372	0	7
36	373	0	7
36	374	0	7
36	375	0	7
36	376	0	7
36	377	0	7
36	378	0	7
36	379	0	7
36	380	0	7
36	381	0	7
36	382	0	7
36	383	0	7
36	384	0	7
36	385	0	7
36	386	0	7
36	387	0	7
36	388	0	7
36	389	0	7
36	390	0	7
36	391	0	7
36	392	0	7
36	393	0	7
36	394	0	7
36	395	0	7
36	396	0	7
36	397	0	7
36	398	0	7
36	399	0	7
36	400	0	7
36	401	0	7
36	402	0	7
36	403	0	7
36	404	0	7
36	405	0	7
36	406	0	7
36	407	0	7
36	408	0	7
36	409	0	7
36	410	0	7
36	411	0	7
36	412	0	7
36	413	0	7
36	414	0	7
36	415	0	7
36	416	0	7
36	417	0	7
36	418	0	7
36	419	0	7
36	420	0	7
36	421	0	7
36	422	0	7
36	423	0	7
36	424	0	7
36	425	0	7
36	426	0	7
36	427	0	7
36	428	0	7
36	429	0	7
36	430	0	7
36	431	0	7
36	432	0	7
36	433	0	7
36	434	0	7
36	435	0	7
36	436	0	7
36	437	0	7
36	438	0	7
36	439	0	7
36	440	0	7
36	441	0	7
36	442	0	7
36	443	0	7
36	444	0	7
36	445	0	7
36	446	0	7
36	447	0	7
36	448	0	7
36	449	0	7
36	450	0	7
36	451	0	7
36	452	0	7
36	453	0	7
36	454	0	7
36	455	0	7
36	456	0	7
36	457	0	7
36	458	0	7
36	459	0	7
36	460	0	7
36	461	0	7
36	462	0	7
36	463	0	7
36	464	0	7
36	465	0	7
36	466	0	7
36	467	0	7
36	468	0	7
36	469	0	7
36	470	0	7
36	471	0	7
36	472	0	7
36	473	0	7
36	474	0	7
36	475	0	7
36	476	0	7
36	477	0	7
36	478	0	7
36	479	0	7
36	480	0	7
36	481	0	7
36	482	0	7
36	483	0	7
36	484	0	7
36	485	0	7
36	486	0	7
36	487	0	7
36	488	0	7
36	489	0	7
36	490	0	7
36	491	0	7
36	492	0	7
36	493	0	7
36	494	0	7
36	495	0	7
36	496	0	7
36	497	0	7
36	498	0	7
36	499	0	7
36	500	0	7
36	501	0	7
36	502	0	7
36	503	0	7
36	504	0	7
36	505	0	7
36	506	0	7
36	507	0	7
36	508	0	7
36	509	0	7
36	510	0	7
36	511	0	7
36	512	0	7
36	513	0	7
36	514	0	7
36	515	0	7
36	516	0	7
36	517	0	7
36	518	0	7
36	519	0	7
36	520	0	7
36	521	0	7
36	522	0	7
36	523	0	7
36	524	0	7
36	525	0	7
36	526	0	7
36	527	0	7
36	528	0	7
36	529	0	7
36	530	0	7
36	531	0	7
36	532	0	7
36	533	0	7
36	534	0	7
36	535	0	7
36	536	0	7
36	537	0	7
36	538	0	7
36	539	0	7
36	540	0	7
36	541	0	7
36	542	0	7
36	543	0	7
36	544	0	7
36	545	0	7
36	546	0	7
36	547	0	7
36	548	0	7
36	549	0	7
36	550	0	7
36	551	0	7
36	552	0	7
36	553	0	7
36	554	0	7
36	555	0	7
36	556	0	7
36	557	0	7
36	558	0	7
36	559	0	7
36	560	0	7
36	561	0	7
36	562	0	7
36	563	0	7
36	564	0	7
36	565	0	7
36	566	0	7
36	567	0	7
36	568	0	7
36	569	0	7
36	570	0	7
36	571	0	7
36	572	0	7
36	573	0	7
36	574	0	7
36	575	0	7
36	576	0	7
36	577	0	7
36	578	0	7
36	579	0	7
36	580	0	7
36	581	0	7
36	582	0	7
36	583	0	7
36	584	0	7
36	585	0	7
36	586	0	7
36	587	0	7
36	588	0	7
36	589	0	7
36	590	0	7
36	591	0	7
36	592	0	7
36	593	0	7
36	594	0	7
36	595	0	7
36	596	0	7
36	597	0	7
36	598	0	7
36	599	0	7
36	600	0	7
36	601	0	7
36	602	0	7
36	603	0	7
36	604	0	7
36	605	0	7
36	606	0	7
36	607	0	7
36	608	0	7
36	609	0	7
36	610	0	7
36	611	0	7
36	612	0	7
36	613	0	7
36	614	0	7
36	615	0	7
36	616	0	7
36	617	0	7
36	618	0	7
36	619	0	7
36	620	0	7
36	621	0	7
36	622	0	7
36	623	0	7
36	624	0	7
36	625	0	7
36	626	0	7
36	627	0	7
36	628	0	7
36	629	0	7
36	630	0	7
36	631	0	7
36	632	0	7
36	633	0	7
36	634	0	7
36	635	0	7
36	636	0	7
36	637	0	7
36	638	0	7
36	639	0	7
36	640	0	7
36	641	0	7
36	642	0	7
36	643	0	7
36	644	0	7
36	645	0	7
36	646	0	7
36	647	0	7
36	648	0	7
36	649	0	7
36	650	0	7
36	651	0	7
36	652	0	7
36	653	0	7
36	654	0	7
36	655	0	7
36	656	0	7
36	657	0	7
36	658	0	7
36	659	0	7
36	660	0	7
36	661	0	7
36	662	0	7
36	663	0	7
36	664	0	7
36	665	0	7
36	666	0	7
36	667	0	7
36	668	0	7
36	669	0	7
36	670	0	7
36	671	0	7
36	672	0	7
36	673	0	7
36	674	0	7
36	675	0	7
36	676	0	7
36	677	0	7
36	678	0	7
36	679	0	7
36	680	0	7
36	681	0	7
36	682	0	7
36	683	0	7
36	684	0	7
36	685	0	7
36	686	0	7
36	687	0	7
36	688	0	7
36	689	0	7
36	690	0	7
36	691	0	7
36	692	0	7
36	693	0	7
36	694	0	7
36	695	0	7
36	696	0	7
36	697	0	7
36	698	0	7
36	699	0	7
36	700	0	7
36	701	0	7
36	702	0	7
36	703	0	7
36	704	0	7
36	705	0	7
36	706	0	7
36	707	0	7
36	708	0	7
36	709	0	7
36	710	0	7
36	711	0	7
36	712	0	7
36	713	0	7
36	714	0	7
36	715	0	7
36	716	0	7
36	717	0	7
36	718	0	7
36	719	0	7
36	720	0	7
36	721	0	7
36	722	0	7
36	723	0	7
36	724	0	7
36	725	0	7
36	726	0	7
36	727	0	7
36	728	0	7
36	729	0	7
36	730	0	7
36	731	0	7
36	732	0	7
36	733	0	7
36	734	0	7
36	735	0	7
36	736	0	7
36	737	0	7
36	738	0	7
36	739	0	7
36	740	0	7
36	741	0	7
36	742	0	7
36	743	0	7
36	744	0	7
36	745	0	7
36	746	0	7
36	747	0	7
36	748	0	7
36	749	0	7
36	750	0	7
36	751	0	7
36	752	0	7
36	753	0	7
36	754	0	7
36	755	0	7
36	756	0	7
36	757	0	7
36	758	0	7
36	759	0	7
36	760	0	7
36	761	0	7
36	762	0	7
36	763	0	7
36	764	0	7
36	765	0	7
36	766	0	7
36	767	0	7
36	768	0	7
36	769	0	7
36	771	0	7
36	772	0	7
36	773	0	7
36	775	0	7
36	777	0	7
36	778	0	7
36	781	0	7
36	782	0	7
36	784	0	7
36	785	0	7
36	787	0	7
36	788	0	7
36	789	0	7
36	790	0	7
36	791	0	7
36	793	0	7
36	796	0	7
36	800	0	7
36	802	0	7
36	803	0	7
36	804	0	7
36	805	0	7
36	808	0	7
37	1	0	5
37	2	0	5
37	3	0	5
37	4	0	5
37	5	0	5
37	6	0	5
37	7	0	5
37	8	0	5
37	9	0	5
37	10	0	5
37	11	0	5
37	12	0	5
37	13	0	5
37	14	0	5
37	15	0	5
37	16	0	5
37	17	0	5
37	18	0	5
37	19	0	5
37	20	0	5
37	21	0	5
37	22	0	5
37	23	0	5
37	24	0	5
37	25	0	5
37	26	0	5
37	27	0	5
37	28	0	5
37	29	0	5
37	30	0	5
37	31	0	5
37	32	0	5
37	33	0	5
37	34	0	5
37	35	0	5
37	36	0	5
37	37	0	5
37	38	0	5
37	39	0	5
37	40	0	5
37	41	0	5
37	42	0	5
37	43	0	5
37	44	0	5
37	45	0	5
37	46	0	5
37	47	0	5
37	48	0	5
37	49	0	5
37	50	0	5
37	51	0	5
37	52	0	5
37	53	0	5
37	54	0	5
37	55	0	5
37	56	0	5
37	57	0	5
37	58	0	5
37	59	0	5
37	60	0	5
37	61	0	5
37	62	0	5
37	63	0	5
37	64	0	5
37	65	0	5
37	66	0	5
37	67	0	5
37	68	0	5
37	69	0	5
37	70	0	5
37	71	0	5
37	72	0	5
37	73	0	5
37	74	0	5
37	75	0	5
37	76	0	5
37	77	0	5
37	78	0	5
37	79	0	5
37	80	0	5
37	81	0	5
37	82	0	5
37	83	0	5
37	84	0	5
37	85	0	5
37	86	0	5
37	87	0	5
37	88	0	5
37	89	0	5
37	90	0	5
37	91	0	5
37	92	0	5
37	93	0	5
37	94	0	5
37	95	0	5
37	96	0	5
37	97	0	5
37	98	0	5
37	99	0	5
37	100	0	5
37	101	0	5
37	102	0	5
37	103	0	5
37	104	0	5
37	105	0	5
37	106	0	5
37	107	0	5
37	108	0	5
37	109	0	5
37	110	0	5
37	111	0	5
37	112	0	5
37	113	0	5
37	114	0	5
37	115	0	5
37	116	0	5
37	117	0	5
37	118	0	5
37	119	0	5
37	120	0	5
37	121	0	5
37	122	0	5
37	123	0	5
37	124	0	5
37	125	0	5
37	126	0	5
37	127	0	5
37	128	0	5
37	129	0	5
37	130	0	5
37	131	0	5
37	132	0	5
37	133	0	5
37	134	0	5
37	135	0	5
37	136	0	5
37	137	0	5
37	138	0	5
37	139	0	5
37	140	0	5
37	141	0	5
37	142	0	5
37	143	0	5
37	144	0	5
37	145	0	5
37	146	0	5
37	147	0	5
37	148	0	5
37	149	0	5
37	150	0	5
37	151	0	5
37	152	0	5
37	153	0	5
37	154	0	5
37	155	0	5
37	156	0	5
37	157	0	5
37	158	0	5
37	159	0	5
37	160	0	5
37	161	0	5
37	162	0	5
37	163	0	5
37	164	0	5
37	165	0	5
37	166	0	5
37	167	0	5
37	168	0	5
37	169	0	5
37	170	0	5
37	171	0	5
37	172	0	5
37	173	0	5
37	174	0	5
37	175	0	5
37	176	0	5
37	177	0	5
37	178	0	5
37	179	0	5
37	180	0	5
37	181	0	5
37	182	0	5
37	183	0	5
37	184	0	5
37	185	0	5
37	186	0	5
37	187	0	5
37	188	0	5
37	189	0	5
37	190	0	5
37	191	0	5
37	192	0	5
37	193	0	5
37	194	0	5
37	195	0	5
37	196	0	5
37	197	0	5
37	198	0	5
37	199	0	5
37	200	0	5
37	201	0	5
37	202	0	5
37	203	0	5
37	204	0	5
37	205	0	5
37	206	0	5
37	207	0	5
37	208	0	5
37	209	0	5
37	210	0	5
37	211	0	5
37	212	0	5
37	213	0	5
37	214	0	5
37	215	0	5
37	216	0	5
37	217	0	5
37	218	0	5
37	219	0	5
37	220	0	5
37	221	0	5
37	222	0	5
37	223	0	5
37	224	0	5
37	225	0	5
37	226	0	5
37	227	0	5
37	228	0	5
37	229	0	5
37	230	0	5
37	231	0	5
37	232	0	5
37	233	0	5
37	234	0	5
37	235	0	5
37	236	0	5
37	237	0	5
37	238	0	5
37	239	0	5
37	240	0	5
37	241	0	5
37	242	0	5
37	243	0	5
37	244	0	5
37	245	0	5
37	246	0	5
37	247	0	5
37	248	0	5
37	249	0	5
37	250	0	5
37	251	0	5
37	252	0	5
37	253	0	5
37	254	0	5
37	255	0	5
37	256	0	5
37	257	0	5
37	258	0	5
37	259	0	5
37	260	0	5
37	261	0	5
37	262	0	5
37	263	0	5
37	264	0	5
37	265	0	5
37	266	0	5
37	267	0	5
37	268	0	5
37	269	0	5
37	270	0	5
37	271	0	5
37	272	0	5
37	273	0	5
37	274	0	5
37	275	0	5
37	276	0	5
37	277	0	5
37	278	0	5
37	279	0	5
37	280	0	5
37	281	0	5
37	282	0	5
37	283	0	5
37	284	0	5
37	285	0	5
37	286	0	5
37	287	0	5
37	288	0	5
37	289	0	5
37	290	0	5
37	291	0	5
37	292	0	5
37	293	0	5
37	294	0	5
37	295	0	5
37	296	0	5
37	297	0	5
37	298	0	5
37	299	0	5
37	300	0	5
37	301	0	5
37	302	0	5
37	303	0	5
37	304	0	5
37	305	0	5
37	306	0	5
37	307	0	5
37	308	0	5
37	309	0	5
37	310	0	5
37	311	0	5
37	312	0	5
37	313	0	5
37	314	0	5
37	315	0	5
37	316	0	5
37	317	0	5
37	318	0	5
37	319	0	5
37	320	0	5
37	321	0	5
37	322	0	5
37	323	0	5
37	324	0	5
37	325	0	5
37	326	0	5
37	327	0	5
37	328	0	5
37	329	0	5
37	330	0	5
37	331	0	5
37	332	0	5
37	333	0	5
37	334	0	5
37	335	0	5
37	336	0	5
37	337	0	5
37	338	0	5
37	339	0	5
37	340	0	5
37	341	0	5
37	342	0	5
37	343	0	5
37	344	0	5
37	345	0	5
37	346	0	5
37	347	0	5
37	348	0	5
37	349	0	5
37	350	0	5
37	351	0	5
37	352	0	5
37	353	0	5
37	354	0	5
37	355	0	5
37	356	0	5
37	357	0	5
37	358	0	5
37	359	0	5
37	360	0	5
37	361	0	5
37	362	0	5
37	363	0	5
37	364	0	5
37	365	0	5
37	366	0	5
37	367	0	5
37	368	0	5
37	369	0	5
37	370	0	5
37	371	0	5
37	372	0	5
37	373	0	5
37	374	0	5
37	375	0	5
37	376	0	5
37	377	0	5
37	378	0	5
37	379	0	5
37	380	0	5
37	381	0	5
37	382	0	5
37	383	0	5
37	384	0	5
37	385	0	5
37	386	0	5
37	387	0	5
37	388	0	5
37	389	0	5
37	390	0	5
37	391	0	5
37	392	0	5
37	393	0	5
37	394	0	5
37	395	0	5
37	396	0	5
37	397	0	5
37	398	0	5
37	399	0	5
37	400	0	5
37	401	0	5
37	402	0	5
37	403	0	5
37	404	0	5
37	405	0	5
37	406	0	5
37	407	0	5
37	408	0	5
37	409	0	5
37	410	0	5
37	411	0	5
37	412	0	5
37	413	0	5
37	414	0	5
37	415	0	5
37	416	0	5
37	417	0	5
37	418	0	5
37	419	0	5
37	420	0	5
37	421	0	5
37	422	0	5
37	423	0	5
37	424	0	5
37	425	0	5
37	426	0	5
37	427	0	5
37	428	0	5
37	429	0	5
37	430	0	5
37	431	0	5
37	432	0	5
37	433	0	5
37	434	0	5
37	435	0	5
37	436	0	5
37	437	0	5
37	438	0	5
37	439	0	5
37	440	0	5
37	441	0	5
37	442	0	5
37	443	0	5
37	444	0	5
37	445	0	5
37	446	0	5
37	447	0	5
37	448	0	5
37	449	0	5
37	450	0	5
37	451	0	5
37	452	0	5
37	453	0	5
37	454	0	5
37	455	0	5
37	456	0	5
37	457	0	5
38	72	0	10
37	459	0	5
37	460	0	5
37	461	0	5
37	462	0	5
37	463	0	5
37	464	0	5
37	465	0	5
37	466	0	5
37	467	0	5
37	468	0	5
37	469	0	5
37	470	0	5
37	471	0	5
37	472	0	5
37	473	0	5
37	474	0	5
37	475	0	5
37	476	0	5
37	477	0	5
37	478	0	5
37	479	0	5
37	480	0	5
37	481	0	5
37	482	0	5
37	483	0	5
37	484	0	5
37	485	0	5
37	486	0	5
37	487	0	5
37	488	0	5
37	489	0	5
37	490	0	5
37	491	0	5
37	492	0	5
37	493	0	5
37	494	0	5
37	495	0	5
37	496	0	5
37	497	0	5
37	498	0	5
37	499	0	5
37	500	0	5
37	501	0	5
37	502	0	5
37	503	0	5
37	504	0	5
37	505	0	5
37	506	0	5
37	507	0	5
37	508	0	5
37	509	0	5
37	510	0	5
37	511	0	5
37	512	0	5
37	513	0	5
37	514	0	5
37	515	0	5
37	516	0	5
37	517	0	5
37	518	0	5
37	519	0	5
37	520	0	5
37	521	0	5
37	522	0	5
37	523	0	5
37	524	0	5
37	525	0	5
37	526	0	5
37	527	0	5
37	528	0	5
37	529	0	5
37	530	0	5
37	531	0	5
37	532	0	5
37	533	0	5
37	534	0	5
37	535	0	5
37	536	0	5
37	537	0	5
37	538	0	5
37	539	0	5
37	540	0	5
37	541	0	5
37	542	0	5
37	543	0	5
37	544	0	5
37	545	0	5
37	546	0	5
37	547	0	5
37	548	0	5
37	549	0	5
37	550	0	5
37	551	0	5
37	552	0	5
37	553	0	5
37	554	0	5
37	555	0	5
37	556	0	5
37	557	0	5
37	558	0	5
37	559	0	5
37	560	0	5
37	561	0	5
37	562	0	5
37	563	0	5
37	564	0	5
37	565	0	5
37	566	0	5
37	567	0	5
37	568	0	5
37	569	0	5
37	570	0	5
37	571	0	5
37	572	0	5
37	573	0	5
37	574	0	5
37	575	0	5
37	576	0	5
37	577	0	5
37	578	0	5
37	579	0	5
37	580	0	5
37	581	0	5
37	582	0	5
37	583	0	5
37	584	0	5
37	585	0	5
37	586	0	5
37	587	0	5
37	588	0	5
37	589	0	5
37	590	0	5
37	591	0	5
37	592	0	5
37	593	0	5
37	594	0	5
37	595	0	5
37	596	0	5
37	597	0	5
37	598	0	5
37	599	0	5
37	600	0	5
37	601	0	5
37	602	0	5
37	603	0	5
37	604	0	5
37	605	0	5
37	606	0	5
37	607	0	5
37	608	0	5
37	609	0	5
37	610	0	5
37	611	0	5
37	612	0	5
37	613	0	5
37	614	0	5
37	615	0	5
37	616	0	5
37	617	0	5
37	618	0	5
37	619	0	5
37	620	0	5
37	621	0	5
37	622	0	5
37	623	0	5
37	624	0	5
37	625	0	5
37	626	0	5
37	627	0	5
37	628	0	5
37	629	0	5
37	630	0	5
37	631	0	5
37	632	0	5
37	633	0	5
37	634	0	5
37	635	0	5
37	636	0	5
37	637	0	5
37	638	0	5
37	639	0	5
37	640	0	5
37	641	0	5
37	642	0	5
37	643	0	5
37	644	0	5
37	645	0	5
37	646	0	5
37	647	0	5
37	648	0	5
37	649	0	5
37	650	0	5
37	651	0	5
37	652	0	5
37	653	0	5
37	654	0	5
37	655	0	5
37	656	0	5
37	657	0	5
37	658	0	5
37	659	0	5
37	660	0	5
37	661	0	5
37	662	0	5
37	663	0	5
37	664	0	5
37	665	0	5
37	666	0	5
37	667	0	5
37	668	0	5
37	669	0	5
37	670	0	5
37	671	0	5
37	672	0	5
37	673	0	5
37	674	0	5
37	675	0	5
37	676	0	5
37	677	0	5
37	678	0	5
37	679	0	5
37	680	0	5
37	681	0	5
37	682	0	5
37	683	0	5
37	684	0	5
37	685	0	5
37	686	0	5
37	687	0	5
37	688	0	5
37	689	0	5
37	690	0	5
37	691	0	5
37	692	0	5
37	693	0	5
37	694	0	5
37	695	0	5
37	696	0	5
37	697	0	5
37	698	0	5
37	699	0	5
37	700	0	5
37	701	0	5
37	702	0	5
37	703	0	5
37	704	0	5
37	705	0	5
37	706	0	5
37	707	0	5
37	708	0	5
37	709	0	5
37	710	0	5
37	711	0	5
37	712	0	5
37	713	0	5
37	714	0	5
37	715	0	5
37	716	0	5
37	717	0	5
37	718	0	5
37	719	0	5
37	720	0	5
37	721	0	5
37	722	0	5
37	723	0	5
37	724	0	5
37	725	0	5
37	726	0	5
37	727	0	5
37	728	0	5
37	729	0	5
37	730	0	5
37	731	0	5
37	732	0	5
37	733	0	5
37	734	0	5
37	735	0	5
37	736	0	5
37	737	0	5
37	738	0	5
37	739	0	5
37	740	0	5
37	741	0	5
37	742	0	5
37	743	0	5
37	744	0	5
37	745	0	5
37	746	0	5
37	747	0	5
37	748	0	5
37	749	0	5
37	750	0	5
37	751	0	5
37	752	0	5
37	753	0	5
37	754	0	5
37	755	0	5
37	756	0	5
37	757	0	5
37	758	0	5
37	759	0	5
37	760	0	5
37	761	0	5
37	762	0	5
37	763	0	5
37	764	0	5
37	765	0	5
37	766	0	5
37	767	0	5
37	768	0	5
37	769	0	5
37	771	0	5
37	772	0	5
37	773	0	5
37	775	0	5
37	777	0	5
37	778	0	5
37	781	0	5
37	782	0	5
37	784	0	5
37	785	0	5
37	787	0	5
37	788	0	5
37	789	0	5
37	790	0	5
37	791	0	5
37	793	0	5
37	796	0	5
37	800	0	5
37	802	0	5
37	803	0	5
37	804	0	5
37	805	0	5
37	808	0	5
25	600	1	16
25	616	1	16
17	344	1	8
17	360	1	8
17	376	1	8
17	392	1	8
17	408	1	8
17	424	1	8
37	458	5	5
22	406	1	12
22	422	1	12
22	438	1	12
38	73	0	10
38	74	0	10
38	75	0	10
38	76	0	10
38	77	0	10
38	78	0	10
38	79	0	10
38	80	0	10
38	81	0	10
38	82	0	10
38	83	0	10
38	84	0	10
38	85	0	10
38	86	0	10
38	87	0	10
38	88	0	10
38	89	0	10
38	90	0	10
38	91	0	10
38	92	0	10
38	93	0	10
38	94	0	10
38	95	0	10
38	96	0	10
38	97	0	10
38	98	0	10
38	99	0	10
38	100	0	10
38	101	0	10
38	102	0	10
38	103	0	10
38	104	0	10
38	105	0	10
38	106	0	10
38	107	0	10
38	108	0	10
38	109	0	10
38	110	0	10
38	111	0	10
38	112	0	10
38	113	0	10
38	114	0	10
38	115	0	10
38	116	0	10
38	117	0	10
38	118	0	10
38	119	0	10
38	120	0	10
38	121	0	10
38	122	0	10
38	123	0	10
38	124	0	10
38	125	0	10
38	126	0	10
38	127	0	10
38	128	0	10
38	129	0	10
38	130	0	10
38	131	0	10
38	132	0	10
38	133	0	10
38	134	0	10
38	135	0	10
38	136	0	10
38	137	0	10
38	138	0	10
38	139	0	10
38	140	0	10
38	141	0	10
38	142	0	10
38	143	0	10
38	144	0	10
38	145	0	10
38	146	0	10
38	147	0	10
38	148	0	10
38	149	0	10
38	150	0	10
38	151	0	10
38	152	0	10
38	153	0	10
38	154	0	10
38	155	0	10
38	156	0	10
38	157	0	10
38	158	0	10
38	159	0	10
38	160	0	10
38	161	0	10
38	162	0	10
38	163	0	10
38	164	0	10
38	165	0	10
38	166	0	10
38	167	0	10
38	168	0	10
38	169	0	10
38	170	0	10
38	171	0	10
38	172	0	10
38	173	0	10
38	174	0	10
38	175	0	10
38	176	0	10
38	177	0	10
38	178	0	10
38	179	0	10
38	180	0	10
38	181	0	10
38	182	0	10
38	183	0	10
38	184	0	10
38	185	0	10
38	186	0	10
38	187	0	10
38	188	0	10
38	189	0	10
38	190	0	10
38	191	0	10
38	192	0	10
38	193	0	10
38	194	0	10
38	195	0	10
38	196	0	10
38	197	0	10
38	198	0	10
38	199	0	10
38	200	0	10
38	201	0	10
38	202	0	10
38	203	0	10
38	204	0	10
38	205	0	10
38	206	0	10
38	207	0	10
38	208	0	10
38	209	0	10
38	210	0	10
38	211	0	10
38	212	0	10
38	213	0	10
38	214	0	10
38	215	0	10
38	216	0	10
38	217	0	10
38	218	0	10
38	219	0	10
38	220	0	10
38	221	0	10
38	222	0	10
38	223	0	10
38	224	0	10
38	225	0	10
38	226	0	10
38	227	0	10
38	228	0	10
38	229	0	10
38	230	0	10
38	231	0	10
38	232	0	10
38	233	0	10
38	234	0	10
38	235	0	10
38	236	0	10
38	237	0	10
38	238	0	10
38	239	0	10
38	240	0	10
38	241	0	10
38	242	0	10
38	243	0	10
38	244	0	10
38	245	0	10
38	246	0	10
38	247	0	10
38	248	0	10
38	249	0	10
38	250	0	10
38	251	0	10
38	252	0	10
38	253	0	10
38	254	0	10
38	255	0	10
38	256	0	10
38	257	0	10
38	258	0	10
38	259	0	10
38	260	0	10
38	261	0	10
38	262	0	10
38	263	0	10
38	264	0	10
38	265	0	10
38	266	0	10
38	267	0	10
38	268	0	10
38	269	0	10
38	270	0	10
38	271	0	10
38	272	0	10
38	273	0	10
38	274	0	10
38	275	0	10
38	276	0	10
38	277	0	10
38	278	0	10
38	279	0	10
38	280	0	10
38	281	0	10
38	282	0	10
38	283	0	10
38	284	0	10
38	285	0	10
38	286	0	10
38	287	0	10
38	288	0	10
38	289	0	10
38	290	0	10
38	291	0	10
38	292	0	10
38	293	0	10
38	294	0	10
38	295	0	10
38	296	0	10
38	297	0	10
38	298	0	10
38	299	0	10
38	300	0	10
38	301	0	10
38	302	0	10
38	303	0	10
38	304	0	10
38	305	0	10
38	306	0	10
38	307	0	10
38	308	0	10
38	309	0	10
38	310	0	10
38	311	0	10
38	312	0	10
38	313	0	10
38	314	0	10
38	315	0	10
38	316	0	10
38	317	0	10
38	318	0	10
38	319	0	10
38	320	0	10
38	321	0	10
38	322	0	10
38	323	0	10
38	324	0	10
38	325	0	10
38	326	0	10
38	327	0	10
38	328	0	10
38	329	0	10
38	330	0	10
38	331	0	10
38	332	0	10
38	333	0	10
38	334	0	10
38	335	0	10
38	336	0	10
38	337	0	10
38	338	0	10
38	339	0	10
38	340	0	10
38	341	0	10
38	342	0	10
38	343	0	10
38	344	0	10
38	345	0	10
38	346	0	10
38	347	0	10
38	348	0	10
38	349	0	10
38	350	0	10
38	351	0	10
38	352	0	10
38	353	0	10
38	354	0	10
38	355	0	10
38	356	0	10
38	357	0	10
38	358	0	10
38	359	0	10
38	360	0	10
38	361	0	10
38	362	0	10
38	363	0	10
38	364	0	10
38	365	0	10
38	366	0	10
38	367	0	10
38	368	0	10
38	369	0	10
38	370	0	10
38	371	0	10
38	372	0	10
38	373	0	10
38	374	0	10
38	375	0	10
38	376	0	10
38	377	0	10
38	378	0	10
38	379	0	10
38	380	0	10
38	381	0	10
38	382	0	10
38	383	0	10
38	384	0	10
38	385	0	10
38	386	0	10
38	387	0	10
38	388	0	10
38	389	0	10
38	390	0	10
38	391	0	10
38	392	0	10
38	393	0	10
38	394	0	10
38	395	0	10
38	396	0	10
38	397	0	10
38	398	0	10
38	399	0	10
38	400	0	10
38	401	0	10
38	402	0	10
38	403	0	10
38	404	0	10
38	405	0	10
38	406	0	10
38	407	0	10
38	408	0	10
38	409	0	10
38	410	0	10
38	411	0	10
38	412	0	10
38	413	0	10
38	414	0	10
38	415	0	10
38	416	0	10
38	417	0	10
38	418	0	10
38	419	0	10
38	420	0	10
38	421	0	10
38	422	0	10
38	423	0	10
38	424	0	10
38	425	0	10
38	426	0	10
38	427	0	10
38	428	0	10
38	429	0	10
38	430	0	10
38	431	0	10
38	432	0	10
38	433	0	10
38	434	0	10
38	435	0	10
38	436	0	10
38	437	0	10
38	438	0	10
38	439	0	10
38	440	0	10
38	441	0	10
38	442	0	10
38	443	0	10
38	444	0	10
38	445	0	10
38	446	0	10
38	447	0	10
38	448	0	10
38	449	0	10
38	450	0	10
38	451	0	10
38	452	0	10
38	453	0	10
38	454	0	10
38	455	0	10
38	456	0	10
38	457	0	10
38	458	0	10
38	459	0	10
38	460	0	10
38	461	0	10
38	462	0	10
38	463	0	10
38	464	0	10
38	465	0	10
38	466	0	10
38	467	0	10
38	468	0	10
38	469	0	10
38	470	0	10
38	471	0	10
38	472	0	10
38	473	0	10
38	474	0	10
38	475	0	10
38	476	0	10
38	477	0	10
38	478	0	10
38	479	0	10
38	480	0	10
38	481	0	10
38	482	0	10
38	483	0	10
38	484	0	10
38	485	0	10
38	486	0	10
38	487	0	10
38	488	0	10
38	489	0	10
38	490	0	10
38	491	0	10
38	492	0	10
38	493	0	10
38	494	0	10
38	495	0	10
38	496	0	10
38	497	0	10
38	498	0	10
38	499	0	10
38	500	0	10
38	501	0	10
38	502	0	10
38	503	0	10
38	504	0	10
38	505	0	10
38	506	0	10
38	507	0	10
38	508	0	10
38	509	0	10
38	510	0	10
38	511	0	10
38	512	0	10
38	513	0	10
38	514	0	10
38	515	0	10
38	516	0	10
38	517	0	10
38	518	0	10
38	519	0	10
38	520	0	10
38	521	0	10
38	522	0	10
38	523	0	10
38	524	0	10
38	525	0	10
38	526	0	10
38	527	0	10
38	528	0	10
38	529	0	10
38	530	0	10
38	531	0	10
38	532	0	10
38	533	0	10
38	534	0	10
38	535	0	10
38	536	0	10
38	537	0	10
38	538	0	10
38	539	0	10
38	540	0	10
38	541	0	10
38	542	0	10
38	543	0	10
38	544	0	10
38	545	0	10
38	546	0	10
38	547	0	10
38	548	0	10
38	549	0	10
38	550	0	10
38	551	0	10
38	552	0	10
38	553	0	10
38	554	0	10
38	555	0	10
38	556	0	10
38	557	0	10
38	558	0	10
38	559	0	10
38	560	0	10
38	561	0	10
38	562	0	10
38	563	0	10
38	564	0	10
38	565	0	10
38	566	0	10
38	567	0	10
38	568	0	10
38	569	0	10
38	570	0	10
38	571	0	10
38	572	0	10
38	573	0	10
38	574	0	10
38	575	0	10
38	576	0	10
38	577	0	10
38	578	0	10
38	579	0	10
38	580	0	10
38	581	0	10
38	582	0	10
38	583	0	10
38	584	0	10
38	585	0	10
38	586	0	10
38	587	0	10
38	588	0	10
38	589	0	10
38	590	0	10
38	591	0	10
38	592	0	10
38	593	0	10
38	594	0	10
38	595	0	10
38	596	0	10
38	597	0	10
38	598	0	10
38	599	0	10
38	600	0	10
38	601	0	10
38	602	0	10
38	603	0	10
38	604	0	10
38	605	0	10
38	606	0	10
38	607	0	10
38	608	0	10
38	609	0	10
38	610	0	10
38	611	0	10
38	612	0	10
38	613	0	10
38	614	0	10
38	615	0	10
38	616	0	10
38	617	0	10
38	618	0	10
38	619	0	10
38	620	0	10
38	621	0	10
38	622	0	10
38	623	0	10
38	624	0	10
38	625	0	10
38	626	0	10
38	627	0	10
38	628	0	10
38	629	0	10
38	630	0	10
38	631	0	10
38	632	0	10
38	633	0	10
38	634	0	10
38	635	0	10
38	636	0	10
38	637	0	10
38	638	0	10
38	639	0	10
38	640	0	10
38	641	0	10
38	642	0	10
38	643	0	10
38	644	0	10
38	645	0	10
38	646	0	10
38	647	0	10
38	648	0	10
38	649	0	10
38	650	0	10
38	651	0	10
38	652	0	10
38	653	0	10
38	654	0	10
38	655	0	10
38	656	0	10
38	657	0	10
38	658	0	10
38	659	0	10
38	660	0	10
38	661	0	10
38	662	0	10
38	663	0	10
38	664	0	10
38	665	0	10
38	666	0	10
38	667	0	10
38	668	0	10
38	669	0	10
38	670	0	10
38	671	0	10
38	672	0	10
38	673	0	10
38	674	0	10
38	675	0	10
38	676	0	10
38	677	0	10
38	678	0	10
38	679	0	10
38	680	0	10
38	681	0	10
38	682	0	10
38	683	0	10
38	684	0	10
38	685	0	10
38	686	0	10
38	687	0	10
38	688	0	10
38	689	0	10
38	690	0	10
38	691	0	10
38	692	0	10
38	693	0	10
38	694	0	10
38	695	0	10
38	696	0	10
38	697	0	10
38	698	0	10
38	699	0	10
38	700	0	10
38	701	0	10
38	702	0	10
38	703	0	10
38	704	0	10
38	705	0	10
38	706	0	10
38	707	0	10
38	708	0	10
38	709	0	10
38	710	0	10
38	711	0	10
38	712	0	10
38	713	0	10
38	714	0	10
38	715	0	10
38	716	0	10
38	717	0	10
38	718	0	10
38	719	0	10
38	720	0	10
38	721	0	10
38	722	0	10
38	723	0	10
38	724	0	10
38	725	0	10
38	726	0	10
38	727	0	10
38	728	0	10
38	729	0	10
38	730	0	10
38	731	0	10
38	732	0	10
38	733	0	10
38	734	0	10
38	735	0	10
38	736	0	10
38	737	0	10
38	738	0	10
38	739	0	10
38	740	0	10
38	741	0	10
38	742	0	10
38	743	0	10
38	744	0	10
38	745	0	10
38	746	0	10
38	747	0	10
38	748	0	10
38	749	0	10
38	750	0	10
38	751	0	10
38	752	0	10
38	753	0	10
38	754	0	10
38	755	0	10
38	756	0	10
38	757	0	10
38	758	0	10
38	759	0	10
38	760	0	10
38	761	0	10
38	762	0	10
38	763	0	10
38	764	0	10
38	765	0	10
38	766	0	10
38	767	0	10
38	768	0	10
38	769	0	10
38	771	0	10
38	772	0	10
38	773	0	10
38	775	0	10
38	777	0	10
38	778	0	10
38	781	0	10
38	782	0	10
38	784	0	10
38	785	0	10
38	787	0	10
38	788	0	10
38	789	0	10
38	790	0	10
38	791	0	10
38	793	0	10
38	796	0	10
38	800	0	10
38	802	0	10
38	803	0	10
38	804	0	10
38	805	0	10
38	808	0	10
39	1	0	9
39	2	0	9
39	3	0	9
39	4	0	9
39	5	0	9
39	6	0	9
39	7	0	9
39	8	0	9
39	9	0	9
39	10	0	9
39	11	0	9
39	12	0	9
39	13	0	9
39	14	0	9
39	15	0	9
39	16	0	9
39	17	0	9
39	18	0	9
39	19	0	9
39	20	0	9
39	21	0	9
39	22	0	9
39	23	0	9
39	24	0	9
39	25	0	9
39	26	0	9
39	27	0	9
39	28	0	9
39	29	0	9
39	30	0	9
39	31	0	9
39	32	0	9
39	33	0	9
39	34	0	9
39	35	0	9
39	36	0	9
39	37	0	9
39	38	0	9
39	39	0	9
39	40	0	9
39	41	0	9
39	42	0	9
39	43	0	9
39	44	0	9
39	45	0	9
39	46	0	9
39	47	0	9
39	48	0	9
39	49	0	9
39	50	0	9
39	51	0	9
39	52	0	9
39	53	0	9
39	54	0	9
39	55	0	9
39	56	0	9
39	57	0	9
39	58	0	9
39	59	0	9
39	60	0	9
39	61	0	9
39	62	0	9
39	63	0	9
39	64	0	9
39	65	0	9
39	66	0	9
39	67	0	9
39	68	0	9
39	69	0	9
39	70	0	9
39	71	0	9
39	72	0	9
39	73	0	9
39	74	0	9
39	75	0	9
39	76	0	9
39	77	0	9
39	78	0	9
39	79	0	9
39	80	0	9
39	81	0	9
39	82	0	9
39	83	0	9
39	84	0	9
39	85	0	9
39	86	0	9
39	87	0	9
39	88	0	9
39	89	0	9
39	90	0	9
39	91	0	9
39	92	0	9
39	93	0	9
39	94	0	9
39	95	0	9
39	96	0	9
39	97	0	9
39	98	0	9
39	99	0	9
39	100	0	9
39	101	0	9
39	102	0	9
39	103	0	9
39	104	0	9
39	105	0	9
39	106	0	9
39	107	0	9
39	108	0	9
39	109	0	9
39	110	0	9
39	111	0	9
39	112	0	9
39	113	0	9
39	114	0	9
39	115	0	9
39	116	0	9
39	117	0	9
39	118	0	9
39	119	0	9
39	120	0	9
39	121	0	9
39	122	0	9
39	123	0	9
39	124	0	9
39	125	0	9
39	126	0	9
39	127	0	9
39	128	0	9
39	129	0	9
39	130	0	9
39	131	0	9
39	132	0	9
39	133	0	9
39	134	0	9
39	135	0	9
39	136	0	9
39	137	0	9
39	138	0	9
39	139	0	9
39	140	0	9
39	141	0	9
39	142	0	9
39	143	0	9
39	144	0	9
39	145	0	9
39	146	0	9
39	147	0	9
39	148	0	9
39	149	0	9
39	150	0	9
39	151	0	9
39	152	0	9
39	153	0	9
39	154	0	9
39	155	0	9
39	156	0	9
39	157	0	9
39	158	0	9
39	159	0	9
39	160	0	9
39	161	0	9
39	162	0	9
39	163	0	9
39	164	0	9
39	165	0	9
39	166	0	9
39	167	0	9
39	168	0	9
39	169	0	9
39	170	0	9
39	171	0	9
39	172	0	9
39	173	0	9
39	174	0	9
39	175	0	9
39	176	0	9
39	177	0	9
39	178	0	9
39	179	0	9
39	180	0	9
39	181	0	9
39	182	0	9
39	183	0	9
39	184	0	9
39	185	0	9
39	186	0	9
39	187	0	9
39	188	0	9
39	189	0	9
39	190	0	9
39	191	0	9
39	192	0	9
39	193	0	9
39	194	0	9
39	195	0	9
39	196	0	9
39	197	0	9
39	198	0	9
39	199	0	9
39	200	0	9
39	201	0	9
39	202	0	9
39	203	0	9
39	204	0	9
39	205	0	9
39	206	0	9
39	207	0	9
39	208	0	9
39	209	0	9
39	210	0	9
39	211	0	9
39	212	0	9
39	213	0	9
39	214	0	9
39	215	0	9
39	216	0	9
39	217	0	9
39	218	0	9
39	219	0	9
39	220	0	9
39	221	0	9
39	222	0	9
39	223	0	9
39	224	0	9
39	225	0	9
39	226	0	9
39	227	0	9
39	228	0	9
39	229	0	9
39	230	0	9
39	231	0	9
39	232	0	9
39	233	0	9
39	234	0	9
39	235	0	9
39	236	0	9
39	237	0	9
39	238	0	9
39	239	0	9
39	240	0	9
39	241	0	9
39	242	0	9
39	243	0	9
39	244	0	9
39	245	0	9
39	246	0	9
39	247	0	9
39	248	0	9
39	249	0	9
39	250	0	9
39	251	0	9
39	252	0	9
39	253	0	9
39	254	0	9
39	255	0	9
39	256	0	9
39	257	0	9
39	258	0	9
39	259	0	9
39	260	0	9
39	261	0	9
39	262	0	9
39	263	0	9
39	264	0	9
39	265	0	9
39	266	0	9
39	267	0	9
39	268	0	9
39	269	0	9
39	270	0	9
39	271	0	9
39	272	0	9
39	273	0	9
39	274	0	9
39	275	0	9
39	276	0	9
39	277	0	9
39	278	0	9
39	279	0	9
39	280	0	9
39	281	0	9
39	282	0	9
39	283	0	9
39	284	0	9
39	285	0	9
39	286	0	9
39	287	0	9
39	288	0	9
39	289	0	9
39	290	0	9
39	291	0	9
39	292	0	9
39	293	0	9
39	294	0	9
39	295	0	9
39	296	0	9
39	297	0	9
39	298	0	9
39	299	0	9
39	300	0	9
39	301	0	9
39	302	0	9
39	303	0	9
39	304	0	9
39	305	0	9
39	306	0	9
39	307	0	9
39	308	0	9
39	309	0	9
39	310	0	9
39	311	0	9
39	312	0	9
39	313	0	9
39	314	0	9
39	315	0	9
39	316	0	9
39	317	0	9
39	318	0	9
39	319	0	9
39	320	0	9
39	321	0	9
39	322	0	9
39	323	0	9
39	324	0	9
39	325	0	9
39	326	0	9
39	327	0	9
39	328	0	9
39	329	0	9
39	330	0	9
39	331	0	9
39	332	0	9
39	333	0	9
39	334	0	9
39	335	0	9
39	336	0	9
39	337	0	9
39	338	0	9
39	339	0	9
39	340	0	9
39	341	0	9
39	342	0	9
39	343	0	9
39	344	0	9
39	345	0	9
39	346	0	9
39	347	0	9
39	348	0	9
39	349	0	9
39	350	0	9
39	351	0	9
39	352	0	9
39	353	0	9
39	354	0	9
39	355	0	9
39	356	0	9
39	357	0	9
39	358	0	9
39	359	0	9
39	360	0	9
39	361	0	9
39	362	0	9
39	363	0	9
39	364	0	9
39	365	0	9
39	366	0	9
39	367	0	9
39	368	0	9
39	369	0	9
39	370	0	9
39	371	0	9
39	372	0	9
39	373	0	9
39	374	0	9
39	375	0	9
39	376	0	9
39	377	0	9
39	378	0	9
39	379	0	9
39	380	0	9
39	381	0	9
39	382	0	9
39	383	0	9
39	384	0	9
39	385	0	9
39	386	0	9
39	387	0	9
39	388	0	9
39	389	0	9
39	390	0	9
39	391	0	9
39	392	0	9
39	393	0	9
39	394	0	9
39	395	0	9
39	396	0	9
39	397	0	9
39	398	0	9
39	399	0	9
39	400	0	9
39	401	0	9
39	402	0	9
39	403	0	9
39	404	0	9
39	405	0	9
39	406	0	9
39	407	0	9
39	408	0	9
39	409	0	9
39	410	0	9
39	411	0	9
39	412	0	9
39	413	0	9
39	414	0	9
39	415	0	9
39	416	0	9
39	417	0	9
39	418	0	9
39	419	0	9
39	420	0	9
39	421	0	9
39	422	0	9
39	423	0	9
39	424	0	9
39	425	0	9
39	426	0	9
39	427	0	9
39	428	0	9
39	429	0	9
39	430	0	9
39	431	0	9
39	432	0	9
39	433	0	9
39	434	0	9
39	435	0	9
39	436	0	9
39	437	0	9
39	438	0	9
39	439	0	9
39	440	0	9
39	441	0	9
39	442	0	9
39	443	0	9
39	444	0	9
39	445	0	9
39	446	0	9
39	447	0	9
39	448	0	9
39	449	0	9
39	450	0	9
39	451	0	9
39	452	0	9
39	453	0	9
39	454	0	9
39	455	0	9
39	456	0	9
39	457	0	9
39	458	0	9
39	459	0	9
39	460	0	9
39	461	0	9
39	462	0	9
39	463	0	9
39	464	0	9
39	465	0	9
39	466	0	9
39	467	0	9
39	468	0	9
39	469	0	9
39	470	0	9
39	471	0	9
39	472	0	9
39	473	0	9
39	474	0	9
39	475	0	9
39	476	0	9
39	477	0	9
39	478	0	9
39	479	0	9
39	480	0	9
39	481	0	9
39	482	0	9
39	483	0	9
39	484	0	9
39	485	0	9
39	486	0	9
39	487	0	9
39	488	0	9
39	489	0	9
39	490	0	9
39	491	0	9
39	492	0	9
39	493	0	9
39	494	0	9
39	495	0	9
39	496	0	9
39	497	0	9
39	498	0	9
39	499	0	9
39	500	0	9
39	501	0	9
39	502	0	9
39	503	0	9
39	504	0	9
39	505	0	9
39	506	0	9
39	507	0	9
39	508	0	9
39	509	0	9
39	510	0	9
39	511	0	9
39	512	0	9
39	513	0	9
39	514	0	9
39	515	0	9
39	516	0	9
39	517	0	9
39	518	0	9
39	519	0	9
39	520	0	9
39	521	0	9
39	522	0	9
39	523	0	9
39	524	0	9
39	525	0	9
39	526	0	9
39	527	0	9
39	528	0	9
39	529	0	9
39	530	0	9
39	531	0	9
39	532	0	9
39	533	0	9
39	534	0	9
39	535	0	9
39	536	0	9
39	537	0	9
39	538	0	9
39	539	0	9
39	540	0	9
39	541	0	9
39	542	0	9
39	543	0	9
39	544	0	9
39	545	0	9
39	546	0	9
39	547	0	9
39	548	0	9
39	549	0	9
39	550	0	9
39	551	0	9
39	552	0	9
39	553	0	9
39	554	0	9
39	555	0	9
39	556	0	9
39	557	0	9
39	558	0	9
39	559	0	9
39	560	0	9
39	561	0	9
39	562	0	9
39	563	0	9
39	564	0	9
39	565	0	9
39	566	0	9
39	567	0	9
39	568	0	9
39	569	0	9
39	570	0	9
39	571	0	9
39	572	0	9
39	573	0	9
39	574	0	9
39	575	0	9
39	576	0	9
39	577	0	9
39	578	0	9
39	579	0	9
39	580	0	9
39	581	0	9
39	582	0	9
39	583	0	9
39	584	0	9
39	585	0	9
39	586	0	9
39	587	0	9
39	588	0	9
39	589	0	9
39	590	0	9
39	591	0	9
39	592	0	9
39	593	0	9
39	594	0	9
39	595	0	9
39	596	0	9
39	597	0	9
39	598	0	9
39	599	0	9
39	600	0	9
39	601	0	9
39	602	0	9
39	603	0	9
39	604	0	9
39	605	0	9
39	606	0	9
39	607	0	9
39	608	0	9
39	609	0	9
39	610	0	9
39	611	0	9
39	612	0	9
39	613	0	9
39	614	0	9
39	615	0	9
39	616	0	9
39	617	0	9
39	618	0	9
39	619	0	9
39	620	0	9
39	621	0	9
39	622	0	9
39	623	0	9
39	624	0	9
39	625	0	9
39	626	0	9
39	627	0	9
39	628	0	9
39	629	0	9
39	630	0	9
39	631	0	9
39	632	0	9
39	633	0	9
39	634	0	9
39	635	0	9
39	636	0	9
39	637	0	9
39	638	0	9
39	639	0	9
39	640	0	9
39	641	0	9
39	642	0	9
39	643	0	9
39	644	0	9
39	645	0	9
39	646	0	9
39	647	0	9
39	648	0	9
39	649	0	9
39	650	0	9
39	651	0	9
39	652	0	9
39	653	0	9
39	654	0	9
39	655	0	9
39	656	0	9
39	657	0	9
39	658	0	9
39	659	0	9
39	660	0	9
39	661	0	9
39	662	0	9
39	663	0	9
39	664	0	9
39	665	0	9
39	666	0	9
39	667	0	9
39	668	0	9
39	669	0	9
39	670	0	9
39	671	0	9
39	672	0	9
39	673	0	9
39	674	0	9
39	675	0	9
39	676	0	9
39	677	0	9
39	678	0	9
39	679	0	9
39	680	0	9
39	681	0	9
39	682	0	9
39	683	0	9
39	684	0	9
39	685	0	9
39	686	0	9
39	687	0	9
39	688	0	9
39	689	0	9
39	690	0	9
39	691	0	9
39	692	0	9
39	693	0	9
39	694	0	9
39	695	0	9
39	696	0	9
39	697	0	9
39	698	0	9
39	699	0	9
39	700	0	9
39	701	0	9
39	702	0	9
39	703	0	9
39	704	0	9
39	705	0	9
39	706	0	9
39	707	0	9
39	708	0	9
39	709	0	9
39	710	0	9
39	711	0	9
39	712	0	9
39	713	0	9
39	714	0	9
39	715	0	9
39	716	0	9
39	717	0	9
39	718	0	9
39	719	0	9
39	720	0	9
39	721	0	9
39	722	0	9
39	723	0	9
39	724	0	9
39	725	0	9
39	726	0	9
39	727	0	9
39	728	0	9
39	729	0	9
39	730	0	9
39	731	0	9
39	732	0	9
39	733	0	9
39	734	0	9
39	735	0	9
39	736	0	9
39	737	0	9
39	738	0	9
39	739	0	9
39	740	0	9
39	741	0	9
39	742	0	9
39	743	0	9
39	744	0	9
39	745	0	9
39	746	0	9
39	747	0	9
39	748	0	9
39	749	0	9
39	750	0	9
39	751	0	9
39	752	0	9
39	753	0	9
39	754	0	9
39	755	0	9
39	756	0	9
39	757	0	9
39	758	0	9
39	759	0	9
39	760	0	9
39	761	0	9
39	762	0	9
39	763	0	9
39	764	0	9
39	765	0	9
39	766	0	9
39	767	0	9
39	768	0	9
39	769	0	9
39	771	0	9
39	772	0	9
39	773	0	9
39	775	0	9
39	777	0	9
39	778	0	9
39	781	0	9
39	782	0	9
39	784	0	9
39	785	0	9
39	787	0	9
39	788	0	9
39	789	0	9
39	790	0	9
39	791	0	9
39	793	0	9
39	796	0	9
39	800	0	9
39	802	0	9
39	803	0	9
39	804	0	9
39	805	0	9
39	808	0	9
40	1	0	5
40	2	0	5
40	3	0	5
40	4	0	5
40	5	0	5
40	6	0	5
40	7	0	5
40	8	0	5
40	9	0	5
40	10	0	5
40	11	0	5
40	12	0	5
40	13	0	5
40	14	0	5
40	15	0	5
40	16	0	5
40	17	0	5
40	18	0	5
40	19	0	5
40	20	0	5
40	21	0	5
40	22	0	5
40	23	0	5
40	24	0	5
40	25	0	5
40	26	0	5
40	27	0	5
40	28	0	5
40	29	0	5
40	30	0	5
40	31	0	5
40	32	0	5
40	33	0	5
40	34	0	5
40	35	0	5
40	36	0	5
40	37	0	5
40	38	0	5
40	39	0	5
40	40	0	5
40	41	0	5
40	42	0	5
40	43	0	5
40	44	0	5
40	45	0	5
40	46	0	5
40	47	0	5
40	48	0	5
40	49	0	5
40	50	0	5
40	51	0	5
40	52	0	5
40	53	0	5
40	54	0	5
40	55	0	5
40	56	0	5
40	57	0	5
40	58	0	5
40	59	0	5
40	60	0	5
40	61	0	5
40	62	0	5
40	63	0	5
40	64	0	5
40	65	0	5
40	66	0	5
40	67	0	5
40	68	0	5
40	69	0	5
40	70	0	5
40	71	0	5
40	72	0	5
40	73	0	5
40	74	0	5
40	75	0	5
40	76	0	5
40	77	0	5
40	78	0	5
40	79	0	5
40	80	0	5
40	81	0	5
40	82	0	5
40	83	0	5
40	84	0	5
40	85	0	5
40	86	0	5
40	87	0	5
40	88	0	5
40	89	0	5
40	90	0	5
40	91	0	5
40	92	0	5
40	93	0	5
40	94	0	5
40	95	0	5
40	96	0	5
40	97	0	5
40	98	0	5
40	99	0	5
40	100	0	5
40	101	0	5
40	102	0	5
40	103	0	5
40	104	0	5
40	105	0	5
40	106	0	5
40	107	0	5
40	108	0	5
40	109	0	5
40	110	0	5
40	111	0	5
40	112	0	5
40	113	0	5
40	114	0	5
40	115	0	5
40	116	0	5
40	117	0	5
40	118	0	5
40	119	0	5
40	120	0	5
40	121	0	5
40	122	0	5
40	123	0	5
40	124	0	5
40	125	0	5
40	126	0	5
40	127	0	5
40	128	0	5
40	129	0	5
40	130	0	5
40	131	0	5
40	132	0	5
40	133	0	5
40	134	0	5
40	135	0	5
40	136	0	5
40	137	0	5
40	138	0	5
40	139	0	5
40	140	0	5
40	141	0	5
40	142	0	5
40	143	0	5
40	144	0	5
40	145	0	5
40	146	0	5
40	147	0	5
40	148	0	5
40	149	0	5
40	150	0	5
40	151	0	5
40	152	0	5
40	153	0	5
40	154	0	5
40	155	0	5
40	156	0	5
40	157	0	5
40	158	0	5
40	159	0	5
40	160	0	5
40	161	0	5
40	162	0	5
40	163	0	5
40	164	0	5
40	165	0	5
40	166	0	5
40	167	0	5
40	168	0	5
40	169	0	5
40	170	0	5
40	171	0	5
40	172	0	5
40	173	0	5
40	174	0	5
40	175	0	5
40	176	0	5
40	177	0	5
40	178	0	5
40	179	0	5
40	180	0	5
40	181	0	5
40	182	0	5
40	183	0	5
40	184	0	5
40	185	0	5
40	186	0	5
40	187	0	5
40	188	0	5
40	189	0	5
40	190	0	5
40	191	0	5
40	192	0	5
40	193	0	5
40	194	0	5
40	195	0	5
40	196	0	5
40	197	0	5
40	198	0	5
40	199	0	5
40	200	0	5
40	201	0	5
40	202	0	5
40	203	0	5
40	204	0	5
40	205	0	5
40	206	0	5
40	207	0	5
40	208	0	5
40	209	0	5
40	210	0	5
40	211	0	5
40	212	0	5
40	213	0	5
40	214	0	5
40	215	0	5
40	216	0	5
40	217	0	5
40	218	0	5
40	219	0	5
40	220	0	5
40	221	0	5
40	222	0	5
40	223	0	5
40	224	0	5
40	225	0	5
40	226	0	5
40	227	0	5
40	228	0	5
40	229	0	5
40	230	0	5
40	231	0	5
40	232	0	5
40	233	0	5
40	234	0	5
40	235	0	5
40	236	0	5
40	237	0	5
40	238	0	5
40	239	0	5
40	240	0	5
40	241	0	5
40	242	0	5
40	243	0	5
40	244	0	5
40	245	0	5
40	246	0	5
40	247	0	5
40	248	0	5
40	249	0	5
40	250	0	5
40	251	0	5
40	252	0	5
40	253	0	5
40	254	0	5
40	255	0	5
40	256	0	5
40	257	0	5
40	258	0	5
40	259	0	5
40	260	0	5
40	261	0	5
40	262	0	5
40	263	0	5
40	264	0	5
40	265	0	5
40	266	0	5
40	267	0	5
40	268	0	5
40	269	0	5
40	270	0	5
40	271	0	5
40	272	0	5
40	273	0	5
40	274	0	5
40	275	0	5
40	276	0	5
40	277	0	5
40	278	0	5
40	279	0	5
40	280	0	5
40	281	0	5
40	282	0	5
40	283	0	5
40	284	0	5
40	285	0	5
40	286	0	5
40	287	0	5
40	288	0	5
40	289	0	5
40	290	0	5
40	291	0	5
40	292	0	5
40	293	0	5
40	294	0	5
40	295	0	5
40	296	0	5
40	297	0	5
40	298	0	5
40	299	0	5
40	300	0	5
40	301	0	5
40	302	0	5
40	303	0	5
40	304	0	5
40	305	0	5
40	306	0	5
40	307	0	5
40	308	0	5
40	309	0	5
40	310	0	5
40	311	0	5
40	312	0	5
40	313	0	5
40	314	0	5
40	315	0	5
40	316	0	5
40	317	0	5
40	318	0	5
40	319	0	5
40	320	0	5
40	321	0	5
40	322	0	5
40	323	0	5
40	324	0	5
40	325	0	5
40	326	0	5
40	327	0	5
40	328	0	5
40	329	0	5
40	330	0	5
40	331	0	5
40	332	0	5
40	333	0	5
40	334	0	5
40	335	0	5
40	336	0	5
40	337	0	5
40	338	0	5
40	339	0	5
40	340	0	5
40	341	0	5
40	342	0	5
40	343	0	5
40	344	0	5
40	345	0	5
40	346	0	5
40	347	0	5
40	348	0	5
40	349	0	5
40	350	0	5
40	351	0	5
40	352	0	5
40	353	0	5
40	354	0	5
40	355	0	5
40	356	0	5
40	357	0	5
40	358	0	5
40	359	0	5
40	360	0	5
40	361	0	5
40	362	0	5
40	363	0	5
40	364	0	5
40	365	0	5
40	366	0	5
40	367	0	5
40	368	0	5
40	369	0	5
40	370	0	5
40	371	0	5
40	372	0	5
40	373	0	5
40	374	0	5
40	375	0	5
40	376	0	5
40	377	0	5
40	378	0	5
40	379	0	5
40	380	0	5
40	381	0	5
40	382	0	5
40	383	0	5
40	384	0	5
40	385	0	5
40	386	0	5
40	387	0	5
40	388	0	5
40	389	0	5
40	390	0	5
40	391	0	5
40	392	0	5
40	393	0	5
40	394	0	5
40	395	0	5
40	396	0	5
40	397	0	5
40	398	0	5
40	399	0	5
40	400	0	5
40	401	0	5
40	402	0	5
40	403	0	5
40	404	0	5
40	405	0	5
40	406	0	5
40	407	0	5
40	408	0	5
40	409	0	5
40	410	0	5
40	411	0	5
40	412	0	5
40	413	0	5
40	414	0	5
40	415	0	5
40	416	0	5
40	417	0	5
40	418	0	5
40	419	0	5
40	420	0	5
40	421	0	5
40	422	0	5
40	423	0	5
40	424	0	5
40	425	0	5
40	426	0	5
40	427	0	5
40	428	0	5
40	429	0	5
40	430	0	5
40	431	0	5
40	432	0	5
40	433	0	5
40	434	0	5
40	435	0	5
40	436	0	5
40	437	0	5
40	438	0	5
40	439	0	5
40	440	0	5
40	441	0	5
40	442	0	5
40	443	0	5
40	444	0	5
40	445	0	5
40	446	0	5
40	447	0	5
40	448	0	5
40	449	0	5
40	450	0	5
40	451	0	5
40	452	0	5
40	453	0	5
40	454	0	5
40	455	0	5
40	456	0	5
40	457	0	5
40	459	0	5
40	460	0	5
40	461	0	5
40	462	0	5
40	463	0	5
40	464	0	5
40	465	0	5
40	466	0	5
40	467	0	5
40	468	0	5
40	469	0	5
40	470	0	5
40	471	0	5
40	472	0	5
40	473	0	5
40	475	0	5
40	476	0	5
40	477	0	5
40	478	0	5
40	479	0	5
40	480	0	5
40	481	0	5
40	482	0	5
40	483	0	5
40	484	0	5
40	485	0	5
40	486	0	5
40	487	0	5
40	488	0	5
40	489	0	5
40	491	0	5
40	492	0	5
40	493	0	5
40	494	0	5
40	495	0	5
40	496	0	5
40	497	0	5
40	498	0	5
40	499	0	5
40	500	0	5
40	501	0	5
40	502	0	5
40	503	0	5
40	504	0	5
40	505	0	5
40	507	0	5
40	508	0	5
40	509	0	5
40	510	0	5
40	511	0	5
40	512	0	5
40	513	0	5
40	514	0	5
40	515	0	5
40	516	0	5
40	517	0	5
40	518	0	5
40	519	0	5
40	520	0	5
40	521	0	5
40	523	0	5
40	524	0	5
40	525	0	5
40	526	0	5
40	527	0	5
40	528	0	5
40	529	0	5
40	530	0	5
40	531	0	5
40	532	0	5
40	533	0	5
40	534	0	5
40	535	0	5
40	536	0	5
40	537	0	5
40	539	0	5
40	540	0	5
40	541	0	5
40	542	0	5
40	543	0	5
40	544	0	5
40	545	0	5
40	546	0	5
40	547	0	5
40	548	0	5
40	549	0	5
40	550	0	5
40	551	0	5
40	552	0	5
40	553	0	5
40	554	0	5
40	555	0	5
40	556	0	5
40	557	0	5
40	558	0	5
40	559	0	5
40	560	0	5
40	561	0	5
40	562	0	5
40	563	0	5
40	564	0	5
40	565	0	5
40	566	0	5
40	567	0	5
40	568	0	5
40	569	0	5
40	570	0	5
40	571	0	5
40	572	0	5
40	573	0	5
40	574	0	5
40	575	0	5
40	576	0	5
40	577	0	5
40	578	0	5
40	579	0	5
40	580	0	5
40	581	0	5
40	582	0	5
40	583	0	5
40	584	0	5
40	585	0	5
40	586	0	5
40	587	0	5
40	588	0	5
40	589	0	5
40	590	0	5
40	591	0	5
40	592	0	5
40	593	0	5
40	594	0	5
40	595	0	5
40	596	0	5
40	597	0	5
40	598	0	5
40	599	0	5
40	600	0	5
40	601	0	5
40	602	0	5
40	603	0	5
40	604	0	5
40	605	0	5
40	606	0	5
40	607	0	5
40	608	0	5
40	609	0	5
40	610	0	5
40	611	0	5
40	612	0	5
40	613	0	5
40	614	0	5
40	615	0	5
40	616	0	5
40	617	0	5
40	618	0	5
40	619	0	5
40	620	0	5
40	621	0	5
40	622	0	5
40	623	0	5
40	624	0	5
40	625	0	5
40	626	0	5
40	627	0	5
40	628	0	5
40	629	0	5
40	630	0	5
40	631	0	5
40	632	0	5
40	633	0	5
40	634	0	5
40	635	0	5
40	636	0	5
40	637	0	5
40	638	0	5
40	639	0	5
40	640	0	5
40	641	0	5
40	642	0	5
40	643	0	5
40	644	0	5
40	645	0	5
40	646	0	5
40	647	0	5
40	648	0	5
40	649	0	5
40	650	0	5
40	651	0	5
40	652	0	5
40	653	0	5
40	654	0	5
40	655	0	5
40	656	0	5
40	657	0	5
40	658	0	5
40	659	0	5
40	660	0	5
40	661	0	5
40	662	0	5
40	663	0	5
40	664	0	5
40	665	0	5
40	666	0	5
40	667	0	5
40	668	0	5
40	669	0	5
40	670	0	5
40	671	0	5
40	672	0	5
40	673	0	5
40	674	0	5
40	675	0	5
40	676	0	5
40	677	0	5
40	678	0	5
40	679	0	5
40	680	0	5
40	681	0	5
40	682	0	5
40	683	0	5
40	684	0	5
40	685	0	5
40	686	0	5
40	687	0	5
40	688	0	5
40	689	0	5
40	690	0	5
40	691	0	5
40	692	0	5
40	693	0	5
40	694	0	5
40	695	0	5
40	696	0	5
40	697	0	5
40	698	0	5
40	699	0	5
40	700	0	5
40	701	0	5
40	702	0	5
40	703	0	5
40	704	0	5
40	705	0	5
40	706	0	5
40	707	0	5
40	708	0	5
40	709	0	5
40	710	0	5
40	711	0	5
40	712	0	5
40	713	0	5
40	714	0	5
40	715	0	5
40	716	0	5
40	717	0	5
40	718	0	5
40	719	0	5
40	720	0	5
40	721	0	5
40	722	0	5
40	723	0	5
40	724	0	5
40	725	0	5
40	726	0	5
40	727	0	5
40	728	0	5
40	729	0	5
40	730	0	5
40	731	0	5
40	732	0	5
40	733	0	5
40	734	0	5
40	735	0	5
40	736	0	5
40	737	0	5
40	738	0	5
40	739	0	5
40	740	0	5
40	741	0	5
40	742	0	5
40	743	0	5
40	744	0	5
40	745	0	5
40	746	0	5
40	747	0	5
40	748	0	5
40	749	0	5
40	750	0	5
40	751	0	5
40	752	0	5
40	753	0	5
40	754	0	5
40	755	0	5
40	756	0	5
40	757	0	5
40	758	0	5
40	759	0	5
40	760	0	5
40	761	0	5
40	762	0	5
40	763	0	5
40	764	0	5
40	765	0	5
40	766	0	5
40	767	0	5
40	768	0	5
40	769	0	5
40	771	0	5
40	772	0	5
40	773	0	5
40	775	0	5
40	777	0	5
40	778	0	5
40	781	0	5
40	782	0	5
40	784	0	5
40	785	0	5
40	787	0	5
40	788	0	5
40	789	0	5
40	790	0	5
40	791	0	5
40	793	0	5
40	796	0	5
40	800	0	5
40	802	0	5
40	803	0	5
40	804	0	5
40	805	0	5
40	808	0	5
41	1	0	14
41	2	0	14
41	3	0	14
41	4	0	14
41	5	0	14
41	6	0	14
41	7	0	14
41	8	0	14
41	9	0	14
41	10	0	14
41	11	0	14
41	12	0	14
41	13	0	14
41	14	0	14
41	15	0	14
41	16	0	14
41	17	0	14
41	18	0	14
41	19	0	14
41	20	0	14
41	21	0	14
41	22	0	14
41	23	0	14
41	24	0	14
41	25	0	14
41	26	0	14
41	27	0	14
41	28	0	14
41	29	0	14
41	30	0	14
41	31	0	14
41	32	0	14
41	33	0	14
41	34	0	14
41	35	0	14
41	36	0	14
41	37	0	14
41	38	0	14
41	39	0	14
41	40	0	14
41	41	0	14
41	42	0	14
41	43	0	14
41	44	0	14
41	45	0	14
41	46	0	14
41	47	0	14
41	48	0	14
41	49	0	14
41	50	0	14
41	51	0	14
41	52	0	14
41	53	0	14
41	54	0	14
41	55	0	14
41	56	0	14
41	57	0	14
41	58	0	14
41	59	0	14
41	60	0	14
41	61	0	14
41	62	0	14
41	63	0	14
41	64	0	14
41	65	0	14
41	66	0	14
41	67	0	14
41	68	0	14
41	69	0	14
41	70	0	14
41	71	0	14
41	72	0	14
41	73	0	14
41	74	0	14
41	75	0	14
41	76	0	14
41	77	0	14
41	78	0	14
41	79	0	14
41	80	0	14
41	81	0	14
41	82	0	14
41	83	0	14
41	84	0	14
41	85	0	14
41	86	0	14
41	87	0	14
41	88	0	14
41	89	0	14
41	90	0	14
41	91	0	14
41	92	0	14
41	93	0	14
41	94	0	14
41	95	0	14
41	96	0	14
41	97	0	14
41	98	0	14
41	99	0	14
41	100	0	14
41	101	0	14
41	102	0	14
41	103	0	14
41	104	0	14
41	105	0	14
41	106	0	14
41	107	0	14
41	108	0	14
41	109	0	14
41	110	0	14
41	111	0	14
41	112	0	14
41	113	0	14
41	114	0	14
41	115	0	14
41	116	0	14
41	117	0	14
41	118	0	14
41	119	0	14
41	120	0	14
41	121	0	14
41	122	0	14
41	123	0	14
41	124	0	14
41	125	0	14
41	126	0	14
41	127	0	14
41	128	0	14
41	129	0	14
41	130	0	14
41	131	0	14
41	132	0	14
41	133	0	14
41	134	0	14
41	135	0	14
41	136	0	14
41	137	0	14
41	138	0	14
41	139	0	14
41	140	0	14
41	141	0	14
41	142	0	14
41	143	0	14
41	144	0	14
41	145	0	14
41	146	0	14
41	147	0	14
41	148	0	14
41	149	0	14
41	150	0	14
41	151	0	14
41	152	0	14
41	153	0	14
41	154	0	14
41	155	0	14
41	156	0	14
41	157	0	14
41	158	0	14
41	159	0	14
41	160	0	14
41	161	0	14
41	162	0	14
41	163	0	14
41	164	0	14
41	165	0	14
41	166	0	14
41	167	0	14
41	168	0	14
41	169	0	14
41	170	0	14
41	171	0	14
41	172	0	14
41	173	0	14
41	174	0	14
41	175	0	14
41	176	0	14
41	177	0	14
41	178	0	14
41	179	0	14
41	180	0	14
41	181	0	14
41	182	0	14
41	183	0	14
41	184	0	14
41	185	0	14
41	186	0	14
41	187	0	14
41	188	0	14
41	189	0	14
41	190	0	14
41	191	0	14
41	192	0	14
41	193	0	14
41	194	0	14
41	195	0	14
41	196	0	14
41	197	0	14
41	198	0	14
41	199	0	14
41	200	0	14
41	201	0	14
41	202	0	14
41	203	0	14
41	204	0	14
41	205	0	14
41	206	0	14
41	207	0	14
41	208	0	14
41	209	0	14
41	210	0	14
41	211	0	14
41	212	0	14
41	213	0	14
41	214	0	14
41	215	0	14
41	216	0	14
41	217	0	14
41	218	0	14
41	219	0	14
41	220	0	14
41	221	0	14
41	222	0	14
41	223	0	14
41	224	0	14
41	225	0	14
41	226	0	14
41	227	0	14
41	228	0	14
41	229	0	14
41	230	0	14
41	231	0	14
41	232	0	14
41	233	0	14
41	234	0	14
41	235	0	14
41	236	0	14
41	237	0	14
41	238	0	14
41	239	0	14
41	240	0	14
41	241	0	14
41	242	0	14
41	243	0	14
41	244	0	14
41	245	0	14
41	246	0	14
41	247	0	14
41	248	0	14
41	249	0	14
41	250	0	14
41	251	0	14
41	252	0	14
41	253	0	14
41	254	0	14
41	255	0	14
41	256	0	14
41	257	0	14
41	258	0	14
41	259	0	14
41	260	0	14
41	261	0	14
41	262	0	14
41	263	0	14
41	264	0	14
41	265	0	14
41	266	0	14
41	267	0	14
41	268	0	14
41	269	0	14
41	270	0	14
41	271	0	14
41	272	0	14
41	273	0	14
41	274	0	14
41	275	0	14
41	276	0	14
41	277	0	14
41	278	0	14
41	279	0	14
41	280	0	14
41	281	0	14
41	282	0	14
41	283	0	14
41	284	0	14
41	285	0	14
41	286	0	14
41	287	0	14
41	288	0	14
41	289	0	14
41	290	0	14
41	291	0	14
41	292	0	14
41	293	0	14
41	294	0	14
41	295	0	14
41	296	0	14
41	297	0	14
41	298	0	14
41	299	0	14
41	300	0	14
41	301	0	14
41	302	0	14
41	303	0	14
41	304	0	14
41	305	0	14
41	306	0	14
41	307	0	14
41	308	0	14
41	309	0	14
41	310	0	14
41	311	0	14
41	312	0	14
41	313	0	14
41	314	0	14
41	315	0	14
41	316	0	14
41	317	0	14
41	318	0	14
41	319	0	14
41	320	0	14
41	321	0	14
41	322	0	14
41	323	0	14
41	324	0	14
41	325	0	14
41	326	0	14
41	327	0	14
41	328	0	14
41	329	0	14
41	330	0	14
41	331	0	14
41	332	0	14
41	333	0	14
41	334	0	14
41	335	0	14
41	336	0	14
41	337	0	14
41	338	0	14
41	339	0	14
41	340	0	14
41	341	0	14
41	342	0	14
41	343	0	14
41	344	0	14
41	345	0	14
41	346	0	14
41	347	0	14
41	348	0	14
41	349	0	14
41	350	0	14
41	351	0	14
41	352	0	14
41	353	0	14
41	354	0	14
41	355	0	14
41	356	0	14
41	357	0	14
41	358	0	14
41	359	0	14
41	360	0	14
41	361	0	14
41	362	0	14
41	363	0	14
41	364	0	14
41	365	0	14
41	366	0	14
41	367	0	14
41	368	0	14
41	369	0	14
41	370	0	14
41	371	0	14
41	372	0	14
41	373	0	14
41	374	0	14
41	375	0	14
41	376	0	14
41	377	0	14
41	378	0	14
41	379	0	14
41	380	0	14
41	381	0	14
41	382	0	14
41	383	0	14
41	384	0	14
41	385	0	14
41	386	0	14
41	387	0	14
41	388	0	14
41	389	0	14
41	390	0	14
41	391	0	14
41	392	0	14
41	393	0	14
41	394	0	14
41	395	0	14
41	396	0	14
41	397	0	14
41	398	0	14
41	399	0	14
41	400	0	14
41	401	0	14
41	402	0	14
41	403	0	14
41	404	0	14
41	405	0	14
41	406	0	14
41	407	0	14
41	408	0	14
41	409	0	14
41	410	0	14
41	411	0	14
41	412	0	14
41	413	0	14
41	414	0	14
41	415	0	14
41	416	0	14
41	417	0	14
41	418	0	14
41	419	0	14
41	420	0	14
41	421	0	14
41	422	0	14
41	423	0	14
41	424	0	14
41	425	0	14
41	426	0	14
41	427	0	14
41	428	0	14
41	429	0	14
41	430	0	14
41	431	0	14
41	432	0	14
41	433	0	14
41	434	0	14
41	435	0	14
41	436	0	14
41	437	0	14
41	438	0	14
41	439	0	14
41	440	0	14
41	441	0	14
41	442	0	14
41	443	0	14
41	444	0	14
41	445	0	14
41	446	0	14
41	447	0	14
41	448	0	14
41	449	0	14
41	450	0	14
41	451	0	14
41	452	0	14
41	453	0	14
41	454	0	14
41	455	0	14
41	456	0	14
41	457	0	14
41	458	0	14
41	459	0	14
41	460	0	14
41	461	0	14
41	462	0	14
41	463	0	14
41	464	0	14
41	465	0	14
41	466	0	14
41	467	0	14
41	468	0	14
41	469	0	14
41	470	0	14
41	471	0	14
41	472	0	14
41	473	0	14
41	474	0	14
41	475	0	14
41	476	0	14
41	477	0	14
41	478	0	14
41	479	0	14
41	480	0	14
41	481	0	14
41	482	0	14
41	483	0	14
41	484	0	14
41	485	0	14
41	486	0	14
41	487	0	14
41	488	0	14
41	489	0	14
41	490	0	14
41	491	0	14
41	492	0	14
41	493	0	14
41	494	0	14
41	495	0	14
41	496	0	14
41	497	0	14
41	498	0	14
41	499	0	14
41	500	0	14
41	501	0	14
41	502	0	14
41	503	0	14
41	504	0	14
41	505	0	14
41	506	0	14
41	507	0	14
41	508	0	14
41	509	0	14
41	510	0	14
41	511	0	14
41	512	0	14
41	513	0	14
41	514	0	14
41	515	0	14
41	516	0	14
41	517	0	14
41	518	0	14
41	519	0	14
41	520	0	14
41	521	0	14
41	522	0	14
41	523	0	14
41	524	0	14
41	525	0	14
41	526	0	14
41	527	0	14
41	528	0	14
41	529	0	14
41	530	0	14
41	531	0	14
41	532	0	14
41	533	0	14
41	534	0	14
41	535	0	14
41	536	0	14
41	537	0	14
41	538	0	14
41	539	0	14
41	540	0	14
41	541	0	14
41	542	0	14
41	543	0	14
41	544	0	14
41	545	0	14
41	546	0	14
41	547	0	14
41	548	0	14
41	549	0	14
41	550	0	14
41	551	0	14
41	552	0	14
41	553	0	14
41	554	0	14
41	555	0	14
41	556	0	14
41	557	0	14
41	558	0	14
41	559	0	14
41	560	0	14
41	561	0	14
41	562	0	14
41	563	0	14
41	564	0	14
41	565	0	14
41	566	0	14
41	567	0	14
41	568	0	14
41	569	0	14
41	570	0	14
41	571	0	14
41	572	0	14
41	573	0	14
41	574	0	14
41	575	0	14
41	576	0	14
41	577	0	14
41	578	0	14
41	579	0	14
41	580	0	14
41	581	0	14
41	582	0	14
41	583	0	14
41	584	0	14
41	585	0	14
41	586	0	14
41	587	0	14
41	588	0	14
41	589	0	14
41	590	0	14
41	591	0	14
41	592	0	14
41	593	0	14
41	594	0	14
41	595	0	14
41	596	0	14
41	597	0	14
41	598	0	14
41	599	0	14
41	600	0	14
41	601	0	14
41	602	0	14
41	603	0	14
41	604	0	14
41	605	0	14
41	606	0	14
41	607	0	14
41	608	0	14
41	609	0	14
41	610	0	14
41	611	0	14
41	612	0	14
41	613	0	14
41	614	0	14
41	615	0	14
41	616	0	14
41	617	0	14
41	618	0	14
41	619	0	14
41	620	0	14
41	621	0	14
41	622	0	14
41	623	0	14
41	624	0	14
41	625	0	14
41	626	0	14
41	627	0	14
41	628	0	14
41	629	0	14
41	630	0	14
41	631	0	14
41	632	0	14
41	633	0	14
41	634	0	14
41	635	0	14
41	636	0	14
41	637	0	14
41	638	0	14
41	639	0	14
41	640	0	14
41	641	0	14
41	642	0	14
41	643	0	14
41	644	0	14
41	645	0	14
41	646	0	14
41	647	0	14
41	648	0	14
41	649	0	14
41	650	0	14
41	651	0	14
41	652	0	14
41	653	0	14
41	654	0	14
41	655	0	14
41	656	0	14
41	657	0	14
41	658	0	14
41	659	0	14
41	660	0	14
41	661	0	14
41	662	0	14
41	663	0	14
41	664	0	14
41	665	0	14
41	666	0	14
41	667	0	14
41	668	0	14
41	669	0	14
41	670	0	14
41	671	0	14
41	672	0	14
41	673	0	14
41	674	0	14
41	675	0	14
41	676	0	14
41	677	0	14
41	678	0	14
41	679	0	14
41	680	0	14
41	681	0	14
41	682	0	14
41	683	0	14
41	684	0	14
41	685	0	14
41	686	0	14
41	687	0	14
41	688	0	14
41	689	0	14
41	690	0	14
41	691	0	14
41	692	0	14
41	693	0	14
41	694	0	14
41	695	0	14
41	696	0	14
41	697	0	14
41	698	0	14
41	699	0	14
41	700	0	14
41	701	0	14
41	702	0	14
41	703	0	14
41	704	0	14
41	705	0	14
41	706	0	14
41	707	0	14
41	708	0	14
41	709	0	14
41	710	0	14
41	711	0	14
41	712	0	14
41	713	0	14
41	714	0	14
41	715	0	14
41	716	0	14
41	717	0	14
41	718	0	14
41	719	0	14
41	720	0	14
41	721	0	14
41	722	0	14
41	723	0	14
41	724	0	14
41	725	0	14
41	726	0	14
41	727	0	14
41	728	0	14
41	729	0	14
41	730	0	14
41	731	0	14
41	732	0	14
41	733	0	14
41	734	0	14
41	735	0	14
41	736	0	14
41	737	0	14
41	738	0	14
41	739	0	14
41	740	0	14
41	741	0	14
41	742	0	14
41	743	0	14
41	744	0	14
41	745	0	14
41	746	0	14
41	747	0	14
41	748	0	14
41	749	0	14
41	750	0	14
41	751	0	14
41	752	0	14
41	753	0	14
41	754	0	14
41	755	0	14
41	756	0	14
41	757	0	14
41	758	0	14
41	759	0	14
41	760	0	14
41	761	0	14
41	762	0	14
41	763	0	14
41	764	0	14
41	765	0	14
41	766	0	14
41	767	0	14
41	768	0	14
41	769	0	14
41	771	0	14
41	772	0	14
41	773	0	14
41	775	0	14
41	777	0	14
41	778	0	14
41	781	0	14
41	782	0	14
41	784	0	14
41	785	0	14
41	787	0	14
41	788	0	14
41	789	0	14
41	790	0	14
41	791	0	14
41	793	0	14
41	796	0	14
41	800	0	14
41	802	0	14
41	803	0	14
41	804	0	14
41	805	0	14
41	808	0	14
8	554	1	4
40	458	1	5
40	474	1	5
40	490	1	5
40	506	1	5
40	522	1	5
40	538	1	5
28	313	1	12
35	601	17	17
35	617	17	17
35	633	17	17
35	649	17	17
2	280	1	40
2	296	1	40
2	312	1	40
\.


--
-- Data for Name: TimeSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."TimeSlot" (slot_id, slot_date, start_time, end_time, bookable) FROM stdin;
1	2026-12-03	00:00:00	00:30:00	f
2	2026-12-04	00:00:00	00:30:00	f
3	2026-12-05	00:00:00	00:30:00	f
4	2026-12-06	00:00:00	00:30:00	f
5	2026-12-07	00:00:00	00:30:00	f
6	2026-12-08	00:00:00	00:30:00	f
7	2026-12-09	00:00:00	00:30:00	f
8	2026-12-10	00:00:00	00:30:00	f
9	2026-12-11	00:00:00	00:30:00	f
10	2026-12-12	00:00:00	00:30:00	f
11	2026-12-13	00:00:00	00:30:00	f
12	2026-12-14	00:00:00	00:30:00	f
13	2026-12-15	00:00:00	00:30:00	f
14	2026-12-16	00:00:00	00:30:00	f
15	2026-12-17	00:00:00	00:30:00	f
16	2026-12-18	00:00:00	00:30:00	f
17	2026-12-03	00:30:00	01:00:00	f
18	2026-12-04	00:30:00	01:00:00	f
19	2026-12-05	00:30:00	01:00:00	f
20	2026-12-06	00:30:00	01:00:00	f
21	2026-12-07	00:30:00	01:00:00	f
22	2026-12-08	00:30:00	01:00:00	f
23	2026-12-09	00:30:00	01:00:00	f
24	2026-12-10	00:30:00	01:00:00	f
25	2026-12-11	00:30:00	01:00:00	f
26	2026-12-12	00:30:00	01:00:00	f
27	2026-12-13	00:30:00	01:00:00	f
28	2026-12-14	00:30:00	01:00:00	f
29	2026-12-15	00:30:00	01:00:00	f
30	2026-12-16	00:30:00	01:00:00	f
31	2026-12-17	00:30:00	01:00:00	f
32	2026-12-18	00:30:00	01:00:00	f
33	2026-12-03	01:00:00	01:30:00	f
34	2026-12-04	01:00:00	01:30:00	f
35	2026-12-05	01:00:00	01:30:00	f
36	2026-12-06	01:00:00	01:30:00	f
37	2026-12-07	01:00:00	01:30:00	f
38	2026-12-08	01:00:00	01:30:00	f
39	2026-12-09	01:00:00	01:30:00	f
40	2026-12-10	01:00:00	01:30:00	f
41	2026-12-11	01:00:00	01:30:00	f
42	2026-12-12	01:00:00	01:30:00	f
43	2026-12-13	01:00:00	01:30:00	f
44	2026-12-14	01:00:00	01:30:00	f
45	2026-12-15	01:00:00	01:30:00	f
46	2026-12-16	01:00:00	01:30:00	f
47	2026-12-17	01:00:00	01:30:00	f
48	2026-12-18	01:00:00	01:30:00	f
49	2026-12-03	01:30:00	02:00:00	f
50	2026-12-04	01:30:00	02:00:00	f
51	2026-12-05	01:30:00	02:00:00	f
52	2026-12-06	01:30:00	02:00:00	f
53	2026-12-07	01:30:00	02:00:00	f
54	2026-12-08	01:30:00	02:00:00	f
55	2026-12-09	01:30:00	02:00:00	f
56	2026-12-10	01:30:00	02:00:00	f
57	2026-12-11	01:30:00	02:00:00	f
58	2026-12-12	01:30:00	02:00:00	f
59	2026-12-13	01:30:00	02:00:00	f
60	2026-12-14	01:30:00	02:00:00	f
61	2026-12-15	01:30:00	02:00:00	f
62	2026-12-16	01:30:00	02:00:00	f
63	2026-12-17	01:30:00	02:00:00	f
64	2026-12-18	01:30:00	02:00:00	f
65	2026-12-03	02:00:00	02:30:00	f
66	2026-12-04	02:00:00	02:30:00	f
67	2026-12-05	02:00:00	02:30:00	f
68	2026-12-06	02:00:00	02:30:00	f
69	2026-12-07	02:00:00	02:30:00	f
70	2026-12-08	02:00:00	02:30:00	f
71	2026-12-09	02:00:00	02:30:00	f
72	2026-12-10	02:00:00	02:30:00	f
73	2026-12-11	02:00:00	02:30:00	f
74	2026-12-12	02:00:00	02:30:00	f
75	2026-12-13	02:00:00	02:30:00	f
76	2026-12-14	02:00:00	02:30:00	f
77	2026-12-15	02:00:00	02:30:00	f
78	2026-12-16	02:00:00	02:30:00	f
79	2026-12-17	02:00:00	02:30:00	f
80	2026-12-18	02:00:00	02:30:00	f
81	2026-12-03	02:30:00	03:00:00	f
82	2026-12-04	02:30:00	03:00:00	f
83	2026-12-05	02:30:00	03:00:00	f
84	2026-12-06	02:30:00	03:00:00	f
85	2026-12-07	02:30:00	03:00:00	f
86	2026-12-08	02:30:00	03:00:00	f
87	2026-12-09	02:30:00	03:00:00	f
88	2026-12-10	02:30:00	03:00:00	f
89	2026-12-11	02:30:00	03:00:00	f
90	2026-12-12	02:30:00	03:00:00	f
91	2026-12-13	02:30:00	03:00:00	f
92	2026-12-14	02:30:00	03:00:00	f
93	2026-12-15	02:30:00	03:00:00	f
94	2026-12-16	02:30:00	03:00:00	f
95	2026-12-17	02:30:00	03:00:00	f
96	2026-12-18	02:30:00	03:00:00	f
97	2026-12-03	03:00:00	03:30:00	f
98	2026-12-04	03:00:00	03:30:00	f
99	2026-12-05	03:00:00	03:30:00	f
100	2026-12-06	03:00:00	03:30:00	f
101	2026-12-07	03:00:00	03:30:00	f
102	2026-12-08	03:00:00	03:30:00	f
103	2026-12-09	03:00:00	03:30:00	f
104	2026-12-10	03:00:00	03:30:00	f
105	2026-12-11	03:00:00	03:30:00	f
106	2026-12-12	03:00:00	03:30:00	f
107	2026-12-13	03:00:00	03:30:00	f
108	2026-12-14	03:00:00	03:30:00	f
109	2026-12-15	03:00:00	03:30:00	f
110	2026-12-16	03:00:00	03:30:00	f
111	2026-12-17	03:00:00	03:30:00	f
112	2026-12-18	03:00:00	03:30:00	f
113	2026-12-03	03:30:00	04:00:00	f
114	2026-12-04	03:30:00	04:00:00	f
115	2026-12-05	03:30:00	04:00:00	f
116	2026-12-06	03:30:00	04:00:00	f
117	2026-12-07	03:30:00	04:00:00	f
118	2026-12-08	03:30:00	04:00:00	f
119	2026-12-09	03:30:00	04:00:00	f
120	2026-12-10	03:30:00	04:00:00	f
121	2026-12-11	03:30:00	04:00:00	f
122	2026-12-12	03:30:00	04:00:00	f
123	2026-12-13	03:30:00	04:00:00	f
124	2026-12-14	03:30:00	04:00:00	f
125	2026-12-15	03:30:00	04:00:00	f
126	2026-12-16	03:30:00	04:00:00	f
127	2026-12-17	03:30:00	04:00:00	f
128	2026-12-18	03:30:00	04:00:00	f
129	2026-12-03	04:00:00	04:30:00	f
130	2026-12-04	04:00:00	04:30:00	f
131	2026-12-05	04:00:00	04:30:00	f
132	2026-12-06	04:00:00	04:30:00	f
133	2026-12-07	04:00:00	04:30:00	f
134	2026-12-08	04:00:00	04:30:00	f
135	2026-12-09	04:00:00	04:30:00	f
136	2026-12-10	04:00:00	04:30:00	f
137	2026-12-11	04:00:00	04:30:00	f
138	2026-12-12	04:00:00	04:30:00	f
139	2026-12-13	04:00:00	04:30:00	f
140	2026-12-14	04:00:00	04:30:00	f
141	2026-12-15	04:00:00	04:30:00	f
142	2026-12-16	04:00:00	04:30:00	f
143	2026-12-17	04:00:00	04:30:00	f
144	2026-12-18	04:00:00	04:30:00	f
145	2026-12-03	04:30:00	05:00:00	f
146	2026-12-04	04:30:00	05:00:00	f
147	2026-12-05	04:30:00	05:00:00	f
148	2026-12-06	04:30:00	05:00:00	f
149	2026-12-07	04:30:00	05:00:00	f
150	2026-12-08	04:30:00	05:00:00	f
151	2026-12-09	04:30:00	05:00:00	f
152	2026-12-10	04:30:00	05:00:00	f
153	2026-12-11	04:30:00	05:00:00	f
154	2026-12-12	04:30:00	05:00:00	f
155	2026-12-13	04:30:00	05:00:00	f
156	2026-12-14	04:30:00	05:00:00	f
157	2026-12-15	04:30:00	05:00:00	f
158	2026-12-16	04:30:00	05:00:00	f
159	2026-12-17	04:30:00	05:00:00	f
160	2026-12-18	04:30:00	05:00:00	f
161	2026-12-03	05:00:00	05:30:00	f
162	2026-12-04	05:00:00	05:30:00	f
163	2026-12-05	05:00:00	05:30:00	f
164	2026-12-06	05:00:00	05:30:00	f
165	2026-12-07	05:00:00	05:30:00	f
166	2026-12-08	05:00:00	05:30:00	f
167	2026-12-09	05:00:00	05:30:00	f
168	2026-12-10	05:00:00	05:30:00	f
169	2026-12-11	05:00:00	05:30:00	f
170	2026-12-12	05:00:00	05:30:00	f
171	2026-12-13	05:00:00	05:30:00	f
172	2026-12-14	05:00:00	05:30:00	f
173	2026-12-15	05:00:00	05:30:00	f
174	2026-12-16	05:00:00	05:30:00	f
175	2026-12-17	05:00:00	05:30:00	f
176	2026-12-18	05:00:00	05:30:00	f
177	2026-12-03	05:30:00	06:00:00	f
178	2026-12-04	05:30:00	06:00:00	f
179	2026-12-05	05:30:00	06:00:00	f
180	2026-12-06	05:30:00	06:00:00	f
181	2026-12-07	05:30:00	06:00:00	f
182	2026-12-08	05:30:00	06:00:00	f
183	2026-12-09	05:30:00	06:00:00	f
184	2026-12-10	05:30:00	06:00:00	f
185	2026-12-11	05:30:00	06:00:00	f
186	2026-12-12	05:30:00	06:00:00	f
187	2026-12-13	05:30:00	06:00:00	f
188	2026-12-14	05:30:00	06:00:00	f
189	2026-12-15	05:30:00	06:00:00	f
190	2026-12-16	05:30:00	06:00:00	f
191	2026-12-17	05:30:00	06:00:00	f
192	2026-12-18	05:30:00	06:00:00	f
193	2026-12-03	06:00:00	06:30:00	f
194	2026-12-04	06:00:00	06:30:00	f
195	2026-12-05	06:00:00	06:30:00	f
196	2026-12-06	06:00:00	06:30:00	f
197	2026-12-07	06:00:00	06:30:00	f
198	2026-12-08	06:00:00	06:30:00	f
199	2026-12-09	06:00:00	06:30:00	f
200	2026-12-10	06:00:00	06:30:00	f
201	2026-12-11	06:00:00	06:30:00	f
202	2026-12-12	06:00:00	06:30:00	f
203	2026-12-13	06:00:00	06:30:00	f
204	2026-12-14	06:00:00	06:30:00	f
205	2026-12-15	06:00:00	06:30:00	f
206	2026-12-16	06:00:00	06:30:00	f
207	2026-12-17	06:00:00	06:30:00	f
208	2026-12-18	06:00:00	06:30:00	f
209	2026-12-03	06:30:00	07:00:00	f
210	2026-12-04	06:30:00	07:00:00	f
211	2026-12-05	06:30:00	07:00:00	f
212	2026-12-06	06:30:00	07:00:00	f
213	2026-12-07	06:30:00	07:00:00	f
214	2026-12-08	06:30:00	07:00:00	f
215	2026-12-09	06:30:00	07:00:00	f
216	2026-12-10	06:30:00	07:00:00	f
217	2026-12-11	06:30:00	07:00:00	f
218	2026-12-12	06:30:00	07:00:00	f
219	2026-12-13	06:30:00	07:00:00	f
220	2026-12-14	06:30:00	07:00:00	f
221	2026-12-15	06:30:00	07:00:00	f
222	2026-12-16	06:30:00	07:00:00	f
223	2026-12-17	06:30:00	07:00:00	f
224	2026-12-18	06:30:00	07:00:00	f
225	2026-12-03	07:00:00	07:30:00	t
226	2026-12-04	07:00:00	07:30:00	t
227	2026-12-05	07:00:00	07:30:00	t
228	2026-12-06	07:00:00	07:30:00	t
229	2026-12-07	07:00:00	07:30:00	t
230	2026-12-08	07:00:00	07:30:00	t
231	2026-12-09	07:00:00	07:30:00	t
232	2026-12-10	07:00:00	07:30:00	t
233	2026-12-11	07:00:00	07:30:00	t
234	2026-12-12	07:00:00	07:30:00	t
235	2026-12-13	07:00:00	07:30:00	t
236	2026-12-14	07:00:00	07:30:00	t
237	2026-12-15	07:00:00	07:30:00	t
238	2026-12-16	07:00:00	07:30:00	t
239	2026-12-17	07:00:00	07:30:00	t
240	2026-12-18	07:00:00	07:30:00	t
241	2026-12-03	07:30:00	08:00:00	t
242	2026-12-04	07:30:00	08:00:00	t
243	2026-12-05	07:30:00	08:00:00	t
244	2026-12-06	07:30:00	08:00:00	t
245	2026-12-07	07:30:00	08:00:00	t
246	2026-12-08	07:30:00	08:00:00	t
247	2026-12-09	07:30:00	08:00:00	t
248	2026-12-10	07:30:00	08:00:00	t
249	2026-12-11	07:30:00	08:00:00	t
250	2026-12-12	07:30:00	08:00:00	t
251	2026-12-13	07:30:00	08:00:00	t
252	2026-12-14	07:30:00	08:00:00	t
253	2026-12-15	07:30:00	08:00:00	t
254	2026-12-16	07:30:00	08:00:00	t
255	2026-12-17	07:30:00	08:00:00	t
256	2026-12-18	07:30:00	08:00:00	t
257	2026-12-03	08:00:00	08:30:00	t
258	2026-12-04	08:00:00	08:30:00	t
259	2026-12-05	08:00:00	08:30:00	t
260	2026-12-06	08:00:00	08:30:00	t
261	2026-12-07	08:00:00	08:30:00	t
262	2026-12-08	08:00:00	08:30:00	t
263	2026-12-09	08:00:00	08:30:00	t
264	2026-12-10	08:00:00	08:30:00	t
265	2026-12-11	08:00:00	08:30:00	t
266	2026-12-12	08:00:00	08:30:00	t
267	2026-12-13	08:00:00	08:30:00	t
268	2026-12-14	08:00:00	08:30:00	t
269	2026-12-15	08:00:00	08:30:00	t
270	2026-12-16	08:00:00	08:30:00	t
271	2026-12-17	08:00:00	08:30:00	t
272	2026-12-18	08:00:00	08:30:00	t
273	2026-12-03	08:30:00	09:00:00	t
274	2026-12-04	08:30:00	09:00:00	t
275	2026-12-05	08:30:00	09:00:00	t
276	2026-12-06	08:30:00	09:00:00	t
277	2026-12-07	08:30:00	09:00:00	t
278	2026-12-08	08:30:00	09:00:00	t
279	2026-12-09	08:30:00	09:00:00	t
280	2026-12-10	08:30:00	09:00:00	t
281	2026-12-11	08:30:00	09:00:00	t
282	2026-12-12	08:30:00	09:00:00	t
283	2026-12-13	08:30:00	09:00:00	t
284	2026-12-14	08:30:00	09:00:00	t
285	2026-12-15	08:30:00	09:00:00	t
286	2026-12-16	08:30:00	09:00:00	t
287	2026-12-17	08:30:00	09:00:00	t
288	2026-12-18	08:30:00	09:00:00	t
289	2026-12-03	09:00:00	09:30:00	t
290	2026-12-04	09:00:00	09:30:00	t
291	2026-12-05	09:00:00	09:30:00	t
292	2026-12-06	09:00:00	09:30:00	t
293	2026-12-07	09:00:00	09:30:00	t
294	2026-12-08	09:00:00	09:30:00	t
295	2026-12-09	09:00:00	09:30:00	t
296	2026-12-10	09:00:00	09:30:00	t
297	2026-12-11	09:00:00	09:30:00	t
298	2026-12-12	09:00:00	09:30:00	t
299	2026-12-13	09:00:00	09:30:00	t
300	2026-12-14	09:00:00	09:30:00	t
301	2026-12-15	09:00:00	09:30:00	t
302	2026-12-16	09:00:00	09:30:00	t
303	2026-12-17	09:00:00	09:30:00	t
304	2026-12-18	09:00:00	09:30:00	t
305	2026-12-03	09:30:00	10:00:00	t
306	2026-12-04	09:30:00	10:00:00	t
307	2026-12-05	09:30:00	10:00:00	t
308	2026-12-06	09:30:00	10:00:00	t
309	2026-12-07	09:30:00	10:00:00	t
310	2026-12-08	09:30:00	10:00:00	t
311	2026-12-09	09:30:00	10:00:00	t
312	2026-12-10	09:30:00	10:00:00	t
313	2026-12-11	09:30:00	10:00:00	t
314	2026-12-12	09:30:00	10:00:00	t
315	2026-12-13	09:30:00	10:00:00	t
316	2026-12-14	09:30:00	10:00:00	t
317	2026-12-15	09:30:00	10:00:00	t
318	2026-12-16	09:30:00	10:00:00	t
319	2026-12-17	09:30:00	10:00:00	t
320	2026-12-18	09:30:00	10:00:00	t
321	2026-12-03	10:00:00	10:30:00	t
322	2026-12-04	10:00:00	10:30:00	t
323	2026-12-05	10:00:00	10:30:00	t
324	2026-12-06	10:00:00	10:30:00	t
325	2026-12-07	10:00:00	10:30:00	t
326	2026-12-08	10:00:00	10:30:00	t
327	2026-12-09	10:00:00	10:30:00	t
328	2026-12-10	10:00:00	10:30:00	t
329	2026-12-11	10:00:00	10:30:00	t
330	2026-12-12	10:00:00	10:30:00	t
331	2026-12-13	10:00:00	10:30:00	t
332	2026-12-14	10:00:00	10:30:00	t
333	2026-12-15	10:00:00	10:30:00	t
334	2026-12-16	10:00:00	10:30:00	t
335	2026-12-17	10:00:00	10:30:00	t
336	2026-12-18	10:00:00	10:30:00	t
337	2026-12-03	10:30:00	11:00:00	t
338	2026-12-04	10:30:00	11:00:00	t
339	2026-12-05	10:30:00	11:00:00	t
340	2026-12-06	10:30:00	11:00:00	t
341	2026-12-07	10:30:00	11:00:00	t
342	2026-12-08	10:30:00	11:00:00	t
343	2026-12-09	10:30:00	11:00:00	t
344	2026-12-10	10:30:00	11:00:00	t
345	2026-12-11	10:30:00	11:00:00	t
346	2026-12-12	10:30:00	11:00:00	t
347	2026-12-13	10:30:00	11:00:00	t
348	2026-12-14	10:30:00	11:00:00	t
349	2026-12-15	10:30:00	11:00:00	t
350	2026-12-16	10:30:00	11:00:00	t
351	2026-12-17	10:30:00	11:00:00	t
352	2026-12-18	10:30:00	11:00:00	t
353	2026-12-03	11:00:00	11:30:00	t
354	2026-12-04	11:00:00	11:30:00	t
355	2026-12-05	11:00:00	11:30:00	t
356	2026-12-06	11:00:00	11:30:00	t
357	2026-12-07	11:00:00	11:30:00	t
358	2026-12-08	11:00:00	11:30:00	t
359	2026-12-09	11:00:00	11:30:00	t
360	2026-12-10	11:00:00	11:30:00	t
361	2026-12-11	11:00:00	11:30:00	t
362	2026-12-12	11:00:00	11:30:00	t
363	2026-12-13	11:00:00	11:30:00	t
364	2026-12-14	11:00:00	11:30:00	t
365	2026-12-15	11:00:00	11:30:00	t
366	2026-12-16	11:00:00	11:30:00	t
367	2026-12-17	11:00:00	11:30:00	t
368	2026-12-18	11:00:00	11:30:00	t
369	2026-12-03	11:30:00	12:00:00	t
370	2026-12-04	11:30:00	12:00:00	t
371	2026-12-05	11:30:00	12:00:00	t
372	2026-12-06	11:30:00	12:00:00	t
373	2026-12-07	11:30:00	12:00:00	t
374	2026-12-08	11:30:00	12:00:00	t
375	2026-12-09	11:30:00	12:00:00	t
376	2026-12-10	11:30:00	12:00:00	t
377	2026-12-11	11:30:00	12:00:00	t
378	2026-12-12	11:30:00	12:00:00	t
379	2026-12-13	11:30:00	12:00:00	t
380	2026-12-14	11:30:00	12:00:00	t
381	2026-12-15	11:30:00	12:00:00	t
382	2026-12-16	11:30:00	12:00:00	t
383	2026-12-17	11:30:00	12:00:00	t
384	2026-12-18	11:30:00	12:00:00	t
385	2026-12-03	12:00:00	12:30:00	t
386	2026-12-04	12:00:00	12:30:00	t
387	2026-12-05	12:00:00	12:30:00	t
388	2026-12-06	12:00:00	12:30:00	t
389	2026-12-07	12:00:00	12:30:00	t
390	2026-12-08	12:00:00	12:30:00	t
391	2026-12-09	12:00:00	12:30:00	t
392	2026-12-10	12:00:00	12:30:00	t
393	2026-12-11	12:00:00	12:30:00	t
394	2026-12-12	12:00:00	12:30:00	t
395	2026-12-13	12:00:00	12:30:00	t
396	2026-12-14	12:00:00	12:30:00	t
397	2026-12-15	12:00:00	12:30:00	t
398	2026-12-16	12:00:00	12:30:00	t
399	2026-12-17	12:00:00	12:30:00	t
400	2026-12-18	12:00:00	12:30:00	t
401	2026-12-03	12:30:00	13:00:00	t
402	2026-12-04	12:30:00	13:00:00	t
403	2026-12-05	12:30:00	13:00:00	t
404	2026-12-06	12:30:00	13:00:00	t
405	2026-12-07	12:30:00	13:00:00	t
406	2026-12-08	12:30:00	13:00:00	t
407	2026-12-09	12:30:00	13:00:00	t
408	2026-12-10	12:30:00	13:00:00	t
409	2026-12-11	12:30:00	13:00:00	t
410	2026-12-12	12:30:00	13:00:00	t
411	2026-12-13	12:30:00	13:00:00	t
412	2026-12-14	12:30:00	13:00:00	t
413	2026-12-15	12:30:00	13:00:00	t
414	2026-12-16	12:30:00	13:00:00	t
415	2026-12-17	12:30:00	13:00:00	t
416	2026-12-18	12:30:00	13:00:00	t
417	2026-12-03	13:00:00	13:30:00	t
418	2026-12-04	13:00:00	13:30:00	t
419	2026-12-05	13:00:00	13:30:00	t
420	2026-12-06	13:00:00	13:30:00	t
421	2026-12-07	13:00:00	13:30:00	t
422	2026-12-08	13:00:00	13:30:00	t
423	2026-12-09	13:00:00	13:30:00	t
424	2026-12-10	13:00:00	13:30:00	t
425	2026-12-11	13:00:00	13:30:00	t
426	2026-12-12	13:00:00	13:30:00	t
427	2026-12-13	13:00:00	13:30:00	t
428	2026-12-14	13:00:00	13:30:00	t
429	2026-12-15	13:00:00	13:30:00	t
430	2026-12-16	13:00:00	13:30:00	t
431	2026-12-17	13:00:00	13:30:00	t
432	2026-12-18	13:00:00	13:30:00	t
433	2026-12-03	13:30:00	14:00:00	t
434	2026-12-04	13:30:00	14:00:00	t
435	2026-12-05	13:30:00	14:00:00	t
436	2026-12-06	13:30:00	14:00:00	t
437	2026-12-07	13:30:00	14:00:00	t
438	2026-12-08	13:30:00	14:00:00	t
439	2026-12-09	13:30:00	14:00:00	t
440	2026-12-10	13:30:00	14:00:00	t
441	2026-12-11	13:30:00	14:00:00	t
442	2026-12-12	13:30:00	14:00:00	t
443	2026-12-13	13:30:00	14:00:00	t
444	2026-12-14	13:30:00	14:00:00	t
445	2026-12-15	13:30:00	14:00:00	t
446	2026-12-16	13:30:00	14:00:00	t
447	2026-12-17	13:30:00	14:00:00	t
448	2026-12-18	13:30:00	14:00:00	t
449	2026-12-03	14:00:00	14:30:00	t
450	2026-12-04	14:00:00	14:30:00	t
451	2026-12-05	14:00:00	14:30:00	t
452	2026-12-06	14:00:00	14:30:00	t
453	2026-12-07	14:00:00	14:30:00	t
454	2026-12-08	14:00:00	14:30:00	t
455	2026-12-09	14:00:00	14:30:00	t
456	2026-12-10	14:00:00	14:30:00	t
457	2026-12-11	14:00:00	14:30:00	t
458	2026-12-12	14:00:00	14:30:00	t
459	2026-12-13	14:00:00	14:30:00	t
460	2026-12-14	14:00:00	14:30:00	t
461	2026-12-15	14:00:00	14:30:00	t
462	2026-12-16	14:00:00	14:30:00	t
463	2026-12-17	14:00:00	14:30:00	t
464	2026-12-18	14:00:00	14:30:00	t
465	2026-12-03	14:30:00	15:00:00	t
466	2026-12-04	14:30:00	15:00:00	t
467	2026-12-05	14:30:00	15:00:00	t
468	2026-12-06	14:30:00	15:00:00	t
469	2026-12-07	14:30:00	15:00:00	t
470	2026-12-08	14:30:00	15:00:00	t
471	2026-12-09	14:30:00	15:00:00	t
472	2026-12-10	14:30:00	15:00:00	t
473	2026-12-11	14:30:00	15:00:00	t
474	2026-12-12	14:30:00	15:00:00	t
475	2026-12-13	14:30:00	15:00:00	t
476	2026-12-14	14:30:00	15:00:00	t
477	2026-12-15	14:30:00	15:00:00	t
478	2026-12-16	14:30:00	15:00:00	t
479	2026-12-17	14:30:00	15:00:00	t
480	2026-12-18	14:30:00	15:00:00	t
481	2026-12-03	15:00:00	15:30:00	t
482	2026-12-04	15:00:00	15:30:00	t
483	2026-12-05	15:00:00	15:30:00	t
484	2026-12-06	15:00:00	15:30:00	t
485	2026-12-07	15:00:00	15:30:00	t
486	2026-12-08	15:00:00	15:30:00	t
487	2026-12-09	15:00:00	15:30:00	t
488	2026-12-10	15:00:00	15:30:00	t
489	2026-12-11	15:00:00	15:30:00	t
490	2026-12-12	15:00:00	15:30:00	t
491	2026-12-13	15:00:00	15:30:00	t
492	2026-12-14	15:00:00	15:30:00	t
493	2026-12-15	15:00:00	15:30:00	t
494	2026-12-16	15:00:00	15:30:00	t
495	2026-12-17	15:00:00	15:30:00	t
496	2026-12-18	15:00:00	15:30:00	t
497	2026-12-03	15:30:00	16:00:00	t
498	2026-12-04	15:30:00	16:00:00	t
499	2026-12-05	15:30:00	16:00:00	t
500	2026-12-06	15:30:00	16:00:00	t
501	2026-12-07	15:30:00	16:00:00	t
502	2026-12-08	15:30:00	16:00:00	t
503	2026-12-09	15:30:00	16:00:00	t
504	2026-12-10	15:30:00	16:00:00	t
505	2026-12-11	15:30:00	16:00:00	t
506	2026-12-12	15:30:00	16:00:00	t
507	2026-12-13	15:30:00	16:00:00	t
508	2026-12-14	15:30:00	16:00:00	t
509	2026-12-15	15:30:00	16:00:00	t
510	2026-12-16	15:30:00	16:00:00	t
511	2026-12-17	15:30:00	16:00:00	t
512	2026-12-18	15:30:00	16:00:00	t
513	2026-12-03	16:00:00	16:30:00	t
514	2026-12-04	16:00:00	16:30:00	t
515	2026-12-05	16:00:00	16:30:00	t
516	2026-12-06	16:00:00	16:30:00	t
517	2026-12-07	16:00:00	16:30:00	t
518	2026-12-08	16:00:00	16:30:00	t
519	2026-12-09	16:00:00	16:30:00	t
520	2026-12-10	16:00:00	16:30:00	t
521	2026-12-11	16:00:00	16:30:00	t
522	2026-12-12	16:00:00	16:30:00	t
523	2026-12-13	16:00:00	16:30:00	t
524	2026-12-14	16:00:00	16:30:00	t
525	2026-12-15	16:00:00	16:30:00	t
526	2026-12-16	16:00:00	16:30:00	t
527	2026-12-17	16:00:00	16:30:00	t
528	2026-12-18	16:00:00	16:30:00	t
529	2026-12-03	16:30:00	17:00:00	t
530	2026-12-04	16:30:00	17:00:00	t
531	2026-12-05	16:30:00	17:00:00	t
532	2026-12-06	16:30:00	17:00:00	t
533	2026-12-07	16:30:00	17:00:00	t
534	2026-12-08	16:30:00	17:00:00	t
535	2026-12-09	16:30:00	17:00:00	t
536	2026-12-10	16:30:00	17:00:00	t
537	2026-12-11	16:30:00	17:00:00	t
538	2026-12-12	16:30:00	17:00:00	t
539	2026-12-13	16:30:00	17:00:00	t
540	2026-12-14	16:30:00	17:00:00	t
541	2026-12-15	16:30:00	17:00:00	t
542	2026-12-16	16:30:00	17:00:00	t
543	2026-12-17	16:30:00	17:00:00	t
544	2026-12-18	16:30:00	17:00:00	t
545	2026-12-03	17:00:00	17:30:00	t
546	2026-12-04	17:00:00	17:30:00	t
547	2026-12-05	17:00:00	17:30:00	t
548	2026-12-06	17:00:00	17:30:00	t
549	2026-12-07	17:00:00	17:30:00	t
550	2026-12-08	17:00:00	17:30:00	t
551	2026-12-09	17:00:00	17:30:00	t
552	2026-12-10	17:00:00	17:30:00	t
553	2026-12-11	17:00:00	17:30:00	t
554	2026-12-12	17:00:00	17:30:00	t
555	2026-12-13	17:00:00	17:30:00	t
556	2026-12-14	17:00:00	17:30:00	t
557	2026-12-15	17:00:00	17:30:00	t
558	2026-12-16	17:00:00	17:30:00	t
559	2026-12-17	17:00:00	17:30:00	t
560	2026-12-18	17:00:00	17:30:00	t
561	2026-12-03	17:30:00	18:00:00	t
562	2026-12-04	17:30:00	18:00:00	t
563	2026-12-05	17:30:00	18:00:00	t
564	2026-12-06	17:30:00	18:00:00	t
565	2026-12-07	17:30:00	18:00:00	t
566	2026-12-08	17:30:00	18:00:00	t
567	2026-12-09	17:30:00	18:00:00	t
568	2026-12-10	17:30:00	18:00:00	t
569	2026-12-11	17:30:00	18:00:00	t
570	2026-12-12	17:30:00	18:00:00	t
571	2026-12-13	17:30:00	18:00:00	t
572	2026-12-14	17:30:00	18:00:00	t
573	2026-12-15	17:30:00	18:00:00	t
574	2026-12-16	17:30:00	18:00:00	t
575	2026-12-17	17:30:00	18:00:00	t
576	2026-12-18	17:30:00	18:00:00	t
577	2026-12-03	18:00:00	18:30:00	t
578	2026-12-04	18:00:00	18:30:00	t
579	2026-12-05	18:00:00	18:30:00	t
580	2026-12-06	18:00:00	18:30:00	t
581	2026-12-07	18:00:00	18:30:00	t
582	2026-12-08	18:00:00	18:30:00	t
583	2026-12-09	18:00:00	18:30:00	t
584	2026-12-10	18:00:00	18:30:00	t
585	2026-12-11	18:00:00	18:30:00	t
586	2026-12-12	18:00:00	18:30:00	t
587	2026-12-13	18:00:00	18:30:00	t
588	2026-12-14	18:00:00	18:30:00	t
589	2026-12-15	18:00:00	18:30:00	t
590	2026-12-16	18:00:00	18:30:00	t
591	2026-12-17	18:00:00	18:30:00	t
592	2026-12-18	18:00:00	18:30:00	t
593	2026-12-03	18:30:00	19:00:00	t
594	2026-12-04	18:30:00	19:00:00	t
595	2026-12-05	18:30:00	19:00:00	t
596	2026-12-06	18:30:00	19:00:00	t
597	2026-12-07	18:30:00	19:00:00	t
598	2026-12-08	18:30:00	19:00:00	t
599	2026-12-09	18:30:00	19:00:00	t
600	2026-12-10	18:30:00	19:00:00	t
601	2026-12-11	18:30:00	19:00:00	t
602	2026-12-12	18:30:00	19:00:00	t
603	2026-12-13	18:30:00	19:00:00	t
604	2026-12-14	18:30:00	19:00:00	t
605	2026-12-15	18:30:00	19:00:00	t
606	2026-12-16	18:30:00	19:00:00	t
607	2026-12-17	18:30:00	19:00:00	t
608	2026-12-18	18:30:00	19:00:00	t
609	2026-12-03	19:00:00	19:30:00	t
610	2026-12-04	19:00:00	19:30:00	t
611	2026-12-05	19:00:00	19:30:00	t
612	2026-12-06	19:00:00	19:30:00	t
613	2026-12-07	19:00:00	19:30:00	t
614	2026-12-08	19:00:00	19:30:00	t
615	2026-12-09	19:00:00	19:30:00	t
616	2026-12-10	19:00:00	19:30:00	t
617	2026-12-11	19:00:00	19:30:00	t
618	2026-12-12	19:00:00	19:30:00	t
619	2026-12-13	19:00:00	19:30:00	t
620	2026-12-14	19:00:00	19:30:00	t
621	2026-12-15	19:00:00	19:30:00	t
622	2026-12-16	19:00:00	19:30:00	t
623	2026-12-17	19:00:00	19:30:00	t
624	2026-12-18	19:00:00	19:30:00	t
625	2026-12-03	19:30:00	20:00:00	t
626	2026-12-04	19:30:00	20:00:00	t
627	2026-12-05	19:30:00	20:00:00	t
628	2026-12-06	19:30:00	20:00:00	t
629	2026-12-07	19:30:00	20:00:00	t
630	2026-12-08	19:30:00	20:00:00	t
631	2026-12-09	19:30:00	20:00:00	t
632	2026-12-10	19:30:00	20:00:00	t
633	2026-12-11	19:30:00	20:00:00	t
634	2026-12-12	19:30:00	20:00:00	t
635	2026-12-13	19:30:00	20:00:00	t
636	2026-12-14	19:30:00	20:00:00	t
637	2026-12-15	19:30:00	20:00:00	t
638	2026-12-16	19:30:00	20:00:00	t
639	2026-12-17	19:30:00	20:00:00	t
640	2026-12-18	19:30:00	20:00:00	t
641	2026-12-03	20:00:00	20:30:00	t
642	2026-12-04	20:00:00	20:30:00	t
643	2026-12-05	20:00:00	20:30:00	t
644	2026-12-06	20:00:00	20:30:00	t
645	2026-12-07	20:00:00	20:30:00	t
646	2026-12-08	20:00:00	20:30:00	t
647	2026-12-09	20:00:00	20:30:00	t
648	2026-12-10	20:00:00	20:30:00	t
649	2026-12-11	20:00:00	20:30:00	t
650	2026-12-12	20:00:00	20:30:00	t
651	2026-12-13	20:00:00	20:30:00	t
652	2026-12-14	20:00:00	20:30:00	t
653	2026-12-15	20:00:00	20:30:00	t
654	2026-12-16	20:00:00	20:30:00	t
655	2026-12-17	20:00:00	20:30:00	t
656	2026-12-18	20:00:00	20:30:00	t
657	2026-12-03	20:30:00	21:00:00	t
658	2026-12-04	20:30:00	21:00:00	t
659	2026-12-05	20:30:00	21:00:00	t
660	2026-12-06	20:30:00	21:00:00	t
661	2026-12-07	20:30:00	21:00:00	t
662	2026-12-08	20:30:00	21:00:00	t
663	2026-12-09	20:30:00	21:00:00	t
664	2026-12-10	20:30:00	21:00:00	t
665	2026-12-11	20:30:00	21:00:00	t
666	2026-12-12	20:30:00	21:00:00	t
667	2026-12-13	20:30:00	21:00:00	t
668	2026-12-14	20:30:00	21:00:00	t
669	2026-12-15	20:30:00	21:00:00	t
670	2026-12-16	20:30:00	21:00:00	t
671	2026-12-17	20:30:00	21:00:00	t
672	2026-12-18	20:30:00	21:00:00	t
673	2026-12-03	21:00:00	21:30:00	t
674	2026-12-04	21:00:00	21:30:00	t
675	2026-12-05	21:00:00	21:30:00	t
676	2026-12-06	21:00:00	21:30:00	t
677	2026-12-07	21:00:00	21:30:00	t
678	2026-12-08	21:00:00	21:30:00	t
679	2026-12-09	21:00:00	21:30:00	t
680	2026-12-10	21:00:00	21:30:00	t
681	2026-12-11	21:00:00	21:30:00	t
682	2026-12-12	21:00:00	21:30:00	t
683	2026-12-13	21:00:00	21:30:00	t
684	2026-12-14	21:00:00	21:30:00	t
685	2026-12-15	21:00:00	21:30:00	t
686	2026-12-16	21:00:00	21:30:00	t
687	2026-12-17	21:00:00	21:30:00	t
688	2026-12-18	21:00:00	21:30:00	t
689	2026-12-03	21:30:00	22:00:00	t
690	2026-12-04	21:30:00	22:00:00	t
691	2026-12-05	21:30:00	22:00:00	t
692	2026-12-06	21:30:00	22:00:00	t
693	2026-12-07	21:30:00	22:00:00	t
694	2026-12-08	21:30:00	22:00:00	t
695	2026-12-09	21:30:00	22:00:00	t
696	2026-12-10	21:30:00	22:00:00	t
697	2026-12-11	21:30:00	22:00:00	t
698	2026-12-12	21:30:00	22:00:00	t
699	2026-12-13	21:30:00	22:00:00	t
700	2026-12-14	21:30:00	22:00:00	t
701	2026-12-15	21:30:00	22:00:00	t
702	2026-12-16	21:30:00	22:00:00	t
703	2026-12-17	21:30:00	22:00:00	t
704	2026-12-18	21:30:00	22:00:00	t
705	2026-12-03	22:00:00	22:30:00	t
706	2026-12-04	22:00:00	22:30:00	t
707	2026-12-05	22:00:00	22:30:00	t
708	2026-12-06	22:00:00	22:30:00	t
709	2026-12-07	22:00:00	22:30:00	t
710	2026-12-08	22:00:00	22:30:00	t
711	2026-12-09	22:00:00	22:30:00	t
712	2026-12-10	22:00:00	22:30:00	t
713	2026-12-11	22:00:00	22:30:00	t
714	2026-12-12	22:00:00	22:30:00	t
715	2026-12-13	22:00:00	22:30:00	t
716	2026-12-14	22:00:00	22:30:00	t
717	2026-12-15	22:00:00	22:30:00	t
718	2026-12-16	22:00:00	22:30:00	t
719	2026-12-17	22:00:00	22:30:00	t
720	2026-12-18	22:00:00	22:30:00	t
721	2026-12-03	22:30:00	23:00:00	t
722	2026-12-04	22:30:00	23:00:00	t
723	2026-12-05	22:30:00	23:00:00	t
724	2026-12-06	22:30:00	23:00:00	t
725	2026-12-07	22:30:00	23:00:00	t
726	2026-12-08	22:30:00	23:00:00	t
727	2026-12-09	22:30:00	23:00:00	t
728	2026-12-10	22:30:00	23:00:00	t
729	2026-12-11	22:30:00	23:00:00	t
730	2026-12-12	22:30:00	23:00:00	t
731	2026-12-13	22:30:00	23:00:00	t
732	2026-12-14	22:30:00	23:00:00	t
733	2026-12-15	22:30:00	23:00:00	t
734	2026-12-16	22:30:00	23:00:00	t
735	2026-12-17	22:30:00	23:00:00	t
736	2026-12-18	22:30:00	23:00:00	t
737	2026-12-03	23:00:00	23:30:00	f
738	2026-12-04	23:00:00	23:30:00	f
739	2026-12-05	23:00:00	23:30:00	f
740	2026-12-06	23:00:00	23:30:00	f
741	2026-12-07	23:00:00	23:30:00	f
742	2026-12-08	23:00:00	23:30:00	f
743	2026-12-09	23:00:00	23:30:00	f
744	2026-12-10	23:00:00	23:30:00	f
745	2026-12-11	23:00:00	23:30:00	f
746	2026-12-12	23:00:00	23:30:00	f
747	2026-12-13	23:00:00	23:30:00	f
748	2026-12-14	23:00:00	23:30:00	f
749	2026-12-15	23:00:00	23:30:00	f
750	2026-12-16	23:00:00	23:30:00	f
751	2026-12-17	23:00:00	23:30:00	f
752	2026-12-18	23:00:00	23:30:00	f
753	2026-12-03	23:30:00	00:00:00	f
754	2026-12-04	23:30:00	00:00:00	f
755	2026-12-05	23:30:00	00:00:00	f
756	2026-12-06	23:30:00	00:00:00	f
757	2026-12-07	23:30:00	00:00:00	f
758	2026-12-08	23:30:00	00:00:00	f
759	2026-12-09	23:30:00	00:00:00	f
760	2026-12-10	23:30:00	00:00:00	f
761	2026-12-11	23:30:00	00:00:00	f
762	2026-12-12	23:30:00	00:00:00	f
763	2026-12-13	23:30:00	00:00:00	f
764	2026-12-14	23:30:00	00:00:00	f
765	2026-12-15	23:30:00	00:00:00	f
766	2026-12-16	23:30:00	00:00:00	f
767	2026-12-17	23:30:00	00:00:00	f
768	2026-12-18	23:30:00	00:00:00	f
769	2027-01-03	12:00:00	12:30:00	t
771	2026-12-21	09:30:00	10:00:00	f
772	2026-12-21	17:30:00	18:00:00	t
773	2026-12-19	12:00:00	12:30:00	f
775	2026-12-31	16:30:00	17:00:00	f
777	2026-12-31	20:00:00	20:30:00	t
778	2026-12-22	10:30:00	11:00:00	t
781	2026-12-31	12:30:00	13:00:00	t
782	2026-12-30	20:00:00	20:30:00	t
784	2026-12-30	15:30:00	16:00:00	f
785	2026-12-24	15:30:00	16:00:00	f
787	2026-12-31	15:00:00	15:30:00	t
788	2026-12-27	16:30:00	17:00:00	t
789	2026-12-21	08:00:00	08:30:00	t
790	2027-01-04	18:00:00	18:30:00	f
791	2026-12-30	19:00:00	19:30:00	f
793	2026-12-19	08:00:00	08:30:00	f
796	2027-01-01	16:00:00	16:30:00	t
800	2027-01-02	13:30:00	14:00:00	f
802	2026-12-24	09:30:00	10:00:00	t
803	2027-01-02	18:30:00	19:00:00	t
804	2027-01-05	11:00:00	11:30:00	f
805	2026-12-27	08:30:00	09:00:00	f
808	2027-01-02	19:30:00	20:00:00	t
\.


--
-- Data for Name: User; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."User" (user_id, name) FROM stdin;
20230001	Chen Yi
20230002	Li Er
20230003	Zhang San
20230004	Wang Si
20230005	Zhao Wu
20230006	Sun Liu
20230007	Zhou Qi
20230008	Wu Ba
00000001	Admin
79741737	Misty Smith
11213206	Connie Fox
33450820	Christopher Mccoy
37052952	David Walker
49496518	Michele Mcgrath
10754608	Samantha Stokes
18915871	Timothy Mayer
73569296	Alexander Page
15893271	Jeffrey Jimenez
62497092	William Pratt
38101371	Kelly Wilson
41878785	Brianna Barrera
23303626	Michael Haley
30646107	Kristi Johnson
79418681	Brandy Gonzales
99028622	Valerie Smith
46422927	Taylor Brooks
52254894	Crystal Hernandez
82466032	Patrick Holt
78183726	Rebecca Strong
34957273	Molly Franco
19505491	Kathryn Long
41394551	Arthur Walters
77943288	Jeffrey Webb
69636371	Michelle Valdez
21482824	Jared West
88769419	Crystal Coleman
83780239	Corey Sweeney
79175492	Michelle Romero
95878021	Lindsay Lopez
44097398	Kelly Abbott
99485894	Joel Williams
71032875	Shelby Dean
66639433	Jose Sheppard
55264738	Kristin Walters
25949194	Andrea Rodriguez
13798776	Barry Walters
61236276	Erin Luna
99564251	Carrie Mcbride
18421120	Samantha Johnston
74429157	Joshua White
32205214	Michael Fields
58966976	Timothy Duncan
85890541	Brenda Thomas
32432030	Alison Jones
87507583	Donna Hayes
25549691	Teresa Gardner
43984047	Alan Baker
95760987	Dustin Moran
66585946	Joseph Snyder
47588404	Glenn Wilson
97559919	Allen Rodriguez
28969134	Maria Cunningham
36666376	Diana Welch
83358858	Joshua Taylor
98142631	Scott Johnson
34708185	Jason Parker
90850764	Amanda Watson
29423895	Kristy Mason
23754305	Rachael Drake
61781581	Patricia Perez
71124783	William Mayer
83854474	Dr. Brandon Cole
95018391	John Beck
45848384	Andrew Morrison
44154104	Andrew Burgess
71596653	Mathew Smith
66495859	Karen Davis
38612461	Timothy Sanchez
41507618	Jennifer Smith
50721085	Gerald Richardson
14788709	Ashley Young
16124585	Austin Schultz
58446384	Alexis Campbell
98259256	Paul Carter
91521148	Lisa Sutton
35956706	Virginia Walton
87161091	Travis Boyer
60572460	Charles Fields
16648557	Richard Williams
\.


--
-- Data for Name: Venue; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Venue" (venue_id, type_id, venue_name, capacity) FROM stdin;
1	2	Basketball Hall	20
2	3	Computer Lab A	40
3	3	Computer Lab B	40
4	4	Lecture Hall 101	100
5	5	Study Room 1	50
6	6	Seminar Room A	6
7	7	Live Studio 1	4
8	7	Live Studio 2	4
10	6	Venue_start	6
11	4	Venue_large	9
12	7	Venue_face	11
13	3	Venue_goal	15
14	4	Venue_close	8
15	8	Venue_animal	5
16	5	Venue_force	11
17	2	Venue_seem	8
18	8	Venue_or	12
19	8	Venue_street	18
20	14	Venue_national	6
21	12	Venue_leave	11
22	11	Venue_choose	12
23	9	Venue_TV	10
24	2	Venue_help	17
25	15	Venue_six	16
26	15	Venue_back	5
27	16	Venue_at	5
28	8	Venue_particular	12
29	3	Venue_candidate	6
30	1	Venue_source	16
31	11	Venue_happy	11
32	21	Venue_rise	15
33	11	Venue_sense	8
34	22	Venue_find	7
35	5	Venue_station	17
36	24	Venue_physical	7
37	22	Venue_year	5
38	26	Venue_ever	10
39	24	Venue_southern	9
40	21	Venue_head	5
41	7	Venue_listen	14
\.


--
-- Data for Name: Waitlist; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Waitlist" (waitlist_id, booking_id, venue_id, slot_id, "position", joined_at, promoted_at) FROM stdin;
3	13	6	327	\N	2026-12-03 11:06:54.801417	2026-12-04 09:06:54.801417
1	7	6	453	\N	2026-12-04 11:06:54.801417	2026-12-04 11:21:02.436272
2	8	6	453	1	2026-12-04 11:06:54.801417	\N
\.


--
-- Name: Booking_booking_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Booking_booking_id_seq"', 127, true);


--
-- Name: NotificationList_notification_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."NotificationList_notification_id_seq"', 4, true);


--
-- Name: ResourceType_type_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."ResourceType_type_id_seq"', 31, true);


--
-- Name: TimeSlot_slot_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."TimeSlot_slot_id_seq"', 1816, true);


--
-- Name: Venue_venue_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Venue_venue_id_seq"', 41, true);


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

\unrestrict ZWXbqYP2uCu1tNEEduFYzZgC8D3bjW2NcgC6hCBtXAonbsypXVd91H7T2g6Bbo1

