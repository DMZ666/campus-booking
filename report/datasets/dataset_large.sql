--
-- PostgreSQL database dump
--

\restrict 0eToVQmtMwraA8HDxpf5HoqDy8hrsjNblu5iDHcZS0xaMNPenSwAuAjM9jOuWTk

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
3246	33036717	90	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2027-01-01 09:30:00","2027-01-01 12:00:00")
3247	93829615	93	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-13 15:30:00","2026-12-13 16:00:00")
3248	59675681	83	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-18 10:00:00","2026-12-18 10:30:00")
3249	77427989	88	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2027-01-01 10:30:00","2027-01-01 12:30:00")
3250	60698791	85	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-29 10:00:00","2026-12-29 12:30:00")
3251	19011619	91	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-30 09:30:00","2026-12-30 12:00:00")
3252	23734533	96	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2027-01-02 17:30:00","2027-01-02 19:00:00")
3253	44785523	100	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-26 11:30:00","2026-12-26 13:00:00")
3254	78494885	92	INDIVIDUAL	\N	Confirmed	2026-12-04 15:03:47.616015	["2026-12-30 14:00:00","2026-12-30 16:00:00")
3255	18531197	89	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-11 08:30:00","2026-12-11 09:00:00")
3256	39947286	96	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-28 18:00:00","2026-12-28 18:30:00")
3257	78494885	90	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-30 18:30:00","2026-12-30 19:30:00")
3258	93357752	90	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-25 08:00:00","2026-12-25 10:00:00")
3259	42650061	91	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-27 11:00:00","2026-12-27 13:00:00")
3260	67656321	101	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-28 15:00:00","2026-12-28 15:30:00")
3261	99107606	93	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-15 08:00:00","2026-12-15 09:00:00")
3262	96853925	82	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-30 17:00:00","2026-12-30 19:00:00")
3263	53913278	86	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-08 13:30:00","2026-12-08 16:00:00")
3264	10685907	98	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-31 16:30:00","2026-12-31 17:00:00")
3265	41647201	88	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-28 10:30:00","2026-12-28 12:00:00")
3266	51565000	86	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-27 08:00:00","2026-12-27 08:30:00")
3267	70105147	90	INDIVIDUAL	\N	Confirmed	2026-12-04 15:03:47.616015	["2026-12-12 17:00:00","2026-12-12 18:30:00")
3268	80126886	94	GROUP	APPROVED	Confirmed	2026-12-04 15:03:47.616015	["2026-12-12 09:30:00","2026-12-12 10:30:00")
3269	31705099	82	INDIVIDUAL	\N	Confirmed	2026-12-04 15:03:47.616015	["2026-12-24 17:30:00","2026-12-24 19:00:00")
3270	59492517	90	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-20 12:30:00","2026-12-20 15:30:00")
3271	72628885	85	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-29 09:30:00","2026-12-29 11:00:00")
3272	16506920	91	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2027-01-04 17:30:00","2027-01-04 19:00:00")
3273	70162498	100	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-16 15:30:00","2026-12-16 16:30:00")
3274	63244221	98	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-20 13:30:00","2026-12-20 14:00:00")
3275	12453778	93	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-23 12:30:00","2026-12-23 15:30:00")
3276	54450628	94	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-15 08:30:00","2026-12-15 10:00:00")
3277	62324775	88	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-16 15:30:00","2026-12-16 17:00:00")
3278	71134811	84	INDIVIDUAL	\N	Confirmed	2026-12-04 15:03:47.616015	["2026-12-13 12:00:00","2026-12-13 13:00:00")
3279	59285441	99	GROUP	APPROVED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-21 10:30:00","2026-12-21 12:30:00")
3280	81451854	92	GROUP	REJECTED	Cancelled	2026-12-04 15:03:47.616015	["2026-12-30 11:30:00","2026-12-30 14:00:00")
3281	57295442	96	INDIVIDUAL	\N	Cancelled	2026-12-04 15:03:47.616015	["2026-12-06 16:30:00","2026-12-06 17:30:00")
\.


--
-- Data for Name: BookingSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."BookingSlot" (booking_id, slot_id) FROM stdin;
3246	3884
3246	3885
3246	3886
3246	3887
3246	3888
3247	3440
3248	3549
3249	3886
3249	3887
3249	3888
3249	3889
3250	3813
3250	3814
3250	3815
3250	3816
3250	3817
3251	3836
3251	3837
3251	3838
3251	3839
3251	3840
3252	3924
3252	3925
3252	3926
3253	3744
3253	3745
3253	3746
3254	3845
3254	3846
3254	3847
3254	3848
3255	3378
3256	3805
3257	3854
3257	3855
3258	3713
3258	3714
3258	3715
3258	3716
3259	3767
3259	3768
3259	3769
3259	3770
3260	3799
3261	3473
3261	3474
3262	3851
3262	3852
3262	3853
3262	3854
3263	3316
3263	3317
3263	3318
3263	3319
3263	3320
3264	3874
3265	3790
3265	3791
3265	3792
3266	3761
3267	3419
3267	3420
3267	3421
3268	3404
3268	3405
3269	3708
3269	3709
3269	3710
3270	3602
3270	3603
3270	3604
3270	3605
3270	3606
3270	3607
3271	3812
3271	3813
3271	3814
3272	3972
3272	3973
3272	3974
3273	3512
3273	3513
3274	3604
3275	3674
3275	3675
3275	3676
3275	3677
3275	3678
3275	3679
3276	3474
3276	3475
3276	3476
3277	3512
3277	3513
3277	3514
3278	3433
3278	3434
3279	3622
3279	3623
3279	3624
3279	3625
3280	3840
3280	3841
3280	3842
3280	3843
3280	3844
3281	3274
3281	3275
\.


--
-- Data for Name: CourseSchedule; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."CourseSchedule" (venue_id, slot_id, occupied) FROM stdin;
82	3673	f
82	3717	f
82	3262	f
82	3445	f
82	3710	f
82	3730	f
82	3965	f
82	3896	f
83	3393	f
83	3581	f
83	3957	f
83	3825	f
83	3363	f
83	3325	f
83	3770	f
83	3266	f
84	3934	f
84	3756	f
84	3580	f
84	3950	f
84	3418	f
84	3520	f
84	3324	f
84	3426	f
85	3589	f
85	3535	f
85	3889	f
85	3474	f
85	3393	f
85	3449	f
85	3884	f
85	3703	f
86	3429	f
86	3800	f
86	3628	f
86	3500	f
86	3855	f
86	3807	f
86	3266	f
86	3403	f
87	3412	f
87	3544	f
87	3646	f
87	3911	f
87	3795	f
87	3424	f
87	3380	f
87	3554	f
88	3666	f
88	3619	f
88	3928	f
88	3612	f
88	3729	f
88	3274	f
88	3457	f
88	3762	f
89	3648	f
89	3528	f
89	3315	f
89	3901	f
89	3301	f
89	3288	f
89	3259	f
89	3818	f
90	3297	f
90	3907	f
90	3481	f
90	3424	f
90	3311	f
90	3641	f
90	3261	f
90	3974	f
91	3896	f
91	3575	f
91	3891	f
91	3803	f
91	3719	f
91	3457	f
91	3388	f
91	3268	f
92	3299	f
92	3891	f
92	3586	f
92	3765	f
92	3495	f
92	3944	f
92	3409	f
92	3651	f
93	3524	f
93	3684	f
93	3712	f
93	3666	f
93	3369	f
93	3685	f
93	3373	f
93	3804	f
94	3676	f
94	3714	f
94	3275	f
94	3953	f
94	3835	f
94	3817	f
94	3956	f
94	3473	f
95	3368	f
95	3326	f
95	3737	f
95	3403	f
95	3685	f
95	3811	f
95	3704	f
95	3836	f
96	3677	f
96	3280	f
96	3281	f
96	3456	f
96	3264	f
96	3590	f
96	3410	f
96	3762	f
97	3933	f
97	3923	f
97	3496	f
97	3566	f
97	3833	f
97	3491	f
97	3957	f
97	3720	f
98	3760	f
98	3672	f
98	3767	f
98	3534	f
98	3622	f
98	3803	f
98	3258	f
98	3563	f
99	3316	f
99	3933	f
99	3664	f
99	3831	f
99	3344	f
99	3391	f
99	3853	f
99	3883	f
100	3688	f
100	3850	f
100	3451	f
100	3275	f
100	3698	f
100	3768	f
100	3849	f
100	3807	f
101	3670	f
101	3623	f
101	3413	f
101	3683	f
101	3566	f
101	3263	f
101	3691	f
101	3326	f
\.


--
-- Data for Name: NotificationList; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."NotificationList" (notification_id, user_id, venue_id, booking_time, venue_name, reason, created_at) FROM stdin;
\.


--
-- Data for Name: ResourceType; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."ResourceType" (type_id, type_name, duration_limited, course_conflict) FROM stdin;
48	admit	f	t
49	forward	t	f
50	also	t	f
51	present	f	t
52	huge	t	f
53	minute	f	t
54	indeed	t	f
55	view	t	f
\.


--
-- Data for Name: SlotInventory; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."SlotInventory" (venue_id, slot_id, booked_count, capacity) FROM stdin;
82	3257	0	6
82	3258	0	6
82	3259	0	6
82	3260	0	6
82	3261	0	6
82	3262	0	6
82	3263	0	6
82	3264	0	6
82	3265	0	6
82	3266	0	6
82	3267	0	6
82	3268	0	6
82	3269	0	6
82	3270	0	6
82	3271	0	6
82	3272	0	6
82	3273	0	6
82	3274	0	6
82	3275	0	6
82	3276	0	6
82	3277	0	6
82	3278	0	6
82	3279	0	6
82	3280	0	6
82	3281	0	6
82	3282	0	6
82	3283	0	6
82	3284	0	6
82	3285	0	6
82	3286	0	6
82	3287	0	6
82	3288	0	6
82	3289	0	6
82	3290	0	6
82	3291	0	6
82	3292	0	6
82	3293	0	6
82	3294	0	6
82	3295	0	6
82	3296	0	6
82	3297	0	6
82	3298	0	6
82	3299	0	6
82	3300	0	6
82	3301	0	6
82	3302	0	6
82	3303	0	6
82	3304	0	6
82	3305	0	6
82	3306	0	6
82	3307	0	6
82	3308	0	6
82	3309	0	6
82	3310	0	6
82	3311	0	6
82	3312	0	6
82	3313	0	6
82	3314	0	6
82	3315	0	6
82	3316	0	6
82	3317	0	6
82	3318	0	6
82	3319	0	6
82	3320	0	6
82	3321	0	6
82	3322	0	6
82	3323	0	6
82	3324	0	6
82	3325	0	6
82	3326	0	6
82	3327	0	6
82	3328	0	6
82	3329	0	6
82	3330	0	6
82	3331	0	6
82	3332	0	6
82	3333	0	6
82	3334	0	6
82	3335	0	6
82	3336	0	6
82	3337	0	6
82	3338	0	6
82	3339	0	6
82	3340	0	6
82	3341	0	6
82	3342	0	6
82	3343	0	6
82	3344	0	6
82	3345	0	6
82	3346	0	6
82	3347	0	6
82	3348	0	6
82	3349	0	6
82	3350	0	6
82	3351	0	6
82	3352	0	6
82	3353	0	6
82	3354	0	6
82	3355	0	6
82	3356	0	6
82	3357	0	6
82	3358	0	6
82	3359	0	6
82	3360	0	6
82	3361	0	6
82	3362	0	6
82	3363	0	6
82	3364	0	6
82	3365	0	6
82	3366	0	6
82	3367	0	6
82	3368	0	6
82	3369	0	6
82	3370	0	6
82	3371	0	6
82	3372	0	6
82	3373	0	6
82	3374	0	6
82	3375	0	6
82	3376	0	6
82	3377	0	6
82	3378	0	6
82	3379	0	6
82	3380	0	6
82	3381	0	6
82	3382	0	6
82	3383	0	6
82	3384	0	6
82	3385	0	6
82	3386	0	6
82	3387	0	6
82	3388	0	6
82	3389	0	6
82	3390	0	6
82	3391	0	6
82	3392	0	6
82	3393	0	6
82	3394	0	6
82	3395	0	6
82	3396	0	6
82	3397	0	6
82	3398	0	6
82	3399	0	6
82	3400	0	6
82	3401	0	6
82	3402	0	6
82	3403	0	6
82	3404	0	6
82	3405	0	6
82	3406	0	6
82	3407	0	6
82	3408	0	6
82	3409	0	6
82	3410	0	6
82	3411	0	6
82	3412	0	6
82	3413	0	6
82	3414	0	6
82	3415	0	6
82	3416	0	6
82	3417	0	6
82	3418	0	6
82	3419	0	6
82	3420	0	6
82	3421	0	6
82	3422	0	6
82	3423	0	6
82	3424	0	6
82	3425	0	6
82	3426	0	6
82	3427	0	6
82	3428	0	6
82	3429	0	6
82	3430	0	6
82	3431	0	6
82	3432	0	6
82	3433	0	6
82	3434	0	6
82	3435	0	6
82	3436	0	6
82	3437	0	6
82	3438	0	6
82	3439	0	6
82	3440	0	6
82	3441	0	6
82	3442	0	6
82	3443	0	6
82	3444	0	6
82	3445	0	6
82	3446	0	6
82	3447	0	6
82	3448	0	6
82	3449	0	6
82	3450	0	6
82	3451	0	6
82	3452	0	6
82	3453	0	6
82	3454	0	6
82	3455	0	6
82	3456	0	6
82	3457	0	6
82	3458	0	6
82	3459	0	6
82	3460	0	6
82	3461	0	6
82	3462	0	6
82	3463	0	6
82	3464	0	6
82	3465	0	6
82	3466	0	6
82	3467	0	6
82	3468	0	6
82	3469	0	6
82	3470	0	6
82	3471	0	6
82	3472	0	6
82	3473	0	6
82	3474	0	6
82	3475	0	6
82	3476	0	6
82	3477	0	6
82	3478	0	6
82	3479	0	6
82	3480	0	6
82	3481	0	6
82	3482	0	6
82	3483	0	6
82	3484	0	6
82	3485	0	6
82	3486	0	6
82	3487	0	6
82	3488	0	6
82	3489	0	6
82	3490	0	6
82	3491	0	6
82	3492	0	6
82	3493	0	6
82	3494	0	6
82	3495	0	6
82	3496	0	6
82	3497	0	6
82	3498	0	6
82	3499	0	6
82	3500	0	6
82	3501	0	6
82	3502	0	6
82	3503	0	6
82	3504	0	6
82	3505	0	6
82	3506	0	6
82	3507	0	6
82	3508	0	6
82	3509	0	6
82	3510	0	6
82	3511	0	6
82	3512	0	6
82	3513	0	6
82	3514	0	6
82	3515	0	6
82	3516	0	6
82	3517	0	6
82	3518	0	6
82	3519	0	6
82	3520	0	6
82	3521	0	6
82	3522	0	6
82	3523	0	6
82	3524	0	6
82	3525	0	6
82	3526	0	6
82	3527	0	6
82	3528	0	6
82	3529	0	6
82	3530	0	6
82	3531	0	6
82	3532	0	6
82	3533	0	6
82	3534	0	6
82	3535	0	6
82	3536	0	6
82	3537	0	6
82	3538	0	6
82	3539	0	6
82	3540	0	6
82	3541	0	6
82	3542	0	6
82	3543	0	6
82	3544	0	6
82	3545	0	6
82	3546	0	6
82	3547	0	6
82	3548	0	6
82	3549	0	6
82	3550	0	6
82	3551	0	6
82	3552	0	6
82	3553	0	6
82	3554	0	6
82	3555	0	6
82	3556	0	6
82	3557	0	6
82	3558	0	6
82	3559	0	6
82	3560	0	6
82	3561	0	6
82	3562	0	6
82	3563	0	6
82	3564	0	6
82	3565	0	6
82	3566	0	6
82	3567	0	6
82	3568	0	6
82	3569	0	6
82	3570	0	6
82	3571	0	6
82	3572	0	6
82	3573	0	6
82	3574	0	6
82	3575	0	6
82	3576	0	6
82	3577	0	6
82	3578	0	6
82	3579	0	6
82	3580	0	6
82	3581	0	6
82	3582	0	6
82	3583	0	6
82	3584	0	6
82	3585	0	6
82	3586	0	6
82	3587	0	6
82	3588	0	6
82	3589	0	6
82	3590	0	6
82	3591	0	6
82	3592	0	6
82	3593	0	6
82	3594	0	6
82	3595	0	6
82	3596	0	6
82	3597	0	6
82	3598	0	6
82	3599	0	6
82	3600	0	6
82	3601	0	6
82	3602	0	6
82	3603	0	6
82	3604	0	6
82	3605	0	6
82	3606	0	6
82	3607	0	6
82	3608	0	6
82	3609	0	6
82	3610	0	6
82	3611	0	6
82	3612	0	6
82	3613	0	6
82	3614	0	6
82	3615	0	6
82	3616	0	6
82	3617	0	6
82	3618	0	6
82	3619	0	6
82	3620	0	6
82	3621	0	6
82	3622	0	6
82	3623	0	6
82	3624	0	6
82	3625	0	6
82	3626	0	6
82	3627	0	6
82	3628	0	6
82	3629	0	6
82	3630	0	6
82	3631	0	6
82	3632	0	6
82	3633	0	6
82	3634	0	6
82	3635	0	6
82	3636	0	6
82	3637	0	6
82	3638	0	6
82	3639	0	6
82	3640	0	6
82	3641	0	6
82	3642	0	6
82	3643	0	6
82	3644	0	6
82	3645	0	6
82	3646	0	6
82	3647	0	6
82	3648	0	6
82	3649	0	6
82	3650	0	6
82	3651	0	6
82	3652	0	6
82	3653	0	6
82	3654	0	6
82	3655	0	6
82	3656	0	6
82	3657	0	6
82	3658	0	6
82	3659	0	6
82	3660	0	6
82	3661	0	6
82	3662	0	6
82	3663	0	6
82	3664	0	6
82	3665	0	6
82	3666	0	6
82	3667	0	6
82	3668	0	6
82	3669	0	6
82	3670	0	6
82	3671	0	6
82	3672	0	6
82	3673	0	6
82	3674	0	6
82	3675	0	6
82	3676	0	6
82	3677	0	6
82	3678	0	6
82	3679	0	6
82	3680	0	6
82	3681	0	6
82	3682	0	6
82	3683	0	6
82	3684	0	6
82	3685	0	6
82	3686	0	6
82	3687	0	6
82	3688	0	6
82	3689	0	6
82	3690	0	6
82	3691	0	6
82	3692	0	6
82	3693	0	6
82	3694	0	6
82	3695	0	6
82	3696	0	6
82	3697	0	6
82	3698	0	6
82	3699	0	6
82	3700	0	6
82	3701	0	6
82	3702	0	6
82	3703	0	6
82	3704	0	6
82	3705	0	6
82	3706	0	6
82	3707	0	6
82	3711	0	6
82	3712	0	6
82	3713	0	6
82	3714	0	6
82	3715	0	6
82	3716	0	6
82	3717	0	6
82	3718	0	6
82	3719	0	6
82	3720	0	6
82	3721	0	6
82	3722	0	6
82	3723	0	6
82	3724	0	6
82	3725	0	6
82	3726	0	6
82	3727	0	6
82	3728	0	6
82	3729	0	6
82	3730	0	6
82	3731	0	6
82	3732	0	6
82	3733	0	6
82	3734	0	6
82	3735	0	6
82	3736	0	6
82	3737	0	6
82	3738	0	6
82	3739	0	6
82	3740	0	6
82	3741	0	6
82	3742	0	6
82	3743	0	6
82	3744	0	6
82	3745	0	6
82	3746	0	6
82	3747	0	6
82	3748	0	6
82	3749	0	6
82	3750	0	6
82	3751	0	6
82	3752	0	6
82	3753	0	6
82	3754	0	6
82	3755	0	6
82	3756	0	6
82	3757	0	6
82	3758	0	6
82	3759	0	6
82	3760	0	6
82	3761	0	6
82	3762	0	6
82	3763	0	6
82	3764	0	6
82	3765	0	6
82	3766	0	6
82	3767	0	6
82	3768	0	6
82	3769	0	6
82	3770	0	6
82	3771	0	6
82	3772	0	6
82	3773	0	6
82	3774	0	6
82	3775	0	6
82	3776	0	6
82	3777	0	6
82	3778	0	6
82	3779	0	6
82	3780	0	6
82	3781	0	6
82	3782	0	6
82	3783	0	6
82	3784	0	6
82	3785	0	6
82	3786	0	6
82	3787	0	6
82	3788	0	6
82	3789	0	6
82	3790	0	6
82	3791	0	6
82	3792	0	6
82	3793	0	6
82	3794	0	6
82	3795	0	6
82	3796	0	6
82	3797	0	6
82	3798	0	6
82	3799	0	6
82	3800	0	6
82	3801	0	6
82	3802	0	6
82	3803	0	6
82	3804	0	6
82	3805	0	6
82	3806	0	6
82	3807	0	6
82	3808	0	6
82	3809	0	6
82	3810	0	6
82	3811	0	6
82	3812	0	6
82	3813	0	6
82	3814	0	6
82	3815	0	6
82	3816	0	6
82	3817	0	6
82	3818	0	6
82	3819	0	6
82	3820	0	6
82	3821	0	6
82	3822	0	6
82	3823	0	6
82	3824	0	6
82	3825	0	6
82	3826	0	6
82	3827	0	6
82	3828	0	6
82	3829	0	6
82	3830	0	6
82	3831	0	6
82	3832	0	6
82	3833	0	6
82	3834	0	6
82	3835	0	6
82	3836	0	6
82	3837	0	6
82	3838	0	6
82	3839	0	6
82	3840	0	6
82	3841	0	6
82	3842	0	6
82	3843	0	6
82	3844	0	6
82	3845	0	6
82	3846	0	6
82	3847	0	6
82	3848	0	6
82	3849	0	6
82	3850	0	6
82	3851	0	6
82	3852	0	6
82	3853	0	6
82	3854	0	6
82	3855	0	6
82	3856	0	6
82	3857	0	6
82	3858	0	6
82	3859	0	6
82	3860	0	6
82	3861	0	6
82	3862	0	6
82	3863	0	6
82	3864	0	6
82	3865	0	6
82	3866	0	6
82	3867	0	6
82	3868	0	6
82	3869	0	6
82	3870	0	6
82	3871	0	6
82	3872	0	6
82	3873	0	6
82	3874	0	6
82	3875	0	6
82	3876	0	6
82	3877	0	6
82	3878	0	6
82	3879	0	6
82	3880	0	6
82	3881	0	6
82	3882	0	6
82	3883	0	6
82	3884	0	6
82	3885	0	6
82	3886	0	6
82	3887	0	6
82	3888	0	6
82	3889	0	6
82	3890	0	6
82	3891	0	6
82	3892	0	6
82	3893	0	6
82	3894	0	6
82	3895	0	6
82	3896	0	6
82	3897	0	6
82	3898	0	6
82	3899	0	6
82	3900	0	6
82	3901	0	6
82	3902	0	6
82	3903	0	6
82	3904	0	6
82	3905	0	6
82	3906	0	6
82	3907	0	6
82	3908	0	6
82	3909	0	6
82	3910	0	6
82	3911	0	6
82	3912	0	6
82	3913	0	6
82	3914	0	6
82	3915	0	6
82	3916	0	6
82	3917	0	6
82	3918	0	6
82	3919	0	6
82	3920	0	6
82	3921	0	6
82	3922	0	6
82	3923	0	6
82	3924	0	6
82	3925	0	6
82	3926	0	6
82	3927	0	6
82	3928	0	6
82	3929	0	6
82	3930	0	6
82	3931	0	6
82	3932	0	6
82	3933	0	6
82	3934	0	6
82	3935	0	6
82	3936	0	6
82	3937	0	6
82	3938	0	6
82	3939	0	6
82	3940	0	6
82	3941	0	6
82	3942	0	6
82	3943	0	6
82	3944	0	6
82	3945	0	6
82	3946	0	6
82	3947	0	6
82	3948	0	6
82	3949	0	6
82	3950	0	6
82	3951	0	6
82	3952	0	6
82	3953	0	6
82	3954	0	6
82	3955	0	6
82	3956	0	6
82	3957	0	6
82	3958	0	6
82	3959	0	6
82	3960	0	6
82	3961	0	6
82	3962	0	6
82	3963	0	6
82	3964	0	6
82	3965	0	6
82	3966	0	6
82	3967	0	6
82	3968	0	6
82	3969	0	6
82	3970	0	6
82	3971	0	6
82	3972	0	6
82	3973	0	6
82	3974	0	6
82	3975	0	6
82	3976	0	6
83	3257	0	14
83	3258	0	14
83	3259	0	14
83	3260	0	14
83	3261	0	14
83	3262	0	14
83	3263	0	14
83	3264	0	14
83	3265	0	14
83	3266	0	14
83	3267	0	14
83	3268	0	14
83	3269	0	14
83	3270	0	14
83	3271	0	14
83	3272	0	14
83	3273	0	14
83	3274	0	14
83	3275	0	14
83	3276	0	14
83	3277	0	14
83	3278	0	14
83	3279	0	14
83	3280	0	14
83	3281	0	14
83	3282	0	14
83	3283	0	14
83	3284	0	14
83	3285	0	14
83	3286	0	14
83	3287	0	14
83	3288	0	14
83	3289	0	14
83	3290	0	14
83	3291	0	14
83	3292	0	14
83	3293	0	14
83	3294	0	14
83	3295	0	14
83	3296	0	14
83	3297	0	14
83	3298	0	14
83	3299	0	14
83	3300	0	14
83	3301	0	14
83	3302	0	14
83	3303	0	14
83	3304	0	14
83	3305	0	14
83	3306	0	14
83	3307	0	14
83	3308	0	14
83	3309	0	14
83	3310	0	14
83	3311	0	14
83	3312	0	14
83	3313	0	14
83	3314	0	14
83	3315	0	14
83	3316	0	14
83	3317	0	14
83	3318	0	14
83	3319	0	14
83	3320	0	14
83	3321	0	14
83	3322	0	14
83	3323	0	14
83	3324	0	14
83	3325	0	14
83	3326	0	14
83	3327	0	14
83	3328	0	14
83	3329	0	14
83	3330	0	14
83	3331	0	14
83	3332	0	14
83	3333	0	14
83	3334	0	14
83	3335	0	14
83	3336	0	14
83	3337	0	14
83	3338	0	14
83	3339	0	14
83	3340	0	14
83	3341	0	14
83	3342	0	14
83	3343	0	14
83	3344	0	14
83	3345	0	14
83	3346	0	14
83	3347	0	14
83	3348	0	14
83	3349	0	14
83	3350	0	14
83	3351	0	14
83	3352	0	14
83	3353	0	14
83	3354	0	14
83	3355	0	14
83	3356	0	14
83	3357	0	14
83	3358	0	14
83	3359	0	14
83	3360	0	14
83	3361	0	14
83	3362	0	14
83	3363	0	14
83	3364	0	14
83	3365	0	14
83	3366	0	14
83	3367	0	14
83	3368	0	14
83	3369	0	14
83	3370	0	14
83	3371	0	14
83	3372	0	14
83	3373	0	14
83	3374	0	14
83	3375	0	14
83	3376	0	14
83	3377	0	14
83	3378	0	14
83	3379	0	14
83	3380	0	14
83	3381	0	14
83	3382	0	14
83	3383	0	14
83	3384	0	14
83	3385	0	14
83	3386	0	14
83	3387	0	14
83	3388	0	14
83	3389	0	14
83	3390	0	14
83	3391	0	14
83	3392	0	14
83	3393	0	14
83	3394	0	14
83	3395	0	14
83	3396	0	14
83	3397	0	14
83	3398	0	14
83	3399	0	14
83	3400	0	14
83	3401	0	14
83	3402	0	14
83	3403	0	14
83	3404	0	14
83	3405	0	14
83	3406	0	14
83	3407	0	14
83	3408	0	14
83	3409	0	14
83	3410	0	14
83	3411	0	14
83	3412	0	14
83	3413	0	14
83	3414	0	14
83	3415	0	14
83	3416	0	14
83	3417	0	14
83	3418	0	14
83	3419	0	14
83	3420	0	14
83	3421	0	14
83	3422	0	14
83	3423	0	14
83	3424	0	14
83	3425	0	14
83	3426	0	14
83	3427	0	14
83	3428	0	14
83	3429	0	14
83	3430	0	14
83	3431	0	14
83	3432	0	14
83	3433	0	14
83	3434	0	14
83	3435	0	14
83	3436	0	14
83	3437	0	14
83	3438	0	14
83	3439	0	14
83	3440	0	14
83	3441	0	14
83	3442	0	14
83	3443	0	14
83	3444	0	14
83	3445	0	14
83	3446	0	14
83	3447	0	14
83	3448	0	14
83	3449	0	14
83	3450	0	14
83	3451	0	14
83	3452	0	14
83	3453	0	14
83	3454	0	14
83	3455	0	14
83	3456	0	14
83	3457	0	14
83	3458	0	14
83	3459	0	14
83	3460	0	14
83	3461	0	14
83	3462	0	14
83	3463	0	14
83	3464	0	14
83	3465	0	14
83	3466	0	14
83	3467	0	14
83	3468	0	14
83	3469	0	14
83	3470	0	14
83	3471	0	14
83	3472	0	14
83	3473	0	14
83	3474	0	14
83	3475	0	14
83	3476	0	14
83	3477	0	14
83	3478	0	14
83	3479	0	14
83	3480	0	14
83	3481	0	14
83	3482	0	14
83	3483	0	14
83	3484	0	14
83	3485	0	14
83	3486	0	14
83	3487	0	14
83	3488	0	14
83	3489	0	14
83	3490	0	14
83	3491	0	14
83	3492	0	14
83	3493	0	14
83	3494	0	14
83	3495	0	14
83	3496	0	14
83	3497	0	14
83	3498	0	14
83	3499	0	14
83	3500	0	14
83	3501	0	14
83	3502	0	14
83	3503	0	14
83	3504	0	14
83	3505	0	14
83	3506	0	14
83	3507	0	14
83	3508	0	14
83	3509	0	14
83	3510	0	14
83	3511	0	14
83	3512	0	14
83	3513	0	14
83	3514	0	14
83	3515	0	14
83	3516	0	14
83	3517	0	14
83	3518	0	14
83	3519	0	14
83	3520	0	14
83	3521	0	14
83	3522	0	14
83	3523	0	14
83	3524	0	14
83	3525	0	14
83	3526	0	14
83	3527	0	14
83	3528	0	14
83	3529	0	14
83	3530	0	14
83	3531	0	14
83	3532	0	14
83	3533	0	14
83	3534	0	14
83	3535	0	14
83	3536	0	14
83	3537	0	14
83	3538	0	14
83	3539	0	14
83	3540	0	14
83	3541	0	14
83	3542	0	14
83	3543	0	14
83	3544	0	14
83	3545	0	14
83	3546	0	14
83	3547	0	14
83	3548	0	14
83	3549	0	14
83	3550	0	14
83	3551	0	14
83	3552	0	14
83	3553	0	14
83	3554	0	14
83	3555	0	14
83	3556	0	14
83	3557	0	14
83	3558	0	14
83	3559	0	14
83	3560	0	14
83	3561	0	14
83	3562	0	14
83	3563	0	14
83	3564	0	14
83	3565	0	14
83	3566	0	14
83	3567	0	14
83	3568	0	14
83	3569	0	14
83	3570	0	14
83	3571	0	14
83	3572	0	14
83	3573	0	14
83	3574	0	14
83	3575	0	14
83	3576	0	14
83	3577	0	14
83	3578	0	14
83	3579	0	14
83	3580	0	14
83	3581	0	14
83	3582	0	14
83	3583	0	14
83	3584	0	14
83	3585	0	14
83	3586	0	14
83	3587	0	14
83	3588	0	14
83	3589	0	14
83	3590	0	14
83	3591	0	14
83	3592	0	14
83	3593	0	14
83	3594	0	14
83	3595	0	14
83	3596	0	14
83	3597	0	14
83	3598	0	14
83	3599	0	14
83	3600	0	14
83	3601	0	14
83	3602	0	14
83	3603	0	14
83	3604	0	14
83	3605	0	14
83	3606	0	14
83	3607	0	14
83	3608	0	14
83	3609	0	14
83	3610	0	14
83	3611	0	14
83	3612	0	14
83	3613	0	14
83	3614	0	14
83	3615	0	14
83	3616	0	14
83	3617	0	14
83	3618	0	14
83	3619	0	14
83	3620	0	14
83	3621	0	14
83	3622	0	14
83	3623	0	14
83	3624	0	14
83	3625	0	14
83	3626	0	14
83	3627	0	14
83	3628	0	14
83	3629	0	14
83	3630	0	14
83	3631	0	14
83	3632	0	14
83	3633	0	14
83	3634	0	14
83	3635	0	14
83	3636	0	14
83	3637	0	14
83	3638	0	14
83	3639	0	14
83	3640	0	14
83	3641	0	14
83	3642	0	14
83	3643	0	14
83	3644	0	14
83	3645	0	14
83	3646	0	14
83	3647	0	14
83	3648	0	14
83	3649	0	14
83	3650	0	14
83	3651	0	14
83	3652	0	14
83	3653	0	14
83	3654	0	14
83	3655	0	14
83	3656	0	14
83	3657	0	14
83	3658	0	14
83	3659	0	14
83	3660	0	14
83	3661	0	14
83	3662	0	14
83	3663	0	14
83	3664	0	14
83	3665	0	14
83	3666	0	14
83	3667	0	14
83	3668	0	14
83	3669	0	14
83	3670	0	14
83	3671	0	14
83	3672	0	14
83	3673	0	14
83	3674	0	14
83	3675	0	14
83	3676	0	14
83	3677	0	14
83	3678	0	14
83	3679	0	14
83	3680	0	14
83	3681	0	14
83	3682	0	14
83	3683	0	14
83	3684	0	14
83	3685	0	14
83	3686	0	14
83	3687	0	14
83	3688	0	14
83	3689	0	14
83	3690	0	14
83	3691	0	14
83	3692	0	14
83	3693	0	14
83	3694	0	14
83	3695	0	14
83	3696	0	14
83	3697	0	14
83	3698	0	14
83	3699	0	14
83	3700	0	14
83	3701	0	14
83	3702	0	14
83	3703	0	14
83	3704	0	14
83	3705	0	14
83	3706	0	14
83	3707	0	14
83	3708	0	14
83	3709	0	14
83	3710	0	14
83	3711	0	14
83	3712	0	14
83	3713	0	14
83	3714	0	14
83	3715	0	14
83	3716	0	14
83	3717	0	14
83	3718	0	14
83	3719	0	14
83	3720	0	14
83	3721	0	14
83	3722	0	14
83	3723	0	14
83	3724	0	14
83	3725	0	14
83	3726	0	14
83	3727	0	14
83	3728	0	14
83	3729	0	14
83	3730	0	14
83	3731	0	14
83	3732	0	14
83	3733	0	14
83	3734	0	14
83	3735	0	14
83	3736	0	14
83	3737	0	14
83	3738	0	14
83	3739	0	14
83	3740	0	14
83	3741	0	14
83	3742	0	14
83	3743	0	14
83	3744	0	14
83	3745	0	14
83	3746	0	14
83	3747	0	14
83	3748	0	14
83	3749	0	14
83	3750	0	14
83	3751	0	14
83	3752	0	14
83	3753	0	14
83	3754	0	14
83	3755	0	14
83	3756	0	14
83	3757	0	14
83	3758	0	14
83	3759	0	14
83	3760	0	14
83	3761	0	14
83	3762	0	14
83	3763	0	14
83	3764	0	14
83	3765	0	14
83	3766	0	14
83	3767	0	14
83	3768	0	14
83	3769	0	14
83	3770	0	14
83	3771	0	14
83	3772	0	14
83	3773	0	14
83	3774	0	14
83	3775	0	14
83	3776	0	14
83	3777	0	14
83	3778	0	14
83	3779	0	14
83	3780	0	14
83	3781	0	14
83	3782	0	14
83	3783	0	14
83	3784	0	14
83	3785	0	14
83	3786	0	14
83	3787	0	14
83	3788	0	14
83	3789	0	14
83	3790	0	14
83	3791	0	14
83	3792	0	14
83	3793	0	14
83	3794	0	14
83	3795	0	14
83	3796	0	14
83	3797	0	14
83	3798	0	14
83	3799	0	14
83	3800	0	14
83	3801	0	14
83	3802	0	14
83	3803	0	14
83	3804	0	14
83	3805	0	14
83	3806	0	14
83	3807	0	14
83	3808	0	14
83	3809	0	14
83	3810	0	14
83	3811	0	14
83	3812	0	14
83	3813	0	14
83	3814	0	14
83	3815	0	14
83	3816	0	14
83	3817	0	14
83	3818	0	14
83	3819	0	14
83	3820	0	14
83	3821	0	14
83	3822	0	14
83	3823	0	14
83	3824	0	14
83	3825	0	14
83	3826	0	14
83	3827	0	14
83	3828	0	14
83	3829	0	14
83	3830	0	14
83	3831	0	14
83	3832	0	14
83	3833	0	14
83	3834	0	14
83	3835	0	14
83	3836	0	14
83	3837	0	14
83	3838	0	14
83	3839	0	14
83	3840	0	14
83	3841	0	14
83	3842	0	14
83	3843	0	14
83	3844	0	14
83	3845	0	14
83	3846	0	14
83	3847	0	14
83	3848	0	14
83	3849	0	14
83	3850	0	14
83	3851	0	14
83	3852	0	14
83	3853	0	14
83	3854	0	14
83	3855	0	14
83	3856	0	14
83	3857	0	14
83	3858	0	14
83	3859	0	14
83	3860	0	14
83	3861	0	14
83	3862	0	14
83	3863	0	14
83	3864	0	14
83	3865	0	14
83	3866	0	14
83	3867	0	14
83	3868	0	14
83	3869	0	14
83	3870	0	14
83	3871	0	14
83	3872	0	14
83	3873	0	14
83	3874	0	14
83	3875	0	14
83	3876	0	14
83	3877	0	14
83	3878	0	14
83	3879	0	14
83	3880	0	14
83	3881	0	14
83	3882	0	14
83	3883	0	14
83	3884	0	14
83	3885	0	14
83	3886	0	14
83	3887	0	14
83	3888	0	14
83	3889	0	14
83	3890	0	14
83	3891	0	14
83	3892	0	14
83	3893	0	14
83	3894	0	14
83	3895	0	14
83	3896	0	14
83	3897	0	14
83	3898	0	14
83	3899	0	14
83	3900	0	14
83	3901	0	14
83	3902	0	14
83	3903	0	14
83	3904	0	14
83	3905	0	14
83	3906	0	14
83	3907	0	14
83	3908	0	14
83	3909	0	14
83	3910	0	14
83	3911	0	14
83	3912	0	14
83	3913	0	14
83	3914	0	14
83	3915	0	14
83	3916	0	14
83	3917	0	14
83	3918	0	14
83	3919	0	14
83	3920	0	14
83	3921	0	14
83	3922	0	14
83	3923	0	14
83	3924	0	14
83	3925	0	14
83	3926	0	14
83	3927	0	14
83	3928	0	14
83	3929	0	14
83	3930	0	14
83	3931	0	14
83	3932	0	14
83	3933	0	14
83	3934	0	14
83	3935	0	14
83	3936	0	14
83	3937	0	14
83	3938	0	14
83	3939	0	14
83	3940	0	14
83	3941	0	14
83	3942	0	14
83	3943	0	14
83	3944	0	14
83	3945	0	14
83	3946	0	14
83	3947	0	14
83	3948	0	14
83	3949	0	14
83	3950	0	14
83	3951	0	14
83	3952	0	14
83	3953	0	14
83	3954	0	14
83	3955	0	14
83	3956	0	14
83	3957	0	14
83	3958	0	14
83	3959	0	14
83	3960	0	14
83	3961	0	14
83	3962	0	14
83	3963	0	14
83	3964	0	14
83	3965	0	14
83	3966	0	14
83	3967	0	14
83	3968	0	14
83	3969	0	14
83	3970	0	14
83	3971	0	14
83	3972	0	14
83	3973	0	14
83	3974	0	14
83	3975	0	14
83	3976	0	14
84	3257	0	13
84	3258	0	13
84	3259	0	13
84	3260	0	13
84	3261	0	13
84	3262	0	13
84	3263	0	13
84	3264	0	13
84	3265	0	13
84	3266	0	13
84	3267	0	13
84	3268	0	13
84	3269	0	13
84	3270	0	13
84	3271	0	13
84	3272	0	13
84	3273	0	13
84	3274	0	13
84	3275	0	13
84	3276	0	13
84	3277	0	13
84	3278	0	13
84	3279	0	13
84	3280	0	13
84	3281	0	13
84	3282	0	13
84	3283	0	13
84	3284	0	13
84	3285	0	13
84	3286	0	13
84	3287	0	13
84	3288	0	13
84	3289	0	13
84	3290	0	13
84	3291	0	13
84	3292	0	13
84	3293	0	13
84	3294	0	13
84	3295	0	13
84	3296	0	13
84	3297	0	13
84	3298	0	13
84	3299	0	13
84	3300	0	13
84	3301	0	13
84	3302	0	13
84	3303	0	13
84	3304	0	13
84	3305	0	13
84	3306	0	13
84	3307	0	13
84	3308	0	13
84	3309	0	13
84	3310	0	13
84	3311	0	13
84	3312	0	13
84	3313	0	13
84	3314	0	13
84	3315	0	13
84	3316	0	13
84	3317	0	13
84	3318	0	13
84	3319	0	13
84	3320	0	13
84	3321	0	13
84	3322	0	13
84	3323	0	13
84	3324	0	13
84	3325	0	13
84	3326	0	13
84	3327	0	13
84	3328	0	13
84	3329	0	13
84	3330	0	13
84	3331	0	13
84	3332	0	13
84	3333	0	13
84	3334	0	13
84	3335	0	13
84	3336	0	13
84	3337	0	13
84	3338	0	13
84	3339	0	13
84	3340	0	13
84	3341	0	13
84	3342	0	13
84	3343	0	13
84	3344	0	13
84	3345	0	13
84	3346	0	13
84	3347	0	13
84	3348	0	13
84	3349	0	13
84	3350	0	13
84	3351	0	13
84	3352	0	13
84	3353	0	13
84	3354	0	13
84	3355	0	13
84	3356	0	13
84	3357	0	13
84	3358	0	13
84	3359	0	13
84	3360	0	13
84	3361	0	13
84	3362	0	13
84	3363	0	13
84	3364	0	13
84	3365	0	13
84	3366	0	13
84	3367	0	13
84	3368	0	13
84	3369	0	13
84	3370	0	13
84	3371	0	13
84	3372	0	13
84	3373	0	13
84	3374	0	13
84	3375	0	13
84	3376	0	13
84	3377	0	13
84	3378	0	13
84	3379	0	13
84	3380	0	13
84	3381	0	13
84	3382	0	13
84	3383	0	13
84	3384	0	13
84	3385	0	13
84	3386	0	13
84	3387	0	13
84	3388	0	13
84	3389	0	13
84	3390	0	13
84	3391	0	13
84	3392	0	13
84	3393	0	13
84	3394	0	13
84	3395	0	13
84	3396	0	13
84	3397	0	13
84	3398	0	13
84	3399	0	13
84	3400	0	13
84	3401	0	13
84	3402	0	13
84	3403	0	13
84	3404	0	13
84	3405	0	13
84	3406	0	13
84	3407	0	13
84	3408	0	13
84	3409	0	13
84	3410	0	13
84	3411	0	13
84	3412	0	13
84	3413	0	13
84	3414	0	13
84	3415	0	13
84	3416	0	13
84	3417	0	13
84	3418	0	13
84	3419	0	13
84	3420	0	13
84	3421	0	13
84	3422	0	13
84	3423	0	13
84	3424	0	13
84	3425	0	13
84	3426	0	13
84	3427	0	13
84	3428	0	13
84	3429	0	13
84	3430	0	13
84	3431	0	13
84	3432	0	13
84	3435	0	13
84	3436	0	13
84	3437	0	13
84	3438	0	13
84	3439	0	13
84	3440	0	13
84	3441	0	13
84	3442	0	13
84	3443	0	13
84	3444	0	13
84	3445	0	13
84	3446	0	13
84	3447	0	13
84	3448	0	13
84	3449	0	13
84	3450	0	13
84	3451	0	13
84	3452	0	13
84	3453	0	13
84	3454	0	13
84	3455	0	13
84	3456	0	13
84	3457	0	13
84	3458	0	13
84	3459	0	13
84	3460	0	13
84	3461	0	13
84	3462	0	13
84	3463	0	13
84	3464	0	13
84	3465	0	13
84	3466	0	13
84	3467	0	13
84	3468	0	13
84	3469	0	13
84	3470	0	13
84	3471	0	13
84	3472	0	13
84	3473	0	13
84	3474	0	13
84	3475	0	13
84	3476	0	13
84	3477	0	13
84	3478	0	13
84	3479	0	13
84	3480	0	13
84	3481	0	13
84	3482	0	13
84	3483	0	13
84	3484	0	13
84	3485	0	13
84	3486	0	13
84	3487	0	13
84	3488	0	13
84	3489	0	13
84	3490	0	13
84	3491	0	13
84	3492	0	13
84	3493	0	13
84	3494	0	13
84	3495	0	13
84	3496	0	13
84	3497	0	13
84	3498	0	13
84	3499	0	13
84	3500	0	13
84	3501	0	13
84	3502	0	13
84	3503	0	13
84	3504	0	13
84	3505	0	13
84	3506	0	13
84	3507	0	13
84	3508	0	13
84	3509	0	13
84	3510	0	13
84	3511	0	13
84	3512	0	13
84	3513	0	13
84	3514	0	13
84	3515	0	13
84	3516	0	13
84	3517	0	13
84	3518	0	13
84	3519	0	13
84	3520	0	13
84	3521	0	13
84	3522	0	13
84	3523	0	13
84	3524	0	13
84	3525	0	13
84	3526	0	13
84	3527	0	13
84	3528	0	13
84	3529	0	13
84	3530	0	13
84	3531	0	13
84	3532	0	13
84	3533	0	13
84	3534	0	13
84	3535	0	13
84	3536	0	13
84	3537	0	13
84	3538	0	13
84	3539	0	13
84	3540	0	13
84	3541	0	13
84	3542	0	13
84	3543	0	13
84	3544	0	13
84	3545	0	13
84	3546	0	13
84	3547	0	13
84	3548	0	13
84	3549	0	13
84	3550	0	13
84	3551	0	13
84	3552	0	13
84	3553	0	13
84	3554	0	13
84	3555	0	13
84	3556	0	13
84	3557	0	13
84	3558	0	13
84	3559	0	13
84	3560	0	13
84	3561	0	13
84	3562	0	13
84	3563	0	13
84	3564	0	13
84	3565	0	13
84	3566	0	13
84	3567	0	13
84	3568	0	13
84	3569	0	13
84	3570	0	13
84	3571	0	13
84	3572	0	13
84	3573	0	13
84	3574	0	13
84	3575	0	13
84	3576	0	13
84	3577	0	13
84	3578	0	13
84	3579	0	13
84	3580	0	13
84	3581	0	13
84	3582	0	13
84	3583	0	13
84	3584	0	13
84	3585	0	13
84	3586	0	13
84	3587	0	13
84	3588	0	13
84	3589	0	13
84	3590	0	13
84	3591	0	13
84	3592	0	13
84	3593	0	13
84	3594	0	13
84	3595	0	13
84	3596	0	13
84	3597	0	13
84	3598	0	13
84	3599	0	13
84	3600	0	13
84	3601	0	13
84	3602	0	13
84	3603	0	13
84	3604	0	13
84	3605	0	13
84	3606	0	13
84	3607	0	13
84	3608	0	13
84	3609	0	13
84	3610	0	13
84	3611	0	13
84	3612	0	13
84	3613	0	13
84	3614	0	13
84	3615	0	13
84	3616	0	13
84	3617	0	13
84	3618	0	13
84	3619	0	13
84	3620	0	13
84	3621	0	13
84	3622	0	13
84	3623	0	13
84	3624	0	13
84	3625	0	13
84	3626	0	13
84	3627	0	13
84	3628	0	13
84	3629	0	13
84	3630	0	13
84	3631	0	13
84	3632	0	13
84	3633	0	13
84	3634	0	13
84	3635	0	13
84	3636	0	13
84	3637	0	13
84	3638	0	13
84	3639	0	13
84	3640	0	13
84	3641	0	13
84	3642	0	13
84	3643	0	13
84	3644	0	13
84	3645	0	13
84	3646	0	13
84	3647	0	13
84	3648	0	13
84	3649	0	13
84	3650	0	13
84	3651	0	13
84	3652	0	13
84	3653	0	13
84	3654	0	13
84	3655	0	13
84	3656	0	13
84	3657	0	13
84	3658	0	13
84	3659	0	13
84	3660	0	13
84	3661	0	13
84	3662	0	13
84	3663	0	13
84	3664	0	13
84	3665	0	13
84	3666	0	13
84	3667	0	13
84	3668	0	13
84	3669	0	13
84	3670	0	13
84	3671	0	13
84	3672	0	13
84	3673	0	13
84	3674	0	13
84	3675	0	13
84	3676	0	13
84	3677	0	13
84	3678	0	13
84	3679	0	13
84	3680	0	13
84	3681	0	13
84	3682	0	13
84	3683	0	13
84	3684	0	13
84	3685	0	13
84	3686	0	13
84	3687	0	13
84	3688	0	13
84	3689	0	13
84	3690	0	13
84	3691	0	13
84	3692	0	13
84	3693	0	13
84	3694	0	13
84	3695	0	13
84	3696	0	13
84	3697	0	13
84	3698	0	13
84	3699	0	13
84	3700	0	13
84	3701	0	13
84	3702	0	13
84	3703	0	13
84	3704	0	13
84	3705	0	13
84	3706	0	13
84	3707	0	13
84	3708	0	13
84	3709	0	13
84	3710	0	13
84	3711	0	13
84	3712	0	13
84	3713	0	13
84	3714	0	13
84	3715	0	13
84	3716	0	13
84	3717	0	13
84	3718	0	13
84	3719	0	13
84	3720	0	13
84	3721	0	13
84	3722	0	13
84	3723	0	13
84	3724	0	13
84	3725	0	13
84	3726	0	13
84	3727	0	13
84	3728	0	13
84	3729	0	13
84	3730	0	13
84	3731	0	13
84	3732	0	13
84	3733	0	13
84	3734	0	13
84	3735	0	13
84	3736	0	13
84	3737	0	13
84	3738	0	13
84	3739	0	13
84	3740	0	13
84	3741	0	13
84	3742	0	13
84	3743	0	13
84	3744	0	13
84	3745	0	13
84	3746	0	13
84	3747	0	13
84	3748	0	13
84	3749	0	13
84	3750	0	13
84	3751	0	13
84	3752	0	13
84	3753	0	13
84	3754	0	13
84	3755	0	13
84	3756	0	13
84	3757	0	13
84	3758	0	13
84	3759	0	13
84	3760	0	13
84	3761	0	13
84	3762	0	13
84	3763	0	13
84	3764	0	13
84	3765	0	13
84	3766	0	13
84	3767	0	13
84	3768	0	13
84	3769	0	13
84	3770	0	13
84	3771	0	13
84	3772	0	13
84	3773	0	13
84	3774	0	13
84	3775	0	13
84	3776	0	13
84	3777	0	13
84	3778	0	13
84	3779	0	13
84	3780	0	13
84	3781	0	13
84	3782	0	13
84	3783	0	13
84	3784	0	13
84	3785	0	13
84	3786	0	13
84	3787	0	13
84	3788	0	13
84	3789	0	13
84	3790	0	13
84	3791	0	13
84	3792	0	13
84	3793	0	13
84	3794	0	13
84	3795	0	13
84	3796	0	13
84	3797	0	13
84	3798	0	13
84	3799	0	13
84	3800	0	13
84	3801	0	13
84	3802	0	13
84	3803	0	13
84	3804	0	13
84	3805	0	13
84	3806	0	13
84	3807	0	13
84	3808	0	13
84	3809	0	13
84	3810	0	13
84	3811	0	13
84	3812	0	13
84	3813	0	13
84	3814	0	13
84	3815	0	13
84	3816	0	13
84	3817	0	13
84	3818	0	13
84	3819	0	13
84	3820	0	13
84	3821	0	13
84	3822	0	13
84	3823	0	13
84	3824	0	13
84	3825	0	13
84	3826	0	13
84	3827	0	13
84	3828	0	13
84	3829	0	13
84	3830	0	13
84	3831	0	13
84	3832	0	13
84	3833	0	13
84	3834	0	13
84	3835	0	13
84	3836	0	13
84	3837	0	13
84	3838	0	13
84	3839	0	13
84	3840	0	13
84	3841	0	13
84	3842	0	13
84	3843	0	13
84	3844	0	13
84	3845	0	13
84	3846	0	13
84	3847	0	13
84	3848	0	13
84	3849	0	13
84	3850	0	13
84	3851	0	13
84	3852	0	13
84	3853	0	13
84	3854	0	13
84	3855	0	13
84	3856	0	13
84	3857	0	13
84	3858	0	13
84	3859	0	13
84	3860	0	13
84	3861	0	13
84	3862	0	13
84	3863	0	13
84	3864	0	13
84	3865	0	13
84	3866	0	13
84	3867	0	13
84	3868	0	13
84	3869	0	13
84	3870	0	13
84	3871	0	13
84	3872	0	13
84	3873	0	13
84	3874	0	13
84	3875	0	13
84	3876	0	13
84	3877	0	13
84	3878	0	13
84	3879	0	13
84	3880	0	13
84	3881	0	13
84	3882	0	13
84	3883	0	13
84	3884	0	13
84	3885	0	13
84	3886	0	13
84	3887	0	13
84	3888	0	13
84	3889	0	13
84	3890	0	13
84	3891	0	13
84	3892	0	13
84	3893	0	13
84	3894	0	13
84	3895	0	13
84	3896	0	13
84	3897	0	13
84	3898	0	13
84	3899	0	13
84	3900	0	13
84	3901	0	13
84	3902	0	13
84	3903	0	13
84	3904	0	13
84	3905	0	13
84	3906	0	13
84	3907	0	13
84	3908	0	13
84	3909	0	13
84	3910	0	13
84	3911	0	13
84	3912	0	13
84	3913	0	13
84	3914	0	13
84	3915	0	13
84	3916	0	13
84	3917	0	13
84	3918	0	13
84	3919	0	13
84	3920	0	13
84	3921	0	13
84	3922	0	13
84	3923	0	13
84	3924	0	13
84	3925	0	13
84	3926	0	13
84	3927	0	13
84	3928	0	13
84	3929	0	13
84	3930	0	13
84	3931	0	13
84	3932	0	13
84	3933	0	13
84	3934	0	13
84	3935	0	13
84	3936	0	13
84	3937	0	13
84	3938	0	13
84	3939	0	13
84	3940	0	13
84	3941	0	13
84	3942	0	13
84	3943	0	13
84	3944	0	13
84	3945	0	13
84	3946	0	13
84	3947	0	13
84	3948	0	13
84	3949	0	13
84	3950	0	13
84	3951	0	13
84	3952	0	13
84	3953	0	13
84	3954	0	13
84	3955	0	13
84	3956	0	13
84	3957	0	13
84	3958	0	13
84	3959	0	13
84	3960	0	13
84	3961	0	13
84	3962	0	13
84	3963	0	13
84	3964	0	13
84	3965	0	13
84	3966	0	13
84	3967	0	13
84	3968	0	13
84	3969	0	13
84	3970	0	13
84	3971	0	13
84	3972	0	13
84	3973	0	13
84	3974	0	13
84	3975	0	13
84	3976	0	13
85	3257	0	12
85	3258	0	12
85	3259	0	12
85	3260	0	12
85	3261	0	12
85	3262	0	12
85	3263	0	12
85	3264	0	12
85	3265	0	12
85	3266	0	12
85	3267	0	12
85	3268	0	12
85	3269	0	12
85	3270	0	12
85	3271	0	12
85	3272	0	12
85	3273	0	12
85	3274	0	12
85	3275	0	12
85	3276	0	12
85	3277	0	12
85	3278	0	12
85	3279	0	12
85	3280	0	12
85	3281	0	12
85	3282	0	12
85	3283	0	12
85	3284	0	12
85	3285	0	12
85	3286	0	12
85	3287	0	12
85	3288	0	12
85	3289	0	12
85	3290	0	12
85	3291	0	12
85	3292	0	12
85	3293	0	12
85	3294	0	12
85	3295	0	12
85	3296	0	12
85	3297	0	12
85	3298	0	12
85	3299	0	12
85	3300	0	12
85	3301	0	12
85	3302	0	12
85	3303	0	12
85	3304	0	12
85	3305	0	12
85	3306	0	12
85	3307	0	12
85	3308	0	12
85	3309	0	12
85	3310	0	12
85	3311	0	12
85	3312	0	12
85	3313	0	12
85	3314	0	12
85	3315	0	12
85	3316	0	12
85	3317	0	12
85	3318	0	12
85	3319	0	12
85	3320	0	12
85	3321	0	12
85	3322	0	12
85	3323	0	12
85	3324	0	12
85	3325	0	12
85	3326	0	12
85	3327	0	12
85	3328	0	12
85	3329	0	12
85	3330	0	12
85	3331	0	12
85	3332	0	12
85	3333	0	12
85	3334	0	12
85	3335	0	12
85	3336	0	12
85	3337	0	12
85	3338	0	12
85	3339	0	12
85	3340	0	12
85	3341	0	12
85	3342	0	12
85	3343	0	12
85	3344	0	12
85	3345	0	12
85	3346	0	12
85	3347	0	12
85	3348	0	12
85	3349	0	12
85	3350	0	12
85	3351	0	12
85	3352	0	12
85	3353	0	12
85	3354	0	12
85	3355	0	12
85	3356	0	12
85	3357	0	12
85	3358	0	12
85	3359	0	12
85	3360	0	12
85	3361	0	12
85	3362	0	12
85	3363	0	12
85	3364	0	12
85	3365	0	12
85	3366	0	12
85	3367	0	12
85	3368	0	12
85	3369	0	12
85	3370	0	12
85	3371	0	12
85	3372	0	12
85	3373	0	12
85	3374	0	12
85	3375	0	12
85	3376	0	12
85	3377	0	12
85	3378	0	12
85	3379	0	12
85	3380	0	12
85	3381	0	12
85	3382	0	12
85	3383	0	12
85	3384	0	12
85	3385	0	12
85	3386	0	12
85	3387	0	12
85	3388	0	12
85	3389	0	12
85	3390	0	12
85	3391	0	12
85	3392	0	12
85	3393	0	12
85	3394	0	12
85	3395	0	12
85	3396	0	12
85	3397	0	12
85	3398	0	12
85	3399	0	12
85	3400	0	12
85	3401	0	12
85	3402	0	12
85	3403	0	12
85	3404	0	12
85	3405	0	12
85	3406	0	12
85	3407	0	12
85	3408	0	12
85	3409	0	12
85	3410	0	12
85	3411	0	12
85	3412	0	12
85	3413	0	12
85	3414	0	12
85	3415	0	12
85	3416	0	12
85	3417	0	12
85	3418	0	12
85	3419	0	12
85	3420	0	12
85	3421	0	12
85	3422	0	12
85	3423	0	12
85	3424	0	12
85	3425	0	12
85	3426	0	12
85	3427	0	12
85	3428	0	12
85	3429	0	12
85	3430	0	12
85	3431	0	12
85	3432	0	12
85	3433	0	12
85	3434	0	12
85	3435	0	12
85	3436	0	12
85	3437	0	12
85	3438	0	12
85	3439	0	12
85	3440	0	12
85	3441	0	12
85	3442	0	12
85	3443	0	12
85	3444	0	12
85	3445	0	12
85	3446	0	12
85	3447	0	12
85	3448	0	12
85	3449	0	12
85	3450	0	12
85	3451	0	12
85	3452	0	12
85	3453	0	12
85	3454	0	12
85	3455	0	12
85	3456	0	12
85	3457	0	12
85	3458	0	12
85	3459	0	12
85	3460	0	12
85	3461	0	12
85	3462	0	12
85	3463	0	12
85	3464	0	12
85	3465	0	12
85	3466	0	12
85	3467	0	12
85	3468	0	12
85	3469	0	12
85	3470	0	12
85	3471	0	12
85	3472	0	12
85	3473	0	12
85	3474	0	12
85	3475	0	12
85	3476	0	12
85	3477	0	12
85	3478	0	12
85	3479	0	12
85	3480	0	12
85	3481	0	12
85	3482	0	12
85	3483	0	12
85	3484	0	12
85	3485	0	12
85	3486	0	12
85	3487	0	12
85	3488	0	12
85	3489	0	12
85	3490	0	12
85	3491	0	12
85	3492	0	12
85	3493	0	12
85	3494	0	12
85	3495	0	12
85	3496	0	12
85	3497	0	12
85	3498	0	12
85	3499	0	12
85	3500	0	12
85	3501	0	12
85	3502	0	12
85	3503	0	12
85	3504	0	12
85	3505	0	12
85	3506	0	12
85	3507	0	12
85	3508	0	12
85	3509	0	12
85	3510	0	12
85	3511	0	12
85	3512	0	12
85	3513	0	12
85	3514	0	12
85	3515	0	12
85	3516	0	12
85	3517	0	12
85	3518	0	12
85	3519	0	12
85	3520	0	12
85	3521	0	12
85	3522	0	12
85	3523	0	12
85	3524	0	12
85	3525	0	12
85	3526	0	12
85	3527	0	12
85	3528	0	12
85	3529	0	12
85	3530	0	12
85	3531	0	12
85	3532	0	12
85	3533	0	12
85	3534	0	12
85	3535	0	12
85	3536	0	12
85	3537	0	12
85	3538	0	12
85	3539	0	12
85	3540	0	12
85	3541	0	12
85	3542	0	12
85	3543	0	12
85	3544	0	12
85	3545	0	12
85	3546	0	12
85	3547	0	12
85	3548	0	12
85	3549	0	12
85	3550	0	12
85	3551	0	12
85	3552	0	12
85	3553	0	12
85	3554	0	12
85	3555	0	12
85	3556	0	12
85	3557	0	12
85	3558	0	12
85	3559	0	12
85	3560	0	12
85	3561	0	12
85	3562	0	12
85	3563	0	12
85	3564	0	12
85	3565	0	12
85	3566	0	12
85	3567	0	12
85	3568	0	12
85	3569	0	12
85	3570	0	12
85	3571	0	12
85	3572	0	12
85	3573	0	12
85	3574	0	12
85	3575	0	12
85	3576	0	12
85	3577	0	12
85	3578	0	12
85	3579	0	12
85	3580	0	12
85	3581	0	12
85	3582	0	12
85	3583	0	12
85	3584	0	12
85	3585	0	12
85	3586	0	12
85	3587	0	12
85	3588	0	12
85	3589	0	12
85	3590	0	12
85	3591	0	12
85	3592	0	12
85	3593	0	12
85	3594	0	12
85	3595	0	12
85	3596	0	12
85	3597	0	12
85	3598	0	12
85	3599	0	12
85	3600	0	12
85	3601	0	12
85	3602	0	12
85	3603	0	12
85	3604	0	12
85	3605	0	12
85	3606	0	12
85	3607	0	12
85	3608	0	12
85	3609	0	12
85	3610	0	12
85	3611	0	12
85	3612	0	12
85	3613	0	12
85	3614	0	12
85	3615	0	12
85	3616	0	12
85	3617	0	12
85	3618	0	12
85	3619	0	12
85	3620	0	12
85	3621	0	12
85	3622	0	12
85	3623	0	12
85	3624	0	12
85	3625	0	12
85	3626	0	12
85	3627	0	12
85	3628	0	12
85	3629	0	12
85	3630	0	12
85	3631	0	12
85	3632	0	12
85	3633	0	12
85	3634	0	12
85	3635	0	12
85	3636	0	12
85	3637	0	12
85	3638	0	12
85	3639	0	12
85	3640	0	12
85	3641	0	12
85	3642	0	12
85	3643	0	12
85	3644	0	12
85	3645	0	12
85	3646	0	12
85	3647	0	12
85	3648	0	12
85	3649	0	12
85	3650	0	12
85	3651	0	12
85	3652	0	12
85	3653	0	12
85	3654	0	12
85	3655	0	12
85	3656	0	12
85	3657	0	12
85	3658	0	12
85	3659	0	12
85	3660	0	12
85	3661	0	12
85	3662	0	12
85	3663	0	12
85	3664	0	12
85	3665	0	12
85	3666	0	12
85	3667	0	12
85	3668	0	12
85	3669	0	12
85	3670	0	12
85	3671	0	12
85	3672	0	12
85	3673	0	12
85	3674	0	12
85	3675	0	12
85	3676	0	12
85	3677	0	12
85	3678	0	12
85	3679	0	12
85	3680	0	12
85	3681	0	12
85	3682	0	12
85	3683	0	12
85	3684	0	12
85	3685	0	12
85	3686	0	12
85	3687	0	12
85	3688	0	12
85	3689	0	12
85	3690	0	12
85	3691	0	12
85	3692	0	12
85	3693	0	12
85	3694	0	12
85	3695	0	12
85	3696	0	12
85	3697	0	12
85	3698	0	12
85	3699	0	12
85	3700	0	12
85	3701	0	12
85	3702	0	12
85	3703	0	12
85	3704	0	12
85	3705	0	12
85	3706	0	12
85	3707	0	12
85	3708	0	12
85	3709	0	12
85	3710	0	12
85	3711	0	12
85	3712	0	12
85	3713	0	12
85	3714	0	12
85	3715	0	12
85	3716	0	12
85	3717	0	12
85	3718	0	12
85	3719	0	12
85	3720	0	12
85	3721	0	12
85	3722	0	12
85	3723	0	12
85	3724	0	12
85	3725	0	12
85	3726	0	12
85	3727	0	12
85	3728	0	12
85	3729	0	12
85	3730	0	12
85	3731	0	12
85	3732	0	12
85	3733	0	12
85	3734	0	12
85	3735	0	12
85	3736	0	12
85	3737	0	12
85	3738	0	12
85	3739	0	12
85	3740	0	12
85	3741	0	12
85	3742	0	12
85	3743	0	12
85	3744	0	12
85	3745	0	12
85	3746	0	12
85	3747	0	12
85	3748	0	12
85	3749	0	12
85	3750	0	12
85	3751	0	12
85	3752	0	12
85	3753	0	12
85	3754	0	12
85	3755	0	12
85	3756	0	12
85	3757	0	12
85	3758	0	12
85	3759	0	12
85	3760	0	12
85	3761	0	12
85	3762	0	12
85	3763	0	12
85	3764	0	12
85	3765	0	12
85	3766	0	12
85	3767	0	12
85	3768	0	12
85	3769	0	12
85	3770	0	12
85	3771	0	12
85	3772	0	12
85	3773	0	12
85	3774	0	12
85	3775	0	12
85	3776	0	12
85	3777	0	12
85	3778	0	12
85	3779	0	12
85	3780	0	12
85	3781	0	12
85	3782	0	12
85	3783	0	12
85	3784	0	12
85	3785	0	12
85	3786	0	12
85	3787	0	12
85	3788	0	12
85	3789	0	12
85	3790	0	12
85	3791	0	12
85	3792	0	12
85	3793	0	12
85	3794	0	12
85	3795	0	12
85	3796	0	12
85	3797	0	12
85	3798	0	12
85	3799	0	12
85	3800	0	12
85	3801	0	12
85	3802	0	12
85	3803	0	12
85	3804	0	12
85	3805	0	12
85	3806	0	12
85	3807	0	12
85	3808	0	12
85	3809	0	12
85	3810	0	12
85	3811	0	12
85	3812	0	12
85	3813	0	12
85	3814	0	12
85	3815	0	12
85	3816	0	12
85	3817	0	12
85	3818	0	12
85	3819	0	12
85	3820	0	12
85	3821	0	12
85	3822	0	12
85	3823	0	12
85	3824	0	12
85	3825	0	12
85	3826	0	12
85	3827	0	12
85	3828	0	12
85	3829	0	12
85	3830	0	12
85	3831	0	12
85	3832	0	12
85	3833	0	12
85	3834	0	12
85	3835	0	12
85	3836	0	12
85	3837	0	12
85	3838	0	12
85	3839	0	12
85	3840	0	12
85	3841	0	12
85	3842	0	12
85	3843	0	12
85	3844	0	12
85	3845	0	12
85	3846	0	12
85	3847	0	12
85	3848	0	12
85	3849	0	12
85	3850	0	12
85	3851	0	12
85	3852	0	12
85	3853	0	12
85	3854	0	12
85	3855	0	12
85	3856	0	12
85	3857	0	12
85	3858	0	12
85	3859	0	12
85	3860	0	12
85	3861	0	12
85	3862	0	12
85	3863	0	12
85	3864	0	12
85	3865	0	12
85	3866	0	12
85	3867	0	12
85	3868	0	12
85	3869	0	12
85	3870	0	12
85	3871	0	12
85	3872	0	12
85	3873	0	12
85	3874	0	12
85	3875	0	12
85	3876	0	12
85	3877	0	12
85	3878	0	12
85	3879	0	12
85	3880	0	12
85	3881	0	12
85	3882	0	12
85	3883	0	12
85	3884	0	12
85	3885	0	12
85	3886	0	12
85	3887	0	12
85	3888	0	12
85	3889	0	12
85	3890	0	12
85	3891	0	12
85	3892	0	12
85	3893	0	12
85	3894	0	12
85	3895	0	12
85	3896	0	12
85	3897	0	12
85	3898	0	12
85	3899	0	12
85	3900	0	12
85	3901	0	12
85	3902	0	12
85	3903	0	12
85	3904	0	12
85	3905	0	12
85	3906	0	12
85	3907	0	12
85	3908	0	12
85	3909	0	12
85	3910	0	12
85	3911	0	12
85	3912	0	12
85	3913	0	12
85	3914	0	12
85	3915	0	12
85	3916	0	12
85	3917	0	12
85	3918	0	12
85	3919	0	12
85	3920	0	12
85	3921	0	12
85	3922	0	12
85	3923	0	12
85	3924	0	12
85	3925	0	12
85	3926	0	12
85	3927	0	12
85	3928	0	12
85	3929	0	12
85	3930	0	12
85	3931	0	12
85	3932	0	12
85	3933	0	12
85	3934	0	12
85	3935	0	12
85	3936	0	12
85	3937	0	12
85	3938	0	12
85	3939	0	12
85	3940	0	12
85	3941	0	12
85	3942	0	12
85	3943	0	12
85	3944	0	12
85	3945	0	12
85	3946	0	12
85	3947	0	12
85	3948	0	12
85	3949	0	12
85	3950	0	12
85	3951	0	12
85	3952	0	12
85	3953	0	12
85	3954	0	12
85	3955	0	12
85	3956	0	12
85	3957	0	12
85	3958	0	12
85	3959	0	12
85	3960	0	12
85	3961	0	12
85	3962	0	12
85	3963	0	12
85	3964	0	12
85	3965	0	12
85	3966	0	12
85	3967	0	12
85	3968	0	12
85	3969	0	12
85	3970	0	12
85	3971	0	12
85	3972	0	12
85	3973	0	12
85	3974	0	12
85	3975	0	12
85	3976	0	12
86	3257	0	16
86	3258	0	16
86	3259	0	16
86	3260	0	16
86	3261	0	16
86	3262	0	16
86	3263	0	16
86	3264	0	16
86	3265	0	16
86	3266	0	16
86	3267	0	16
86	3268	0	16
86	3269	0	16
86	3270	0	16
86	3271	0	16
86	3272	0	16
86	3273	0	16
86	3274	0	16
86	3275	0	16
86	3276	0	16
86	3277	0	16
86	3278	0	16
86	3279	0	16
86	3280	0	16
86	3281	0	16
86	3282	0	16
86	3283	0	16
86	3284	0	16
86	3285	0	16
86	3286	0	16
86	3287	0	16
86	3288	0	16
86	3289	0	16
86	3290	0	16
86	3291	0	16
86	3292	0	16
86	3293	0	16
86	3294	0	16
86	3295	0	16
86	3296	0	16
86	3297	0	16
86	3298	0	16
86	3299	0	16
86	3300	0	16
86	3301	0	16
86	3302	0	16
86	3303	0	16
86	3304	0	16
86	3305	0	16
86	3306	0	16
86	3307	0	16
86	3308	0	16
86	3309	0	16
86	3310	0	16
86	3311	0	16
86	3312	0	16
86	3313	0	16
86	3314	0	16
86	3315	0	16
86	3316	0	16
86	3317	0	16
86	3318	0	16
86	3319	0	16
86	3320	0	16
86	3321	0	16
86	3322	0	16
86	3323	0	16
86	3324	0	16
86	3325	0	16
86	3326	0	16
86	3327	0	16
86	3328	0	16
86	3329	0	16
86	3330	0	16
86	3331	0	16
86	3332	0	16
86	3333	0	16
86	3334	0	16
86	3335	0	16
86	3336	0	16
86	3337	0	16
86	3338	0	16
86	3339	0	16
86	3340	0	16
86	3341	0	16
86	3342	0	16
86	3343	0	16
86	3344	0	16
86	3345	0	16
86	3346	0	16
86	3347	0	16
86	3348	0	16
86	3349	0	16
86	3350	0	16
86	3351	0	16
86	3352	0	16
86	3353	0	16
86	3354	0	16
86	3355	0	16
86	3356	0	16
86	3357	0	16
86	3358	0	16
86	3359	0	16
86	3360	0	16
86	3361	0	16
86	3362	0	16
86	3363	0	16
86	3364	0	16
86	3365	0	16
86	3366	0	16
86	3367	0	16
86	3368	0	16
86	3369	0	16
86	3370	0	16
86	3371	0	16
86	3372	0	16
86	3373	0	16
86	3374	0	16
86	3375	0	16
86	3376	0	16
86	3377	0	16
86	3378	0	16
86	3379	0	16
86	3380	0	16
86	3381	0	16
86	3382	0	16
86	3383	0	16
86	3384	0	16
86	3385	0	16
86	3386	0	16
86	3387	0	16
86	3388	0	16
86	3389	0	16
86	3390	0	16
86	3391	0	16
86	3392	0	16
86	3393	0	16
86	3394	0	16
86	3395	0	16
86	3396	0	16
86	3397	0	16
86	3398	0	16
86	3399	0	16
86	3400	0	16
86	3401	0	16
86	3402	0	16
86	3403	0	16
86	3404	0	16
86	3405	0	16
86	3406	0	16
86	3407	0	16
86	3408	0	16
86	3409	0	16
86	3410	0	16
86	3411	0	16
86	3412	0	16
86	3413	0	16
86	3414	0	16
86	3415	0	16
86	3416	0	16
86	3417	0	16
86	3418	0	16
86	3419	0	16
86	3420	0	16
86	3421	0	16
86	3422	0	16
86	3423	0	16
86	3424	0	16
86	3425	0	16
86	3426	0	16
86	3427	0	16
86	3428	0	16
86	3429	0	16
86	3430	0	16
86	3431	0	16
86	3432	0	16
86	3433	0	16
86	3434	0	16
86	3435	0	16
86	3436	0	16
86	3437	0	16
86	3438	0	16
86	3439	0	16
86	3440	0	16
86	3441	0	16
86	3442	0	16
86	3443	0	16
86	3444	0	16
86	3445	0	16
86	3446	0	16
86	3447	0	16
86	3448	0	16
86	3449	0	16
86	3450	0	16
86	3451	0	16
86	3452	0	16
86	3453	0	16
86	3454	0	16
86	3455	0	16
86	3456	0	16
86	3457	0	16
86	3458	0	16
86	3459	0	16
86	3460	0	16
86	3461	0	16
86	3462	0	16
86	3463	0	16
86	3464	0	16
86	3465	0	16
86	3466	0	16
86	3467	0	16
86	3468	0	16
86	3469	0	16
86	3470	0	16
86	3471	0	16
86	3472	0	16
86	3473	0	16
86	3474	0	16
86	3475	0	16
86	3476	0	16
86	3477	0	16
86	3478	0	16
86	3479	0	16
86	3480	0	16
86	3481	0	16
86	3482	0	16
86	3483	0	16
86	3484	0	16
86	3485	0	16
86	3486	0	16
86	3487	0	16
86	3488	0	16
86	3489	0	16
86	3490	0	16
86	3491	0	16
86	3492	0	16
86	3493	0	16
86	3494	0	16
86	3495	0	16
86	3496	0	16
86	3497	0	16
86	3498	0	16
86	3499	0	16
86	3500	0	16
86	3501	0	16
86	3502	0	16
86	3503	0	16
86	3504	0	16
86	3505	0	16
86	3506	0	16
86	3507	0	16
86	3508	0	16
86	3509	0	16
86	3510	0	16
86	3511	0	16
86	3512	0	16
86	3513	0	16
86	3514	0	16
86	3515	0	16
86	3516	0	16
86	3517	0	16
86	3518	0	16
86	3519	0	16
86	3520	0	16
86	3521	0	16
86	3522	0	16
86	3523	0	16
86	3524	0	16
86	3525	0	16
86	3526	0	16
86	3527	0	16
86	3528	0	16
86	3529	0	16
86	3530	0	16
86	3531	0	16
86	3532	0	16
86	3533	0	16
86	3534	0	16
86	3535	0	16
86	3536	0	16
86	3537	0	16
86	3538	0	16
86	3539	0	16
86	3540	0	16
86	3541	0	16
86	3542	0	16
86	3543	0	16
86	3544	0	16
86	3545	0	16
86	3546	0	16
86	3547	0	16
86	3548	0	16
86	3549	0	16
86	3550	0	16
86	3551	0	16
86	3552	0	16
86	3553	0	16
86	3554	0	16
86	3555	0	16
86	3556	0	16
86	3557	0	16
86	3558	0	16
86	3559	0	16
86	3560	0	16
86	3561	0	16
86	3562	0	16
86	3563	0	16
86	3564	0	16
86	3565	0	16
86	3566	0	16
86	3567	0	16
86	3568	0	16
86	3569	0	16
86	3570	0	16
86	3571	0	16
86	3572	0	16
86	3573	0	16
86	3574	0	16
86	3575	0	16
86	3576	0	16
86	3577	0	16
86	3578	0	16
86	3579	0	16
86	3580	0	16
86	3581	0	16
86	3582	0	16
86	3583	0	16
86	3584	0	16
86	3585	0	16
86	3586	0	16
86	3587	0	16
86	3588	0	16
86	3589	0	16
86	3590	0	16
86	3591	0	16
86	3592	0	16
86	3593	0	16
86	3594	0	16
86	3595	0	16
86	3596	0	16
86	3597	0	16
86	3598	0	16
86	3599	0	16
86	3600	0	16
86	3601	0	16
86	3602	0	16
86	3603	0	16
86	3604	0	16
86	3605	0	16
86	3606	0	16
86	3607	0	16
86	3608	0	16
86	3609	0	16
86	3610	0	16
86	3611	0	16
86	3612	0	16
86	3613	0	16
86	3614	0	16
86	3615	0	16
86	3616	0	16
86	3617	0	16
86	3618	0	16
86	3619	0	16
86	3620	0	16
86	3621	0	16
86	3622	0	16
86	3623	0	16
86	3624	0	16
86	3625	0	16
86	3626	0	16
86	3627	0	16
86	3628	0	16
86	3629	0	16
86	3630	0	16
86	3631	0	16
86	3632	0	16
86	3633	0	16
86	3634	0	16
86	3635	0	16
86	3636	0	16
86	3637	0	16
86	3638	0	16
86	3639	0	16
86	3640	0	16
86	3641	0	16
86	3642	0	16
86	3643	0	16
86	3644	0	16
86	3645	0	16
86	3646	0	16
86	3647	0	16
86	3648	0	16
86	3649	0	16
86	3650	0	16
86	3651	0	16
86	3652	0	16
86	3653	0	16
86	3654	0	16
86	3655	0	16
86	3656	0	16
86	3657	0	16
86	3658	0	16
86	3659	0	16
86	3660	0	16
86	3661	0	16
86	3662	0	16
86	3663	0	16
86	3664	0	16
86	3665	0	16
86	3666	0	16
86	3667	0	16
86	3668	0	16
86	3669	0	16
86	3670	0	16
86	3671	0	16
86	3672	0	16
86	3673	0	16
86	3674	0	16
86	3675	0	16
86	3676	0	16
86	3677	0	16
86	3678	0	16
86	3679	0	16
86	3680	0	16
86	3681	0	16
86	3682	0	16
86	3683	0	16
86	3684	0	16
86	3685	0	16
86	3686	0	16
86	3687	0	16
86	3688	0	16
86	3689	0	16
86	3690	0	16
86	3691	0	16
86	3692	0	16
86	3693	0	16
86	3694	0	16
86	3695	0	16
86	3696	0	16
86	3697	0	16
86	3698	0	16
86	3699	0	16
86	3700	0	16
86	3701	0	16
86	3702	0	16
86	3703	0	16
86	3704	0	16
86	3705	0	16
86	3706	0	16
86	3707	0	16
86	3708	0	16
86	3709	0	16
86	3710	0	16
86	3711	0	16
86	3712	0	16
86	3713	0	16
86	3714	0	16
86	3715	0	16
86	3716	0	16
86	3717	0	16
86	3718	0	16
86	3719	0	16
86	3720	0	16
86	3721	0	16
86	3722	0	16
86	3723	0	16
86	3724	0	16
86	3725	0	16
86	3726	0	16
86	3727	0	16
86	3728	0	16
86	3729	0	16
86	3730	0	16
86	3731	0	16
86	3732	0	16
86	3733	0	16
86	3734	0	16
86	3735	0	16
86	3736	0	16
86	3737	0	16
86	3738	0	16
86	3739	0	16
86	3740	0	16
86	3741	0	16
86	3742	0	16
86	3743	0	16
86	3744	0	16
86	3745	0	16
86	3746	0	16
86	3747	0	16
86	3748	0	16
86	3749	0	16
86	3750	0	16
86	3751	0	16
86	3752	0	16
86	3753	0	16
86	3754	0	16
86	3755	0	16
86	3756	0	16
86	3757	0	16
86	3758	0	16
86	3759	0	16
86	3760	0	16
86	3761	0	16
86	3762	0	16
86	3763	0	16
86	3764	0	16
86	3765	0	16
86	3766	0	16
86	3767	0	16
86	3768	0	16
86	3769	0	16
86	3770	0	16
86	3771	0	16
86	3772	0	16
86	3773	0	16
86	3774	0	16
86	3775	0	16
86	3776	0	16
86	3777	0	16
86	3778	0	16
86	3779	0	16
86	3780	0	16
86	3781	0	16
86	3782	0	16
86	3783	0	16
86	3784	0	16
86	3785	0	16
86	3786	0	16
86	3787	0	16
86	3788	0	16
86	3789	0	16
86	3790	0	16
86	3791	0	16
86	3792	0	16
86	3793	0	16
86	3794	0	16
86	3795	0	16
86	3796	0	16
86	3797	0	16
86	3798	0	16
86	3799	0	16
86	3800	0	16
86	3801	0	16
86	3802	0	16
86	3803	0	16
86	3804	0	16
86	3805	0	16
86	3806	0	16
86	3807	0	16
86	3808	0	16
86	3809	0	16
86	3810	0	16
86	3811	0	16
86	3812	0	16
86	3813	0	16
86	3814	0	16
86	3815	0	16
86	3816	0	16
86	3817	0	16
86	3818	0	16
86	3819	0	16
86	3820	0	16
86	3821	0	16
86	3822	0	16
86	3823	0	16
86	3824	0	16
86	3825	0	16
86	3826	0	16
86	3827	0	16
86	3828	0	16
86	3829	0	16
86	3830	0	16
86	3831	0	16
86	3832	0	16
86	3833	0	16
86	3834	0	16
86	3835	0	16
86	3836	0	16
86	3837	0	16
86	3838	0	16
86	3839	0	16
86	3840	0	16
86	3841	0	16
86	3842	0	16
86	3843	0	16
86	3844	0	16
86	3845	0	16
86	3846	0	16
86	3847	0	16
86	3848	0	16
86	3849	0	16
86	3850	0	16
86	3851	0	16
86	3852	0	16
86	3853	0	16
86	3854	0	16
86	3855	0	16
86	3856	0	16
86	3857	0	16
86	3858	0	16
86	3859	0	16
86	3860	0	16
86	3861	0	16
86	3862	0	16
86	3863	0	16
86	3864	0	16
86	3865	0	16
86	3866	0	16
86	3867	0	16
86	3868	0	16
86	3869	0	16
86	3870	0	16
86	3871	0	16
86	3872	0	16
86	3873	0	16
86	3874	0	16
86	3875	0	16
86	3876	0	16
86	3877	0	16
86	3878	0	16
86	3879	0	16
86	3880	0	16
86	3881	0	16
86	3882	0	16
86	3883	0	16
86	3884	0	16
86	3885	0	16
86	3886	0	16
86	3887	0	16
86	3888	0	16
86	3889	0	16
86	3890	0	16
86	3891	0	16
86	3892	0	16
86	3893	0	16
86	3894	0	16
86	3895	0	16
86	3896	0	16
86	3897	0	16
86	3898	0	16
86	3899	0	16
86	3900	0	16
86	3901	0	16
86	3902	0	16
86	3903	0	16
86	3904	0	16
86	3905	0	16
86	3906	0	16
86	3907	0	16
86	3908	0	16
86	3909	0	16
86	3910	0	16
86	3911	0	16
86	3912	0	16
86	3913	0	16
86	3914	0	16
86	3915	0	16
86	3916	0	16
86	3917	0	16
86	3918	0	16
86	3919	0	16
86	3920	0	16
86	3921	0	16
86	3922	0	16
86	3923	0	16
86	3924	0	16
86	3925	0	16
86	3926	0	16
86	3927	0	16
86	3928	0	16
86	3929	0	16
86	3930	0	16
86	3931	0	16
86	3932	0	16
86	3933	0	16
86	3934	0	16
86	3935	0	16
86	3936	0	16
86	3937	0	16
86	3938	0	16
86	3939	0	16
86	3940	0	16
86	3941	0	16
86	3942	0	16
86	3943	0	16
86	3944	0	16
86	3945	0	16
86	3946	0	16
86	3947	0	16
86	3948	0	16
86	3949	0	16
86	3950	0	16
86	3951	0	16
86	3952	0	16
86	3953	0	16
86	3954	0	16
86	3955	0	16
86	3956	0	16
86	3957	0	16
86	3958	0	16
86	3959	0	16
86	3960	0	16
86	3961	0	16
86	3962	0	16
86	3963	0	16
86	3964	0	16
86	3965	0	16
86	3966	0	16
86	3967	0	16
86	3968	0	16
86	3969	0	16
86	3970	0	16
86	3971	0	16
86	3972	0	16
86	3973	0	16
86	3974	0	16
86	3975	0	16
86	3976	0	16
87	3257	0	8
87	3258	0	8
87	3259	0	8
87	3260	0	8
87	3261	0	8
87	3262	0	8
87	3263	0	8
87	3264	0	8
87	3265	0	8
87	3266	0	8
87	3267	0	8
87	3268	0	8
87	3269	0	8
87	3270	0	8
87	3271	0	8
87	3272	0	8
87	3273	0	8
87	3274	0	8
87	3275	0	8
87	3276	0	8
87	3277	0	8
87	3278	0	8
87	3279	0	8
87	3280	0	8
87	3281	0	8
87	3282	0	8
87	3283	0	8
87	3284	0	8
87	3285	0	8
87	3286	0	8
87	3287	0	8
87	3288	0	8
87	3289	0	8
87	3290	0	8
87	3291	0	8
87	3292	0	8
87	3293	0	8
87	3294	0	8
87	3295	0	8
87	3296	0	8
87	3297	0	8
87	3298	0	8
87	3299	0	8
87	3300	0	8
87	3301	0	8
87	3302	0	8
87	3303	0	8
87	3304	0	8
87	3305	0	8
87	3306	0	8
87	3307	0	8
87	3308	0	8
87	3309	0	8
87	3310	0	8
87	3311	0	8
87	3312	0	8
87	3313	0	8
87	3314	0	8
87	3315	0	8
87	3316	0	8
87	3317	0	8
87	3318	0	8
87	3319	0	8
87	3320	0	8
87	3321	0	8
87	3322	0	8
87	3323	0	8
87	3324	0	8
87	3325	0	8
87	3326	0	8
87	3327	0	8
87	3328	0	8
87	3329	0	8
87	3330	0	8
87	3331	0	8
87	3332	0	8
87	3333	0	8
87	3334	0	8
87	3335	0	8
87	3336	0	8
87	3337	0	8
87	3338	0	8
87	3339	0	8
87	3340	0	8
87	3341	0	8
87	3342	0	8
87	3343	0	8
87	3344	0	8
87	3345	0	8
87	3346	0	8
87	3347	0	8
87	3348	0	8
87	3349	0	8
87	3350	0	8
87	3351	0	8
87	3352	0	8
87	3353	0	8
87	3354	0	8
87	3355	0	8
87	3356	0	8
87	3357	0	8
87	3358	0	8
87	3359	0	8
87	3360	0	8
87	3361	0	8
87	3362	0	8
87	3363	0	8
87	3364	0	8
87	3365	0	8
87	3366	0	8
87	3367	0	8
87	3368	0	8
87	3369	0	8
87	3370	0	8
87	3371	0	8
87	3372	0	8
87	3373	0	8
87	3374	0	8
87	3375	0	8
87	3376	0	8
87	3377	0	8
87	3378	0	8
87	3379	0	8
87	3380	0	8
87	3381	0	8
87	3382	0	8
87	3383	0	8
87	3384	0	8
87	3385	0	8
87	3386	0	8
87	3387	0	8
87	3388	0	8
87	3389	0	8
87	3390	0	8
87	3391	0	8
87	3392	0	8
87	3393	0	8
87	3394	0	8
87	3395	0	8
87	3396	0	8
87	3397	0	8
87	3398	0	8
87	3399	0	8
87	3400	0	8
87	3401	0	8
87	3402	0	8
87	3403	0	8
87	3404	0	8
87	3405	0	8
87	3406	0	8
87	3407	0	8
87	3408	0	8
87	3409	0	8
87	3410	0	8
87	3411	0	8
87	3412	0	8
87	3413	0	8
87	3414	0	8
87	3415	0	8
87	3416	0	8
87	3417	0	8
87	3418	0	8
87	3419	0	8
87	3420	0	8
87	3421	0	8
87	3422	0	8
87	3423	0	8
87	3424	0	8
87	3425	0	8
87	3426	0	8
87	3427	0	8
87	3428	0	8
87	3429	0	8
87	3430	0	8
87	3431	0	8
87	3432	0	8
87	3433	0	8
87	3434	0	8
87	3435	0	8
87	3436	0	8
87	3437	0	8
87	3438	0	8
87	3439	0	8
87	3440	0	8
87	3441	0	8
87	3442	0	8
87	3443	0	8
87	3444	0	8
87	3445	0	8
87	3446	0	8
87	3447	0	8
87	3448	0	8
87	3449	0	8
87	3450	0	8
87	3451	0	8
87	3452	0	8
87	3453	0	8
87	3454	0	8
87	3455	0	8
87	3456	0	8
87	3457	0	8
87	3458	0	8
87	3459	0	8
87	3460	0	8
87	3461	0	8
87	3462	0	8
87	3463	0	8
87	3464	0	8
87	3465	0	8
87	3466	0	8
87	3467	0	8
87	3468	0	8
87	3469	0	8
87	3470	0	8
87	3471	0	8
87	3472	0	8
87	3473	0	8
87	3474	0	8
87	3475	0	8
87	3476	0	8
87	3477	0	8
87	3478	0	8
87	3479	0	8
87	3480	0	8
87	3481	0	8
87	3482	0	8
87	3483	0	8
87	3484	0	8
87	3485	0	8
87	3486	0	8
87	3487	0	8
87	3488	0	8
87	3489	0	8
87	3490	0	8
87	3491	0	8
87	3492	0	8
87	3493	0	8
87	3494	0	8
87	3495	0	8
87	3496	0	8
87	3497	0	8
87	3498	0	8
87	3499	0	8
87	3500	0	8
87	3501	0	8
87	3502	0	8
87	3503	0	8
87	3504	0	8
87	3505	0	8
87	3506	0	8
87	3507	0	8
87	3508	0	8
87	3509	0	8
87	3510	0	8
87	3511	0	8
87	3512	0	8
87	3513	0	8
87	3514	0	8
87	3515	0	8
87	3516	0	8
87	3517	0	8
87	3518	0	8
87	3519	0	8
87	3520	0	8
87	3521	0	8
87	3522	0	8
87	3523	0	8
87	3524	0	8
87	3525	0	8
87	3526	0	8
87	3527	0	8
87	3528	0	8
87	3529	0	8
87	3530	0	8
87	3531	0	8
87	3532	0	8
87	3533	0	8
87	3534	0	8
87	3535	0	8
87	3536	0	8
87	3537	0	8
87	3538	0	8
87	3539	0	8
87	3540	0	8
87	3541	0	8
87	3542	0	8
87	3543	0	8
87	3544	0	8
87	3545	0	8
87	3546	0	8
87	3547	0	8
87	3548	0	8
87	3549	0	8
87	3550	0	8
87	3551	0	8
87	3552	0	8
87	3553	0	8
87	3554	0	8
87	3555	0	8
87	3556	0	8
87	3557	0	8
87	3558	0	8
87	3559	0	8
87	3560	0	8
87	3561	0	8
87	3562	0	8
87	3563	0	8
87	3564	0	8
87	3565	0	8
87	3566	0	8
87	3567	0	8
87	3568	0	8
87	3569	0	8
87	3570	0	8
87	3571	0	8
87	3572	0	8
87	3573	0	8
87	3574	0	8
87	3575	0	8
87	3576	0	8
87	3577	0	8
87	3578	0	8
87	3579	0	8
87	3580	0	8
87	3581	0	8
87	3582	0	8
87	3583	0	8
87	3584	0	8
87	3585	0	8
87	3586	0	8
87	3587	0	8
87	3588	0	8
87	3589	0	8
87	3590	0	8
87	3591	0	8
87	3592	0	8
87	3593	0	8
87	3594	0	8
87	3595	0	8
87	3596	0	8
87	3597	0	8
87	3598	0	8
87	3599	0	8
87	3600	0	8
87	3601	0	8
87	3602	0	8
87	3603	0	8
87	3604	0	8
87	3605	0	8
87	3606	0	8
87	3607	0	8
87	3608	0	8
87	3609	0	8
87	3610	0	8
87	3611	0	8
87	3612	0	8
87	3613	0	8
87	3614	0	8
87	3615	0	8
87	3616	0	8
87	3617	0	8
87	3618	0	8
87	3619	0	8
87	3620	0	8
87	3621	0	8
87	3622	0	8
87	3623	0	8
87	3624	0	8
87	3625	0	8
87	3626	0	8
87	3627	0	8
87	3628	0	8
87	3629	0	8
87	3630	0	8
87	3631	0	8
87	3632	0	8
87	3633	0	8
87	3634	0	8
87	3635	0	8
87	3636	0	8
87	3637	0	8
87	3638	0	8
87	3639	0	8
87	3640	0	8
87	3641	0	8
87	3642	0	8
87	3643	0	8
87	3644	0	8
87	3645	0	8
87	3646	0	8
87	3647	0	8
87	3648	0	8
87	3649	0	8
87	3650	0	8
87	3651	0	8
87	3652	0	8
87	3653	0	8
87	3654	0	8
87	3655	0	8
87	3656	0	8
87	3657	0	8
87	3658	0	8
87	3659	0	8
87	3660	0	8
87	3661	0	8
87	3662	0	8
87	3663	0	8
87	3664	0	8
87	3665	0	8
87	3666	0	8
87	3667	0	8
87	3668	0	8
87	3669	0	8
87	3670	0	8
87	3671	0	8
87	3672	0	8
87	3673	0	8
87	3674	0	8
87	3675	0	8
87	3676	0	8
87	3677	0	8
87	3678	0	8
87	3679	0	8
87	3680	0	8
87	3681	0	8
87	3682	0	8
87	3683	0	8
87	3684	0	8
87	3685	0	8
87	3686	0	8
87	3687	0	8
87	3688	0	8
87	3689	0	8
87	3690	0	8
87	3691	0	8
87	3692	0	8
87	3693	0	8
87	3694	0	8
87	3695	0	8
87	3696	0	8
87	3697	0	8
87	3698	0	8
87	3699	0	8
87	3700	0	8
87	3701	0	8
87	3702	0	8
87	3703	0	8
87	3704	0	8
87	3705	0	8
87	3706	0	8
87	3707	0	8
87	3708	0	8
87	3709	0	8
87	3710	0	8
87	3711	0	8
87	3712	0	8
87	3713	0	8
87	3714	0	8
87	3715	0	8
87	3716	0	8
87	3717	0	8
87	3718	0	8
87	3719	0	8
87	3720	0	8
87	3721	0	8
87	3722	0	8
87	3723	0	8
87	3724	0	8
87	3725	0	8
87	3726	0	8
87	3727	0	8
87	3728	0	8
87	3729	0	8
87	3730	0	8
87	3731	0	8
87	3732	0	8
87	3733	0	8
87	3734	0	8
87	3735	0	8
87	3736	0	8
87	3737	0	8
87	3738	0	8
87	3739	0	8
87	3740	0	8
87	3741	0	8
87	3742	0	8
87	3743	0	8
87	3744	0	8
87	3745	0	8
87	3746	0	8
87	3747	0	8
87	3748	0	8
87	3749	0	8
87	3750	0	8
87	3751	0	8
87	3752	0	8
87	3753	0	8
87	3754	0	8
87	3755	0	8
87	3756	0	8
87	3757	0	8
87	3758	0	8
87	3759	0	8
87	3760	0	8
87	3761	0	8
87	3762	0	8
87	3763	0	8
87	3764	0	8
87	3765	0	8
87	3766	0	8
87	3767	0	8
87	3768	0	8
87	3769	0	8
87	3770	0	8
87	3771	0	8
87	3772	0	8
87	3773	0	8
87	3774	0	8
87	3775	0	8
87	3776	0	8
87	3777	0	8
87	3778	0	8
87	3779	0	8
87	3780	0	8
87	3781	0	8
87	3782	0	8
87	3783	0	8
87	3784	0	8
87	3785	0	8
87	3786	0	8
87	3787	0	8
87	3788	0	8
87	3789	0	8
87	3790	0	8
87	3791	0	8
87	3792	0	8
87	3793	0	8
87	3794	0	8
87	3795	0	8
87	3796	0	8
87	3797	0	8
87	3798	0	8
87	3799	0	8
87	3800	0	8
87	3801	0	8
87	3802	0	8
87	3803	0	8
87	3804	0	8
87	3805	0	8
87	3806	0	8
87	3807	0	8
87	3808	0	8
87	3809	0	8
87	3810	0	8
87	3811	0	8
87	3812	0	8
87	3813	0	8
87	3814	0	8
87	3815	0	8
87	3816	0	8
87	3817	0	8
87	3818	0	8
87	3819	0	8
87	3820	0	8
87	3821	0	8
87	3822	0	8
87	3823	0	8
87	3824	0	8
87	3825	0	8
87	3826	0	8
87	3827	0	8
87	3828	0	8
87	3829	0	8
87	3830	0	8
87	3831	0	8
87	3832	0	8
87	3833	0	8
87	3834	0	8
87	3835	0	8
87	3836	0	8
87	3837	0	8
87	3838	0	8
87	3839	0	8
87	3840	0	8
87	3841	0	8
87	3842	0	8
87	3843	0	8
87	3844	0	8
87	3845	0	8
87	3846	0	8
87	3847	0	8
87	3848	0	8
87	3849	0	8
87	3850	0	8
87	3851	0	8
87	3852	0	8
87	3853	0	8
87	3854	0	8
87	3855	0	8
87	3856	0	8
87	3857	0	8
87	3858	0	8
87	3859	0	8
87	3860	0	8
87	3861	0	8
87	3862	0	8
87	3863	0	8
87	3864	0	8
87	3865	0	8
87	3866	0	8
87	3867	0	8
87	3868	0	8
87	3869	0	8
87	3870	0	8
87	3871	0	8
87	3872	0	8
87	3873	0	8
87	3874	0	8
87	3875	0	8
87	3876	0	8
87	3877	0	8
87	3878	0	8
87	3879	0	8
87	3880	0	8
87	3881	0	8
87	3882	0	8
87	3883	0	8
87	3884	0	8
87	3885	0	8
87	3886	0	8
87	3887	0	8
87	3888	0	8
87	3889	0	8
87	3890	0	8
87	3891	0	8
87	3892	0	8
87	3893	0	8
87	3894	0	8
87	3895	0	8
87	3896	0	8
87	3897	0	8
87	3898	0	8
87	3899	0	8
87	3900	0	8
87	3901	0	8
87	3902	0	8
87	3903	0	8
87	3904	0	8
87	3905	0	8
87	3906	0	8
87	3907	0	8
87	3908	0	8
87	3909	0	8
87	3910	0	8
87	3911	0	8
87	3912	0	8
87	3913	0	8
87	3914	0	8
87	3915	0	8
87	3916	0	8
87	3917	0	8
87	3918	0	8
87	3919	0	8
87	3920	0	8
87	3921	0	8
87	3922	0	8
87	3923	0	8
87	3924	0	8
87	3925	0	8
87	3926	0	8
87	3927	0	8
87	3928	0	8
87	3929	0	8
87	3930	0	8
87	3931	0	8
87	3932	0	8
87	3933	0	8
87	3934	0	8
87	3935	0	8
87	3936	0	8
87	3937	0	8
87	3938	0	8
87	3939	0	8
87	3940	0	8
87	3941	0	8
87	3942	0	8
87	3943	0	8
87	3944	0	8
87	3945	0	8
87	3946	0	8
87	3947	0	8
87	3948	0	8
87	3949	0	8
87	3950	0	8
87	3951	0	8
87	3952	0	8
87	3953	0	8
87	3954	0	8
87	3955	0	8
87	3956	0	8
87	3957	0	8
87	3958	0	8
87	3959	0	8
87	3960	0	8
87	3961	0	8
87	3962	0	8
87	3963	0	8
87	3964	0	8
87	3965	0	8
87	3966	0	8
87	3967	0	8
87	3968	0	8
87	3969	0	8
87	3970	0	8
87	3971	0	8
87	3972	0	8
87	3973	0	8
87	3974	0	8
87	3975	0	8
87	3976	0	8
88	3257	0	19
88	3258	0	19
88	3259	0	19
88	3260	0	19
88	3261	0	19
88	3262	0	19
88	3263	0	19
88	3264	0	19
88	3265	0	19
88	3266	0	19
88	3267	0	19
88	3268	0	19
88	3269	0	19
88	3270	0	19
88	3271	0	19
88	3272	0	19
88	3273	0	19
88	3274	0	19
88	3275	0	19
88	3276	0	19
88	3277	0	19
88	3278	0	19
88	3279	0	19
88	3280	0	19
88	3281	0	19
88	3282	0	19
88	3283	0	19
88	3284	0	19
88	3285	0	19
88	3286	0	19
88	3287	0	19
88	3288	0	19
88	3289	0	19
88	3290	0	19
88	3291	0	19
88	3292	0	19
88	3293	0	19
88	3294	0	19
88	3295	0	19
88	3296	0	19
88	3297	0	19
88	3298	0	19
88	3299	0	19
88	3300	0	19
88	3301	0	19
88	3302	0	19
88	3303	0	19
88	3304	0	19
88	3305	0	19
88	3306	0	19
88	3307	0	19
88	3308	0	19
88	3309	0	19
88	3310	0	19
88	3311	0	19
88	3312	0	19
88	3313	0	19
88	3314	0	19
88	3315	0	19
88	3316	0	19
88	3317	0	19
88	3318	0	19
88	3319	0	19
88	3320	0	19
88	3321	0	19
88	3322	0	19
88	3323	0	19
88	3324	0	19
88	3325	0	19
88	3326	0	19
88	3327	0	19
88	3328	0	19
88	3329	0	19
88	3330	0	19
88	3331	0	19
88	3332	0	19
88	3333	0	19
88	3334	0	19
88	3335	0	19
88	3336	0	19
88	3337	0	19
88	3338	0	19
88	3339	0	19
88	3340	0	19
88	3341	0	19
88	3342	0	19
88	3343	0	19
88	3344	0	19
88	3345	0	19
88	3346	0	19
88	3347	0	19
88	3348	0	19
88	3349	0	19
88	3350	0	19
88	3351	0	19
88	3352	0	19
88	3353	0	19
88	3354	0	19
88	3355	0	19
88	3356	0	19
88	3357	0	19
88	3358	0	19
88	3359	0	19
88	3360	0	19
88	3361	0	19
88	3362	0	19
88	3363	0	19
88	3364	0	19
88	3365	0	19
88	3366	0	19
88	3367	0	19
88	3368	0	19
88	3369	0	19
88	3370	0	19
88	3371	0	19
88	3372	0	19
88	3373	0	19
88	3374	0	19
88	3375	0	19
88	3376	0	19
88	3377	0	19
88	3378	0	19
88	3379	0	19
88	3380	0	19
88	3381	0	19
88	3382	0	19
88	3383	0	19
88	3384	0	19
88	3385	0	19
88	3386	0	19
88	3387	0	19
88	3388	0	19
88	3389	0	19
88	3390	0	19
88	3391	0	19
88	3392	0	19
88	3393	0	19
88	3394	0	19
88	3395	0	19
88	3396	0	19
88	3397	0	19
88	3398	0	19
88	3399	0	19
88	3400	0	19
88	3401	0	19
88	3402	0	19
88	3403	0	19
88	3404	0	19
88	3405	0	19
88	3406	0	19
88	3407	0	19
88	3408	0	19
88	3409	0	19
88	3410	0	19
88	3411	0	19
88	3412	0	19
88	3413	0	19
88	3414	0	19
88	3415	0	19
88	3416	0	19
88	3417	0	19
88	3418	0	19
88	3419	0	19
88	3420	0	19
88	3421	0	19
88	3422	0	19
88	3423	0	19
88	3424	0	19
88	3425	0	19
88	3426	0	19
88	3427	0	19
88	3428	0	19
88	3429	0	19
88	3430	0	19
88	3431	0	19
88	3432	0	19
88	3433	0	19
88	3434	0	19
88	3435	0	19
88	3436	0	19
88	3437	0	19
88	3438	0	19
88	3439	0	19
88	3440	0	19
88	3441	0	19
88	3442	0	19
88	3443	0	19
88	3444	0	19
88	3445	0	19
88	3446	0	19
88	3447	0	19
88	3448	0	19
88	3449	0	19
88	3450	0	19
88	3451	0	19
88	3452	0	19
88	3453	0	19
88	3454	0	19
88	3455	0	19
88	3456	0	19
88	3457	0	19
88	3458	0	19
88	3459	0	19
88	3460	0	19
88	3461	0	19
88	3462	0	19
88	3463	0	19
88	3464	0	19
88	3465	0	19
88	3466	0	19
88	3467	0	19
88	3468	0	19
88	3469	0	19
88	3470	0	19
88	3471	0	19
88	3472	0	19
88	3473	0	19
88	3474	0	19
88	3475	0	19
88	3476	0	19
88	3477	0	19
88	3478	0	19
88	3479	0	19
88	3480	0	19
88	3481	0	19
88	3482	0	19
88	3483	0	19
88	3484	0	19
88	3485	0	19
88	3486	0	19
88	3487	0	19
88	3488	0	19
88	3489	0	19
88	3490	0	19
88	3491	0	19
88	3492	0	19
88	3493	0	19
88	3494	0	19
88	3495	0	19
88	3496	0	19
88	3497	0	19
88	3498	0	19
88	3499	0	19
88	3500	0	19
88	3501	0	19
88	3502	0	19
88	3503	0	19
88	3504	0	19
88	3505	0	19
88	3506	0	19
88	3507	0	19
88	3508	0	19
88	3509	0	19
88	3510	0	19
88	3511	0	19
88	3512	0	19
88	3513	0	19
88	3514	0	19
88	3515	0	19
88	3516	0	19
88	3517	0	19
88	3518	0	19
88	3519	0	19
88	3520	0	19
88	3521	0	19
88	3522	0	19
88	3523	0	19
88	3524	0	19
88	3525	0	19
88	3526	0	19
88	3527	0	19
88	3528	0	19
88	3529	0	19
88	3530	0	19
88	3531	0	19
88	3532	0	19
88	3533	0	19
88	3534	0	19
88	3535	0	19
88	3536	0	19
88	3537	0	19
88	3538	0	19
88	3539	0	19
88	3540	0	19
88	3541	0	19
88	3542	0	19
88	3543	0	19
88	3544	0	19
88	3545	0	19
88	3546	0	19
88	3547	0	19
88	3548	0	19
88	3549	0	19
88	3550	0	19
88	3551	0	19
88	3552	0	19
88	3553	0	19
88	3554	0	19
88	3555	0	19
88	3556	0	19
88	3557	0	19
88	3558	0	19
88	3559	0	19
88	3560	0	19
88	3561	0	19
88	3562	0	19
88	3563	0	19
88	3564	0	19
88	3565	0	19
88	3566	0	19
88	3567	0	19
88	3568	0	19
88	3569	0	19
88	3570	0	19
88	3571	0	19
88	3572	0	19
88	3573	0	19
88	3574	0	19
88	3575	0	19
88	3576	0	19
88	3577	0	19
88	3578	0	19
88	3579	0	19
88	3580	0	19
88	3581	0	19
88	3582	0	19
88	3583	0	19
88	3584	0	19
88	3585	0	19
88	3586	0	19
88	3587	0	19
88	3588	0	19
88	3589	0	19
88	3590	0	19
88	3591	0	19
88	3592	0	19
88	3593	0	19
88	3594	0	19
88	3595	0	19
88	3596	0	19
88	3597	0	19
88	3598	0	19
88	3599	0	19
88	3600	0	19
88	3601	0	19
88	3602	0	19
88	3603	0	19
88	3604	0	19
88	3605	0	19
88	3606	0	19
88	3607	0	19
88	3608	0	19
88	3609	0	19
88	3610	0	19
88	3611	0	19
88	3612	0	19
88	3613	0	19
88	3614	0	19
88	3615	0	19
88	3616	0	19
88	3617	0	19
88	3618	0	19
88	3619	0	19
88	3620	0	19
88	3621	0	19
88	3622	0	19
88	3623	0	19
88	3624	0	19
88	3625	0	19
88	3626	0	19
88	3627	0	19
88	3628	0	19
88	3629	0	19
88	3630	0	19
88	3631	0	19
88	3632	0	19
88	3633	0	19
88	3634	0	19
88	3635	0	19
88	3636	0	19
88	3637	0	19
88	3638	0	19
88	3639	0	19
88	3640	0	19
88	3641	0	19
88	3642	0	19
88	3643	0	19
88	3644	0	19
88	3645	0	19
88	3646	0	19
88	3647	0	19
88	3648	0	19
88	3649	0	19
88	3650	0	19
88	3651	0	19
88	3652	0	19
88	3653	0	19
88	3654	0	19
88	3655	0	19
88	3656	0	19
88	3657	0	19
88	3658	0	19
88	3659	0	19
88	3660	0	19
88	3661	0	19
88	3662	0	19
88	3663	0	19
88	3664	0	19
88	3665	0	19
88	3666	0	19
88	3667	0	19
88	3668	0	19
88	3669	0	19
88	3670	0	19
88	3671	0	19
88	3672	0	19
88	3673	0	19
88	3674	0	19
88	3675	0	19
88	3676	0	19
88	3677	0	19
88	3678	0	19
88	3679	0	19
88	3680	0	19
88	3681	0	19
88	3682	0	19
88	3683	0	19
88	3684	0	19
88	3685	0	19
88	3686	0	19
88	3687	0	19
88	3688	0	19
88	3689	0	19
88	3690	0	19
88	3691	0	19
88	3692	0	19
88	3693	0	19
88	3694	0	19
88	3695	0	19
88	3696	0	19
88	3697	0	19
88	3698	0	19
88	3699	0	19
88	3700	0	19
88	3701	0	19
88	3702	0	19
88	3703	0	19
88	3704	0	19
88	3705	0	19
88	3706	0	19
88	3707	0	19
88	3708	0	19
88	3709	0	19
88	3710	0	19
88	3711	0	19
88	3712	0	19
88	3713	0	19
88	3714	0	19
88	3715	0	19
88	3716	0	19
88	3717	0	19
88	3718	0	19
88	3719	0	19
88	3720	0	19
88	3721	0	19
88	3722	0	19
88	3723	0	19
88	3724	0	19
88	3725	0	19
88	3726	0	19
88	3727	0	19
88	3728	0	19
88	3729	0	19
88	3730	0	19
88	3731	0	19
88	3732	0	19
88	3733	0	19
88	3734	0	19
88	3735	0	19
88	3736	0	19
88	3737	0	19
88	3738	0	19
88	3739	0	19
88	3740	0	19
88	3741	0	19
88	3742	0	19
88	3743	0	19
88	3744	0	19
88	3745	0	19
88	3746	0	19
88	3747	0	19
88	3748	0	19
88	3749	0	19
88	3750	0	19
88	3751	0	19
88	3752	0	19
88	3753	0	19
88	3754	0	19
88	3755	0	19
88	3756	0	19
88	3757	0	19
88	3758	0	19
88	3759	0	19
88	3760	0	19
88	3761	0	19
88	3762	0	19
88	3763	0	19
88	3764	0	19
88	3765	0	19
88	3766	0	19
88	3767	0	19
88	3768	0	19
88	3769	0	19
88	3770	0	19
88	3771	0	19
88	3772	0	19
88	3773	0	19
88	3774	0	19
88	3775	0	19
88	3776	0	19
88	3777	0	19
88	3778	0	19
88	3779	0	19
88	3780	0	19
88	3781	0	19
88	3782	0	19
88	3783	0	19
88	3784	0	19
88	3785	0	19
88	3786	0	19
88	3787	0	19
88	3788	0	19
88	3789	0	19
88	3790	0	19
88	3791	0	19
88	3792	0	19
88	3793	0	19
88	3794	0	19
88	3795	0	19
88	3796	0	19
88	3797	0	19
88	3798	0	19
88	3799	0	19
88	3800	0	19
88	3801	0	19
88	3802	0	19
88	3803	0	19
88	3804	0	19
88	3805	0	19
88	3806	0	19
88	3807	0	19
88	3808	0	19
88	3809	0	19
88	3810	0	19
88	3811	0	19
88	3812	0	19
88	3813	0	19
88	3814	0	19
88	3815	0	19
88	3816	0	19
88	3817	0	19
88	3818	0	19
88	3819	0	19
88	3820	0	19
88	3821	0	19
88	3822	0	19
88	3823	0	19
88	3824	0	19
88	3825	0	19
88	3826	0	19
88	3827	0	19
88	3828	0	19
88	3829	0	19
88	3830	0	19
88	3831	0	19
88	3832	0	19
88	3833	0	19
88	3834	0	19
88	3835	0	19
88	3836	0	19
88	3837	0	19
88	3838	0	19
88	3839	0	19
88	3840	0	19
88	3841	0	19
88	3842	0	19
88	3843	0	19
88	3844	0	19
88	3845	0	19
88	3846	0	19
88	3847	0	19
88	3848	0	19
88	3849	0	19
88	3850	0	19
88	3851	0	19
88	3852	0	19
88	3853	0	19
88	3854	0	19
88	3855	0	19
88	3856	0	19
88	3857	0	19
88	3858	0	19
88	3859	0	19
88	3860	0	19
88	3861	0	19
88	3862	0	19
88	3863	0	19
88	3864	0	19
88	3865	0	19
88	3866	0	19
88	3867	0	19
88	3868	0	19
88	3869	0	19
88	3870	0	19
88	3871	0	19
88	3872	0	19
88	3873	0	19
88	3874	0	19
88	3875	0	19
88	3876	0	19
88	3877	0	19
88	3878	0	19
88	3879	0	19
88	3880	0	19
88	3881	0	19
88	3882	0	19
88	3883	0	19
88	3884	0	19
88	3885	0	19
88	3886	0	19
88	3887	0	19
88	3888	0	19
88	3889	0	19
88	3890	0	19
88	3891	0	19
88	3892	0	19
88	3893	0	19
88	3894	0	19
88	3895	0	19
88	3896	0	19
88	3897	0	19
88	3898	0	19
88	3899	0	19
88	3900	0	19
88	3901	0	19
88	3902	0	19
88	3903	0	19
88	3904	0	19
88	3905	0	19
88	3906	0	19
88	3907	0	19
88	3908	0	19
88	3909	0	19
88	3910	0	19
88	3911	0	19
88	3912	0	19
88	3913	0	19
88	3914	0	19
88	3915	0	19
88	3916	0	19
88	3917	0	19
88	3918	0	19
88	3919	0	19
88	3920	0	19
88	3921	0	19
88	3922	0	19
88	3923	0	19
88	3924	0	19
88	3925	0	19
88	3926	0	19
88	3927	0	19
88	3928	0	19
88	3929	0	19
88	3930	0	19
88	3931	0	19
88	3932	0	19
88	3933	0	19
88	3934	0	19
88	3935	0	19
88	3936	0	19
88	3937	0	19
88	3938	0	19
88	3939	0	19
88	3940	0	19
88	3941	0	19
88	3942	0	19
88	3943	0	19
88	3944	0	19
88	3945	0	19
88	3946	0	19
88	3947	0	19
88	3948	0	19
88	3949	0	19
88	3950	0	19
88	3951	0	19
88	3952	0	19
88	3953	0	19
88	3954	0	19
88	3955	0	19
88	3956	0	19
88	3957	0	19
88	3958	0	19
88	3959	0	19
88	3960	0	19
88	3961	0	19
88	3962	0	19
88	3963	0	19
88	3964	0	19
88	3965	0	19
88	3966	0	19
88	3967	0	19
88	3968	0	19
88	3969	0	19
88	3970	0	19
88	3971	0	19
88	3972	0	19
88	3973	0	19
88	3974	0	19
88	3975	0	19
88	3976	0	19
89	3257	0	20
89	3258	0	20
89	3259	0	20
89	3260	0	20
89	3261	0	20
89	3262	0	20
89	3263	0	20
89	3264	0	20
89	3265	0	20
89	3266	0	20
89	3267	0	20
89	3268	0	20
89	3269	0	20
89	3270	0	20
89	3271	0	20
89	3272	0	20
89	3273	0	20
89	3274	0	20
89	3275	0	20
89	3276	0	20
89	3277	0	20
89	3278	0	20
89	3279	0	20
89	3280	0	20
89	3281	0	20
89	3282	0	20
89	3283	0	20
89	3284	0	20
89	3285	0	20
89	3286	0	20
89	3287	0	20
89	3288	0	20
89	3289	0	20
89	3290	0	20
89	3291	0	20
89	3292	0	20
89	3293	0	20
89	3294	0	20
89	3295	0	20
89	3296	0	20
89	3297	0	20
89	3298	0	20
89	3299	0	20
89	3300	0	20
89	3301	0	20
89	3302	0	20
89	3303	0	20
89	3304	0	20
89	3305	0	20
89	3306	0	20
89	3307	0	20
89	3308	0	20
89	3309	0	20
89	3310	0	20
89	3311	0	20
89	3312	0	20
89	3313	0	20
89	3314	0	20
89	3315	0	20
89	3316	0	20
89	3317	0	20
89	3318	0	20
89	3319	0	20
89	3320	0	20
89	3321	0	20
89	3322	0	20
89	3323	0	20
89	3324	0	20
89	3325	0	20
89	3326	0	20
89	3327	0	20
89	3328	0	20
89	3329	0	20
89	3330	0	20
89	3331	0	20
89	3332	0	20
89	3333	0	20
89	3334	0	20
89	3335	0	20
89	3336	0	20
89	3337	0	20
89	3338	0	20
89	3339	0	20
89	3340	0	20
89	3341	0	20
89	3342	0	20
89	3343	0	20
89	3344	0	20
89	3345	0	20
89	3346	0	20
89	3347	0	20
89	3348	0	20
89	3349	0	20
89	3350	0	20
89	3351	0	20
89	3352	0	20
89	3353	0	20
89	3354	0	20
89	3355	0	20
89	3356	0	20
89	3357	0	20
89	3358	0	20
89	3359	0	20
89	3360	0	20
89	3361	0	20
89	3362	0	20
89	3363	0	20
89	3364	0	20
89	3365	0	20
89	3366	0	20
89	3367	0	20
89	3368	0	20
89	3369	0	20
89	3370	0	20
89	3371	0	20
89	3372	0	20
89	3373	0	20
89	3374	0	20
89	3375	0	20
89	3376	0	20
89	3377	0	20
89	3378	0	20
89	3379	0	20
89	3380	0	20
89	3381	0	20
89	3382	0	20
89	3383	0	20
89	3384	0	20
89	3385	0	20
89	3386	0	20
89	3387	0	20
89	3388	0	20
89	3389	0	20
89	3390	0	20
89	3391	0	20
89	3392	0	20
89	3393	0	20
89	3394	0	20
89	3395	0	20
89	3396	0	20
89	3397	0	20
89	3398	0	20
89	3399	0	20
89	3400	0	20
89	3401	0	20
89	3402	0	20
89	3403	0	20
89	3404	0	20
89	3405	0	20
89	3406	0	20
89	3407	0	20
89	3408	0	20
89	3409	0	20
89	3410	0	20
89	3411	0	20
89	3412	0	20
89	3413	0	20
89	3414	0	20
89	3415	0	20
89	3416	0	20
89	3417	0	20
89	3418	0	20
89	3419	0	20
89	3420	0	20
89	3421	0	20
89	3422	0	20
89	3423	0	20
89	3424	0	20
89	3425	0	20
89	3426	0	20
89	3427	0	20
89	3428	0	20
89	3429	0	20
89	3430	0	20
89	3431	0	20
89	3432	0	20
89	3433	0	20
89	3434	0	20
89	3435	0	20
89	3436	0	20
89	3437	0	20
89	3438	0	20
89	3439	0	20
89	3440	0	20
89	3441	0	20
89	3442	0	20
89	3443	0	20
89	3444	0	20
89	3445	0	20
89	3446	0	20
89	3447	0	20
89	3448	0	20
89	3449	0	20
89	3450	0	20
89	3451	0	20
89	3452	0	20
89	3453	0	20
89	3454	0	20
89	3455	0	20
89	3456	0	20
89	3457	0	20
89	3458	0	20
89	3459	0	20
89	3460	0	20
89	3461	0	20
89	3462	0	20
89	3463	0	20
89	3464	0	20
89	3465	0	20
89	3466	0	20
89	3467	0	20
89	3468	0	20
89	3469	0	20
89	3470	0	20
89	3471	0	20
89	3472	0	20
89	3473	0	20
89	3474	0	20
89	3475	0	20
89	3476	0	20
89	3477	0	20
89	3478	0	20
89	3479	0	20
89	3480	0	20
89	3481	0	20
89	3482	0	20
89	3483	0	20
89	3484	0	20
89	3485	0	20
89	3486	0	20
89	3487	0	20
89	3488	0	20
89	3489	0	20
89	3490	0	20
89	3491	0	20
89	3492	0	20
89	3493	0	20
89	3494	0	20
89	3495	0	20
89	3496	0	20
89	3497	0	20
89	3498	0	20
89	3499	0	20
89	3500	0	20
89	3501	0	20
89	3502	0	20
89	3503	0	20
89	3504	0	20
89	3505	0	20
89	3506	0	20
89	3507	0	20
89	3508	0	20
89	3509	0	20
89	3510	0	20
89	3511	0	20
89	3512	0	20
89	3513	0	20
89	3514	0	20
89	3515	0	20
89	3516	0	20
89	3517	0	20
89	3518	0	20
89	3519	0	20
89	3520	0	20
89	3521	0	20
89	3522	0	20
89	3523	0	20
89	3524	0	20
89	3525	0	20
89	3526	0	20
89	3527	0	20
89	3528	0	20
89	3529	0	20
89	3530	0	20
89	3531	0	20
89	3532	0	20
89	3533	0	20
89	3534	0	20
89	3535	0	20
89	3536	0	20
89	3537	0	20
89	3538	0	20
89	3539	0	20
89	3540	0	20
89	3541	0	20
89	3542	0	20
89	3543	0	20
89	3544	0	20
89	3545	0	20
89	3546	0	20
89	3547	0	20
89	3548	0	20
89	3549	0	20
89	3550	0	20
89	3551	0	20
89	3552	0	20
89	3553	0	20
89	3554	0	20
89	3555	0	20
89	3556	0	20
89	3557	0	20
89	3558	0	20
89	3559	0	20
89	3560	0	20
89	3561	0	20
89	3562	0	20
89	3563	0	20
89	3564	0	20
89	3565	0	20
89	3566	0	20
89	3567	0	20
89	3568	0	20
89	3569	0	20
89	3570	0	20
89	3571	0	20
89	3572	0	20
89	3573	0	20
89	3574	0	20
89	3575	0	20
89	3576	0	20
89	3577	0	20
89	3578	0	20
89	3579	0	20
89	3580	0	20
89	3581	0	20
89	3582	0	20
89	3583	0	20
89	3584	0	20
89	3585	0	20
89	3586	0	20
89	3587	0	20
89	3588	0	20
89	3589	0	20
89	3590	0	20
89	3591	0	20
89	3592	0	20
89	3593	0	20
89	3594	0	20
89	3595	0	20
89	3596	0	20
89	3597	0	20
89	3598	0	20
89	3599	0	20
89	3600	0	20
89	3601	0	20
89	3602	0	20
89	3603	0	20
89	3604	0	20
89	3605	0	20
89	3606	0	20
89	3607	0	20
89	3608	0	20
89	3609	0	20
89	3610	0	20
89	3611	0	20
89	3612	0	20
89	3613	0	20
89	3614	0	20
89	3615	0	20
89	3616	0	20
89	3617	0	20
89	3618	0	20
89	3619	0	20
89	3620	0	20
89	3621	0	20
89	3622	0	20
89	3623	0	20
89	3624	0	20
89	3625	0	20
89	3626	0	20
89	3627	0	20
89	3628	0	20
89	3629	0	20
89	3630	0	20
89	3631	0	20
89	3632	0	20
89	3633	0	20
89	3634	0	20
89	3635	0	20
89	3636	0	20
89	3637	0	20
89	3638	0	20
89	3639	0	20
89	3640	0	20
89	3641	0	20
89	3642	0	20
89	3643	0	20
89	3644	0	20
89	3645	0	20
89	3646	0	20
89	3647	0	20
89	3648	0	20
89	3649	0	20
89	3650	0	20
89	3651	0	20
89	3652	0	20
89	3653	0	20
89	3654	0	20
89	3655	0	20
89	3656	0	20
89	3657	0	20
89	3658	0	20
89	3659	0	20
89	3660	0	20
89	3661	0	20
89	3662	0	20
89	3663	0	20
89	3664	0	20
89	3665	0	20
89	3666	0	20
89	3667	0	20
89	3668	0	20
89	3669	0	20
89	3670	0	20
89	3671	0	20
89	3672	0	20
89	3673	0	20
89	3674	0	20
89	3675	0	20
89	3676	0	20
89	3677	0	20
89	3678	0	20
89	3679	0	20
89	3680	0	20
89	3681	0	20
89	3682	0	20
89	3683	0	20
89	3684	0	20
89	3685	0	20
89	3686	0	20
89	3687	0	20
89	3688	0	20
89	3689	0	20
89	3690	0	20
89	3691	0	20
89	3692	0	20
89	3693	0	20
89	3694	0	20
89	3695	0	20
89	3696	0	20
89	3697	0	20
89	3698	0	20
89	3699	0	20
89	3700	0	20
89	3701	0	20
89	3702	0	20
89	3703	0	20
89	3704	0	20
89	3705	0	20
89	3706	0	20
89	3707	0	20
89	3708	0	20
89	3709	0	20
89	3710	0	20
89	3711	0	20
89	3712	0	20
89	3713	0	20
89	3714	0	20
89	3715	0	20
89	3716	0	20
89	3717	0	20
89	3718	0	20
89	3719	0	20
89	3720	0	20
89	3721	0	20
89	3722	0	20
89	3723	0	20
89	3724	0	20
89	3725	0	20
89	3726	0	20
89	3727	0	20
89	3728	0	20
89	3729	0	20
89	3730	0	20
89	3731	0	20
89	3732	0	20
89	3733	0	20
89	3734	0	20
89	3735	0	20
89	3736	0	20
89	3737	0	20
89	3738	0	20
89	3739	0	20
89	3740	0	20
89	3741	0	20
89	3742	0	20
89	3743	0	20
89	3744	0	20
89	3745	0	20
89	3746	0	20
89	3747	0	20
89	3748	0	20
89	3749	0	20
89	3750	0	20
89	3751	0	20
89	3752	0	20
89	3753	0	20
89	3754	0	20
89	3755	0	20
89	3756	0	20
89	3757	0	20
89	3758	0	20
89	3759	0	20
89	3760	0	20
89	3761	0	20
89	3762	0	20
89	3763	0	20
89	3764	0	20
89	3765	0	20
89	3766	0	20
89	3767	0	20
89	3768	0	20
89	3769	0	20
89	3770	0	20
89	3771	0	20
89	3772	0	20
89	3773	0	20
89	3774	0	20
89	3775	0	20
89	3776	0	20
89	3777	0	20
89	3778	0	20
89	3779	0	20
89	3780	0	20
89	3781	0	20
89	3782	0	20
89	3783	0	20
89	3784	0	20
89	3785	0	20
89	3786	0	20
89	3787	0	20
89	3788	0	20
89	3789	0	20
89	3790	0	20
89	3791	0	20
89	3792	0	20
89	3793	0	20
89	3794	0	20
89	3795	0	20
89	3796	0	20
89	3797	0	20
89	3798	0	20
89	3799	0	20
89	3800	0	20
89	3801	0	20
89	3802	0	20
89	3803	0	20
89	3804	0	20
89	3805	0	20
89	3806	0	20
89	3807	0	20
89	3808	0	20
89	3809	0	20
89	3810	0	20
89	3811	0	20
89	3812	0	20
89	3813	0	20
89	3814	0	20
89	3815	0	20
89	3816	0	20
89	3817	0	20
89	3818	0	20
89	3819	0	20
89	3820	0	20
89	3821	0	20
89	3822	0	20
89	3823	0	20
89	3824	0	20
89	3825	0	20
89	3826	0	20
89	3827	0	20
89	3828	0	20
89	3829	0	20
89	3830	0	20
89	3831	0	20
89	3832	0	20
89	3833	0	20
89	3834	0	20
89	3835	0	20
89	3836	0	20
89	3837	0	20
89	3838	0	20
89	3839	0	20
89	3840	0	20
89	3841	0	20
89	3842	0	20
89	3843	0	20
89	3844	0	20
89	3845	0	20
89	3846	0	20
89	3847	0	20
89	3848	0	20
89	3849	0	20
89	3850	0	20
89	3851	0	20
89	3852	0	20
89	3853	0	20
89	3854	0	20
89	3855	0	20
89	3856	0	20
89	3857	0	20
89	3858	0	20
89	3859	0	20
89	3860	0	20
89	3861	0	20
89	3862	0	20
89	3863	0	20
89	3864	0	20
89	3865	0	20
89	3866	0	20
89	3867	0	20
89	3868	0	20
89	3869	0	20
89	3870	0	20
89	3871	0	20
89	3872	0	20
89	3873	0	20
89	3874	0	20
89	3875	0	20
89	3876	0	20
89	3877	0	20
89	3878	0	20
89	3879	0	20
89	3880	0	20
89	3881	0	20
89	3882	0	20
89	3883	0	20
89	3884	0	20
89	3885	0	20
89	3886	0	20
89	3887	0	20
89	3888	0	20
89	3889	0	20
89	3890	0	20
89	3891	0	20
89	3892	0	20
89	3893	0	20
89	3894	0	20
89	3895	0	20
89	3896	0	20
89	3897	0	20
89	3898	0	20
89	3899	0	20
89	3900	0	20
89	3901	0	20
89	3902	0	20
89	3903	0	20
89	3904	0	20
89	3905	0	20
89	3906	0	20
89	3907	0	20
89	3908	0	20
89	3909	0	20
89	3910	0	20
89	3911	0	20
89	3912	0	20
89	3913	0	20
89	3914	0	20
89	3915	0	20
89	3916	0	20
89	3917	0	20
89	3918	0	20
89	3919	0	20
89	3920	0	20
89	3921	0	20
89	3922	0	20
89	3923	0	20
89	3924	0	20
89	3925	0	20
89	3926	0	20
89	3927	0	20
89	3928	0	20
89	3929	0	20
89	3930	0	20
89	3931	0	20
89	3932	0	20
89	3933	0	20
89	3934	0	20
89	3935	0	20
89	3936	0	20
89	3937	0	20
89	3938	0	20
89	3939	0	20
89	3940	0	20
89	3941	0	20
89	3942	0	20
89	3943	0	20
89	3944	0	20
89	3945	0	20
89	3946	0	20
89	3947	0	20
89	3948	0	20
89	3949	0	20
89	3950	0	20
89	3951	0	20
89	3952	0	20
89	3953	0	20
89	3954	0	20
89	3955	0	20
89	3956	0	20
89	3957	0	20
89	3958	0	20
89	3959	0	20
89	3960	0	20
89	3961	0	20
89	3962	0	20
89	3963	0	20
89	3964	0	20
89	3965	0	20
89	3966	0	20
89	3967	0	20
89	3968	0	20
89	3969	0	20
89	3970	0	20
89	3971	0	20
89	3972	0	20
89	3973	0	20
89	3974	0	20
89	3975	0	20
89	3976	0	20
90	3257	0	14
90	3258	0	14
90	3259	0	14
90	3260	0	14
90	3261	0	14
90	3262	0	14
90	3263	0	14
90	3264	0	14
90	3265	0	14
90	3266	0	14
90	3267	0	14
90	3268	0	14
90	3269	0	14
90	3270	0	14
90	3271	0	14
90	3272	0	14
90	3273	0	14
90	3274	0	14
90	3275	0	14
90	3276	0	14
90	3277	0	14
90	3278	0	14
90	3279	0	14
90	3280	0	14
90	3281	0	14
90	3282	0	14
90	3283	0	14
90	3284	0	14
90	3285	0	14
90	3286	0	14
90	3287	0	14
90	3288	0	14
90	3289	0	14
90	3290	0	14
90	3291	0	14
90	3292	0	14
90	3293	0	14
90	3294	0	14
90	3295	0	14
90	3296	0	14
90	3297	0	14
90	3298	0	14
90	3299	0	14
90	3300	0	14
90	3301	0	14
90	3302	0	14
90	3303	0	14
90	3304	0	14
90	3305	0	14
90	3306	0	14
90	3307	0	14
90	3308	0	14
90	3309	0	14
90	3310	0	14
90	3311	0	14
90	3312	0	14
90	3313	0	14
90	3314	0	14
90	3315	0	14
90	3316	0	14
90	3317	0	14
90	3318	0	14
90	3319	0	14
90	3320	0	14
90	3321	0	14
90	3322	0	14
90	3323	0	14
90	3324	0	14
90	3325	0	14
90	3326	0	14
90	3327	0	14
90	3328	0	14
90	3329	0	14
90	3330	0	14
90	3331	0	14
90	3332	0	14
90	3333	0	14
90	3334	0	14
90	3335	0	14
90	3336	0	14
90	3337	0	14
90	3338	0	14
90	3339	0	14
90	3340	0	14
90	3341	0	14
90	3342	0	14
90	3343	0	14
90	3344	0	14
90	3345	0	14
90	3346	0	14
90	3347	0	14
90	3348	0	14
90	3349	0	14
90	3350	0	14
90	3351	0	14
90	3352	0	14
90	3353	0	14
90	3354	0	14
90	3355	0	14
90	3356	0	14
90	3357	0	14
90	3358	0	14
90	3359	0	14
90	3360	0	14
90	3361	0	14
90	3362	0	14
90	3363	0	14
90	3364	0	14
90	3365	0	14
90	3366	0	14
90	3367	0	14
90	3368	0	14
90	3369	0	14
90	3370	0	14
90	3371	0	14
90	3372	0	14
90	3373	0	14
90	3374	0	14
90	3375	0	14
90	3376	0	14
90	3377	0	14
90	3378	0	14
90	3379	0	14
90	3380	0	14
90	3381	0	14
90	3382	0	14
90	3383	0	14
90	3384	0	14
90	3385	0	14
90	3386	0	14
90	3387	0	14
90	3388	0	14
90	3389	0	14
90	3390	0	14
90	3391	0	14
90	3392	0	14
90	3393	0	14
90	3394	0	14
90	3395	0	14
90	3396	0	14
90	3397	0	14
90	3398	0	14
90	3399	0	14
90	3400	0	14
90	3401	0	14
90	3402	0	14
90	3403	0	14
90	3404	0	14
90	3405	0	14
90	3406	0	14
90	3407	0	14
90	3408	0	14
90	3409	0	14
90	3410	0	14
90	3411	0	14
90	3412	0	14
90	3413	0	14
90	3414	0	14
90	3415	0	14
90	3416	0	14
90	3417	0	14
90	3418	0	14
90	3422	0	14
90	3423	0	14
90	3424	0	14
90	3425	0	14
90	3426	0	14
90	3427	0	14
90	3428	0	14
90	3429	0	14
90	3430	0	14
90	3431	0	14
90	3432	0	14
90	3433	0	14
90	3434	0	14
90	3435	0	14
90	3436	0	14
90	3437	0	14
90	3438	0	14
90	3439	0	14
90	3440	0	14
90	3441	0	14
90	3442	0	14
90	3443	0	14
90	3444	0	14
90	3445	0	14
90	3446	0	14
90	3447	0	14
90	3448	0	14
90	3449	0	14
90	3450	0	14
90	3451	0	14
90	3452	0	14
90	3453	0	14
90	3454	0	14
90	3455	0	14
90	3456	0	14
90	3457	0	14
90	3458	0	14
90	3459	0	14
90	3460	0	14
90	3461	0	14
90	3462	0	14
90	3463	0	14
90	3464	0	14
90	3465	0	14
90	3466	0	14
90	3467	0	14
90	3468	0	14
90	3469	0	14
90	3470	0	14
90	3471	0	14
90	3472	0	14
90	3473	0	14
90	3474	0	14
90	3475	0	14
90	3476	0	14
90	3477	0	14
90	3478	0	14
90	3479	0	14
90	3480	0	14
90	3481	0	14
90	3482	0	14
90	3483	0	14
90	3484	0	14
90	3485	0	14
90	3486	0	14
90	3487	0	14
90	3488	0	14
90	3489	0	14
90	3490	0	14
90	3491	0	14
90	3492	0	14
90	3493	0	14
90	3494	0	14
90	3495	0	14
90	3496	0	14
90	3497	0	14
90	3498	0	14
90	3499	0	14
90	3500	0	14
90	3501	0	14
90	3502	0	14
90	3503	0	14
90	3504	0	14
90	3505	0	14
90	3506	0	14
90	3507	0	14
90	3508	0	14
90	3509	0	14
90	3510	0	14
90	3511	0	14
90	3512	0	14
90	3513	0	14
90	3514	0	14
90	3515	0	14
90	3516	0	14
90	3517	0	14
90	3518	0	14
90	3519	0	14
90	3520	0	14
90	3521	0	14
90	3522	0	14
90	3523	0	14
90	3524	0	14
90	3525	0	14
90	3526	0	14
90	3527	0	14
90	3528	0	14
90	3529	0	14
90	3530	0	14
90	3531	0	14
90	3532	0	14
90	3533	0	14
90	3534	0	14
90	3535	0	14
90	3536	0	14
90	3537	0	14
90	3538	0	14
90	3539	0	14
90	3540	0	14
90	3541	0	14
90	3542	0	14
90	3543	0	14
90	3544	0	14
90	3545	0	14
90	3546	0	14
90	3547	0	14
90	3548	0	14
90	3549	0	14
90	3550	0	14
90	3551	0	14
90	3552	0	14
90	3553	0	14
90	3554	0	14
90	3555	0	14
90	3556	0	14
90	3557	0	14
90	3558	0	14
90	3559	0	14
90	3560	0	14
90	3561	0	14
90	3562	0	14
90	3563	0	14
90	3564	0	14
90	3565	0	14
90	3566	0	14
90	3567	0	14
90	3568	0	14
90	3569	0	14
90	3570	0	14
90	3571	0	14
90	3572	0	14
90	3573	0	14
90	3574	0	14
90	3575	0	14
90	3576	0	14
90	3577	0	14
90	3578	0	14
90	3579	0	14
90	3580	0	14
90	3581	0	14
90	3582	0	14
90	3583	0	14
90	3584	0	14
90	3585	0	14
90	3586	0	14
90	3587	0	14
90	3588	0	14
90	3589	0	14
90	3590	0	14
90	3591	0	14
90	3592	0	14
90	3593	0	14
90	3594	0	14
90	3595	0	14
90	3596	0	14
90	3597	0	14
90	3598	0	14
90	3599	0	14
90	3600	0	14
90	3601	0	14
90	3602	0	14
90	3603	0	14
90	3604	0	14
90	3605	0	14
90	3606	0	14
90	3607	0	14
90	3608	0	14
90	3609	0	14
90	3610	0	14
90	3611	0	14
90	3612	0	14
90	3613	0	14
90	3614	0	14
90	3615	0	14
90	3616	0	14
90	3617	0	14
90	3618	0	14
90	3619	0	14
90	3620	0	14
90	3621	0	14
90	3622	0	14
90	3623	0	14
90	3624	0	14
90	3625	0	14
90	3626	0	14
90	3627	0	14
90	3628	0	14
90	3629	0	14
90	3630	0	14
90	3631	0	14
90	3632	0	14
90	3633	0	14
90	3634	0	14
90	3635	0	14
90	3636	0	14
90	3637	0	14
90	3638	0	14
90	3639	0	14
90	3640	0	14
90	3641	0	14
90	3642	0	14
90	3643	0	14
90	3644	0	14
90	3645	0	14
90	3646	0	14
90	3647	0	14
90	3648	0	14
90	3649	0	14
90	3650	0	14
90	3651	0	14
90	3652	0	14
90	3653	0	14
90	3654	0	14
90	3655	0	14
90	3656	0	14
90	3657	0	14
90	3658	0	14
90	3659	0	14
90	3660	0	14
90	3661	0	14
90	3662	0	14
90	3663	0	14
90	3664	0	14
90	3665	0	14
90	3666	0	14
90	3667	0	14
90	3668	0	14
90	3669	0	14
90	3670	0	14
90	3671	0	14
90	3672	0	14
90	3673	0	14
90	3674	0	14
90	3675	0	14
90	3676	0	14
90	3677	0	14
90	3678	0	14
90	3679	0	14
90	3680	0	14
90	3681	0	14
90	3682	0	14
90	3683	0	14
90	3684	0	14
90	3685	0	14
90	3686	0	14
90	3687	0	14
90	3688	0	14
90	3689	0	14
90	3690	0	14
90	3691	0	14
90	3692	0	14
90	3693	0	14
90	3694	0	14
90	3695	0	14
90	3696	0	14
90	3697	0	14
90	3698	0	14
90	3699	0	14
90	3700	0	14
90	3701	0	14
90	3702	0	14
90	3703	0	14
90	3704	0	14
90	3705	0	14
90	3706	0	14
90	3707	0	14
90	3708	0	14
90	3709	0	14
90	3710	0	14
90	3711	0	14
90	3712	0	14
90	3713	0	14
90	3714	0	14
90	3715	0	14
90	3716	0	14
90	3717	0	14
90	3718	0	14
90	3719	0	14
90	3720	0	14
90	3721	0	14
90	3722	0	14
90	3723	0	14
90	3724	0	14
90	3725	0	14
90	3726	0	14
90	3727	0	14
90	3728	0	14
90	3729	0	14
90	3730	0	14
90	3731	0	14
90	3732	0	14
90	3733	0	14
90	3734	0	14
90	3735	0	14
90	3736	0	14
90	3737	0	14
90	3738	0	14
90	3739	0	14
90	3740	0	14
90	3741	0	14
90	3742	0	14
90	3743	0	14
90	3744	0	14
90	3745	0	14
90	3746	0	14
90	3747	0	14
90	3748	0	14
90	3749	0	14
90	3750	0	14
90	3751	0	14
90	3752	0	14
90	3753	0	14
90	3754	0	14
90	3755	0	14
90	3756	0	14
90	3757	0	14
90	3758	0	14
90	3759	0	14
90	3760	0	14
90	3761	0	14
90	3762	0	14
90	3763	0	14
90	3764	0	14
90	3765	0	14
90	3766	0	14
90	3767	0	14
90	3768	0	14
90	3769	0	14
90	3770	0	14
90	3771	0	14
90	3772	0	14
90	3773	0	14
90	3774	0	14
90	3775	0	14
90	3776	0	14
90	3777	0	14
90	3778	0	14
90	3779	0	14
90	3780	0	14
90	3781	0	14
90	3782	0	14
90	3783	0	14
90	3784	0	14
90	3785	0	14
90	3786	0	14
90	3787	0	14
90	3788	0	14
90	3789	0	14
90	3790	0	14
90	3791	0	14
90	3792	0	14
90	3793	0	14
90	3794	0	14
90	3795	0	14
90	3796	0	14
90	3797	0	14
90	3798	0	14
90	3799	0	14
90	3800	0	14
90	3801	0	14
90	3802	0	14
90	3803	0	14
90	3804	0	14
90	3805	0	14
90	3806	0	14
90	3807	0	14
90	3808	0	14
90	3809	0	14
90	3810	0	14
90	3811	0	14
90	3812	0	14
90	3813	0	14
90	3814	0	14
90	3815	0	14
90	3816	0	14
90	3817	0	14
90	3818	0	14
90	3819	0	14
90	3820	0	14
90	3821	0	14
90	3822	0	14
90	3823	0	14
90	3824	0	14
90	3825	0	14
90	3826	0	14
90	3827	0	14
90	3828	0	14
90	3829	0	14
90	3830	0	14
90	3831	0	14
90	3832	0	14
90	3833	0	14
90	3834	0	14
90	3835	0	14
90	3836	0	14
90	3837	0	14
90	3838	0	14
90	3839	0	14
90	3840	0	14
90	3841	0	14
90	3842	0	14
90	3843	0	14
90	3844	0	14
90	3845	0	14
90	3846	0	14
90	3847	0	14
90	3848	0	14
90	3849	0	14
90	3850	0	14
90	3851	0	14
90	3852	0	14
90	3853	0	14
90	3854	0	14
90	3855	0	14
90	3856	0	14
90	3857	0	14
90	3858	0	14
90	3859	0	14
90	3860	0	14
90	3861	0	14
90	3862	0	14
90	3863	0	14
90	3864	0	14
90	3865	0	14
90	3866	0	14
90	3867	0	14
90	3868	0	14
90	3869	0	14
90	3870	0	14
90	3871	0	14
90	3872	0	14
90	3873	0	14
90	3874	0	14
90	3875	0	14
90	3876	0	14
90	3877	0	14
90	3878	0	14
90	3879	0	14
90	3880	0	14
90	3881	0	14
90	3882	0	14
90	3883	0	14
90	3884	0	14
90	3885	0	14
90	3886	0	14
90	3887	0	14
90	3888	0	14
90	3889	0	14
90	3890	0	14
90	3891	0	14
90	3892	0	14
90	3893	0	14
90	3894	0	14
90	3895	0	14
90	3896	0	14
90	3897	0	14
90	3898	0	14
90	3899	0	14
90	3900	0	14
90	3901	0	14
90	3902	0	14
90	3903	0	14
90	3904	0	14
90	3905	0	14
90	3906	0	14
90	3907	0	14
90	3908	0	14
90	3909	0	14
90	3910	0	14
90	3911	0	14
90	3912	0	14
90	3913	0	14
90	3914	0	14
90	3915	0	14
90	3916	0	14
90	3917	0	14
90	3918	0	14
90	3919	0	14
90	3920	0	14
90	3921	0	14
90	3922	0	14
90	3923	0	14
90	3924	0	14
90	3925	0	14
90	3926	0	14
90	3927	0	14
90	3928	0	14
90	3929	0	14
90	3930	0	14
90	3931	0	14
90	3932	0	14
90	3933	0	14
90	3934	0	14
90	3935	0	14
90	3936	0	14
90	3937	0	14
90	3938	0	14
90	3939	0	14
90	3940	0	14
90	3941	0	14
90	3942	0	14
90	3943	0	14
90	3944	0	14
90	3945	0	14
90	3946	0	14
90	3947	0	14
90	3948	0	14
90	3949	0	14
90	3950	0	14
90	3951	0	14
90	3952	0	14
90	3953	0	14
90	3954	0	14
90	3955	0	14
90	3956	0	14
90	3957	0	14
90	3958	0	14
90	3959	0	14
90	3960	0	14
90	3961	0	14
90	3962	0	14
90	3963	0	14
90	3964	0	14
90	3965	0	14
90	3966	0	14
90	3967	0	14
90	3968	0	14
90	3969	0	14
90	3970	0	14
90	3971	0	14
90	3972	0	14
90	3973	0	14
90	3974	0	14
90	3975	0	14
90	3976	0	14
91	3257	0	15
91	3258	0	15
91	3259	0	15
91	3260	0	15
91	3261	0	15
91	3262	0	15
91	3263	0	15
91	3264	0	15
91	3265	0	15
91	3266	0	15
91	3267	0	15
91	3268	0	15
91	3269	0	15
91	3270	0	15
91	3271	0	15
91	3272	0	15
91	3273	0	15
91	3274	0	15
91	3275	0	15
91	3276	0	15
91	3277	0	15
91	3278	0	15
91	3279	0	15
91	3280	0	15
91	3281	0	15
91	3282	0	15
91	3283	0	15
91	3284	0	15
91	3285	0	15
91	3286	0	15
91	3287	0	15
91	3288	0	15
91	3289	0	15
91	3290	0	15
91	3291	0	15
91	3292	0	15
91	3293	0	15
91	3294	0	15
91	3295	0	15
91	3296	0	15
91	3297	0	15
91	3298	0	15
91	3299	0	15
91	3300	0	15
91	3301	0	15
91	3302	0	15
91	3303	0	15
91	3304	0	15
91	3305	0	15
91	3306	0	15
91	3307	0	15
91	3308	0	15
91	3309	0	15
91	3310	0	15
91	3311	0	15
91	3312	0	15
91	3313	0	15
91	3314	0	15
91	3315	0	15
91	3316	0	15
91	3317	0	15
91	3318	0	15
91	3319	0	15
91	3320	0	15
91	3321	0	15
91	3322	0	15
91	3323	0	15
91	3324	0	15
91	3325	0	15
91	3326	0	15
91	3327	0	15
91	3328	0	15
91	3329	0	15
91	3330	0	15
91	3331	0	15
91	3332	0	15
91	3333	0	15
91	3334	0	15
91	3335	0	15
91	3336	0	15
91	3337	0	15
91	3338	0	15
91	3339	0	15
91	3340	0	15
91	3341	0	15
91	3342	0	15
91	3343	0	15
91	3344	0	15
91	3345	0	15
91	3346	0	15
91	3347	0	15
91	3348	0	15
91	3349	0	15
91	3350	0	15
91	3351	0	15
91	3352	0	15
91	3353	0	15
91	3354	0	15
91	3355	0	15
91	3356	0	15
91	3357	0	15
91	3358	0	15
91	3359	0	15
91	3360	0	15
91	3361	0	15
91	3362	0	15
91	3363	0	15
91	3364	0	15
91	3365	0	15
91	3366	0	15
91	3367	0	15
91	3368	0	15
91	3369	0	15
91	3370	0	15
91	3371	0	15
91	3372	0	15
91	3373	0	15
91	3374	0	15
91	3375	0	15
91	3376	0	15
91	3377	0	15
91	3378	0	15
91	3379	0	15
91	3380	0	15
91	3381	0	15
91	3382	0	15
91	3383	0	15
91	3384	0	15
91	3385	0	15
91	3386	0	15
91	3387	0	15
91	3388	0	15
91	3389	0	15
91	3390	0	15
91	3391	0	15
91	3392	0	15
91	3393	0	15
91	3394	0	15
91	3395	0	15
91	3396	0	15
91	3397	0	15
91	3398	0	15
91	3399	0	15
91	3400	0	15
91	3401	0	15
91	3402	0	15
91	3403	0	15
91	3404	0	15
91	3405	0	15
91	3406	0	15
91	3407	0	15
91	3408	0	15
91	3409	0	15
91	3410	0	15
91	3411	0	15
91	3412	0	15
91	3413	0	15
91	3414	0	15
91	3415	0	15
91	3416	0	15
91	3417	0	15
91	3418	0	15
91	3419	0	15
91	3420	0	15
91	3421	0	15
91	3422	0	15
91	3423	0	15
91	3424	0	15
91	3425	0	15
91	3426	0	15
91	3427	0	15
91	3428	0	15
91	3429	0	15
91	3430	0	15
91	3431	0	15
91	3432	0	15
91	3433	0	15
91	3434	0	15
91	3435	0	15
91	3436	0	15
91	3437	0	15
91	3438	0	15
91	3439	0	15
91	3440	0	15
91	3441	0	15
91	3442	0	15
91	3443	0	15
91	3444	0	15
91	3445	0	15
91	3446	0	15
91	3447	0	15
91	3448	0	15
91	3449	0	15
91	3450	0	15
91	3451	0	15
91	3452	0	15
91	3453	0	15
91	3454	0	15
91	3455	0	15
91	3456	0	15
91	3457	0	15
91	3458	0	15
91	3459	0	15
91	3460	0	15
91	3461	0	15
91	3462	0	15
91	3463	0	15
91	3464	0	15
91	3465	0	15
91	3466	0	15
91	3467	0	15
91	3468	0	15
91	3469	0	15
91	3470	0	15
91	3471	0	15
91	3472	0	15
91	3473	0	15
91	3474	0	15
91	3475	0	15
91	3476	0	15
91	3477	0	15
91	3478	0	15
91	3479	0	15
91	3480	0	15
91	3481	0	15
91	3482	0	15
91	3483	0	15
91	3484	0	15
91	3485	0	15
91	3486	0	15
91	3487	0	15
91	3488	0	15
91	3489	0	15
91	3490	0	15
91	3491	0	15
91	3492	0	15
91	3493	0	15
91	3494	0	15
91	3495	0	15
91	3496	0	15
91	3497	0	15
91	3498	0	15
91	3499	0	15
91	3500	0	15
91	3501	0	15
91	3502	0	15
91	3503	0	15
91	3504	0	15
91	3505	0	15
91	3506	0	15
91	3507	0	15
91	3508	0	15
91	3509	0	15
91	3510	0	15
91	3511	0	15
91	3512	0	15
91	3513	0	15
91	3514	0	15
91	3515	0	15
91	3516	0	15
91	3517	0	15
91	3518	0	15
91	3519	0	15
91	3520	0	15
91	3521	0	15
91	3522	0	15
91	3523	0	15
91	3524	0	15
91	3525	0	15
91	3526	0	15
91	3527	0	15
91	3528	0	15
91	3529	0	15
91	3530	0	15
91	3531	0	15
91	3532	0	15
91	3533	0	15
91	3534	0	15
91	3535	0	15
91	3536	0	15
91	3537	0	15
91	3538	0	15
91	3539	0	15
91	3540	0	15
91	3541	0	15
91	3542	0	15
91	3543	0	15
91	3544	0	15
91	3545	0	15
91	3546	0	15
91	3547	0	15
91	3548	0	15
91	3549	0	15
91	3550	0	15
91	3551	0	15
91	3552	0	15
91	3553	0	15
91	3554	0	15
91	3555	0	15
91	3556	0	15
91	3557	0	15
91	3558	0	15
91	3559	0	15
91	3560	0	15
91	3561	0	15
91	3562	0	15
91	3563	0	15
91	3564	0	15
91	3565	0	15
91	3566	0	15
91	3567	0	15
91	3568	0	15
91	3569	0	15
91	3570	0	15
91	3571	0	15
91	3572	0	15
91	3573	0	15
91	3574	0	15
91	3575	0	15
91	3576	0	15
91	3577	0	15
91	3578	0	15
91	3579	0	15
91	3580	0	15
91	3581	0	15
91	3582	0	15
91	3583	0	15
91	3584	0	15
91	3585	0	15
91	3586	0	15
91	3587	0	15
91	3588	0	15
91	3589	0	15
91	3590	0	15
91	3591	0	15
91	3592	0	15
91	3593	0	15
91	3594	0	15
91	3595	0	15
91	3596	0	15
91	3597	0	15
91	3598	0	15
91	3599	0	15
91	3600	0	15
91	3601	0	15
91	3602	0	15
91	3603	0	15
91	3604	0	15
91	3605	0	15
91	3606	0	15
91	3607	0	15
91	3608	0	15
91	3609	0	15
91	3610	0	15
91	3611	0	15
91	3612	0	15
91	3613	0	15
91	3614	0	15
91	3615	0	15
91	3616	0	15
91	3617	0	15
91	3618	0	15
91	3619	0	15
91	3620	0	15
91	3621	0	15
91	3622	0	15
91	3623	0	15
91	3624	0	15
91	3625	0	15
91	3626	0	15
91	3627	0	15
91	3628	0	15
91	3629	0	15
91	3630	0	15
91	3631	0	15
91	3632	0	15
91	3633	0	15
91	3634	0	15
91	3635	0	15
91	3636	0	15
91	3637	0	15
91	3638	0	15
91	3639	0	15
91	3640	0	15
91	3641	0	15
91	3642	0	15
91	3643	0	15
91	3644	0	15
91	3645	0	15
91	3646	0	15
91	3647	0	15
91	3648	0	15
91	3649	0	15
91	3650	0	15
91	3651	0	15
91	3652	0	15
91	3653	0	15
91	3654	0	15
91	3655	0	15
91	3656	0	15
91	3657	0	15
91	3658	0	15
91	3659	0	15
91	3660	0	15
91	3661	0	15
91	3662	0	15
91	3663	0	15
91	3664	0	15
91	3665	0	15
91	3666	0	15
91	3667	0	15
91	3668	0	15
91	3669	0	15
91	3670	0	15
91	3671	0	15
91	3672	0	15
91	3673	0	15
91	3674	0	15
91	3675	0	15
91	3676	0	15
91	3677	0	15
91	3678	0	15
91	3679	0	15
91	3680	0	15
91	3681	0	15
91	3682	0	15
91	3683	0	15
91	3684	0	15
91	3685	0	15
91	3686	0	15
91	3687	0	15
91	3688	0	15
91	3689	0	15
91	3690	0	15
91	3691	0	15
91	3692	0	15
91	3693	0	15
91	3694	0	15
91	3695	0	15
91	3696	0	15
91	3697	0	15
91	3698	0	15
91	3699	0	15
91	3700	0	15
91	3701	0	15
91	3702	0	15
91	3703	0	15
91	3704	0	15
91	3705	0	15
91	3706	0	15
91	3707	0	15
91	3708	0	15
91	3709	0	15
91	3710	0	15
91	3711	0	15
91	3712	0	15
91	3713	0	15
91	3714	0	15
91	3715	0	15
91	3716	0	15
91	3717	0	15
91	3718	0	15
91	3719	0	15
91	3720	0	15
91	3721	0	15
91	3722	0	15
91	3723	0	15
91	3724	0	15
91	3725	0	15
91	3726	0	15
91	3727	0	15
91	3728	0	15
91	3729	0	15
91	3730	0	15
91	3731	0	15
91	3732	0	15
91	3733	0	15
91	3734	0	15
91	3735	0	15
91	3736	0	15
91	3737	0	15
91	3738	0	15
91	3739	0	15
91	3740	0	15
91	3741	0	15
91	3742	0	15
91	3743	0	15
91	3744	0	15
91	3745	0	15
91	3746	0	15
91	3747	0	15
91	3748	0	15
91	3749	0	15
91	3750	0	15
91	3751	0	15
91	3752	0	15
91	3753	0	15
91	3754	0	15
91	3755	0	15
91	3756	0	15
91	3757	0	15
91	3758	0	15
91	3759	0	15
91	3760	0	15
91	3761	0	15
91	3762	0	15
91	3763	0	15
91	3764	0	15
91	3765	0	15
91	3766	0	15
91	3767	0	15
91	3768	0	15
91	3769	0	15
91	3770	0	15
91	3771	0	15
91	3772	0	15
91	3773	0	15
91	3774	0	15
91	3775	0	15
91	3776	0	15
91	3777	0	15
91	3778	0	15
91	3779	0	15
91	3780	0	15
91	3781	0	15
91	3782	0	15
91	3783	0	15
91	3784	0	15
91	3785	0	15
91	3786	0	15
91	3787	0	15
91	3788	0	15
91	3789	0	15
91	3790	0	15
91	3791	0	15
91	3792	0	15
91	3793	0	15
91	3794	0	15
91	3795	0	15
91	3796	0	15
91	3797	0	15
91	3798	0	15
91	3799	0	15
91	3800	0	15
91	3801	0	15
91	3802	0	15
91	3803	0	15
91	3804	0	15
91	3805	0	15
91	3806	0	15
91	3807	0	15
91	3808	0	15
91	3809	0	15
91	3810	0	15
91	3811	0	15
91	3812	0	15
91	3813	0	15
91	3814	0	15
91	3815	0	15
91	3816	0	15
91	3817	0	15
91	3818	0	15
91	3819	0	15
91	3820	0	15
91	3821	0	15
91	3822	0	15
91	3823	0	15
91	3824	0	15
91	3825	0	15
91	3826	0	15
91	3827	0	15
91	3828	0	15
91	3829	0	15
91	3830	0	15
91	3831	0	15
91	3832	0	15
91	3833	0	15
91	3834	0	15
91	3835	0	15
91	3836	0	15
91	3837	0	15
91	3838	0	15
91	3839	0	15
91	3840	0	15
91	3841	0	15
91	3842	0	15
91	3843	0	15
91	3844	0	15
91	3845	0	15
91	3846	0	15
91	3847	0	15
91	3848	0	15
91	3849	0	15
91	3850	0	15
91	3851	0	15
91	3852	0	15
91	3853	0	15
91	3854	0	15
91	3855	0	15
91	3856	0	15
91	3857	0	15
91	3858	0	15
91	3859	0	15
91	3860	0	15
91	3861	0	15
91	3862	0	15
91	3863	0	15
91	3864	0	15
91	3865	0	15
91	3866	0	15
91	3867	0	15
91	3868	0	15
91	3869	0	15
91	3870	0	15
91	3871	0	15
91	3872	0	15
91	3873	0	15
91	3874	0	15
91	3875	0	15
91	3876	0	15
91	3877	0	15
91	3878	0	15
91	3879	0	15
91	3880	0	15
91	3881	0	15
91	3882	0	15
91	3883	0	15
91	3884	0	15
91	3885	0	15
91	3886	0	15
91	3887	0	15
91	3888	0	15
91	3889	0	15
91	3890	0	15
91	3891	0	15
91	3892	0	15
91	3893	0	15
91	3894	0	15
91	3895	0	15
91	3896	0	15
91	3897	0	15
91	3898	0	15
91	3899	0	15
91	3900	0	15
91	3901	0	15
91	3902	0	15
91	3903	0	15
91	3904	0	15
91	3905	0	15
91	3906	0	15
91	3907	0	15
91	3908	0	15
91	3909	0	15
91	3910	0	15
91	3911	0	15
91	3912	0	15
91	3913	0	15
91	3914	0	15
91	3915	0	15
91	3916	0	15
91	3917	0	15
91	3918	0	15
91	3919	0	15
91	3920	0	15
91	3921	0	15
91	3922	0	15
91	3923	0	15
91	3924	0	15
91	3925	0	15
91	3926	0	15
91	3927	0	15
91	3928	0	15
91	3929	0	15
91	3930	0	15
91	3931	0	15
91	3932	0	15
91	3933	0	15
91	3934	0	15
91	3935	0	15
91	3936	0	15
91	3937	0	15
91	3938	0	15
91	3939	0	15
91	3940	0	15
91	3941	0	15
91	3942	0	15
91	3943	0	15
91	3944	0	15
91	3945	0	15
91	3946	0	15
91	3947	0	15
91	3948	0	15
91	3949	0	15
91	3950	0	15
91	3951	0	15
91	3952	0	15
91	3953	0	15
91	3954	0	15
91	3955	0	15
91	3956	0	15
91	3957	0	15
91	3958	0	15
91	3959	0	15
91	3960	0	15
91	3961	0	15
91	3962	0	15
91	3963	0	15
91	3964	0	15
91	3965	0	15
91	3966	0	15
91	3967	0	15
91	3968	0	15
91	3969	0	15
91	3970	0	15
91	3971	0	15
91	3972	0	15
91	3973	0	15
91	3974	0	15
91	3975	0	15
91	3976	0	15
92	3257	0	6
92	3258	0	6
92	3259	0	6
92	3260	0	6
92	3261	0	6
92	3262	0	6
92	3263	0	6
92	3264	0	6
92	3265	0	6
92	3266	0	6
92	3267	0	6
92	3268	0	6
92	3269	0	6
92	3270	0	6
92	3271	0	6
92	3272	0	6
92	3273	0	6
92	3274	0	6
92	3275	0	6
92	3276	0	6
92	3277	0	6
92	3278	0	6
92	3279	0	6
92	3280	0	6
92	3281	0	6
92	3282	0	6
92	3283	0	6
92	3284	0	6
92	3285	0	6
92	3286	0	6
92	3287	0	6
92	3288	0	6
92	3289	0	6
92	3290	0	6
92	3291	0	6
92	3292	0	6
92	3293	0	6
92	3294	0	6
92	3295	0	6
92	3296	0	6
92	3297	0	6
92	3298	0	6
92	3299	0	6
92	3300	0	6
92	3301	0	6
92	3302	0	6
92	3303	0	6
92	3304	0	6
92	3305	0	6
92	3306	0	6
92	3307	0	6
92	3308	0	6
92	3309	0	6
92	3310	0	6
92	3311	0	6
92	3312	0	6
92	3313	0	6
92	3314	0	6
92	3315	0	6
92	3316	0	6
92	3317	0	6
92	3318	0	6
92	3319	0	6
92	3320	0	6
92	3321	0	6
92	3322	0	6
92	3323	0	6
92	3324	0	6
92	3325	0	6
92	3326	0	6
92	3327	0	6
92	3328	0	6
92	3329	0	6
92	3330	0	6
92	3331	0	6
92	3332	0	6
92	3333	0	6
92	3334	0	6
92	3335	0	6
92	3336	0	6
92	3337	0	6
92	3338	0	6
92	3339	0	6
92	3340	0	6
92	3341	0	6
92	3342	0	6
92	3343	0	6
92	3344	0	6
92	3345	0	6
92	3346	0	6
92	3347	0	6
92	3348	0	6
92	3349	0	6
92	3350	0	6
92	3351	0	6
92	3352	0	6
92	3353	0	6
92	3354	0	6
92	3355	0	6
92	3356	0	6
92	3357	0	6
92	3358	0	6
92	3359	0	6
92	3360	0	6
92	3361	0	6
92	3362	0	6
92	3363	0	6
92	3364	0	6
92	3365	0	6
92	3366	0	6
92	3367	0	6
92	3368	0	6
92	3369	0	6
92	3370	0	6
92	3371	0	6
92	3372	0	6
92	3373	0	6
92	3374	0	6
92	3375	0	6
92	3376	0	6
92	3377	0	6
92	3378	0	6
92	3379	0	6
92	3380	0	6
92	3381	0	6
92	3382	0	6
92	3383	0	6
92	3384	0	6
92	3385	0	6
92	3386	0	6
92	3387	0	6
92	3388	0	6
92	3389	0	6
92	3390	0	6
92	3391	0	6
92	3392	0	6
92	3393	0	6
92	3394	0	6
92	3395	0	6
92	3396	0	6
92	3397	0	6
92	3398	0	6
92	3399	0	6
92	3400	0	6
92	3401	0	6
92	3402	0	6
92	3403	0	6
92	3404	0	6
92	3405	0	6
92	3406	0	6
92	3407	0	6
92	3408	0	6
92	3409	0	6
92	3410	0	6
92	3411	0	6
92	3412	0	6
92	3413	0	6
92	3414	0	6
92	3415	0	6
92	3416	0	6
92	3417	0	6
92	3418	0	6
92	3419	0	6
92	3420	0	6
92	3421	0	6
92	3422	0	6
92	3423	0	6
92	3424	0	6
92	3425	0	6
92	3426	0	6
92	3427	0	6
92	3428	0	6
92	3429	0	6
92	3430	0	6
92	3431	0	6
92	3432	0	6
92	3433	0	6
92	3434	0	6
92	3435	0	6
92	3436	0	6
92	3437	0	6
92	3438	0	6
92	3439	0	6
92	3440	0	6
92	3441	0	6
92	3442	0	6
92	3443	0	6
92	3444	0	6
92	3445	0	6
92	3446	0	6
92	3447	0	6
92	3448	0	6
92	3449	0	6
92	3450	0	6
92	3451	0	6
92	3452	0	6
92	3453	0	6
92	3454	0	6
92	3455	0	6
92	3456	0	6
92	3457	0	6
92	3458	0	6
92	3459	0	6
92	3460	0	6
92	3461	0	6
92	3462	0	6
92	3463	0	6
92	3464	0	6
92	3465	0	6
92	3466	0	6
92	3467	0	6
92	3468	0	6
92	3469	0	6
92	3470	0	6
92	3471	0	6
92	3472	0	6
92	3473	0	6
92	3474	0	6
92	3475	0	6
92	3476	0	6
92	3477	0	6
92	3478	0	6
92	3479	0	6
92	3480	0	6
92	3481	0	6
92	3482	0	6
92	3483	0	6
92	3484	0	6
92	3485	0	6
92	3486	0	6
92	3487	0	6
92	3488	0	6
92	3489	0	6
92	3490	0	6
92	3491	0	6
92	3492	0	6
92	3493	0	6
92	3494	0	6
92	3495	0	6
92	3496	0	6
92	3497	0	6
92	3498	0	6
92	3499	0	6
92	3500	0	6
92	3501	0	6
92	3502	0	6
92	3503	0	6
92	3504	0	6
92	3505	0	6
92	3506	0	6
92	3507	0	6
92	3508	0	6
92	3509	0	6
92	3510	0	6
92	3511	0	6
92	3512	0	6
92	3513	0	6
92	3514	0	6
92	3515	0	6
92	3516	0	6
92	3517	0	6
92	3518	0	6
92	3519	0	6
92	3520	0	6
92	3521	0	6
92	3522	0	6
92	3523	0	6
92	3524	0	6
92	3525	0	6
92	3526	0	6
92	3527	0	6
92	3528	0	6
92	3529	0	6
92	3530	0	6
92	3531	0	6
92	3532	0	6
92	3533	0	6
92	3534	0	6
92	3535	0	6
92	3536	0	6
92	3537	0	6
92	3538	0	6
92	3539	0	6
92	3540	0	6
92	3541	0	6
92	3542	0	6
92	3543	0	6
92	3544	0	6
92	3545	0	6
92	3546	0	6
92	3547	0	6
92	3548	0	6
92	3549	0	6
92	3550	0	6
92	3551	0	6
92	3552	0	6
92	3553	0	6
92	3554	0	6
92	3555	0	6
92	3556	0	6
92	3557	0	6
92	3558	0	6
92	3559	0	6
92	3560	0	6
92	3561	0	6
92	3562	0	6
92	3563	0	6
92	3564	0	6
92	3565	0	6
92	3566	0	6
92	3567	0	6
92	3568	0	6
92	3569	0	6
92	3570	0	6
92	3571	0	6
92	3572	0	6
92	3573	0	6
92	3574	0	6
92	3575	0	6
92	3576	0	6
92	3577	0	6
92	3578	0	6
92	3579	0	6
92	3580	0	6
92	3581	0	6
92	3582	0	6
92	3583	0	6
92	3584	0	6
92	3585	0	6
92	3586	0	6
92	3587	0	6
92	3588	0	6
92	3589	0	6
92	3590	0	6
92	3591	0	6
92	3592	0	6
92	3593	0	6
92	3594	0	6
92	3595	0	6
92	3596	0	6
92	3597	0	6
92	3598	0	6
92	3599	0	6
92	3600	0	6
92	3601	0	6
92	3602	0	6
92	3603	0	6
92	3604	0	6
92	3605	0	6
92	3606	0	6
92	3607	0	6
92	3608	0	6
92	3609	0	6
92	3610	0	6
92	3611	0	6
92	3612	0	6
92	3613	0	6
92	3614	0	6
92	3615	0	6
92	3616	0	6
92	3617	0	6
92	3618	0	6
92	3619	0	6
92	3620	0	6
92	3621	0	6
92	3622	0	6
92	3623	0	6
92	3624	0	6
92	3625	0	6
92	3626	0	6
92	3627	0	6
92	3628	0	6
92	3629	0	6
92	3630	0	6
92	3631	0	6
92	3632	0	6
92	3633	0	6
92	3634	0	6
92	3635	0	6
92	3636	0	6
92	3637	0	6
92	3638	0	6
92	3639	0	6
92	3640	0	6
92	3641	0	6
92	3642	0	6
92	3643	0	6
92	3644	0	6
92	3645	0	6
92	3646	0	6
92	3647	0	6
92	3648	0	6
92	3649	0	6
92	3650	0	6
92	3651	0	6
92	3652	0	6
92	3653	0	6
92	3654	0	6
92	3655	0	6
92	3656	0	6
92	3657	0	6
92	3658	0	6
92	3659	0	6
92	3660	0	6
92	3661	0	6
92	3662	0	6
92	3663	0	6
92	3664	0	6
92	3665	0	6
92	3666	0	6
92	3667	0	6
92	3668	0	6
92	3669	0	6
92	3670	0	6
92	3671	0	6
92	3672	0	6
92	3673	0	6
92	3674	0	6
92	3675	0	6
92	3676	0	6
92	3677	0	6
92	3678	0	6
92	3679	0	6
92	3680	0	6
92	3681	0	6
92	3682	0	6
92	3683	0	6
92	3684	0	6
92	3685	0	6
92	3686	0	6
92	3687	0	6
92	3688	0	6
92	3689	0	6
92	3690	0	6
92	3691	0	6
92	3692	0	6
92	3693	0	6
92	3694	0	6
92	3695	0	6
92	3696	0	6
92	3697	0	6
92	3698	0	6
92	3699	0	6
92	3700	0	6
92	3701	0	6
92	3702	0	6
92	3703	0	6
92	3704	0	6
92	3705	0	6
92	3706	0	6
92	3707	0	6
92	3708	0	6
92	3709	0	6
92	3710	0	6
92	3711	0	6
92	3712	0	6
92	3713	0	6
92	3714	0	6
92	3715	0	6
92	3716	0	6
92	3717	0	6
92	3718	0	6
92	3719	0	6
92	3720	0	6
92	3721	0	6
92	3722	0	6
92	3723	0	6
92	3724	0	6
92	3725	0	6
92	3726	0	6
92	3727	0	6
92	3728	0	6
92	3729	0	6
92	3730	0	6
92	3731	0	6
92	3732	0	6
92	3733	0	6
92	3734	0	6
92	3735	0	6
92	3736	0	6
92	3737	0	6
92	3738	0	6
92	3739	0	6
92	3740	0	6
92	3741	0	6
92	3742	0	6
92	3743	0	6
92	3744	0	6
92	3745	0	6
92	3746	0	6
92	3747	0	6
92	3748	0	6
92	3749	0	6
92	3750	0	6
92	3751	0	6
92	3752	0	6
92	3753	0	6
92	3754	0	6
92	3755	0	6
92	3756	0	6
92	3757	0	6
92	3758	0	6
92	3759	0	6
92	3760	0	6
92	3761	0	6
92	3762	0	6
92	3763	0	6
92	3764	0	6
92	3765	0	6
92	3766	0	6
92	3767	0	6
92	3768	0	6
92	3769	0	6
92	3770	0	6
92	3771	0	6
92	3772	0	6
92	3773	0	6
92	3774	0	6
92	3775	0	6
92	3776	0	6
92	3777	0	6
92	3778	0	6
92	3779	0	6
92	3780	0	6
92	3781	0	6
92	3782	0	6
92	3783	0	6
92	3784	0	6
92	3785	0	6
92	3786	0	6
92	3787	0	6
92	3788	0	6
92	3789	0	6
92	3790	0	6
92	3791	0	6
92	3792	0	6
92	3793	0	6
92	3794	0	6
92	3795	0	6
92	3796	0	6
92	3797	0	6
92	3798	0	6
92	3799	0	6
92	3800	0	6
92	3801	0	6
92	3802	0	6
92	3803	0	6
92	3804	0	6
92	3805	0	6
92	3806	0	6
92	3807	0	6
92	3808	0	6
92	3809	0	6
92	3810	0	6
92	3811	0	6
92	3812	0	6
92	3813	0	6
92	3814	0	6
92	3815	0	6
92	3816	0	6
92	3817	0	6
92	3818	0	6
92	3819	0	6
92	3820	0	6
92	3821	0	6
92	3822	0	6
92	3823	0	6
92	3824	0	6
92	3825	0	6
92	3826	0	6
92	3827	0	6
92	3828	0	6
92	3829	0	6
92	3830	0	6
92	3831	0	6
92	3832	0	6
92	3833	0	6
92	3834	0	6
92	3835	0	6
92	3836	0	6
92	3837	0	6
92	3838	0	6
92	3839	0	6
92	3840	0	6
92	3841	0	6
92	3842	0	6
92	3843	0	6
92	3844	0	6
92	3849	0	6
92	3850	0	6
92	3851	0	6
92	3852	0	6
92	3853	0	6
92	3854	0	6
92	3855	0	6
92	3856	0	6
92	3857	0	6
92	3858	0	6
92	3859	0	6
92	3860	0	6
92	3861	0	6
92	3862	0	6
92	3863	0	6
92	3864	0	6
92	3865	0	6
92	3866	0	6
92	3867	0	6
92	3868	0	6
92	3869	0	6
92	3870	0	6
92	3871	0	6
92	3872	0	6
92	3873	0	6
92	3874	0	6
92	3875	0	6
92	3876	0	6
92	3877	0	6
92	3878	0	6
92	3879	0	6
92	3880	0	6
92	3881	0	6
92	3882	0	6
92	3883	0	6
92	3884	0	6
92	3885	0	6
92	3886	0	6
92	3887	0	6
92	3888	0	6
92	3889	0	6
92	3890	0	6
92	3891	0	6
92	3892	0	6
92	3893	0	6
92	3894	0	6
92	3895	0	6
92	3896	0	6
92	3897	0	6
92	3898	0	6
92	3899	0	6
92	3900	0	6
92	3901	0	6
92	3902	0	6
92	3903	0	6
92	3904	0	6
92	3905	0	6
92	3906	0	6
92	3907	0	6
92	3908	0	6
92	3909	0	6
92	3910	0	6
92	3911	0	6
92	3912	0	6
92	3913	0	6
92	3914	0	6
92	3915	0	6
92	3916	0	6
92	3917	0	6
92	3918	0	6
92	3919	0	6
92	3920	0	6
92	3921	0	6
92	3922	0	6
92	3923	0	6
92	3924	0	6
92	3925	0	6
92	3926	0	6
92	3927	0	6
92	3928	0	6
92	3929	0	6
92	3930	0	6
92	3931	0	6
92	3932	0	6
92	3933	0	6
92	3934	0	6
92	3935	0	6
92	3936	0	6
92	3937	0	6
92	3938	0	6
92	3939	0	6
92	3940	0	6
92	3941	0	6
92	3942	0	6
92	3943	0	6
92	3944	0	6
92	3945	0	6
92	3946	0	6
92	3947	0	6
92	3948	0	6
92	3949	0	6
92	3950	0	6
92	3951	0	6
92	3952	0	6
92	3953	0	6
92	3954	0	6
92	3955	0	6
92	3956	0	6
92	3957	0	6
92	3958	0	6
92	3959	0	6
92	3960	0	6
92	3961	0	6
92	3962	0	6
92	3963	0	6
92	3964	0	6
92	3965	0	6
92	3966	0	6
92	3967	0	6
92	3968	0	6
92	3969	0	6
92	3970	0	6
92	3971	0	6
92	3972	0	6
92	3973	0	6
92	3974	0	6
92	3975	0	6
92	3976	0	6
93	3257	0	5
93	3258	0	5
93	3259	0	5
93	3260	0	5
93	3261	0	5
93	3262	0	5
93	3263	0	5
93	3264	0	5
93	3265	0	5
93	3266	0	5
93	3267	0	5
93	3268	0	5
93	3269	0	5
93	3270	0	5
93	3271	0	5
93	3272	0	5
93	3273	0	5
93	3274	0	5
93	3275	0	5
93	3276	0	5
93	3277	0	5
93	3278	0	5
93	3279	0	5
93	3280	0	5
93	3281	0	5
93	3282	0	5
93	3283	0	5
93	3284	0	5
93	3285	0	5
93	3286	0	5
93	3287	0	5
93	3288	0	5
93	3289	0	5
93	3290	0	5
93	3291	0	5
93	3292	0	5
93	3293	0	5
93	3294	0	5
93	3295	0	5
93	3296	0	5
93	3297	0	5
93	3298	0	5
93	3299	0	5
93	3300	0	5
93	3301	0	5
93	3302	0	5
93	3303	0	5
93	3304	0	5
93	3305	0	5
93	3306	0	5
93	3307	0	5
93	3308	0	5
93	3309	0	5
93	3310	0	5
93	3311	0	5
93	3312	0	5
93	3313	0	5
93	3314	0	5
93	3315	0	5
93	3316	0	5
93	3317	0	5
93	3318	0	5
93	3319	0	5
93	3320	0	5
93	3321	0	5
93	3322	0	5
93	3323	0	5
93	3324	0	5
93	3325	0	5
93	3326	0	5
93	3327	0	5
93	3328	0	5
93	3329	0	5
93	3330	0	5
93	3331	0	5
93	3332	0	5
93	3333	0	5
93	3334	0	5
93	3335	0	5
93	3336	0	5
93	3337	0	5
93	3338	0	5
93	3339	0	5
93	3340	0	5
93	3341	0	5
93	3342	0	5
93	3343	0	5
93	3344	0	5
93	3345	0	5
93	3346	0	5
93	3347	0	5
93	3348	0	5
93	3349	0	5
93	3350	0	5
93	3351	0	5
93	3352	0	5
93	3353	0	5
93	3354	0	5
93	3355	0	5
93	3356	0	5
93	3357	0	5
93	3358	0	5
93	3359	0	5
93	3360	0	5
93	3361	0	5
93	3362	0	5
93	3363	0	5
93	3364	0	5
93	3365	0	5
93	3366	0	5
93	3367	0	5
93	3368	0	5
93	3369	0	5
93	3370	0	5
93	3371	0	5
93	3372	0	5
93	3373	0	5
93	3374	0	5
93	3375	0	5
93	3376	0	5
93	3377	0	5
93	3378	0	5
93	3379	0	5
93	3380	0	5
93	3381	0	5
93	3382	0	5
93	3383	0	5
93	3384	0	5
93	3385	0	5
93	3386	0	5
93	3387	0	5
93	3388	0	5
93	3389	0	5
93	3390	0	5
93	3391	0	5
93	3392	0	5
93	3393	0	5
93	3394	0	5
93	3395	0	5
93	3396	0	5
93	3397	0	5
93	3398	0	5
93	3399	0	5
93	3400	0	5
93	3401	0	5
93	3402	0	5
93	3403	0	5
93	3404	0	5
93	3405	0	5
93	3406	0	5
93	3407	0	5
93	3408	0	5
93	3409	0	5
93	3410	0	5
93	3411	0	5
93	3412	0	5
93	3413	0	5
93	3414	0	5
93	3415	0	5
93	3416	0	5
93	3417	0	5
93	3418	0	5
93	3419	0	5
93	3420	0	5
93	3421	0	5
93	3422	0	5
93	3423	0	5
93	3424	0	5
93	3425	0	5
93	3426	0	5
93	3427	0	5
93	3428	0	5
93	3429	0	5
93	3430	0	5
93	3431	0	5
93	3432	0	5
93	3433	0	5
93	3434	0	5
93	3435	0	5
93	3436	0	5
93	3437	0	5
93	3438	0	5
93	3439	0	5
93	3440	0	5
93	3441	0	5
93	3442	0	5
93	3443	0	5
93	3444	0	5
93	3445	0	5
93	3446	0	5
93	3447	0	5
93	3448	0	5
93	3449	0	5
93	3450	0	5
93	3451	0	5
93	3452	0	5
93	3453	0	5
93	3454	0	5
93	3455	0	5
93	3456	0	5
93	3457	0	5
93	3458	0	5
93	3459	0	5
93	3460	0	5
93	3461	0	5
93	3462	0	5
93	3463	0	5
93	3464	0	5
93	3465	0	5
93	3466	0	5
93	3467	0	5
93	3468	0	5
93	3469	0	5
93	3470	0	5
93	3471	0	5
93	3472	0	5
93	3473	0	5
93	3474	0	5
93	3475	0	5
93	3476	0	5
93	3477	0	5
93	3478	0	5
93	3479	0	5
93	3480	0	5
93	3481	0	5
93	3482	0	5
93	3483	0	5
93	3484	0	5
93	3485	0	5
93	3486	0	5
93	3487	0	5
93	3488	0	5
93	3489	0	5
93	3490	0	5
93	3491	0	5
93	3492	0	5
93	3493	0	5
93	3494	0	5
93	3495	0	5
93	3496	0	5
93	3497	0	5
93	3498	0	5
93	3499	0	5
93	3500	0	5
93	3501	0	5
93	3502	0	5
93	3503	0	5
93	3504	0	5
93	3505	0	5
93	3506	0	5
93	3507	0	5
93	3508	0	5
93	3509	0	5
93	3510	0	5
93	3511	0	5
93	3512	0	5
93	3513	0	5
93	3514	0	5
93	3515	0	5
93	3516	0	5
93	3517	0	5
93	3518	0	5
93	3519	0	5
93	3520	0	5
93	3521	0	5
93	3522	0	5
93	3523	0	5
93	3524	0	5
93	3525	0	5
93	3526	0	5
93	3527	0	5
93	3528	0	5
93	3529	0	5
93	3530	0	5
93	3531	0	5
93	3532	0	5
93	3533	0	5
93	3534	0	5
93	3535	0	5
93	3536	0	5
93	3537	0	5
93	3538	0	5
93	3539	0	5
93	3540	0	5
93	3541	0	5
93	3542	0	5
93	3543	0	5
93	3544	0	5
93	3545	0	5
93	3546	0	5
93	3547	0	5
93	3548	0	5
93	3549	0	5
93	3550	0	5
93	3551	0	5
93	3552	0	5
93	3553	0	5
93	3554	0	5
93	3555	0	5
93	3556	0	5
93	3557	0	5
93	3558	0	5
93	3559	0	5
93	3560	0	5
93	3561	0	5
93	3562	0	5
93	3563	0	5
93	3564	0	5
93	3565	0	5
93	3566	0	5
93	3567	0	5
93	3568	0	5
93	3569	0	5
93	3570	0	5
93	3571	0	5
93	3572	0	5
93	3573	0	5
93	3574	0	5
93	3575	0	5
93	3576	0	5
93	3577	0	5
93	3578	0	5
93	3579	0	5
93	3580	0	5
93	3581	0	5
93	3582	0	5
93	3583	0	5
93	3584	0	5
93	3585	0	5
93	3586	0	5
93	3587	0	5
93	3588	0	5
93	3589	0	5
93	3590	0	5
93	3591	0	5
93	3592	0	5
93	3593	0	5
93	3594	0	5
93	3595	0	5
93	3596	0	5
93	3597	0	5
93	3598	0	5
93	3599	0	5
93	3600	0	5
93	3601	0	5
93	3602	0	5
93	3603	0	5
93	3604	0	5
93	3605	0	5
93	3606	0	5
93	3607	0	5
93	3608	0	5
93	3609	0	5
93	3610	0	5
93	3611	0	5
93	3612	0	5
93	3613	0	5
93	3614	0	5
93	3615	0	5
93	3616	0	5
93	3617	0	5
93	3618	0	5
93	3619	0	5
93	3620	0	5
93	3621	0	5
93	3622	0	5
93	3623	0	5
93	3624	0	5
93	3625	0	5
93	3626	0	5
93	3627	0	5
93	3628	0	5
93	3629	0	5
93	3630	0	5
93	3631	0	5
93	3632	0	5
93	3633	0	5
93	3634	0	5
93	3635	0	5
93	3636	0	5
93	3637	0	5
93	3638	0	5
93	3639	0	5
93	3640	0	5
93	3641	0	5
93	3642	0	5
93	3643	0	5
93	3644	0	5
93	3645	0	5
93	3646	0	5
93	3647	0	5
93	3648	0	5
93	3649	0	5
93	3650	0	5
93	3651	0	5
93	3652	0	5
93	3653	0	5
93	3654	0	5
93	3655	0	5
93	3656	0	5
93	3657	0	5
93	3658	0	5
93	3659	0	5
93	3660	0	5
93	3661	0	5
93	3662	0	5
93	3663	0	5
93	3664	0	5
93	3665	0	5
93	3666	0	5
93	3667	0	5
93	3668	0	5
93	3669	0	5
93	3670	0	5
93	3671	0	5
93	3672	0	5
93	3673	0	5
93	3674	0	5
93	3675	0	5
93	3676	0	5
93	3677	0	5
93	3678	0	5
93	3679	0	5
93	3680	0	5
93	3681	0	5
93	3682	0	5
93	3683	0	5
93	3684	0	5
93	3685	0	5
93	3686	0	5
93	3687	0	5
93	3688	0	5
93	3689	0	5
93	3690	0	5
93	3691	0	5
93	3692	0	5
93	3693	0	5
93	3694	0	5
93	3695	0	5
93	3696	0	5
93	3697	0	5
93	3698	0	5
93	3699	0	5
93	3700	0	5
93	3701	0	5
93	3702	0	5
93	3703	0	5
93	3704	0	5
93	3705	0	5
93	3706	0	5
93	3707	0	5
93	3708	0	5
93	3709	0	5
93	3710	0	5
93	3711	0	5
93	3712	0	5
93	3713	0	5
93	3714	0	5
93	3715	0	5
93	3716	0	5
93	3717	0	5
93	3718	0	5
93	3719	0	5
93	3720	0	5
93	3721	0	5
93	3722	0	5
93	3723	0	5
93	3724	0	5
93	3725	0	5
93	3726	0	5
93	3727	0	5
93	3728	0	5
93	3729	0	5
93	3730	0	5
93	3731	0	5
93	3732	0	5
93	3733	0	5
93	3734	0	5
93	3735	0	5
93	3736	0	5
93	3737	0	5
93	3738	0	5
93	3739	0	5
93	3740	0	5
93	3741	0	5
93	3742	0	5
93	3743	0	5
93	3744	0	5
93	3745	0	5
93	3746	0	5
93	3747	0	5
93	3748	0	5
93	3749	0	5
93	3750	0	5
93	3751	0	5
93	3752	0	5
93	3753	0	5
93	3754	0	5
93	3755	0	5
93	3756	0	5
93	3757	0	5
93	3758	0	5
93	3759	0	5
93	3760	0	5
93	3761	0	5
93	3762	0	5
93	3763	0	5
93	3764	0	5
93	3765	0	5
93	3766	0	5
93	3767	0	5
93	3768	0	5
93	3769	0	5
93	3770	0	5
93	3771	0	5
93	3772	0	5
93	3773	0	5
93	3774	0	5
93	3775	0	5
93	3776	0	5
93	3777	0	5
93	3778	0	5
93	3779	0	5
93	3780	0	5
93	3781	0	5
93	3782	0	5
93	3783	0	5
93	3784	0	5
93	3785	0	5
93	3786	0	5
93	3787	0	5
93	3788	0	5
93	3789	0	5
93	3790	0	5
93	3791	0	5
93	3792	0	5
93	3793	0	5
93	3794	0	5
93	3795	0	5
93	3796	0	5
93	3797	0	5
93	3798	0	5
93	3799	0	5
93	3800	0	5
93	3801	0	5
93	3802	0	5
93	3803	0	5
93	3804	0	5
93	3805	0	5
93	3806	0	5
93	3807	0	5
93	3808	0	5
93	3809	0	5
93	3810	0	5
93	3811	0	5
93	3812	0	5
93	3813	0	5
93	3814	0	5
93	3815	0	5
93	3816	0	5
93	3817	0	5
93	3818	0	5
93	3819	0	5
93	3820	0	5
93	3821	0	5
93	3822	0	5
93	3823	0	5
93	3824	0	5
93	3825	0	5
93	3826	0	5
93	3827	0	5
93	3828	0	5
93	3829	0	5
93	3830	0	5
93	3831	0	5
93	3832	0	5
93	3833	0	5
93	3834	0	5
93	3835	0	5
93	3836	0	5
93	3837	0	5
93	3838	0	5
93	3839	0	5
93	3840	0	5
93	3841	0	5
93	3842	0	5
93	3843	0	5
93	3844	0	5
93	3845	0	5
93	3846	0	5
93	3847	0	5
93	3848	0	5
93	3849	0	5
93	3850	0	5
93	3851	0	5
93	3852	0	5
93	3853	0	5
93	3854	0	5
93	3855	0	5
93	3856	0	5
93	3857	0	5
93	3858	0	5
93	3859	0	5
93	3860	0	5
93	3861	0	5
93	3862	0	5
93	3863	0	5
93	3864	0	5
93	3865	0	5
93	3866	0	5
93	3867	0	5
93	3868	0	5
93	3869	0	5
93	3870	0	5
93	3871	0	5
93	3872	0	5
93	3873	0	5
93	3874	0	5
93	3875	0	5
93	3876	0	5
93	3877	0	5
93	3878	0	5
93	3879	0	5
93	3880	0	5
93	3881	0	5
93	3882	0	5
93	3883	0	5
93	3884	0	5
93	3885	0	5
93	3886	0	5
93	3887	0	5
93	3888	0	5
93	3889	0	5
93	3890	0	5
93	3891	0	5
93	3892	0	5
93	3893	0	5
93	3894	0	5
93	3895	0	5
93	3896	0	5
93	3897	0	5
93	3898	0	5
93	3899	0	5
93	3900	0	5
93	3901	0	5
93	3902	0	5
93	3903	0	5
93	3904	0	5
93	3905	0	5
93	3906	0	5
93	3907	0	5
93	3908	0	5
93	3909	0	5
93	3910	0	5
93	3911	0	5
93	3912	0	5
93	3913	0	5
93	3914	0	5
93	3915	0	5
93	3916	0	5
93	3917	0	5
93	3918	0	5
93	3919	0	5
93	3920	0	5
93	3921	0	5
93	3922	0	5
93	3923	0	5
93	3924	0	5
93	3925	0	5
93	3926	0	5
93	3927	0	5
93	3928	0	5
93	3929	0	5
93	3930	0	5
93	3931	0	5
93	3932	0	5
93	3933	0	5
93	3934	0	5
93	3935	0	5
93	3936	0	5
93	3937	0	5
93	3938	0	5
93	3939	0	5
93	3940	0	5
93	3941	0	5
93	3942	0	5
93	3943	0	5
93	3944	0	5
93	3945	0	5
93	3946	0	5
93	3947	0	5
93	3948	0	5
93	3949	0	5
93	3950	0	5
93	3951	0	5
93	3952	0	5
93	3953	0	5
93	3954	0	5
93	3955	0	5
93	3956	0	5
93	3957	0	5
93	3958	0	5
93	3959	0	5
93	3960	0	5
93	3961	0	5
93	3962	0	5
93	3963	0	5
93	3964	0	5
93	3965	0	5
93	3966	0	5
93	3967	0	5
93	3968	0	5
93	3969	0	5
93	3970	0	5
93	3971	0	5
93	3972	0	5
93	3973	0	5
93	3974	0	5
93	3975	0	5
93	3976	0	5
94	3257	0	5
94	3258	0	5
94	3259	0	5
94	3260	0	5
94	3261	0	5
94	3262	0	5
94	3263	0	5
94	3264	0	5
94	3265	0	5
94	3266	0	5
94	3267	0	5
94	3268	0	5
94	3269	0	5
94	3270	0	5
94	3271	0	5
94	3272	0	5
94	3273	0	5
94	3274	0	5
94	3275	0	5
94	3276	0	5
94	3277	0	5
94	3278	0	5
94	3279	0	5
94	3280	0	5
94	3281	0	5
94	3282	0	5
94	3283	0	5
94	3284	0	5
94	3285	0	5
94	3286	0	5
94	3287	0	5
94	3288	0	5
94	3289	0	5
94	3290	0	5
94	3291	0	5
94	3292	0	5
94	3293	0	5
94	3294	0	5
94	3295	0	5
94	3296	0	5
94	3297	0	5
94	3298	0	5
94	3299	0	5
94	3300	0	5
94	3301	0	5
94	3302	0	5
94	3303	0	5
94	3304	0	5
94	3305	0	5
94	3306	0	5
94	3307	0	5
94	3308	0	5
94	3309	0	5
94	3310	0	5
94	3311	0	5
94	3312	0	5
94	3313	0	5
94	3314	0	5
94	3315	0	5
94	3316	0	5
94	3317	0	5
94	3318	0	5
94	3319	0	5
94	3320	0	5
94	3321	0	5
94	3322	0	5
94	3323	0	5
94	3324	0	5
94	3325	0	5
94	3326	0	5
94	3327	0	5
94	3328	0	5
94	3329	0	5
94	3330	0	5
94	3331	0	5
94	3332	0	5
94	3333	0	5
94	3334	0	5
94	3335	0	5
94	3336	0	5
94	3337	0	5
94	3338	0	5
94	3339	0	5
94	3340	0	5
94	3341	0	5
94	3342	0	5
94	3343	0	5
94	3344	0	5
94	3345	0	5
94	3346	0	5
94	3347	0	5
94	3348	0	5
94	3349	0	5
94	3350	0	5
94	3351	0	5
94	3352	0	5
94	3353	0	5
94	3354	0	5
94	3355	0	5
94	3356	0	5
94	3357	0	5
94	3358	0	5
94	3359	0	5
94	3360	0	5
94	3361	0	5
94	3362	0	5
94	3363	0	5
94	3364	0	5
94	3365	0	5
94	3366	0	5
94	3367	0	5
94	3368	0	5
94	3369	0	5
94	3370	0	5
94	3371	0	5
94	3372	0	5
94	3373	0	5
94	3374	0	5
94	3375	0	5
94	3376	0	5
94	3377	0	5
94	3378	0	5
94	3379	0	5
94	3380	0	5
94	3381	0	5
94	3382	0	5
94	3383	0	5
94	3384	0	5
94	3385	0	5
94	3386	0	5
94	3387	0	5
94	3388	0	5
94	3389	0	5
94	3390	0	5
94	3391	0	5
94	3392	0	5
94	3393	0	5
94	3394	0	5
94	3395	0	5
94	3396	0	5
94	3397	0	5
94	3398	0	5
94	3399	0	5
94	3400	0	5
94	3401	0	5
94	3402	0	5
94	3403	0	5
94	3406	0	5
94	3407	0	5
94	3408	0	5
94	3409	0	5
94	3410	0	5
94	3411	0	5
94	3412	0	5
94	3413	0	5
94	3414	0	5
94	3415	0	5
94	3416	0	5
94	3417	0	5
94	3418	0	5
94	3419	0	5
94	3420	0	5
94	3421	0	5
94	3422	0	5
94	3423	0	5
94	3424	0	5
94	3425	0	5
94	3426	0	5
94	3427	0	5
94	3428	0	5
94	3429	0	5
94	3430	0	5
94	3431	0	5
94	3432	0	5
94	3433	0	5
94	3434	0	5
94	3435	0	5
94	3436	0	5
94	3437	0	5
94	3438	0	5
94	3439	0	5
94	3440	0	5
94	3441	0	5
94	3442	0	5
94	3443	0	5
94	3444	0	5
94	3445	0	5
94	3446	0	5
94	3447	0	5
94	3448	0	5
94	3449	0	5
94	3450	0	5
94	3451	0	5
94	3452	0	5
94	3453	0	5
94	3454	0	5
94	3455	0	5
94	3456	0	5
94	3457	0	5
94	3458	0	5
94	3459	0	5
94	3460	0	5
94	3461	0	5
94	3462	0	5
94	3463	0	5
94	3464	0	5
94	3465	0	5
94	3466	0	5
94	3467	0	5
94	3468	0	5
94	3469	0	5
94	3470	0	5
94	3471	0	5
94	3472	0	5
94	3473	0	5
94	3474	0	5
94	3475	0	5
94	3476	0	5
94	3477	0	5
94	3478	0	5
94	3479	0	5
94	3480	0	5
94	3481	0	5
94	3482	0	5
94	3483	0	5
94	3484	0	5
94	3485	0	5
94	3486	0	5
94	3487	0	5
94	3488	0	5
94	3489	0	5
94	3490	0	5
94	3491	0	5
94	3492	0	5
94	3493	0	5
94	3494	0	5
94	3495	0	5
94	3496	0	5
94	3497	0	5
94	3498	0	5
94	3499	0	5
94	3500	0	5
94	3501	0	5
94	3502	0	5
94	3503	0	5
94	3504	0	5
94	3505	0	5
94	3506	0	5
94	3507	0	5
94	3508	0	5
94	3509	0	5
94	3510	0	5
94	3511	0	5
94	3512	0	5
94	3513	0	5
94	3514	0	5
94	3515	0	5
94	3516	0	5
94	3517	0	5
94	3518	0	5
94	3519	0	5
94	3520	0	5
94	3521	0	5
94	3522	0	5
94	3523	0	5
94	3524	0	5
94	3525	0	5
94	3526	0	5
94	3527	0	5
94	3528	0	5
94	3529	0	5
94	3530	0	5
94	3531	0	5
94	3532	0	5
94	3533	0	5
94	3534	0	5
94	3535	0	5
94	3536	0	5
94	3537	0	5
94	3538	0	5
94	3539	0	5
94	3540	0	5
94	3541	0	5
94	3542	0	5
94	3543	0	5
94	3544	0	5
94	3545	0	5
94	3546	0	5
94	3547	0	5
94	3548	0	5
94	3549	0	5
94	3550	0	5
94	3551	0	5
94	3552	0	5
94	3553	0	5
94	3554	0	5
94	3555	0	5
94	3556	0	5
94	3557	0	5
94	3558	0	5
94	3559	0	5
94	3560	0	5
94	3561	0	5
94	3562	0	5
94	3563	0	5
94	3564	0	5
94	3565	0	5
94	3566	0	5
94	3567	0	5
94	3568	0	5
94	3569	0	5
94	3570	0	5
94	3571	0	5
94	3572	0	5
94	3573	0	5
94	3574	0	5
94	3575	0	5
94	3576	0	5
94	3577	0	5
94	3578	0	5
94	3579	0	5
94	3580	0	5
94	3581	0	5
94	3582	0	5
94	3583	0	5
94	3584	0	5
94	3585	0	5
94	3586	0	5
94	3587	0	5
94	3588	0	5
94	3589	0	5
94	3590	0	5
94	3591	0	5
94	3592	0	5
94	3593	0	5
94	3594	0	5
94	3595	0	5
94	3596	0	5
94	3597	0	5
94	3598	0	5
94	3599	0	5
94	3600	0	5
94	3601	0	5
94	3602	0	5
94	3603	0	5
94	3604	0	5
94	3605	0	5
94	3606	0	5
94	3607	0	5
94	3608	0	5
94	3609	0	5
94	3610	0	5
94	3611	0	5
94	3612	0	5
94	3613	0	5
94	3614	0	5
94	3615	0	5
94	3616	0	5
94	3617	0	5
94	3618	0	5
94	3619	0	5
94	3620	0	5
94	3621	0	5
94	3622	0	5
94	3623	0	5
94	3624	0	5
94	3625	0	5
94	3626	0	5
94	3627	0	5
94	3628	0	5
94	3629	0	5
94	3630	0	5
94	3631	0	5
94	3632	0	5
94	3633	0	5
94	3634	0	5
94	3635	0	5
94	3636	0	5
94	3637	0	5
94	3638	0	5
94	3639	0	5
94	3640	0	5
94	3641	0	5
94	3642	0	5
94	3643	0	5
94	3644	0	5
94	3645	0	5
94	3646	0	5
94	3647	0	5
94	3648	0	5
94	3649	0	5
94	3650	0	5
94	3651	0	5
94	3652	0	5
94	3653	0	5
94	3654	0	5
94	3655	0	5
94	3656	0	5
94	3657	0	5
94	3658	0	5
94	3659	0	5
94	3660	0	5
94	3661	0	5
94	3662	0	5
94	3663	0	5
94	3664	0	5
94	3665	0	5
94	3666	0	5
94	3667	0	5
94	3668	0	5
94	3669	0	5
94	3670	0	5
94	3671	0	5
94	3672	0	5
94	3673	0	5
94	3674	0	5
94	3675	0	5
94	3676	0	5
94	3677	0	5
94	3678	0	5
94	3679	0	5
94	3680	0	5
94	3681	0	5
94	3682	0	5
94	3683	0	5
94	3684	0	5
94	3685	0	5
94	3686	0	5
94	3687	0	5
94	3688	0	5
94	3689	0	5
94	3690	0	5
94	3691	0	5
94	3692	0	5
94	3693	0	5
94	3694	0	5
94	3695	0	5
94	3696	0	5
94	3697	0	5
94	3698	0	5
94	3699	0	5
94	3700	0	5
94	3701	0	5
94	3702	0	5
94	3703	0	5
94	3704	0	5
94	3705	0	5
94	3706	0	5
94	3707	0	5
94	3708	0	5
94	3709	0	5
94	3710	0	5
94	3711	0	5
94	3712	0	5
94	3713	0	5
94	3714	0	5
94	3715	0	5
94	3716	0	5
94	3717	0	5
94	3718	0	5
94	3719	0	5
94	3720	0	5
94	3721	0	5
94	3722	0	5
94	3723	0	5
94	3724	0	5
94	3725	0	5
94	3726	0	5
94	3727	0	5
94	3728	0	5
94	3729	0	5
94	3730	0	5
94	3731	0	5
94	3732	0	5
94	3733	0	5
94	3734	0	5
94	3735	0	5
94	3736	0	5
94	3737	0	5
94	3738	0	5
94	3739	0	5
94	3740	0	5
94	3741	0	5
94	3742	0	5
94	3743	0	5
94	3744	0	5
94	3745	0	5
94	3746	0	5
94	3747	0	5
94	3748	0	5
94	3749	0	5
94	3750	0	5
94	3751	0	5
94	3752	0	5
94	3753	0	5
94	3754	0	5
94	3755	0	5
94	3756	0	5
94	3757	0	5
94	3758	0	5
94	3759	0	5
94	3760	0	5
94	3761	0	5
94	3762	0	5
94	3763	0	5
94	3764	0	5
94	3765	0	5
94	3766	0	5
94	3767	0	5
94	3768	0	5
94	3769	0	5
94	3770	0	5
94	3771	0	5
94	3772	0	5
94	3773	0	5
94	3774	0	5
94	3775	0	5
94	3776	0	5
94	3777	0	5
94	3778	0	5
94	3779	0	5
94	3780	0	5
94	3781	0	5
94	3782	0	5
94	3783	0	5
94	3784	0	5
94	3785	0	5
94	3786	0	5
94	3787	0	5
94	3788	0	5
94	3789	0	5
94	3790	0	5
94	3791	0	5
94	3792	0	5
94	3793	0	5
94	3794	0	5
94	3795	0	5
94	3796	0	5
94	3797	0	5
94	3798	0	5
94	3799	0	5
94	3800	0	5
94	3801	0	5
94	3802	0	5
94	3803	0	5
94	3804	0	5
94	3805	0	5
94	3806	0	5
94	3807	0	5
94	3808	0	5
94	3809	0	5
94	3810	0	5
94	3811	0	5
94	3812	0	5
94	3813	0	5
94	3814	0	5
94	3815	0	5
94	3816	0	5
94	3817	0	5
94	3818	0	5
94	3819	0	5
94	3820	0	5
94	3821	0	5
94	3822	0	5
94	3823	0	5
94	3824	0	5
94	3825	0	5
94	3826	0	5
94	3827	0	5
94	3828	0	5
94	3829	0	5
94	3830	0	5
94	3831	0	5
94	3832	0	5
94	3833	0	5
94	3834	0	5
94	3835	0	5
94	3836	0	5
94	3837	0	5
94	3838	0	5
94	3839	0	5
94	3840	0	5
94	3841	0	5
94	3842	0	5
94	3843	0	5
94	3844	0	5
94	3845	0	5
94	3846	0	5
94	3847	0	5
94	3848	0	5
94	3849	0	5
94	3850	0	5
94	3851	0	5
94	3852	0	5
94	3853	0	5
94	3854	0	5
94	3855	0	5
94	3856	0	5
94	3857	0	5
94	3858	0	5
94	3859	0	5
94	3860	0	5
94	3861	0	5
94	3862	0	5
94	3863	0	5
94	3864	0	5
94	3865	0	5
94	3866	0	5
94	3867	0	5
94	3868	0	5
94	3869	0	5
94	3870	0	5
94	3871	0	5
94	3872	0	5
94	3873	0	5
94	3874	0	5
94	3875	0	5
94	3876	0	5
94	3877	0	5
94	3878	0	5
94	3879	0	5
94	3880	0	5
94	3881	0	5
94	3882	0	5
94	3883	0	5
94	3884	0	5
94	3885	0	5
94	3886	0	5
94	3887	0	5
94	3888	0	5
94	3889	0	5
94	3890	0	5
94	3891	0	5
94	3892	0	5
94	3893	0	5
94	3894	0	5
94	3895	0	5
94	3896	0	5
94	3897	0	5
94	3898	0	5
94	3899	0	5
94	3900	0	5
94	3901	0	5
94	3902	0	5
94	3903	0	5
94	3904	0	5
94	3905	0	5
94	3906	0	5
94	3907	0	5
94	3908	0	5
94	3909	0	5
94	3910	0	5
94	3911	0	5
94	3912	0	5
94	3913	0	5
94	3914	0	5
94	3915	0	5
94	3916	0	5
94	3917	0	5
94	3918	0	5
94	3919	0	5
94	3920	0	5
94	3921	0	5
94	3922	0	5
94	3923	0	5
94	3924	0	5
94	3925	0	5
94	3926	0	5
94	3927	0	5
94	3928	0	5
94	3929	0	5
94	3930	0	5
94	3931	0	5
94	3932	0	5
94	3933	0	5
94	3934	0	5
94	3935	0	5
94	3936	0	5
94	3937	0	5
94	3938	0	5
94	3939	0	5
94	3940	0	5
94	3941	0	5
94	3942	0	5
94	3943	0	5
94	3944	0	5
94	3945	0	5
94	3946	0	5
94	3947	0	5
94	3948	0	5
94	3949	0	5
94	3950	0	5
94	3951	0	5
94	3952	0	5
94	3953	0	5
94	3954	0	5
94	3955	0	5
94	3956	0	5
94	3957	0	5
94	3958	0	5
94	3959	0	5
94	3960	0	5
94	3961	0	5
94	3962	0	5
94	3963	0	5
94	3964	0	5
94	3965	0	5
94	3966	0	5
94	3967	0	5
94	3968	0	5
94	3969	0	5
94	3970	0	5
94	3971	0	5
94	3972	0	5
94	3973	0	5
94	3974	0	5
94	3975	0	5
94	3976	0	5
95	3257	0	6
95	3258	0	6
95	3259	0	6
95	3260	0	6
95	3261	0	6
95	3262	0	6
95	3263	0	6
95	3264	0	6
95	3265	0	6
95	3266	0	6
95	3267	0	6
95	3268	0	6
95	3269	0	6
95	3270	0	6
95	3271	0	6
95	3272	0	6
95	3273	0	6
95	3274	0	6
95	3275	0	6
95	3276	0	6
95	3277	0	6
95	3278	0	6
95	3279	0	6
95	3280	0	6
95	3281	0	6
95	3282	0	6
95	3283	0	6
95	3284	0	6
95	3285	0	6
95	3286	0	6
95	3287	0	6
95	3288	0	6
95	3289	0	6
95	3290	0	6
95	3291	0	6
95	3292	0	6
95	3293	0	6
95	3294	0	6
95	3295	0	6
95	3296	0	6
95	3297	0	6
95	3298	0	6
95	3299	0	6
95	3300	0	6
95	3301	0	6
95	3302	0	6
95	3303	0	6
95	3304	0	6
95	3305	0	6
95	3306	0	6
95	3307	0	6
95	3308	0	6
95	3309	0	6
95	3310	0	6
95	3311	0	6
95	3312	0	6
95	3313	0	6
95	3314	0	6
95	3315	0	6
95	3316	0	6
95	3317	0	6
95	3318	0	6
95	3319	0	6
95	3320	0	6
95	3321	0	6
95	3322	0	6
95	3323	0	6
95	3324	0	6
95	3325	0	6
95	3326	0	6
95	3327	0	6
95	3328	0	6
95	3329	0	6
95	3330	0	6
95	3331	0	6
95	3332	0	6
95	3333	0	6
95	3334	0	6
95	3335	0	6
95	3336	0	6
95	3337	0	6
95	3338	0	6
95	3339	0	6
95	3340	0	6
95	3341	0	6
95	3342	0	6
95	3343	0	6
95	3344	0	6
95	3345	0	6
95	3346	0	6
95	3347	0	6
95	3348	0	6
95	3349	0	6
95	3350	0	6
95	3351	0	6
95	3352	0	6
95	3353	0	6
95	3354	0	6
95	3355	0	6
95	3356	0	6
95	3357	0	6
95	3358	0	6
95	3359	0	6
95	3360	0	6
95	3361	0	6
95	3362	0	6
95	3363	0	6
95	3364	0	6
95	3365	0	6
95	3366	0	6
95	3367	0	6
95	3368	0	6
95	3369	0	6
95	3370	0	6
95	3371	0	6
95	3372	0	6
95	3373	0	6
95	3374	0	6
95	3375	0	6
95	3376	0	6
95	3377	0	6
95	3378	0	6
95	3379	0	6
95	3380	0	6
95	3381	0	6
95	3382	0	6
95	3383	0	6
95	3384	0	6
95	3385	0	6
95	3386	0	6
95	3387	0	6
95	3388	0	6
95	3389	0	6
95	3390	0	6
95	3391	0	6
95	3392	0	6
95	3393	0	6
95	3394	0	6
95	3395	0	6
95	3396	0	6
95	3397	0	6
95	3398	0	6
95	3399	0	6
95	3400	0	6
95	3401	0	6
95	3402	0	6
95	3403	0	6
95	3404	0	6
95	3405	0	6
95	3406	0	6
95	3407	0	6
95	3408	0	6
95	3409	0	6
95	3410	0	6
95	3411	0	6
95	3412	0	6
95	3413	0	6
95	3414	0	6
95	3415	0	6
95	3416	0	6
95	3417	0	6
95	3418	0	6
95	3419	0	6
95	3420	0	6
95	3421	0	6
95	3422	0	6
95	3423	0	6
95	3424	0	6
95	3425	0	6
95	3426	0	6
95	3427	0	6
95	3428	0	6
95	3429	0	6
95	3430	0	6
95	3431	0	6
95	3432	0	6
95	3433	0	6
95	3434	0	6
95	3435	0	6
95	3436	0	6
95	3437	0	6
95	3438	0	6
95	3439	0	6
95	3440	0	6
95	3441	0	6
95	3442	0	6
95	3443	0	6
95	3444	0	6
95	3445	0	6
95	3446	0	6
95	3447	0	6
95	3448	0	6
95	3449	0	6
95	3450	0	6
95	3451	0	6
95	3452	0	6
95	3453	0	6
95	3454	0	6
95	3455	0	6
95	3456	0	6
95	3457	0	6
95	3458	0	6
95	3459	0	6
95	3460	0	6
95	3461	0	6
95	3462	0	6
95	3463	0	6
95	3464	0	6
95	3465	0	6
95	3466	0	6
95	3467	0	6
95	3468	0	6
95	3469	0	6
95	3470	0	6
95	3471	0	6
95	3472	0	6
95	3473	0	6
95	3474	0	6
95	3475	0	6
95	3476	0	6
95	3477	0	6
95	3478	0	6
95	3479	0	6
95	3480	0	6
95	3481	0	6
95	3482	0	6
95	3483	0	6
95	3484	0	6
95	3485	0	6
95	3486	0	6
95	3487	0	6
95	3488	0	6
95	3489	0	6
95	3490	0	6
95	3491	0	6
95	3492	0	6
95	3493	0	6
95	3494	0	6
95	3495	0	6
95	3496	0	6
95	3497	0	6
95	3498	0	6
95	3499	0	6
95	3500	0	6
95	3501	0	6
95	3502	0	6
95	3503	0	6
95	3504	0	6
95	3505	0	6
95	3506	0	6
95	3507	0	6
95	3508	0	6
95	3509	0	6
95	3510	0	6
95	3511	0	6
95	3512	0	6
95	3513	0	6
95	3514	0	6
95	3515	0	6
95	3516	0	6
95	3517	0	6
95	3518	0	6
95	3519	0	6
95	3520	0	6
95	3521	0	6
95	3522	0	6
95	3523	0	6
95	3524	0	6
95	3525	0	6
95	3526	0	6
95	3527	0	6
95	3528	0	6
95	3529	0	6
95	3530	0	6
95	3531	0	6
95	3532	0	6
95	3533	0	6
95	3534	0	6
95	3535	0	6
95	3536	0	6
95	3537	0	6
95	3538	0	6
95	3539	0	6
95	3540	0	6
95	3541	0	6
95	3542	0	6
95	3543	0	6
95	3544	0	6
95	3545	0	6
95	3546	0	6
95	3547	0	6
95	3548	0	6
95	3549	0	6
95	3550	0	6
95	3551	0	6
95	3552	0	6
95	3553	0	6
95	3554	0	6
95	3555	0	6
95	3556	0	6
95	3557	0	6
95	3558	0	6
95	3559	0	6
95	3560	0	6
95	3561	0	6
95	3562	0	6
95	3563	0	6
95	3564	0	6
95	3565	0	6
95	3566	0	6
95	3567	0	6
95	3568	0	6
95	3569	0	6
95	3570	0	6
95	3571	0	6
95	3572	0	6
95	3573	0	6
95	3574	0	6
95	3575	0	6
95	3576	0	6
95	3577	0	6
95	3578	0	6
95	3579	0	6
95	3580	0	6
95	3581	0	6
95	3582	0	6
95	3583	0	6
95	3584	0	6
95	3585	0	6
95	3586	0	6
95	3587	0	6
95	3588	0	6
95	3589	0	6
95	3590	0	6
95	3591	0	6
95	3592	0	6
95	3593	0	6
95	3594	0	6
95	3595	0	6
95	3596	0	6
95	3597	0	6
95	3598	0	6
95	3599	0	6
95	3600	0	6
95	3601	0	6
95	3602	0	6
95	3603	0	6
95	3604	0	6
95	3605	0	6
95	3606	0	6
95	3607	0	6
95	3608	0	6
95	3609	0	6
95	3610	0	6
95	3611	0	6
95	3612	0	6
95	3613	0	6
95	3614	0	6
95	3615	0	6
95	3616	0	6
95	3617	0	6
95	3618	0	6
95	3619	0	6
95	3620	0	6
95	3621	0	6
95	3622	0	6
95	3623	0	6
95	3624	0	6
95	3625	0	6
95	3626	0	6
95	3627	0	6
95	3628	0	6
95	3629	0	6
95	3630	0	6
95	3631	0	6
95	3632	0	6
95	3633	0	6
95	3634	0	6
95	3635	0	6
95	3636	0	6
95	3637	0	6
95	3638	0	6
95	3639	0	6
95	3640	0	6
95	3641	0	6
95	3642	0	6
95	3643	0	6
95	3644	0	6
95	3645	0	6
95	3646	0	6
95	3647	0	6
95	3648	0	6
95	3649	0	6
95	3650	0	6
95	3651	0	6
95	3652	0	6
95	3653	0	6
95	3654	0	6
95	3655	0	6
95	3656	0	6
95	3657	0	6
95	3658	0	6
95	3659	0	6
95	3660	0	6
95	3661	0	6
95	3662	0	6
95	3663	0	6
95	3664	0	6
95	3665	0	6
95	3666	0	6
95	3667	0	6
95	3668	0	6
95	3669	0	6
95	3670	0	6
95	3671	0	6
95	3672	0	6
95	3673	0	6
95	3674	0	6
95	3675	0	6
95	3676	0	6
95	3677	0	6
95	3678	0	6
95	3679	0	6
95	3680	0	6
95	3681	0	6
95	3682	0	6
95	3683	0	6
95	3684	0	6
95	3685	0	6
95	3686	0	6
95	3687	0	6
95	3688	0	6
95	3689	0	6
95	3690	0	6
95	3691	0	6
95	3692	0	6
95	3693	0	6
95	3694	0	6
95	3695	0	6
95	3696	0	6
95	3697	0	6
95	3698	0	6
95	3699	0	6
95	3700	0	6
95	3701	0	6
95	3702	0	6
95	3703	0	6
95	3704	0	6
95	3705	0	6
95	3706	0	6
95	3707	0	6
95	3708	0	6
95	3709	0	6
95	3710	0	6
95	3711	0	6
95	3712	0	6
95	3713	0	6
95	3714	0	6
95	3715	0	6
95	3716	0	6
95	3717	0	6
95	3718	0	6
95	3719	0	6
95	3720	0	6
95	3721	0	6
95	3722	0	6
95	3723	0	6
95	3724	0	6
95	3725	0	6
95	3726	0	6
95	3727	0	6
95	3728	0	6
95	3729	0	6
95	3730	0	6
95	3731	0	6
95	3732	0	6
95	3733	0	6
95	3734	0	6
95	3735	0	6
95	3736	0	6
95	3737	0	6
95	3738	0	6
95	3739	0	6
95	3740	0	6
95	3741	0	6
95	3742	0	6
95	3743	0	6
95	3744	0	6
95	3745	0	6
95	3746	0	6
95	3747	0	6
95	3748	0	6
95	3749	0	6
95	3750	0	6
95	3751	0	6
95	3752	0	6
95	3753	0	6
95	3754	0	6
95	3755	0	6
95	3756	0	6
95	3757	0	6
95	3758	0	6
95	3759	0	6
95	3760	0	6
95	3761	0	6
95	3762	0	6
95	3763	0	6
95	3764	0	6
95	3765	0	6
95	3766	0	6
95	3767	0	6
95	3768	0	6
95	3769	0	6
95	3770	0	6
95	3771	0	6
95	3772	0	6
95	3773	0	6
95	3774	0	6
95	3775	0	6
95	3776	0	6
95	3777	0	6
95	3778	0	6
95	3779	0	6
95	3780	0	6
95	3781	0	6
95	3782	0	6
95	3783	0	6
95	3784	0	6
95	3785	0	6
95	3786	0	6
95	3787	0	6
95	3788	0	6
95	3789	0	6
95	3790	0	6
95	3791	0	6
95	3792	0	6
95	3793	0	6
95	3794	0	6
95	3795	0	6
95	3796	0	6
95	3797	0	6
95	3798	0	6
95	3799	0	6
95	3800	0	6
95	3801	0	6
95	3802	0	6
95	3803	0	6
95	3804	0	6
95	3805	0	6
95	3806	0	6
95	3807	0	6
95	3808	0	6
95	3809	0	6
95	3810	0	6
95	3811	0	6
95	3812	0	6
95	3813	0	6
95	3814	0	6
95	3815	0	6
95	3816	0	6
95	3817	0	6
95	3818	0	6
95	3819	0	6
95	3820	0	6
95	3821	0	6
95	3822	0	6
95	3823	0	6
95	3824	0	6
95	3825	0	6
95	3826	0	6
95	3827	0	6
95	3828	0	6
95	3829	0	6
95	3830	0	6
95	3831	0	6
95	3832	0	6
95	3833	0	6
95	3834	0	6
95	3835	0	6
95	3836	0	6
95	3837	0	6
95	3838	0	6
95	3839	0	6
95	3840	0	6
95	3841	0	6
95	3842	0	6
95	3843	0	6
95	3844	0	6
95	3845	0	6
95	3846	0	6
95	3847	0	6
95	3848	0	6
95	3849	0	6
95	3850	0	6
95	3851	0	6
95	3852	0	6
95	3853	0	6
95	3854	0	6
95	3855	0	6
95	3856	0	6
95	3857	0	6
95	3858	0	6
95	3859	0	6
95	3860	0	6
95	3861	0	6
95	3862	0	6
95	3863	0	6
95	3864	0	6
95	3865	0	6
95	3866	0	6
95	3867	0	6
95	3868	0	6
95	3869	0	6
95	3870	0	6
95	3871	0	6
95	3872	0	6
95	3873	0	6
95	3874	0	6
95	3875	0	6
95	3876	0	6
95	3877	0	6
95	3878	0	6
95	3879	0	6
95	3880	0	6
95	3881	0	6
95	3882	0	6
95	3883	0	6
95	3884	0	6
95	3885	0	6
95	3886	0	6
95	3887	0	6
95	3888	0	6
95	3889	0	6
95	3890	0	6
95	3891	0	6
95	3892	0	6
95	3893	0	6
95	3894	0	6
95	3895	0	6
95	3896	0	6
95	3897	0	6
95	3898	0	6
95	3899	0	6
95	3900	0	6
95	3901	0	6
95	3902	0	6
95	3903	0	6
95	3904	0	6
95	3905	0	6
95	3906	0	6
95	3907	0	6
95	3908	0	6
95	3909	0	6
95	3910	0	6
95	3911	0	6
95	3912	0	6
95	3913	0	6
95	3914	0	6
95	3915	0	6
95	3916	0	6
95	3917	0	6
95	3918	0	6
95	3919	0	6
95	3920	0	6
95	3921	0	6
95	3922	0	6
95	3923	0	6
95	3924	0	6
95	3925	0	6
95	3926	0	6
95	3927	0	6
95	3928	0	6
95	3929	0	6
95	3930	0	6
95	3931	0	6
95	3932	0	6
95	3933	0	6
95	3934	0	6
95	3935	0	6
95	3936	0	6
95	3937	0	6
95	3938	0	6
95	3939	0	6
95	3940	0	6
95	3941	0	6
95	3942	0	6
95	3943	0	6
95	3944	0	6
95	3945	0	6
95	3946	0	6
95	3947	0	6
95	3948	0	6
95	3949	0	6
95	3950	0	6
95	3951	0	6
95	3952	0	6
95	3953	0	6
95	3954	0	6
95	3955	0	6
95	3956	0	6
95	3957	0	6
95	3958	0	6
95	3959	0	6
95	3960	0	6
95	3961	0	6
95	3962	0	6
95	3963	0	6
95	3964	0	6
95	3965	0	6
95	3966	0	6
95	3967	0	6
95	3968	0	6
95	3969	0	6
95	3970	0	6
95	3971	0	6
95	3972	0	6
95	3973	0	6
95	3974	0	6
95	3975	0	6
95	3976	0	6
96	3257	0	18
96	3258	0	18
96	3259	0	18
96	3260	0	18
96	3261	0	18
96	3262	0	18
96	3263	0	18
96	3264	0	18
96	3265	0	18
96	3266	0	18
96	3267	0	18
96	3268	0	18
96	3269	0	18
96	3270	0	18
96	3271	0	18
96	3272	0	18
96	3273	0	18
96	3274	0	18
96	3275	0	18
96	3276	0	18
96	3277	0	18
96	3278	0	18
96	3279	0	18
96	3280	0	18
96	3281	0	18
96	3282	0	18
96	3283	0	18
96	3284	0	18
96	3285	0	18
96	3286	0	18
96	3287	0	18
96	3288	0	18
96	3289	0	18
96	3290	0	18
96	3291	0	18
96	3292	0	18
96	3293	0	18
96	3294	0	18
96	3295	0	18
96	3296	0	18
96	3297	0	18
96	3298	0	18
96	3299	0	18
96	3300	0	18
96	3301	0	18
96	3302	0	18
96	3303	0	18
96	3304	0	18
96	3305	0	18
96	3306	0	18
96	3307	0	18
96	3308	0	18
96	3309	0	18
96	3310	0	18
96	3311	0	18
96	3312	0	18
96	3313	0	18
96	3314	0	18
96	3315	0	18
96	3316	0	18
96	3317	0	18
96	3318	0	18
96	3319	0	18
96	3320	0	18
96	3321	0	18
96	3322	0	18
96	3323	0	18
96	3324	0	18
96	3325	0	18
96	3326	0	18
96	3327	0	18
96	3328	0	18
96	3329	0	18
96	3330	0	18
96	3331	0	18
96	3332	0	18
96	3333	0	18
96	3334	0	18
96	3335	0	18
96	3336	0	18
96	3337	0	18
96	3338	0	18
96	3339	0	18
96	3340	0	18
96	3341	0	18
96	3342	0	18
96	3343	0	18
96	3344	0	18
96	3345	0	18
96	3346	0	18
96	3347	0	18
96	3348	0	18
96	3349	0	18
96	3350	0	18
96	3351	0	18
96	3352	0	18
96	3353	0	18
96	3354	0	18
96	3355	0	18
96	3356	0	18
96	3357	0	18
96	3358	0	18
96	3359	0	18
96	3360	0	18
96	3361	0	18
96	3362	0	18
96	3363	0	18
96	3364	0	18
96	3365	0	18
96	3366	0	18
96	3367	0	18
96	3368	0	18
96	3369	0	18
96	3370	0	18
96	3371	0	18
96	3372	0	18
96	3373	0	18
96	3374	0	18
96	3375	0	18
96	3376	0	18
96	3377	0	18
96	3378	0	18
96	3379	0	18
96	3380	0	18
96	3381	0	18
96	3382	0	18
96	3383	0	18
96	3384	0	18
96	3385	0	18
96	3386	0	18
96	3387	0	18
96	3388	0	18
96	3389	0	18
96	3390	0	18
96	3391	0	18
96	3392	0	18
96	3393	0	18
96	3394	0	18
96	3395	0	18
96	3396	0	18
96	3397	0	18
96	3398	0	18
96	3399	0	18
96	3400	0	18
96	3401	0	18
96	3402	0	18
96	3403	0	18
96	3404	0	18
96	3405	0	18
96	3406	0	18
96	3407	0	18
96	3408	0	18
96	3409	0	18
96	3410	0	18
96	3411	0	18
96	3412	0	18
96	3413	0	18
96	3414	0	18
96	3415	0	18
96	3416	0	18
96	3417	0	18
96	3418	0	18
96	3419	0	18
96	3420	0	18
96	3421	0	18
96	3422	0	18
96	3423	0	18
96	3424	0	18
96	3425	0	18
96	3426	0	18
96	3427	0	18
96	3428	0	18
96	3429	0	18
96	3430	0	18
96	3431	0	18
96	3432	0	18
96	3433	0	18
96	3434	0	18
96	3435	0	18
96	3436	0	18
96	3437	0	18
96	3438	0	18
96	3439	0	18
96	3440	0	18
96	3441	0	18
96	3442	0	18
96	3443	0	18
96	3444	0	18
96	3445	0	18
96	3446	0	18
96	3447	0	18
96	3448	0	18
96	3449	0	18
96	3450	0	18
96	3451	0	18
96	3452	0	18
96	3453	0	18
96	3454	0	18
96	3455	0	18
96	3456	0	18
96	3457	0	18
96	3458	0	18
96	3459	0	18
96	3460	0	18
96	3461	0	18
96	3462	0	18
96	3463	0	18
96	3464	0	18
96	3465	0	18
96	3466	0	18
96	3467	0	18
96	3468	0	18
96	3469	0	18
96	3470	0	18
96	3471	0	18
96	3472	0	18
96	3473	0	18
96	3474	0	18
96	3475	0	18
96	3476	0	18
96	3477	0	18
96	3478	0	18
96	3479	0	18
96	3480	0	18
96	3481	0	18
96	3482	0	18
96	3483	0	18
96	3484	0	18
96	3485	0	18
96	3486	0	18
96	3487	0	18
96	3488	0	18
96	3489	0	18
96	3490	0	18
96	3491	0	18
96	3492	0	18
96	3493	0	18
96	3494	0	18
96	3495	0	18
96	3496	0	18
96	3497	0	18
96	3498	0	18
96	3499	0	18
96	3500	0	18
96	3501	0	18
96	3502	0	18
96	3503	0	18
96	3504	0	18
96	3505	0	18
96	3506	0	18
96	3507	0	18
96	3508	0	18
96	3509	0	18
96	3510	0	18
96	3511	0	18
96	3512	0	18
96	3513	0	18
96	3514	0	18
96	3515	0	18
96	3516	0	18
96	3517	0	18
96	3518	0	18
96	3519	0	18
96	3520	0	18
96	3521	0	18
96	3522	0	18
96	3523	0	18
96	3524	0	18
96	3525	0	18
96	3526	0	18
96	3527	0	18
96	3528	0	18
96	3529	0	18
96	3530	0	18
96	3531	0	18
96	3532	0	18
96	3533	0	18
96	3534	0	18
96	3535	0	18
96	3536	0	18
96	3537	0	18
96	3538	0	18
96	3539	0	18
96	3540	0	18
96	3541	0	18
96	3542	0	18
96	3543	0	18
96	3544	0	18
96	3545	0	18
96	3546	0	18
96	3547	0	18
96	3548	0	18
96	3549	0	18
96	3550	0	18
96	3551	0	18
96	3552	0	18
96	3553	0	18
96	3554	0	18
96	3555	0	18
96	3556	0	18
96	3557	0	18
96	3558	0	18
96	3559	0	18
96	3560	0	18
96	3561	0	18
96	3562	0	18
96	3563	0	18
96	3564	0	18
96	3565	0	18
96	3566	0	18
96	3567	0	18
96	3568	0	18
96	3569	0	18
96	3570	0	18
96	3571	0	18
96	3572	0	18
96	3573	0	18
96	3574	0	18
96	3575	0	18
96	3576	0	18
96	3577	0	18
96	3578	0	18
96	3579	0	18
96	3580	0	18
96	3581	0	18
96	3582	0	18
96	3583	0	18
96	3584	0	18
96	3585	0	18
96	3586	0	18
96	3587	0	18
96	3588	0	18
96	3589	0	18
96	3590	0	18
96	3591	0	18
96	3592	0	18
96	3593	0	18
96	3594	0	18
96	3595	0	18
96	3596	0	18
96	3597	0	18
96	3598	0	18
96	3599	0	18
96	3600	0	18
96	3601	0	18
96	3602	0	18
96	3603	0	18
96	3604	0	18
96	3605	0	18
96	3606	0	18
96	3607	0	18
96	3608	0	18
96	3609	0	18
96	3610	0	18
96	3611	0	18
96	3612	0	18
96	3613	0	18
96	3614	0	18
96	3615	0	18
96	3616	0	18
96	3617	0	18
96	3618	0	18
96	3619	0	18
96	3620	0	18
96	3621	0	18
96	3622	0	18
96	3623	0	18
96	3624	0	18
96	3625	0	18
96	3626	0	18
96	3627	0	18
96	3628	0	18
96	3629	0	18
96	3630	0	18
96	3631	0	18
96	3632	0	18
96	3633	0	18
96	3634	0	18
96	3635	0	18
96	3636	0	18
96	3637	0	18
96	3638	0	18
96	3639	0	18
96	3640	0	18
96	3641	0	18
96	3642	0	18
96	3643	0	18
96	3644	0	18
96	3645	0	18
96	3646	0	18
96	3647	0	18
96	3648	0	18
96	3649	0	18
96	3650	0	18
96	3651	0	18
96	3652	0	18
96	3653	0	18
96	3654	0	18
96	3655	0	18
96	3656	0	18
96	3657	0	18
96	3658	0	18
96	3659	0	18
96	3660	0	18
96	3661	0	18
96	3662	0	18
96	3663	0	18
96	3664	0	18
96	3665	0	18
96	3666	0	18
96	3667	0	18
96	3668	0	18
96	3669	0	18
96	3670	0	18
96	3671	0	18
96	3672	0	18
96	3673	0	18
96	3674	0	18
96	3675	0	18
96	3676	0	18
96	3677	0	18
96	3678	0	18
96	3679	0	18
96	3680	0	18
96	3681	0	18
96	3682	0	18
96	3683	0	18
96	3684	0	18
96	3685	0	18
96	3686	0	18
96	3687	0	18
96	3688	0	18
96	3689	0	18
96	3690	0	18
96	3691	0	18
96	3692	0	18
96	3693	0	18
96	3694	0	18
96	3695	0	18
96	3696	0	18
96	3697	0	18
96	3698	0	18
96	3699	0	18
96	3700	0	18
96	3701	0	18
96	3702	0	18
96	3703	0	18
96	3704	0	18
96	3705	0	18
96	3706	0	18
96	3707	0	18
96	3708	0	18
96	3709	0	18
96	3710	0	18
96	3711	0	18
96	3712	0	18
96	3713	0	18
96	3714	0	18
96	3715	0	18
96	3716	0	18
96	3717	0	18
96	3718	0	18
96	3719	0	18
96	3720	0	18
96	3721	0	18
96	3722	0	18
96	3723	0	18
96	3724	0	18
96	3725	0	18
96	3726	0	18
96	3727	0	18
96	3728	0	18
96	3729	0	18
96	3730	0	18
96	3731	0	18
96	3732	0	18
96	3733	0	18
96	3734	0	18
96	3735	0	18
96	3736	0	18
96	3737	0	18
96	3738	0	18
96	3739	0	18
96	3740	0	18
96	3741	0	18
96	3742	0	18
96	3743	0	18
96	3744	0	18
96	3745	0	18
96	3746	0	18
96	3747	0	18
96	3748	0	18
96	3749	0	18
96	3750	0	18
96	3751	0	18
96	3752	0	18
96	3753	0	18
96	3754	0	18
96	3755	0	18
96	3756	0	18
96	3757	0	18
96	3758	0	18
96	3759	0	18
96	3760	0	18
96	3761	0	18
96	3762	0	18
96	3763	0	18
96	3764	0	18
96	3765	0	18
96	3766	0	18
96	3767	0	18
96	3768	0	18
96	3769	0	18
96	3770	0	18
96	3771	0	18
96	3772	0	18
96	3773	0	18
96	3774	0	18
96	3775	0	18
96	3776	0	18
96	3777	0	18
96	3778	0	18
96	3779	0	18
96	3780	0	18
96	3781	0	18
96	3782	0	18
96	3783	0	18
96	3784	0	18
96	3785	0	18
96	3786	0	18
96	3787	0	18
96	3788	0	18
96	3789	0	18
96	3790	0	18
96	3791	0	18
96	3792	0	18
96	3793	0	18
96	3794	0	18
96	3795	0	18
96	3796	0	18
96	3797	0	18
96	3798	0	18
96	3799	0	18
96	3800	0	18
96	3801	0	18
96	3802	0	18
96	3803	0	18
96	3804	0	18
96	3805	0	18
96	3806	0	18
96	3807	0	18
96	3808	0	18
96	3809	0	18
96	3810	0	18
96	3811	0	18
96	3812	0	18
96	3813	0	18
96	3814	0	18
96	3815	0	18
96	3816	0	18
96	3817	0	18
96	3818	0	18
96	3819	0	18
96	3820	0	18
96	3821	0	18
96	3822	0	18
96	3823	0	18
96	3824	0	18
96	3825	0	18
96	3826	0	18
96	3827	0	18
96	3828	0	18
96	3829	0	18
96	3830	0	18
96	3831	0	18
96	3832	0	18
96	3833	0	18
96	3834	0	18
96	3835	0	18
96	3836	0	18
96	3837	0	18
96	3838	0	18
96	3839	0	18
96	3840	0	18
96	3841	0	18
96	3842	0	18
96	3843	0	18
96	3844	0	18
96	3845	0	18
96	3846	0	18
96	3847	0	18
96	3848	0	18
96	3849	0	18
96	3850	0	18
96	3851	0	18
96	3852	0	18
96	3853	0	18
96	3854	0	18
96	3855	0	18
96	3856	0	18
96	3857	0	18
96	3858	0	18
96	3859	0	18
96	3860	0	18
96	3861	0	18
96	3862	0	18
96	3863	0	18
96	3864	0	18
96	3865	0	18
96	3866	0	18
96	3867	0	18
96	3868	0	18
96	3869	0	18
96	3870	0	18
96	3871	0	18
96	3872	0	18
96	3873	0	18
96	3874	0	18
96	3875	0	18
96	3876	0	18
96	3877	0	18
96	3878	0	18
96	3879	0	18
96	3880	0	18
96	3881	0	18
96	3882	0	18
96	3883	0	18
96	3884	0	18
96	3885	0	18
96	3886	0	18
96	3887	0	18
96	3888	0	18
96	3889	0	18
96	3890	0	18
96	3891	0	18
96	3892	0	18
96	3893	0	18
96	3894	0	18
96	3895	0	18
96	3896	0	18
96	3897	0	18
96	3898	0	18
96	3899	0	18
96	3900	0	18
96	3901	0	18
96	3902	0	18
96	3903	0	18
96	3904	0	18
96	3905	0	18
96	3906	0	18
96	3907	0	18
96	3908	0	18
96	3909	0	18
96	3910	0	18
96	3911	0	18
96	3912	0	18
96	3913	0	18
96	3914	0	18
96	3915	0	18
96	3916	0	18
96	3917	0	18
96	3918	0	18
96	3919	0	18
96	3920	0	18
96	3921	0	18
96	3922	0	18
96	3923	0	18
96	3924	0	18
96	3925	0	18
96	3926	0	18
96	3927	0	18
96	3928	0	18
96	3929	0	18
96	3930	0	18
96	3931	0	18
96	3932	0	18
96	3933	0	18
96	3934	0	18
96	3935	0	18
96	3936	0	18
96	3937	0	18
96	3938	0	18
96	3939	0	18
96	3940	0	18
96	3941	0	18
96	3942	0	18
96	3943	0	18
96	3944	0	18
96	3945	0	18
96	3946	0	18
96	3947	0	18
96	3948	0	18
96	3949	0	18
96	3950	0	18
96	3951	0	18
96	3952	0	18
96	3953	0	18
96	3954	0	18
96	3955	0	18
96	3956	0	18
96	3957	0	18
96	3958	0	18
96	3959	0	18
96	3960	0	18
96	3961	0	18
96	3962	0	18
96	3963	0	18
96	3964	0	18
96	3965	0	18
96	3966	0	18
96	3967	0	18
96	3968	0	18
96	3969	0	18
96	3970	0	18
96	3971	0	18
96	3972	0	18
96	3973	0	18
96	3974	0	18
96	3975	0	18
96	3976	0	18
97	3257	0	11
97	3258	0	11
97	3259	0	11
97	3260	0	11
97	3261	0	11
97	3262	0	11
97	3263	0	11
97	3264	0	11
97	3265	0	11
97	3266	0	11
97	3267	0	11
97	3268	0	11
97	3269	0	11
97	3270	0	11
97	3271	0	11
97	3272	0	11
97	3273	0	11
97	3274	0	11
97	3275	0	11
97	3276	0	11
97	3277	0	11
97	3278	0	11
97	3279	0	11
97	3280	0	11
97	3281	0	11
97	3282	0	11
97	3283	0	11
97	3284	0	11
97	3285	0	11
97	3286	0	11
97	3287	0	11
97	3288	0	11
97	3289	0	11
97	3290	0	11
97	3291	0	11
97	3292	0	11
97	3293	0	11
97	3294	0	11
97	3295	0	11
97	3296	0	11
97	3297	0	11
97	3298	0	11
97	3299	0	11
97	3300	0	11
97	3301	0	11
97	3302	0	11
97	3303	0	11
97	3304	0	11
97	3305	0	11
97	3306	0	11
97	3307	0	11
97	3308	0	11
97	3309	0	11
97	3310	0	11
97	3311	0	11
97	3312	0	11
97	3313	0	11
97	3314	0	11
97	3315	0	11
97	3316	0	11
97	3317	0	11
97	3318	0	11
97	3319	0	11
97	3320	0	11
97	3321	0	11
97	3322	0	11
97	3323	0	11
97	3324	0	11
97	3325	0	11
97	3326	0	11
97	3327	0	11
97	3328	0	11
97	3329	0	11
97	3330	0	11
97	3331	0	11
97	3332	0	11
97	3333	0	11
97	3334	0	11
97	3335	0	11
97	3336	0	11
97	3337	0	11
97	3338	0	11
97	3339	0	11
97	3340	0	11
97	3341	0	11
97	3342	0	11
97	3343	0	11
97	3344	0	11
97	3345	0	11
97	3346	0	11
97	3347	0	11
97	3348	0	11
97	3349	0	11
97	3350	0	11
97	3351	0	11
97	3352	0	11
97	3353	0	11
97	3354	0	11
97	3355	0	11
97	3356	0	11
97	3357	0	11
97	3358	0	11
97	3359	0	11
97	3360	0	11
97	3361	0	11
97	3362	0	11
97	3363	0	11
97	3364	0	11
97	3365	0	11
97	3366	0	11
97	3367	0	11
97	3368	0	11
97	3369	0	11
97	3370	0	11
97	3371	0	11
97	3372	0	11
97	3373	0	11
97	3374	0	11
97	3375	0	11
97	3376	0	11
97	3377	0	11
97	3378	0	11
97	3379	0	11
97	3380	0	11
97	3381	0	11
97	3382	0	11
97	3383	0	11
97	3384	0	11
97	3385	0	11
97	3386	0	11
97	3387	0	11
97	3388	0	11
97	3389	0	11
97	3390	0	11
97	3391	0	11
97	3392	0	11
97	3393	0	11
97	3394	0	11
97	3395	0	11
97	3396	0	11
97	3397	0	11
97	3398	0	11
97	3399	0	11
97	3400	0	11
97	3401	0	11
97	3402	0	11
97	3403	0	11
97	3404	0	11
97	3405	0	11
97	3406	0	11
97	3407	0	11
97	3408	0	11
97	3409	0	11
97	3410	0	11
97	3411	0	11
97	3412	0	11
97	3413	0	11
97	3414	0	11
97	3415	0	11
97	3416	0	11
97	3417	0	11
97	3418	0	11
97	3419	0	11
97	3420	0	11
97	3421	0	11
97	3422	0	11
97	3423	0	11
97	3424	0	11
97	3425	0	11
97	3426	0	11
97	3427	0	11
97	3428	0	11
97	3429	0	11
97	3430	0	11
97	3431	0	11
97	3432	0	11
97	3433	0	11
97	3434	0	11
97	3435	0	11
97	3436	0	11
97	3437	0	11
97	3438	0	11
97	3439	0	11
97	3440	0	11
97	3441	0	11
97	3442	0	11
97	3443	0	11
97	3444	0	11
97	3445	0	11
97	3446	0	11
97	3447	0	11
97	3448	0	11
97	3449	0	11
97	3450	0	11
97	3451	0	11
97	3452	0	11
97	3453	0	11
97	3454	0	11
97	3455	0	11
97	3456	0	11
97	3457	0	11
97	3458	0	11
97	3459	0	11
97	3460	0	11
97	3461	0	11
97	3462	0	11
97	3463	0	11
97	3464	0	11
97	3465	0	11
97	3466	0	11
97	3467	0	11
97	3468	0	11
97	3469	0	11
97	3470	0	11
97	3471	0	11
97	3472	0	11
97	3473	0	11
97	3474	0	11
97	3475	0	11
97	3476	0	11
97	3477	0	11
97	3478	0	11
97	3479	0	11
97	3480	0	11
97	3481	0	11
97	3482	0	11
97	3483	0	11
97	3484	0	11
97	3485	0	11
97	3486	0	11
97	3487	0	11
97	3488	0	11
97	3489	0	11
97	3490	0	11
97	3491	0	11
97	3492	0	11
97	3493	0	11
97	3494	0	11
97	3495	0	11
97	3496	0	11
97	3497	0	11
97	3498	0	11
97	3499	0	11
97	3500	0	11
97	3501	0	11
97	3502	0	11
97	3503	0	11
97	3504	0	11
97	3505	0	11
97	3506	0	11
97	3507	0	11
97	3508	0	11
97	3509	0	11
97	3510	0	11
97	3511	0	11
97	3512	0	11
97	3513	0	11
97	3514	0	11
97	3515	0	11
97	3516	0	11
97	3517	0	11
97	3518	0	11
97	3519	0	11
97	3520	0	11
97	3521	0	11
97	3522	0	11
97	3523	0	11
97	3524	0	11
97	3525	0	11
97	3526	0	11
97	3527	0	11
97	3528	0	11
97	3529	0	11
97	3530	0	11
97	3531	0	11
97	3532	0	11
97	3533	0	11
97	3534	0	11
97	3535	0	11
97	3536	0	11
97	3537	0	11
97	3538	0	11
97	3539	0	11
97	3540	0	11
97	3541	0	11
97	3542	0	11
97	3543	0	11
97	3544	0	11
97	3545	0	11
97	3546	0	11
97	3547	0	11
97	3548	0	11
97	3549	0	11
97	3550	0	11
97	3551	0	11
97	3552	0	11
97	3553	0	11
97	3554	0	11
97	3555	0	11
97	3556	0	11
97	3557	0	11
97	3558	0	11
97	3559	0	11
97	3560	0	11
97	3561	0	11
97	3562	0	11
97	3563	0	11
97	3564	0	11
97	3565	0	11
97	3566	0	11
97	3567	0	11
97	3568	0	11
97	3569	0	11
97	3570	0	11
97	3571	0	11
97	3572	0	11
97	3573	0	11
97	3574	0	11
97	3575	0	11
97	3576	0	11
97	3577	0	11
97	3578	0	11
97	3579	0	11
97	3580	0	11
97	3581	0	11
97	3582	0	11
97	3583	0	11
97	3584	0	11
97	3585	0	11
97	3586	0	11
97	3587	0	11
97	3588	0	11
97	3589	0	11
97	3590	0	11
97	3591	0	11
97	3592	0	11
97	3593	0	11
97	3594	0	11
97	3595	0	11
97	3596	0	11
97	3597	0	11
97	3598	0	11
97	3599	0	11
97	3600	0	11
97	3601	0	11
97	3602	0	11
97	3603	0	11
97	3604	0	11
97	3605	0	11
97	3606	0	11
97	3607	0	11
97	3608	0	11
97	3609	0	11
97	3610	0	11
97	3611	0	11
97	3612	0	11
97	3613	0	11
97	3614	0	11
97	3615	0	11
97	3616	0	11
97	3617	0	11
97	3618	0	11
97	3619	0	11
97	3620	0	11
97	3621	0	11
97	3622	0	11
97	3623	0	11
97	3624	0	11
97	3625	0	11
97	3626	0	11
97	3627	0	11
97	3628	0	11
97	3629	0	11
97	3630	0	11
97	3631	0	11
97	3632	0	11
97	3633	0	11
97	3634	0	11
97	3635	0	11
97	3636	0	11
97	3637	0	11
97	3638	0	11
97	3639	0	11
97	3640	0	11
97	3641	0	11
97	3642	0	11
97	3643	0	11
97	3644	0	11
97	3645	0	11
97	3646	0	11
97	3647	0	11
97	3648	0	11
97	3649	0	11
97	3650	0	11
97	3651	0	11
97	3652	0	11
97	3653	0	11
97	3654	0	11
97	3655	0	11
97	3656	0	11
97	3657	0	11
97	3658	0	11
97	3659	0	11
97	3660	0	11
97	3661	0	11
97	3662	0	11
97	3663	0	11
97	3664	0	11
97	3665	0	11
97	3666	0	11
97	3667	0	11
97	3668	0	11
97	3669	0	11
97	3670	0	11
97	3671	0	11
97	3672	0	11
97	3673	0	11
97	3674	0	11
97	3675	0	11
97	3676	0	11
97	3677	0	11
97	3678	0	11
97	3679	0	11
97	3680	0	11
97	3681	0	11
97	3682	0	11
97	3683	0	11
97	3684	0	11
97	3685	0	11
97	3686	0	11
97	3687	0	11
97	3688	0	11
97	3689	0	11
97	3690	0	11
97	3691	0	11
97	3692	0	11
97	3693	0	11
97	3694	0	11
97	3695	0	11
97	3696	0	11
97	3697	0	11
97	3698	0	11
97	3699	0	11
97	3700	0	11
97	3701	0	11
97	3702	0	11
97	3703	0	11
97	3704	0	11
97	3705	0	11
97	3706	0	11
97	3707	0	11
97	3708	0	11
97	3709	0	11
97	3710	0	11
97	3711	0	11
97	3712	0	11
97	3713	0	11
97	3714	0	11
97	3715	0	11
97	3716	0	11
97	3717	0	11
97	3718	0	11
97	3719	0	11
97	3720	0	11
97	3721	0	11
97	3722	0	11
97	3723	0	11
97	3724	0	11
97	3725	0	11
97	3726	0	11
97	3727	0	11
97	3728	0	11
97	3729	0	11
97	3730	0	11
97	3731	0	11
97	3732	0	11
97	3733	0	11
97	3734	0	11
97	3735	0	11
97	3736	0	11
97	3737	0	11
97	3738	0	11
97	3739	0	11
97	3740	0	11
97	3741	0	11
97	3742	0	11
97	3743	0	11
97	3744	0	11
97	3745	0	11
97	3746	0	11
97	3747	0	11
97	3748	0	11
97	3749	0	11
97	3750	0	11
97	3751	0	11
97	3752	0	11
97	3753	0	11
97	3754	0	11
97	3755	0	11
97	3756	0	11
97	3757	0	11
97	3758	0	11
97	3759	0	11
97	3760	0	11
97	3761	0	11
97	3762	0	11
97	3763	0	11
97	3764	0	11
97	3765	0	11
97	3766	0	11
97	3767	0	11
97	3768	0	11
97	3769	0	11
97	3770	0	11
97	3771	0	11
97	3772	0	11
97	3773	0	11
97	3774	0	11
97	3775	0	11
97	3776	0	11
97	3777	0	11
97	3778	0	11
97	3779	0	11
97	3780	0	11
97	3781	0	11
97	3782	0	11
97	3783	0	11
97	3784	0	11
97	3785	0	11
97	3786	0	11
97	3787	0	11
97	3788	0	11
97	3789	0	11
97	3790	0	11
97	3791	0	11
97	3792	0	11
97	3793	0	11
97	3794	0	11
97	3795	0	11
97	3796	0	11
97	3797	0	11
97	3798	0	11
97	3799	0	11
97	3800	0	11
97	3801	0	11
97	3802	0	11
97	3803	0	11
97	3804	0	11
97	3805	0	11
97	3806	0	11
97	3807	0	11
97	3808	0	11
97	3809	0	11
97	3810	0	11
97	3811	0	11
97	3812	0	11
97	3813	0	11
97	3814	0	11
97	3815	0	11
97	3816	0	11
97	3817	0	11
97	3818	0	11
97	3819	0	11
97	3820	0	11
97	3821	0	11
97	3822	0	11
97	3823	0	11
97	3824	0	11
97	3825	0	11
97	3826	0	11
97	3827	0	11
97	3828	0	11
97	3829	0	11
97	3830	0	11
97	3831	0	11
97	3832	0	11
97	3833	0	11
97	3834	0	11
97	3835	0	11
97	3836	0	11
97	3837	0	11
97	3838	0	11
97	3839	0	11
97	3840	0	11
97	3841	0	11
97	3842	0	11
97	3843	0	11
97	3844	0	11
97	3845	0	11
97	3846	0	11
97	3847	0	11
97	3848	0	11
97	3849	0	11
97	3850	0	11
97	3851	0	11
97	3852	0	11
97	3853	0	11
97	3854	0	11
97	3855	0	11
97	3856	0	11
97	3857	0	11
97	3858	0	11
97	3859	0	11
97	3860	0	11
97	3861	0	11
97	3862	0	11
97	3863	0	11
97	3864	0	11
97	3865	0	11
97	3866	0	11
97	3867	0	11
97	3868	0	11
97	3869	0	11
97	3870	0	11
97	3871	0	11
97	3872	0	11
97	3873	0	11
97	3874	0	11
97	3875	0	11
97	3876	0	11
97	3877	0	11
97	3878	0	11
97	3879	0	11
97	3880	0	11
97	3881	0	11
97	3882	0	11
97	3883	0	11
97	3884	0	11
97	3885	0	11
97	3886	0	11
97	3887	0	11
97	3888	0	11
97	3889	0	11
97	3890	0	11
97	3891	0	11
97	3892	0	11
97	3893	0	11
97	3894	0	11
97	3895	0	11
97	3896	0	11
97	3897	0	11
97	3898	0	11
97	3899	0	11
97	3900	0	11
97	3901	0	11
97	3902	0	11
97	3903	0	11
97	3904	0	11
97	3905	0	11
97	3906	0	11
97	3907	0	11
97	3908	0	11
97	3909	0	11
97	3910	0	11
97	3911	0	11
97	3912	0	11
97	3913	0	11
97	3914	0	11
97	3915	0	11
97	3916	0	11
97	3917	0	11
97	3918	0	11
97	3919	0	11
97	3920	0	11
97	3921	0	11
97	3922	0	11
97	3923	0	11
97	3924	0	11
97	3925	0	11
97	3926	0	11
97	3927	0	11
97	3928	0	11
97	3929	0	11
97	3930	0	11
97	3931	0	11
97	3932	0	11
97	3933	0	11
97	3934	0	11
97	3935	0	11
97	3936	0	11
97	3937	0	11
97	3938	0	11
97	3939	0	11
97	3940	0	11
97	3941	0	11
97	3942	0	11
97	3943	0	11
97	3944	0	11
97	3945	0	11
97	3946	0	11
97	3947	0	11
97	3948	0	11
97	3949	0	11
97	3950	0	11
97	3951	0	11
97	3952	0	11
97	3953	0	11
97	3954	0	11
97	3955	0	11
97	3956	0	11
97	3957	0	11
97	3958	0	11
97	3959	0	11
97	3960	0	11
97	3961	0	11
97	3962	0	11
97	3963	0	11
97	3964	0	11
97	3965	0	11
97	3966	0	11
97	3967	0	11
97	3968	0	11
97	3969	0	11
97	3970	0	11
97	3971	0	11
97	3972	0	11
97	3973	0	11
97	3974	0	11
97	3975	0	11
97	3976	0	11
98	3257	0	9
98	3258	0	9
98	3259	0	9
98	3260	0	9
98	3261	0	9
98	3262	0	9
98	3263	0	9
98	3264	0	9
98	3265	0	9
98	3266	0	9
98	3267	0	9
98	3268	0	9
98	3269	0	9
98	3270	0	9
98	3271	0	9
98	3272	0	9
98	3273	0	9
98	3274	0	9
98	3275	0	9
98	3276	0	9
98	3277	0	9
98	3278	0	9
98	3279	0	9
98	3280	0	9
98	3281	0	9
98	3282	0	9
98	3283	0	9
98	3284	0	9
98	3285	0	9
98	3286	0	9
98	3287	0	9
98	3288	0	9
98	3289	0	9
98	3290	0	9
98	3291	0	9
98	3292	0	9
98	3293	0	9
98	3294	0	9
98	3295	0	9
98	3296	0	9
98	3297	0	9
98	3298	0	9
98	3299	0	9
98	3300	0	9
98	3301	0	9
98	3302	0	9
98	3303	0	9
98	3304	0	9
98	3305	0	9
98	3306	0	9
98	3307	0	9
98	3308	0	9
98	3309	0	9
98	3310	0	9
98	3311	0	9
98	3312	0	9
98	3313	0	9
98	3314	0	9
98	3315	0	9
98	3316	0	9
98	3317	0	9
98	3318	0	9
98	3319	0	9
98	3320	0	9
98	3321	0	9
98	3322	0	9
98	3323	0	9
98	3324	0	9
98	3325	0	9
98	3326	0	9
98	3327	0	9
98	3328	0	9
98	3329	0	9
98	3330	0	9
98	3331	0	9
98	3332	0	9
98	3333	0	9
98	3334	0	9
98	3335	0	9
98	3336	0	9
98	3337	0	9
98	3338	0	9
98	3339	0	9
98	3340	0	9
98	3341	0	9
98	3342	0	9
98	3343	0	9
98	3344	0	9
98	3345	0	9
98	3346	0	9
98	3347	0	9
98	3348	0	9
98	3349	0	9
98	3350	0	9
98	3351	0	9
98	3352	0	9
98	3353	0	9
98	3354	0	9
98	3355	0	9
98	3356	0	9
98	3357	0	9
98	3358	0	9
98	3359	0	9
98	3360	0	9
98	3361	0	9
98	3362	0	9
98	3363	0	9
98	3364	0	9
98	3365	0	9
98	3366	0	9
98	3367	0	9
98	3368	0	9
98	3369	0	9
98	3370	0	9
98	3371	0	9
98	3372	0	9
98	3373	0	9
98	3374	0	9
98	3375	0	9
98	3376	0	9
98	3377	0	9
98	3378	0	9
98	3379	0	9
98	3380	0	9
98	3381	0	9
98	3382	0	9
98	3383	0	9
98	3384	0	9
98	3385	0	9
98	3386	0	9
98	3387	0	9
98	3388	0	9
98	3389	0	9
98	3390	0	9
98	3391	0	9
98	3392	0	9
98	3393	0	9
98	3394	0	9
98	3395	0	9
98	3396	0	9
98	3397	0	9
98	3398	0	9
98	3399	0	9
98	3400	0	9
98	3401	0	9
98	3402	0	9
98	3403	0	9
98	3404	0	9
98	3405	0	9
98	3406	0	9
98	3407	0	9
98	3408	0	9
98	3409	0	9
98	3410	0	9
98	3411	0	9
98	3412	0	9
98	3413	0	9
98	3414	0	9
98	3415	0	9
98	3416	0	9
98	3417	0	9
98	3418	0	9
98	3419	0	9
98	3420	0	9
98	3421	0	9
98	3422	0	9
98	3423	0	9
98	3424	0	9
98	3425	0	9
98	3426	0	9
98	3427	0	9
98	3428	0	9
98	3429	0	9
98	3430	0	9
98	3431	0	9
98	3432	0	9
98	3433	0	9
98	3434	0	9
98	3435	0	9
98	3436	0	9
98	3437	0	9
98	3438	0	9
98	3439	0	9
98	3440	0	9
98	3441	0	9
98	3442	0	9
98	3443	0	9
98	3444	0	9
98	3445	0	9
98	3446	0	9
98	3447	0	9
98	3448	0	9
98	3449	0	9
98	3450	0	9
98	3451	0	9
98	3452	0	9
98	3453	0	9
98	3454	0	9
98	3455	0	9
98	3456	0	9
98	3457	0	9
98	3458	0	9
98	3459	0	9
98	3460	0	9
98	3461	0	9
98	3462	0	9
98	3463	0	9
98	3464	0	9
98	3465	0	9
98	3466	0	9
98	3467	0	9
98	3468	0	9
98	3469	0	9
98	3470	0	9
98	3471	0	9
98	3472	0	9
98	3473	0	9
98	3474	0	9
98	3475	0	9
98	3476	0	9
98	3477	0	9
98	3478	0	9
98	3479	0	9
98	3480	0	9
98	3481	0	9
98	3482	0	9
98	3483	0	9
98	3484	0	9
98	3485	0	9
98	3486	0	9
98	3487	0	9
98	3488	0	9
98	3489	0	9
98	3490	0	9
98	3491	0	9
98	3492	0	9
98	3493	0	9
98	3494	0	9
98	3495	0	9
98	3496	0	9
98	3497	0	9
98	3498	0	9
98	3499	0	9
98	3500	0	9
98	3501	0	9
98	3502	0	9
98	3503	0	9
98	3504	0	9
98	3505	0	9
98	3506	0	9
98	3507	0	9
98	3508	0	9
98	3509	0	9
98	3510	0	9
98	3511	0	9
98	3512	0	9
98	3513	0	9
98	3514	0	9
98	3515	0	9
98	3516	0	9
98	3517	0	9
98	3518	0	9
98	3519	0	9
98	3520	0	9
98	3521	0	9
98	3522	0	9
98	3523	0	9
98	3524	0	9
98	3525	0	9
98	3526	0	9
98	3527	0	9
98	3528	0	9
98	3529	0	9
98	3530	0	9
98	3531	0	9
98	3532	0	9
98	3533	0	9
98	3534	0	9
98	3535	0	9
98	3536	0	9
98	3537	0	9
98	3538	0	9
98	3539	0	9
98	3540	0	9
98	3541	0	9
98	3542	0	9
98	3543	0	9
98	3544	0	9
98	3545	0	9
98	3546	0	9
98	3547	0	9
98	3548	0	9
98	3549	0	9
98	3550	0	9
98	3551	0	9
98	3552	0	9
98	3553	0	9
98	3554	0	9
98	3555	0	9
98	3556	0	9
98	3557	0	9
98	3558	0	9
98	3559	0	9
98	3560	0	9
98	3561	0	9
98	3562	0	9
98	3563	0	9
98	3564	0	9
98	3565	0	9
98	3566	0	9
98	3567	0	9
98	3568	0	9
98	3569	0	9
98	3570	0	9
98	3571	0	9
98	3572	0	9
98	3573	0	9
98	3574	0	9
98	3575	0	9
98	3576	0	9
98	3577	0	9
98	3578	0	9
98	3579	0	9
98	3580	0	9
98	3581	0	9
98	3582	0	9
98	3583	0	9
98	3584	0	9
98	3585	0	9
98	3586	0	9
98	3587	0	9
98	3588	0	9
98	3589	0	9
98	3590	0	9
98	3591	0	9
98	3592	0	9
98	3593	0	9
98	3594	0	9
98	3595	0	9
98	3596	0	9
98	3597	0	9
98	3598	0	9
98	3599	0	9
98	3600	0	9
98	3601	0	9
98	3602	0	9
98	3603	0	9
98	3604	0	9
98	3605	0	9
98	3606	0	9
98	3607	0	9
98	3608	0	9
98	3609	0	9
98	3610	0	9
98	3611	0	9
98	3612	0	9
98	3613	0	9
98	3614	0	9
98	3615	0	9
98	3616	0	9
98	3617	0	9
98	3618	0	9
98	3619	0	9
98	3620	0	9
98	3621	0	9
98	3622	0	9
98	3623	0	9
98	3624	0	9
98	3625	0	9
98	3626	0	9
98	3627	0	9
98	3628	0	9
98	3629	0	9
98	3630	0	9
98	3631	0	9
98	3632	0	9
98	3633	0	9
98	3634	0	9
98	3635	0	9
98	3636	0	9
98	3637	0	9
98	3638	0	9
98	3639	0	9
98	3640	0	9
98	3641	0	9
98	3642	0	9
98	3643	0	9
98	3644	0	9
98	3645	0	9
98	3646	0	9
98	3647	0	9
98	3648	0	9
98	3649	0	9
98	3650	0	9
98	3651	0	9
98	3652	0	9
98	3653	0	9
98	3654	0	9
98	3655	0	9
98	3656	0	9
98	3657	0	9
98	3658	0	9
98	3659	0	9
98	3660	0	9
98	3661	0	9
98	3662	0	9
98	3663	0	9
98	3664	0	9
98	3665	0	9
98	3666	0	9
98	3667	0	9
98	3668	0	9
98	3669	0	9
98	3670	0	9
98	3671	0	9
98	3672	0	9
98	3673	0	9
98	3674	0	9
98	3675	0	9
98	3676	0	9
98	3677	0	9
98	3678	0	9
98	3679	0	9
98	3680	0	9
98	3681	0	9
98	3682	0	9
98	3683	0	9
98	3684	0	9
98	3685	0	9
98	3686	0	9
98	3687	0	9
98	3688	0	9
98	3689	0	9
98	3690	0	9
98	3691	0	9
98	3692	0	9
98	3693	0	9
98	3694	0	9
98	3695	0	9
98	3696	0	9
98	3697	0	9
98	3698	0	9
98	3699	0	9
98	3700	0	9
98	3701	0	9
98	3702	0	9
98	3703	0	9
98	3704	0	9
98	3705	0	9
98	3706	0	9
98	3707	0	9
98	3708	0	9
98	3709	0	9
98	3710	0	9
98	3711	0	9
98	3712	0	9
98	3713	0	9
98	3714	0	9
98	3715	0	9
98	3716	0	9
98	3717	0	9
98	3718	0	9
98	3719	0	9
98	3720	0	9
98	3721	0	9
98	3722	0	9
98	3723	0	9
98	3724	0	9
98	3725	0	9
98	3726	0	9
98	3727	0	9
98	3728	0	9
98	3729	0	9
98	3730	0	9
98	3731	0	9
98	3732	0	9
98	3733	0	9
98	3734	0	9
98	3735	0	9
98	3736	0	9
98	3737	0	9
98	3738	0	9
98	3739	0	9
98	3740	0	9
98	3741	0	9
98	3742	0	9
98	3743	0	9
98	3744	0	9
98	3745	0	9
98	3746	0	9
98	3747	0	9
98	3748	0	9
98	3749	0	9
98	3750	0	9
98	3751	0	9
98	3752	0	9
98	3753	0	9
98	3754	0	9
98	3755	0	9
98	3756	0	9
98	3757	0	9
98	3758	0	9
98	3759	0	9
98	3760	0	9
98	3761	0	9
98	3762	0	9
98	3763	0	9
98	3764	0	9
98	3765	0	9
98	3766	0	9
98	3767	0	9
98	3768	0	9
98	3769	0	9
98	3770	0	9
98	3771	0	9
98	3772	0	9
98	3773	0	9
98	3774	0	9
98	3775	0	9
98	3776	0	9
98	3777	0	9
98	3778	0	9
98	3779	0	9
98	3780	0	9
98	3781	0	9
98	3782	0	9
98	3783	0	9
98	3784	0	9
98	3785	0	9
98	3786	0	9
98	3787	0	9
98	3788	0	9
98	3789	0	9
98	3790	0	9
98	3791	0	9
98	3792	0	9
98	3793	0	9
98	3794	0	9
98	3795	0	9
98	3796	0	9
98	3797	0	9
98	3798	0	9
98	3799	0	9
98	3800	0	9
98	3801	0	9
98	3802	0	9
98	3803	0	9
98	3804	0	9
98	3805	0	9
98	3806	0	9
98	3807	0	9
98	3808	0	9
98	3809	0	9
98	3810	0	9
98	3811	0	9
98	3812	0	9
98	3813	0	9
98	3814	0	9
98	3815	0	9
98	3816	0	9
98	3817	0	9
98	3818	0	9
98	3819	0	9
98	3820	0	9
98	3821	0	9
98	3822	0	9
98	3823	0	9
98	3824	0	9
98	3825	0	9
98	3826	0	9
98	3827	0	9
98	3828	0	9
98	3829	0	9
98	3830	0	9
98	3831	0	9
98	3832	0	9
98	3833	0	9
98	3834	0	9
98	3835	0	9
98	3836	0	9
98	3837	0	9
98	3838	0	9
98	3839	0	9
98	3840	0	9
98	3841	0	9
98	3842	0	9
98	3843	0	9
98	3844	0	9
98	3845	0	9
98	3846	0	9
98	3847	0	9
98	3848	0	9
98	3849	0	9
98	3850	0	9
98	3851	0	9
98	3852	0	9
98	3853	0	9
98	3854	0	9
98	3855	0	9
98	3856	0	9
98	3857	0	9
98	3858	0	9
98	3859	0	9
98	3860	0	9
98	3861	0	9
98	3862	0	9
98	3863	0	9
98	3864	0	9
98	3865	0	9
98	3866	0	9
98	3867	0	9
98	3868	0	9
98	3869	0	9
98	3870	0	9
98	3871	0	9
98	3872	0	9
98	3873	0	9
98	3874	0	9
98	3875	0	9
98	3876	0	9
98	3877	0	9
98	3878	0	9
98	3879	0	9
98	3880	0	9
98	3881	0	9
98	3882	0	9
98	3883	0	9
98	3884	0	9
98	3885	0	9
98	3886	0	9
98	3887	0	9
98	3888	0	9
98	3889	0	9
98	3890	0	9
98	3891	0	9
98	3892	0	9
98	3893	0	9
98	3894	0	9
98	3895	0	9
98	3896	0	9
98	3897	0	9
98	3898	0	9
98	3899	0	9
98	3900	0	9
98	3901	0	9
98	3902	0	9
98	3903	0	9
98	3904	0	9
98	3905	0	9
98	3906	0	9
98	3907	0	9
98	3908	0	9
98	3909	0	9
98	3910	0	9
98	3911	0	9
98	3912	0	9
98	3913	0	9
98	3914	0	9
98	3915	0	9
98	3916	0	9
98	3917	0	9
98	3918	0	9
98	3919	0	9
98	3920	0	9
98	3921	0	9
98	3922	0	9
98	3923	0	9
98	3924	0	9
98	3925	0	9
98	3926	0	9
98	3927	0	9
98	3928	0	9
98	3929	0	9
98	3930	0	9
98	3931	0	9
98	3932	0	9
98	3933	0	9
98	3934	0	9
98	3935	0	9
98	3936	0	9
98	3937	0	9
98	3938	0	9
98	3939	0	9
98	3940	0	9
98	3941	0	9
98	3942	0	9
98	3943	0	9
98	3944	0	9
98	3945	0	9
98	3946	0	9
98	3947	0	9
98	3948	0	9
98	3949	0	9
98	3950	0	9
98	3951	0	9
98	3952	0	9
98	3953	0	9
98	3954	0	9
98	3955	0	9
98	3956	0	9
98	3957	0	9
98	3958	0	9
98	3959	0	9
98	3960	0	9
98	3961	0	9
98	3962	0	9
98	3963	0	9
98	3964	0	9
98	3965	0	9
98	3966	0	9
98	3967	0	9
98	3968	0	9
98	3969	0	9
98	3970	0	9
98	3971	0	9
98	3972	0	9
98	3973	0	9
98	3974	0	9
98	3975	0	9
98	3976	0	9
99	3257	0	18
99	3258	0	18
99	3259	0	18
99	3260	0	18
99	3261	0	18
99	3262	0	18
99	3263	0	18
99	3264	0	18
99	3265	0	18
99	3266	0	18
99	3267	0	18
99	3268	0	18
99	3269	0	18
99	3270	0	18
99	3271	0	18
99	3272	0	18
99	3273	0	18
99	3274	0	18
99	3275	0	18
99	3276	0	18
99	3277	0	18
99	3278	0	18
99	3279	0	18
99	3280	0	18
99	3281	0	18
99	3282	0	18
99	3283	0	18
99	3284	0	18
99	3285	0	18
99	3286	0	18
99	3287	0	18
99	3288	0	18
99	3289	0	18
99	3290	0	18
99	3291	0	18
99	3292	0	18
99	3293	0	18
99	3294	0	18
99	3295	0	18
99	3296	0	18
99	3297	0	18
99	3298	0	18
99	3299	0	18
99	3300	0	18
99	3301	0	18
99	3302	0	18
99	3303	0	18
99	3304	0	18
99	3305	0	18
99	3306	0	18
99	3307	0	18
99	3308	0	18
99	3309	0	18
99	3310	0	18
99	3311	0	18
99	3312	0	18
99	3313	0	18
99	3314	0	18
99	3315	0	18
99	3316	0	18
99	3317	0	18
99	3318	0	18
99	3319	0	18
99	3320	0	18
99	3321	0	18
99	3322	0	18
99	3323	0	18
99	3324	0	18
99	3325	0	18
99	3326	0	18
99	3327	0	18
99	3328	0	18
99	3329	0	18
99	3330	0	18
99	3331	0	18
99	3332	0	18
99	3333	0	18
99	3334	0	18
99	3335	0	18
99	3336	0	18
99	3337	0	18
99	3338	0	18
99	3339	0	18
99	3340	0	18
99	3341	0	18
99	3342	0	18
99	3343	0	18
99	3344	0	18
99	3345	0	18
99	3346	0	18
99	3347	0	18
99	3348	0	18
99	3349	0	18
99	3350	0	18
99	3351	0	18
99	3352	0	18
99	3353	0	18
99	3354	0	18
99	3355	0	18
99	3356	0	18
99	3357	0	18
99	3358	0	18
99	3359	0	18
99	3360	0	18
99	3361	0	18
99	3362	0	18
99	3363	0	18
99	3364	0	18
99	3365	0	18
99	3366	0	18
99	3367	0	18
99	3368	0	18
99	3369	0	18
99	3370	0	18
99	3371	0	18
99	3372	0	18
99	3373	0	18
99	3374	0	18
99	3375	0	18
99	3376	0	18
99	3377	0	18
99	3378	0	18
99	3379	0	18
99	3380	0	18
99	3381	0	18
99	3382	0	18
99	3383	0	18
99	3384	0	18
99	3385	0	18
99	3386	0	18
99	3387	0	18
99	3388	0	18
99	3389	0	18
99	3390	0	18
99	3391	0	18
99	3392	0	18
99	3393	0	18
99	3394	0	18
99	3395	0	18
99	3396	0	18
99	3397	0	18
99	3398	0	18
99	3399	0	18
99	3400	0	18
99	3401	0	18
99	3402	0	18
99	3403	0	18
99	3404	0	18
99	3405	0	18
99	3406	0	18
99	3407	0	18
99	3408	0	18
99	3409	0	18
99	3410	0	18
99	3411	0	18
99	3412	0	18
99	3413	0	18
99	3414	0	18
99	3415	0	18
99	3416	0	18
99	3417	0	18
99	3418	0	18
99	3419	0	18
99	3420	0	18
99	3421	0	18
99	3422	0	18
99	3423	0	18
99	3424	0	18
99	3425	0	18
99	3426	0	18
99	3427	0	18
99	3428	0	18
99	3429	0	18
99	3430	0	18
99	3431	0	18
99	3432	0	18
99	3433	0	18
99	3434	0	18
99	3435	0	18
99	3436	0	18
99	3437	0	18
99	3438	0	18
99	3439	0	18
99	3440	0	18
99	3441	0	18
99	3442	0	18
99	3443	0	18
99	3444	0	18
99	3445	0	18
99	3446	0	18
99	3447	0	18
99	3448	0	18
99	3449	0	18
99	3450	0	18
99	3451	0	18
99	3452	0	18
99	3453	0	18
99	3454	0	18
99	3455	0	18
99	3456	0	18
99	3457	0	18
99	3458	0	18
99	3459	0	18
99	3460	0	18
99	3461	0	18
99	3462	0	18
99	3463	0	18
99	3464	0	18
99	3465	0	18
99	3466	0	18
99	3467	0	18
99	3468	0	18
99	3469	0	18
99	3470	0	18
99	3471	0	18
99	3472	0	18
99	3473	0	18
99	3474	0	18
99	3475	0	18
99	3476	0	18
99	3477	0	18
99	3478	0	18
99	3479	0	18
99	3480	0	18
99	3481	0	18
99	3482	0	18
99	3483	0	18
99	3484	0	18
99	3485	0	18
99	3486	0	18
99	3487	0	18
99	3488	0	18
99	3489	0	18
99	3490	0	18
99	3491	0	18
99	3492	0	18
99	3493	0	18
99	3494	0	18
99	3495	0	18
99	3496	0	18
99	3497	0	18
99	3498	0	18
99	3499	0	18
99	3500	0	18
99	3501	0	18
99	3502	0	18
99	3503	0	18
99	3504	0	18
99	3505	0	18
99	3506	0	18
99	3507	0	18
99	3508	0	18
99	3509	0	18
99	3510	0	18
99	3511	0	18
99	3512	0	18
99	3513	0	18
99	3514	0	18
99	3515	0	18
99	3516	0	18
99	3517	0	18
99	3518	0	18
99	3519	0	18
99	3520	0	18
99	3521	0	18
99	3522	0	18
99	3523	0	18
99	3524	0	18
99	3525	0	18
99	3526	0	18
99	3527	0	18
99	3528	0	18
99	3529	0	18
99	3530	0	18
99	3531	0	18
99	3532	0	18
99	3533	0	18
99	3534	0	18
99	3535	0	18
99	3536	0	18
99	3537	0	18
99	3538	0	18
99	3539	0	18
99	3540	0	18
99	3541	0	18
99	3542	0	18
99	3543	0	18
99	3544	0	18
99	3545	0	18
99	3546	0	18
99	3547	0	18
99	3548	0	18
99	3549	0	18
99	3550	0	18
99	3551	0	18
99	3552	0	18
99	3553	0	18
99	3554	0	18
99	3555	0	18
99	3556	0	18
99	3557	0	18
99	3558	0	18
99	3559	0	18
99	3560	0	18
99	3561	0	18
99	3562	0	18
99	3563	0	18
99	3564	0	18
99	3565	0	18
99	3566	0	18
99	3567	0	18
99	3568	0	18
99	3569	0	18
99	3570	0	18
99	3571	0	18
99	3572	0	18
99	3573	0	18
99	3574	0	18
99	3575	0	18
99	3576	0	18
99	3577	0	18
99	3578	0	18
99	3579	0	18
99	3580	0	18
99	3581	0	18
99	3582	0	18
99	3583	0	18
99	3584	0	18
99	3585	0	18
99	3586	0	18
99	3587	0	18
99	3588	0	18
99	3589	0	18
99	3590	0	18
99	3591	0	18
99	3592	0	18
99	3593	0	18
99	3594	0	18
99	3595	0	18
99	3596	0	18
99	3597	0	18
99	3598	0	18
99	3599	0	18
99	3600	0	18
99	3601	0	18
99	3602	0	18
99	3603	0	18
99	3604	0	18
99	3605	0	18
99	3606	0	18
99	3607	0	18
99	3608	0	18
99	3609	0	18
99	3610	0	18
99	3611	0	18
99	3612	0	18
99	3613	0	18
99	3614	0	18
99	3615	0	18
99	3616	0	18
99	3617	0	18
99	3618	0	18
99	3619	0	18
99	3620	0	18
99	3621	0	18
99	3622	0	18
99	3623	0	18
99	3624	0	18
99	3625	0	18
99	3626	0	18
99	3627	0	18
99	3628	0	18
99	3629	0	18
99	3630	0	18
99	3631	0	18
99	3632	0	18
99	3633	0	18
99	3634	0	18
99	3635	0	18
99	3636	0	18
99	3637	0	18
99	3638	0	18
99	3639	0	18
99	3640	0	18
99	3641	0	18
99	3642	0	18
99	3643	0	18
99	3644	0	18
99	3645	0	18
99	3646	0	18
99	3647	0	18
99	3648	0	18
99	3649	0	18
99	3650	0	18
99	3651	0	18
99	3652	0	18
99	3653	0	18
99	3654	0	18
99	3655	0	18
99	3656	0	18
99	3657	0	18
99	3658	0	18
99	3659	0	18
99	3660	0	18
99	3661	0	18
99	3662	0	18
99	3663	0	18
99	3664	0	18
99	3665	0	18
99	3666	0	18
99	3667	0	18
99	3668	0	18
99	3669	0	18
99	3670	0	18
99	3671	0	18
99	3672	0	18
99	3673	0	18
99	3674	0	18
99	3675	0	18
99	3676	0	18
99	3677	0	18
99	3678	0	18
99	3679	0	18
99	3680	0	18
99	3681	0	18
99	3682	0	18
99	3683	0	18
99	3684	0	18
99	3685	0	18
99	3686	0	18
99	3687	0	18
99	3688	0	18
99	3689	0	18
99	3690	0	18
99	3691	0	18
99	3692	0	18
99	3693	0	18
99	3694	0	18
99	3695	0	18
99	3696	0	18
99	3697	0	18
99	3698	0	18
99	3699	0	18
99	3700	0	18
99	3701	0	18
99	3702	0	18
99	3703	0	18
99	3704	0	18
99	3705	0	18
99	3706	0	18
99	3707	0	18
99	3708	0	18
99	3709	0	18
99	3710	0	18
99	3711	0	18
99	3712	0	18
99	3713	0	18
99	3714	0	18
99	3715	0	18
99	3716	0	18
99	3717	0	18
99	3718	0	18
99	3719	0	18
99	3720	0	18
99	3721	0	18
99	3722	0	18
99	3723	0	18
99	3724	0	18
99	3725	0	18
99	3726	0	18
99	3727	0	18
99	3728	0	18
99	3729	0	18
99	3730	0	18
99	3731	0	18
99	3732	0	18
99	3733	0	18
99	3734	0	18
99	3735	0	18
99	3736	0	18
99	3737	0	18
99	3738	0	18
99	3739	0	18
99	3740	0	18
99	3741	0	18
99	3742	0	18
99	3743	0	18
99	3744	0	18
99	3745	0	18
99	3746	0	18
99	3747	0	18
99	3748	0	18
99	3749	0	18
99	3750	0	18
99	3751	0	18
99	3752	0	18
99	3753	0	18
99	3754	0	18
99	3755	0	18
99	3756	0	18
99	3757	0	18
99	3758	0	18
99	3759	0	18
99	3760	0	18
99	3761	0	18
99	3762	0	18
99	3763	0	18
99	3764	0	18
99	3765	0	18
99	3766	0	18
99	3767	0	18
99	3768	0	18
99	3769	0	18
99	3770	0	18
99	3771	0	18
99	3772	0	18
99	3773	0	18
99	3774	0	18
99	3775	0	18
99	3776	0	18
99	3777	0	18
99	3778	0	18
99	3779	0	18
99	3780	0	18
99	3781	0	18
99	3782	0	18
99	3783	0	18
99	3784	0	18
99	3785	0	18
99	3786	0	18
99	3787	0	18
99	3788	0	18
99	3789	0	18
99	3790	0	18
99	3791	0	18
99	3792	0	18
99	3793	0	18
99	3794	0	18
99	3795	0	18
99	3796	0	18
99	3797	0	18
99	3798	0	18
99	3799	0	18
99	3800	0	18
99	3801	0	18
99	3802	0	18
99	3803	0	18
99	3804	0	18
99	3805	0	18
99	3806	0	18
99	3807	0	18
99	3808	0	18
99	3809	0	18
99	3810	0	18
99	3811	0	18
99	3812	0	18
99	3813	0	18
99	3814	0	18
99	3815	0	18
99	3816	0	18
99	3817	0	18
99	3818	0	18
99	3819	0	18
99	3820	0	18
99	3821	0	18
99	3822	0	18
99	3823	0	18
99	3824	0	18
99	3825	0	18
99	3826	0	18
99	3827	0	18
99	3828	0	18
99	3829	0	18
99	3830	0	18
99	3831	0	18
99	3832	0	18
99	3833	0	18
99	3834	0	18
99	3835	0	18
99	3836	0	18
99	3837	0	18
99	3838	0	18
99	3839	0	18
99	3840	0	18
99	3841	0	18
99	3842	0	18
99	3843	0	18
99	3844	0	18
99	3845	0	18
99	3846	0	18
99	3847	0	18
99	3848	0	18
99	3849	0	18
99	3850	0	18
99	3851	0	18
99	3852	0	18
99	3853	0	18
99	3854	0	18
99	3855	0	18
99	3856	0	18
99	3857	0	18
99	3858	0	18
99	3859	0	18
99	3860	0	18
99	3861	0	18
99	3862	0	18
99	3863	0	18
99	3864	0	18
99	3865	0	18
99	3866	0	18
99	3867	0	18
99	3868	0	18
99	3869	0	18
99	3870	0	18
99	3871	0	18
99	3872	0	18
99	3873	0	18
99	3874	0	18
99	3875	0	18
99	3876	0	18
99	3877	0	18
99	3878	0	18
99	3879	0	18
99	3880	0	18
99	3881	0	18
99	3882	0	18
99	3883	0	18
99	3884	0	18
99	3885	0	18
99	3886	0	18
99	3887	0	18
99	3888	0	18
99	3889	0	18
99	3890	0	18
99	3891	0	18
99	3892	0	18
99	3893	0	18
99	3894	0	18
99	3895	0	18
99	3896	0	18
99	3897	0	18
99	3898	0	18
99	3899	0	18
99	3900	0	18
99	3901	0	18
99	3902	0	18
99	3903	0	18
99	3904	0	18
99	3905	0	18
99	3906	0	18
99	3907	0	18
99	3908	0	18
99	3909	0	18
99	3910	0	18
99	3911	0	18
99	3912	0	18
99	3913	0	18
99	3914	0	18
99	3915	0	18
99	3916	0	18
99	3917	0	18
99	3918	0	18
99	3919	0	18
99	3920	0	18
99	3921	0	18
99	3922	0	18
99	3923	0	18
99	3924	0	18
99	3925	0	18
99	3926	0	18
99	3927	0	18
99	3928	0	18
99	3929	0	18
99	3930	0	18
99	3931	0	18
99	3932	0	18
99	3933	0	18
99	3934	0	18
99	3935	0	18
99	3936	0	18
99	3937	0	18
99	3938	0	18
99	3939	0	18
99	3940	0	18
99	3941	0	18
99	3942	0	18
99	3943	0	18
99	3944	0	18
99	3945	0	18
99	3946	0	18
99	3947	0	18
99	3948	0	18
99	3949	0	18
99	3950	0	18
99	3951	0	18
99	3952	0	18
99	3953	0	18
99	3954	0	18
99	3955	0	18
99	3956	0	18
99	3957	0	18
99	3958	0	18
99	3959	0	18
99	3960	0	18
99	3961	0	18
99	3962	0	18
99	3963	0	18
99	3964	0	18
99	3965	0	18
99	3966	0	18
99	3967	0	18
99	3968	0	18
99	3969	0	18
99	3970	0	18
99	3971	0	18
99	3972	0	18
99	3973	0	18
99	3974	0	18
99	3975	0	18
99	3976	0	18
100	3257	0	19
100	3258	0	19
100	3259	0	19
100	3260	0	19
100	3261	0	19
100	3262	0	19
100	3263	0	19
100	3264	0	19
100	3265	0	19
100	3266	0	19
100	3267	0	19
100	3268	0	19
100	3269	0	19
100	3270	0	19
100	3271	0	19
100	3272	0	19
100	3273	0	19
100	3274	0	19
100	3275	0	19
100	3276	0	19
100	3277	0	19
100	3278	0	19
100	3279	0	19
100	3280	0	19
100	3281	0	19
100	3282	0	19
100	3283	0	19
100	3284	0	19
100	3285	0	19
100	3286	0	19
100	3287	0	19
100	3288	0	19
100	3289	0	19
100	3290	0	19
100	3291	0	19
100	3292	0	19
100	3293	0	19
100	3294	0	19
100	3295	0	19
100	3296	0	19
100	3297	0	19
100	3298	0	19
100	3299	0	19
100	3300	0	19
100	3301	0	19
100	3302	0	19
100	3303	0	19
100	3304	0	19
100	3305	0	19
100	3306	0	19
100	3307	0	19
100	3308	0	19
100	3309	0	19
100	3310	0	19
100	3311	0	19
100	3312	0	19
100	3313	0	19
100	3314	0	19
100	3315	0	19
100	3316	0	19
100	3317	0	19
100	3318	0	19
100	3319	0	19
100	3320	0	19
100	3321	0	19
100	3322	0	19
100	3323	0	19
100	3324	0	19
100	3325	0	19
100	3326	0	19
100	3327	0	19
100	3328	0	19
100	3329	0	19
100	3330	0	19
100	3331	0	19
100	3332	0	19
100	3333	0	19
100	3334	0	19
100	3335	0	19
100	3336	0	19
100	3337	0	19
100	3338	0	19
100	3339	0	19
100	3340	0	19
100	3341	0	19
100	3342	0	19
100	3343	0	19
100	3344	0	19
100	3345	0	19
100	3346	0	19
100	3347	0	19
100	3348	0	19
100	3349	0	19
100	3350	0	19
100	3351	0	19
100	3352	0	19
100	3353	0	19
100	3354	0	19
100	3355	0	19
100	3356	0	19
100	3357	0	19
100	3358	0	19
100	3359	0	19
100	3360	0	19
100	3361	0	19
100	3362	0	19
100	3363	0	19
100	3364	0	19
100	3365	0	19
100	3366	0	19
100	3367	0	19
100	3368	0	19
100	3369	0	19
100	3370	0	19
100	3371	0	19
100	3372	0	19
100	3373	0	19
100	3374	0	19
100	3375	0	19
100	3376	0	19
100	3377	0	19
100	3378	0	19
100	3379	0	19
100	3380	0	19
100	3381	0	19
100	3382	0	19
100	3383	0	19
100	3384	0	19
100	3385	0	19
100	3386	0	19
100	3387	0	19
100	3388	0	19
100	3389	0	19
100	3390	0	19
100	3391	0	19
100	3392	0	19
100	3393	0	19
100	3394	0	19
100	3395	0	19
100	3396	0	19
100	3397	0	19
100	3398	0	19
100	3399	0	19
100	3400	0	19
100	3401	0	19
100	3402	0	19
100	3403	0	19
100	3404	0	19
100	3405	0	19
100	3406	0	19
100	3407	0	19
100	3408	0	19
100	3409	0	19
100	3410	0	19
100	3411	0	19
100	3412	0	19
100	3413	0	19
100	3414	0	19
100	3415	0	19
100	3416	0	19
100	3417	0	19
100	3418	0	19
100	3419	0	19
100	3420	0	19
100	3421	0	19
100	3422	0	19
100	3423	0	19
100	3424	0	19
100	3425	0	19
100	3426	0	19
100	3427	0	19
100	3428	0	19
100	3429	0	19
100	3430	0	19
100	3431	0	19
100	3432	0	19
100	3433	0	19
100	3434	0	19
100	3435	0	19
100	3436	0	19
100	3437	0	19
100	3438	0	19
100	3439	0	19
100	3440	0	19
100	3441	0	19
100	3442	0	19
100	3443	0	19
100	3444	0	19
100	3445	0	19
100	3446	0	19
100	3447	0	19
100	3448	0	19
100	3449	0	19
100	3450	0	19
100	3451	0	19
100	3452	0	19
100	3453	0	19
100	3454	0	19
100	3455	0	19
100	3456	0	19
100	3457	0	19
100	3458	0	19
100	3459	0	19
100	3460	0	19
100	3461	0	19
100	3462	0	19
100	3463	0	19
100	3464	0	19
100	3465	0	19
100	3466	0	19
100	3467	0	19
100	3468	0	19
100	3469	0	19
100	3470	0	19
100	3471	0	19
100	3472	0	19
100	3473	0	19
100	3474	0	19
100	3475	0	19
100	3476	0	19
100	3477	0	19
100	3478	0	19
100	3479	0	19
100	3480	0	19
100	3481	0	19
100	3482	0	19
100	3483	0	19
100	3484	0	19
100	3485	0	19
100	3486	0	19
100	3487	0	19
100	3488	0	19
100	3489	0	19
100	3490	0	19
100	3491	0	19
100	3492	0	19
100	3493	0	19
100	3494	0	19
100	3495	0	19
100	3496	0	19
100	3497	0	19
100	3498	0	19
100	3499	0	19
100	3500	0	19
100	3501	0	19
100	3502	0	19
100	3503	0	19
100	3504	0	19
100	3505	0	19
100	3506	0	19
100	3507	0	19
100	3508	0	19
100	3509	0	19
100	3510	0	19
100	3511	0	19
100	3512	0	19
100	3513	0	19
100	3514	0	19
100	3515	0	19
100	3516	0	19
100	3517	0	19
100	3518	0	19
100	3519	0	19
100	3520	0	19
100	3521	0	19
100	3522	0	19
100	3523	0	19
100	3524	0	19
100	3525	0	19
100	3526	0	19
100	3527	0	19
100	3528	0	19
100	3529	0	19
100	3530	0	19
100	3531	0	19
100	3532	0	19
100	3533	0	19
100	3534	0	19
100	3535	0	19
100	3536	0	19
100	3537	0	19
100	3538	0	19
100	3539	0	19
100	3540	0	19
100	3541	0	19
100	3542	0	19
100	3543	0	19
100	3544	0	19
100	3545	0	19
100	3546	0	19
100	3547	0	19
100	3548	0	19
100	3549	0	19
100	3550	0	19
100	3551	0	19
100	3552	0	19
100	3553	0	19
100	3554	0	19
100	3555	0	19
100	3556	0	19
100	3557	0	19
100	3558	0	19
100	3559	0	19
100	3560	0	19
100	3561	0	19
100	3562	0	19
100	3563	0	19
100	3564	0	19
100	3565	0	19
100	3566	0	19
100	3567	0	19
100	3568	0	19
100	3569	0	19
100	3570	0	19
100	3571	0	19
100	3572	0	19
100	3573	0	19
100	3574	0	19
100	3575	0	19
100	3576	0	19
100	3577	0	19
100	3578	0	19
100	3579	0	19
100	3580	0	19
100	3581	0	19
100	3582	0	19
100	3583	0	19
100	3584	0	19
100	3585	0	19
100	3586	0	19
100	3587	0	19
100	3588	0	19
100	3589	0	19
100	3590	0	19
100	3591	0	19
100	3592	0	19
100	3593	0	19
100	3594	0	19
100	3595	0	19
100	3596	0	19
100	3597	0	19
100	3598	0	19
100	3599	0	19
100	3600	0	19
100	3601	0	19
100	3602	0	19
100	3603	0	19
100	3604	0	19
100	3605	0	19
100	3606	0	19
100	3607	0	19
100	3608	0	19
100	3609	0	19
100	3610	0	19
100	3611	0	19
100	3612	0	19
100	3613	0	19
100	3614	0	19
100	3615	0	19
100	3616	0	19
100	3617	0	19
100	3618	0	19
100	3619	0	19
100	3620	0	19
100	3621	0	19
100	3622	0	19
100	3623	0	19
100	3624	0	19
100	3625	0	19
100	3626	0	19
100	3627	0	19
100	3628	0	19
100	3629	0	19
100	3630	0	19
100	3631	0	19
100	3632	0	19
100	3633	0	19
100	3634	0	19
100	3635	0	19
100	3636	0	19
100	3637	0	19
100	3638	0	19
100	3639	0	19
100	3640	0	19
100	3641	0	19
100	3642	0	19
100	3643	0	19
100	3644	0	19
100	3645	0	19
100	3646	0	19
100	3647	0	19
100	3648	0	19
100	3649	0	19
100	3650	0	19
100	3651	0	19
100	3652	0	19
100	3653	0	19
100	3654	0	19
100	3655	0	19
100	3656	0	19
100	3657	0	19
100	3658	0	19
100	3659	0	19
100	3660	0	19
100	3661	0	19
100	3662	0	19
100	3663	0	19
100	3664	0	19
100	3665	0	19
100	3666	0	19
100	3667	0	19
100	3668	0	19
100	3669	0	19
100	3670	0	19
100	3671	0	19
100	3672	0	19
100	3673	0	19
100	3674	0	19
100	3675	0	19
100	3676	0	19
100	3677	0	19
100	3678	0	19
100	3679	0	19
100	3680	0	19
100	3681	0	19
100	3682	0	19
100	3683	0	19
100	3684	0	19
100	3685	0	19
100	3686	0	19
100	3687	0	19
100	3688	0	19
100	3689	0	19
100	3690	0	19
100	3691	0	19
100	3692	0	19
100	3693	0	19
100	3694	0	19
100	3695	0	19
100	3696	0	19
100	3697	0	19
100	3698	0	19
100	3699	0	19
100	3700	0	19
100	3701	0	19
100	3702	0	19
100	3703	0	19
100	3704	0	19
100	3705	0	19
100	3706	0	19
100	3707	0	19
100	3708	0	19
100	3709	0	19
100	3710	0	19
100	3711	0	19
100	3712	0	19
100	3713	0	19
100	3714	0	19
100	3715	0	19
100	3716	0	19
100	3717	0	19
100	3718	0	19
100	3719	0	19
100	3720	0	19
100	3721	0	19
100	3722	0	19
100	3723	0	19
100	3724	0	19
100	3725	0	19
100	3726	0	19
100	3727	0	19
100	3728	0	19
100	3729	0	19
100	3730	0	19
100	3731	0	19
100	3732	0	19
100	3733	0	19
100	3734	0	19
100	3735	0	19
100	3736	0	19
100	3737	0	19
100	3738	0	19
100	3739	0	19
100	3740	0	19
100	3741	0	19
100	3742	0	19
100	3743	0	19
100	3744	0	19
100	3745	0	19
100	3746	0	19
100	3747	0	19
100	3748	0	19
100	3749	0	19
100	3750	0	19
100	3751	0	19
100	3752	0	19
100	3753	0	19
100	3754	0	19
100	3755	0	19
100	3756	0	19
100	3757	0	19
100	3758	0	19
100	3759	0	19
100	3760	0	19
100	3761	0	19
100	3762	0	19
100	3763	0	19
100	3764	0	19
100	3765	0	19
100	3766	0	19
100	3767	0	19
100	3768	0	19
100	3769	0	19
100	3770	0	19
100	3771	0	19
100	3772	0	19
100	3773	0	19
100	3774	0	19
100	3775	0	19
100	3776	0	19
100	3777	0	19
100	3778	0	19
100	3779	0	19
100	3780	0	19
100	3781	0	19
100	3782	0	19
100	3783	0	19
100	3784	0	19
100	3785	0	19
100	3786	0	19
100	3787	0	19
100	3788	0	19
100	3789	0	19
100	3790	0	19
100	3791	0	19
100	3792	0	19
100	3793	0	19
100	3794	0	19
100	3795	0	19
100	3796	0	19
100	3797	0	19
100	3798	0	19
100	3799	0	19
100	3800	0	19
100	3801	0	19
100	3802	0	19
100	3803	0	19
100	3804	0	19
100	3805	0	19
100	3806	0	19
100	3807	0	19
100	3808	0	19
100	3809	0	19
100	3810	0	19
100	3811	0	19
100	3812	0	19
100	3813	0	19
100	3814	0	19
100	3815	0	19
100	3816	0	19
100	3817	0	19
100	3818	0	19
100	3819	0	19
100	3820	0	19
100	3821	0	19
100	3822	0	19
100	3823	0	19
100	3824	0	19
100	3825	0	19
100	3826	0	19
100	3827	0	19
100	3828	0	19
100	3829	0	19
100	3830	0	19
100	3831	0	19
100	3832	0	19
100	3833	0	19
100	3834	0	19
100	3835	0	19
100	3836	0	19
100	3837	0	19
100	3838	0	19
100	3839	0	19
100	3840	0	19
100	3841	0	19
100	3842	0	19
100	3843	0	19
100	3844	0	19
100	3845	0	19
100	3846	0	19
100	3847	0	19
100	3848	0	19
100	3849	0	19
100	3850	0	19
100	3851	0	19
100	3852	0	19
100	3853	0	19
100	3854	0	19
100	3855	0	19
100	3856	0	19
100	3857	0	19
100	3858	0	19
100	3859	0	19
100	3860	0	19
100	3861	0	19
100	3862	0	19
100	3863	0	19
100	3864	0	19
100	3865	0	19
100	3866	0	19
100	3867	0	19
100	3868	0	19
100	3869	0	19
100	3870	0	19
100	3871	0	19
100	3872	0	19
100	3873	0	19
100	3874	0	19
100	3875	0	19
100	3876	0	19
100	3877	0	19
100	3878	0	19
100	3879	0	19
100	3880	0	19
100	3881	0	19
100	3882	0	19
100	3883	0	19
100	3884	0	19
100	3885	0	19
100	3886	0	19
100	3887	0	19
100	3888	0	19
100	3889	0	19
100	3890	0	19
100	3891	0	19
100	3892	0	19
100	3893	0	19
100	3894	0	19
100	3895	0	19
100	3896	0	19
100	3897	0	19
100	3898	0	19
100	3899	0	19
100	3900	0	19
100	3901	0	19
100	3902	0	19
100	3903	0	19
100	3904	0	19
100	3905	0	19
100	3906	0	19
100	3907	0	19
100	3908	0	19
100	3909	0	19
100	3910	0	19
100	3911	0	19
100	3912	0	19
100	3913	0	19
100	3914	0	19
100	3915	0	19
100	3916	0	19
100	3917	0	19
100	3918	0	19
100	3919	0	19
100	3920	0	19
100	3921	0	19
100	3922	0	19
100	3923	0	19
100	3924	0	19
100	3925	0	19
100	3926	0	19
100	3927	0	19
100	3928	0	19
100	3929	0	19
100	3930	0	19
100	3931	0	19
100	3932	0	19
100	3933	0	19
100	3934	0	19
100	3935	0	19
100	3936	0	19
100	3937	0	19
100	3938	0	19
100	3939	0	19
100	3940	0	19
100	3941	0	19
100	3942	0	19
100	3943	0	19
100	3944	0	19
100	3945	0	19
100	3946	0	19
100	3947	0	19
100	3948	0	19
100	3949	0	19
100	3950	0	19
100	3951	0	19
100	3952	0	19
100	3953	0	19
100	3954	0	19
100	3955	0	19
100	3956	0	19
100	3957	0	19
100	3958	0	19
100	3959	0	19
100	3960	0	19
100	3961	0	19
100	3962	0	19
100	3963	0	19
100	3964	0	19
100	3965	0	19
100	3966	0	19
100	3967	0	19
100	3968	0	19
100	3969	0	19
100	3970	0	19
100	3971	0	19
100	3972	0	19
100	3973	0	19
100	3974	0	19
100	3975	0	19
100	3976	0	19
101	3257	0	16
101	3258	0	16
101	3259	0	16
101	3260	0	16
101	3261	0	16
101	3262	0	16
101	3263	0	16
101	3264	0	16
101	3265	0	16
101	3266	0	16
101	3267	0	16
101	3268	0	16
101	3269	0	16
101	3270	0	16
101	3271	0	16
101	3272	0	16
101	3273	0	16
101	3274	0	16
101	3275	0	16
101	3276	0	16
101	3277	0	16
101	3278	0	16
101	3279	0	16
101	3280	0	16
101	3281	0	16
101	3282	0	16
101	3283	0	16
101	3284	0	16
101	3285	0	16
101	3286	0	16
101	3287	0	16
101	3288	0	16
101	3289	0	16
101	3290	0	16
101	3291	0	16
101	3292	0	16
101	3293	0	16
101	3294	0	16
101	3295	0	16
101	3296	0	16
101	3297	0	16
101	3298	0	16
101	3299	0	16
101	3300	0	16
101	3301	0	16
101	3302	0	16
101	3303	0	16
101	3304	0	16
101	3305	0	16
101	3306	0	16
101	3307	0	16
101	3308	0	16
101	3309	0	16
101	3310	0	16
101	3311	0	16
101	3312	0	16
101	3313	0	16
101	3314	0	16
101	3315	0	16
101	3316	0	16
101	3317	0	16
101	3318	0	16
101	3319	0	16
101	3320	0	16
101	3321	0	16
101	3322	0	16
101	3323	0	16
101	3324	0	16
101	3325	0	16
101	3326	0	16
101	3327	0	16
101	3328	0	16
101	3329	0	16
101	3330	0	16
101	3331	0	16
101	3332	0	16
101	3333	0	16
101	3334	0	16
101	3335	0	16
101	3336	0	16
101	3337	0	16
101	3338	0	16
101	3339	0	16
101	3340	0	16
101	3341	0	16
101	3342	0	16
101	3343	0	16
101	3344	0	16
101	3345	0	16
101	3346	0	16
101	3347	0	16
101	3348	0	16
101	3349	0	16
101	3350	0	16
101	3351	0	16
101	3352	0	16
101	3353	0	16
101	3354	0	16
101	3355	0	16
101	3356	0	16
101	3357	0	16
101	3358	0	16
101	3359	0	16
101	3360	0	16
101	3361	0	16
101	3362	0	16
101	3363	0	16
101	3364	0	16
101	3365	0	16
101	3366	0	16
101	3367	0	16
101	3368	0	16
101	3369	0	16
101	3370	0	16
101	3371	0	16
101	3372	0	16
101	3373	0	16
101	3374	0	16
101	3375	0	16
101	3376	0	16
101	3377	0	16
101	3378	0	16
101	3379	0	16
101	3380	0	16
101	3381	0	16
101	3382	0	16
101	3383	0	16
101	3384	0	16
101	3385	0	16
101	3386	0	16
101	3387	0	16
101	3388	0	16
101	3389	0	16
101	3390	0	16
101	3391	0	16
101	3392	0	16
101	3393	0	16
101	3394	0	16
101	3395	0	16
101	3396	0	16
101	3397	0	16
101	3398	0	16
101	3399	0	16
101	3400	0	16
101	3401	0	16
101	3402	0	16
101	3403	0	16
101	3404	0	16
101	3405	0	16
101	3406	0	16
101	3407	0	16
101	3408	0	16
101	3409	0	16
101	3410	0	16
101	3411	0	16
101	3412	0	16
101	3413	0	16
101	3414	0	16
101	3415	0	16
101	3416	0	16
101	3417	0	16
101	3418	0	16
101	3419	0	16
101	3420	0	16
101	3421	0	16
101	3422	0	16
101	3423	0	16
101	3424	0	16
101	3425	0	16
101	3426	0	16
101	3427	0	16
101	3428	0	16
101	3429	0	16
101	3430	0	16
101	3431	0	16
101	3432	0	16
101	3433	0	16
101	3434	0	16
101	3435	0	16
101	3436	0	16
101	3437	0	16
101	3438	0	16
101	3439	0	16
101	3440	0	16
101	3441	0	16
101	3442	0	16
101	3443	0	16
101	3444	0	16
101	3445	0	16
101	3446	0	16
101	3447	0	16
101	3448	0	16
101	3449	0	16
101	3450	0	16
101	3451	0	16
101	3452	0	16
101	3453	0	16
101	3454	0	16
101	3455	0	16
101	3456	0	16
101	3457	0	16
101	3458	0	16
101	3459	0	16
101	3460	0	16
101	3461	0	16
101	3462	0	16
101	3463	0	16
101	3464	0	16
101	3465	0	16
101	3466	0	16
101	3467	0	16
101	3468	0	16
101	3469	0	16
101	3470	0	16
101	3471	0	16
101	3472	0	16
101	3473	0	16
101	3474	0	16
101	3475	0	16
101	3476	0	16
101	3477	0	16
101	3478	0	16
101	3479	0	16
101	3480	0	16
101	3481	0	16
101	3482	0	16
101	3483	0	16
101	3484	0	16
101	3485	0	16
101	3486	0	16
101	3487	0	16
101	3488	0	16
101	3489	0	16
101	3490	0	16
101	3491	0	16
101	3492	0	16
101	3493	0	16
101	3494	0	16
101	3495	0	16
101	3496	0	16
101	3497	0	16
101	3498	0	16
101	3499	0	16
101	3500	0	16
101	3501	0	16
101	3502	0	16
101	3503	0	16
101	3504	0	16
101	3505	0	16
101	3506	0	16
101	3507	0	16
101	3508	0	16
101	3509	0	16
101	3510	0	16
101	3511	0	16
101	3512	0	16
101	3513	0	16
101	3514	0	16
101	3515	0	16
101	3516	0	16
101	3517	0	16
101	3518	0	16
101	3519	0	16
101	3520	0	16
101	3521	0	16
101	3522	0	16
101	3523	0	16
101	3524	0	16
101	3525	0	16
101	3526	0	16
101	3527	0	16
101	3528	0	16
101	3529	0	16
101	3530	0	16
101	3531	0	16
101	3532	0	16
101	3533	0	16
101	3534	0	16
101	3535	0	16
101	3536	0	16
101	3537	0	16
101	3538	0	16
101	3539	0	16
101	3540	0	16
101	3541	0	16
101	3542	0	16
101	3543	0	16
101	3544	0	16
101	3545	0	16
101	3546	0	16
101	3547	0	16
101	3548	0	16
101	3549	0	16
101	3550	0	16
101	3551	0	16
101	3552	0	16
101	3553	0	16
101	3554	0	16
101	3555	0	16
101	3556	0	16
101	3557	0	16
101	3558	0	16
101	3559	0	16
101	3560	0	16
101	3561	0	16
101	3562	0	16
101	3563	0	16
101	3564	0	16
101	3565	0	16
101	3566	0	16
101	3567	0	16
101	3568	0	16
101	3569	0	16
101	3570	0	16
101	3571	0	16
101	3572	0	16
101	3573	0	16
101	3574	0	16
101	3575	0	16
101	3576	0	16
101	3577	0	16
101	3578	0	16
101	3579	0	16
101	3580	0	16
101	3581	0	16
101	3582	0	16
101	3583	0	16
101	3584	0	16
101	3585	0	16
101	3586	0	16
101	3587	0	16
101	3588	0	16
101	3589	0	16
101	3590	0	16
101	3591	0	16
101	3592	0	16
101	3593	0	16
101	3594	0	16
101	3595	0	16
101	3596	0	16
101	3597	0	16
101	3598	0	16
101	3599	0	16
101	3600	0	16
101	3601	0	16
101	3602	0	16
101	3603	0	16
101	3604	0	16
101	3605	0	16
101	3606	0	16
101	3607	0	16
101	3608	0	16
101	3609	0	16
101	3610	0	16
101	3611	0	16
101	3612	0	16
101	3613	0	16
101	3614	0	16
101	3615	0	16
101	3616	0	16
101	3617	0	16
101	3618	0	16
101	3619	0	16
101	3620	0	16
101	3621	0	16
101	3622	0	16
101	3623	0	16
101	3624	0	16
101	3625	0	16
101	3626	0	16
101	3627	0	16
101	3628	0	16
101	3629	0	16
101	3630	0	16
101	3631	0	16
101	3632	0	16
101	3633	0	16
101	3634	0	16
101	3635	0	16
101	3636	0	16
101	3637	0	16
101	3638	0	16
101	3639	0	16
101	3640	0	16
101	3641	0	16
101	3642	0	16
101	3643	0	16
101	3644	0	16
101	3645	0	16
101	3646	0	16
101	3647	0	16
101	3648	0	16
101	3649	0	16
101	3650	0	16
101	3651	0	16
101	3652	0	16
101	3653	0	16
101	3654	0	16
101	3655	0	16
101	3656	0	16
101	3657	0	16
101	3658	0	16
101	3659	0	16
101	3660	0	16
101	3661	0	16
101	3662	0	16
101	3663	0	16
101	3664	0	16
101	3665	0	16
101	3666	0	16
101	3667	0	16
101	3668	0	16
101	3669	0	16
101	3670	0	16
101	3671	0	16
101	3672	0	16
101	3673	0	16
101	3674	0	16
101	3675	0	16
101	3676	0	16
101	3677	0	16
101	3678	0	16
101	3679	0	16
101	3680	0	16
101	3681	0	16
101	3682	0	16
101	3683	0	16
101	3684	0	16
101	3685	0	16
101	3686	0	16
101	3687	0	16
101	3688	0	16
101	3689	0	16
101	3690	0	16
101	3691	0	16
101	3692	0	16
101	3693	0	16
101	3694	0	16
101	3695	0	16
101	3696	0	16
101	3697	0	16
101	3698	0	16
101	3699	0	16
101	3700	0	16
101	3701	0	16
101	3702	0	16
101	3703	0	16
101	3704	0	16
101	3705	0	16
101	3706	0	16
101	3707	0	16
101	3708	0	16
101	3709	0	16
101	3710	0	16
101	3711	0	16
101	3712	0	16
101	3713	0	16
101	3714	0	16
101	3715	0	16
101	3716	0	16
101	3717	0	16
101	3718	0	16
101	3719	0	16
101	3720	0	16
101	3721	0	16
101	3722	0	16
101	3723	0	16
101	3724	0	16
101	3725	0	16
101	3726	0	16
101	3727	0	16
101	3728	0	16
101	3729	0	16
101	3730	0	16
101	3731	0	16
101	3732	0	16
101	3733	0	16
101	3734	0	16
101	3735	0	16
101	3736	0	16
101	3737	0	16
101	3738	0	16
101	3739	0	16
101	3740	0	16
101	3741	0	16
101	3742	0	16
101	3743	0	16
101	3744	0	16
101	3745	0	16
101	3746	0	16
101	3747	0	16
101	3748	0	16
101	3749	0	16
101	3750	0	16
101	3751	0	16
101	3752	0	16
101	3753	0	16
101	3754	0	16
101	3755	0	16
101	3756	0	16
101	3757	0	16
101	3758	0	16
101	3759	0	16
101	3760	0	16
101	3761	0	16
101	3762	0	16
101	3763	0	16
101	3764	0	16
101	3765	0	16
101	3766	0	16
101	3767	0	16
101	3768	0	16
101	3769	0	16
101	3770	0	16
101	3771	0	16
101	3772	0	16
101	3773	0	16
101	3774	0	16
101	3775	0	16
101	3776	0	16
101	3777	0	16
101	3778	0	16
101	3779	0	16
101	3780	0	16
101	3781	0	16
101	3782	0	16
101	3783	0	16
101	3784	0	16
101	3785	0	16
101	3786	0	16
101	3787	0	16
101	3788	0	16
101	3789	0	16
101	3790	0	16
101	3791	0	16
101	3792	0	16
101	3793	0	16
101	3794	0	16
101	3795	0	16
101	3796	0	16
101	3797	0	16
101	3798	0	16
101	3799	0	16
101	3800	0	16
101	3801	0	16
101	3802	0	16
101	3803	0	16
101	3804	0	16
101	3805	0	16
101	3806	0	16
101	3807	0	16
101	3808	0	16
101	3809	0	16
101	3810	0	16
101	3811	0	16
101	3812	0	16
101	3813	0	16
101	3814	0	16
101	3815	0	16
101	3816	0	16
101	3817	0	16
101	3818	0	16
101	3819	0	16
101	3820	0	16
101	3821	0	16
101	3822	0	16
101	3823	0	16
101	3824	0	16
101	3825	0	16
101	3826	0	16
101	3827	0	16
101	3828	0	16
101	3829	0	16
101	3830	0	16
101	3831	0	16
101	3832	0	16
101	3833	0	16
101	3834	0	16
101	3835	0	16
101	3836	0	16
101	3837	0	16
101	3838	0	16
101	3839	0	16
101	3840	0	16
101	3841	0	16
101	3842	0	16
101	3843	0	16
101	3844	0	16
101	3845	0	16
101	3846	0	16
101	3847	0	16
101	3848	0	16
101	3849	0	16
101	3850	0	16
101	3851	0	16
101	3852	0	16
101	3853	0	16
101	3854	0	16
101	3855	0	16
101	3856	0	16
101	3857	0	16
101	3858	0	16
101	3859	0	16
101	3860	0	16
101	3861	0	16
101	3862	0	16
101	3863	0	16
101	3864	0	16
101	3865	0	16
101	3866	0	16
101	3867	0	16
101	3868	0	16
101	3869	0	16
101	3870	0	16
101	3871	0	16
101	3872	0	16
101	3873	0	16
101	3874	0	16
101	3875	0	16
101	3876	0	16
101	3877	0	16
101	3878	0	16
101	3879	0	16
101	3880	0	16
101	3881	0	16
101	3882	0	16
101	3883	0	16
101	3884	0	16
101	3885	0	16
101	3886	0	16
101	3887	0	16
101	3888	0	16
101	3889	0	16
101	3890	0	16
101	3891	0	16
101	3892	0	16
101	3893	0	16
101	3894	0	16
101	3895	0	16
101	3896	0	16
101	3897	0	16
101	3898	0	16
101	3899	0	16
101	3900	0	16
101	3901	0	16
101	3902	0	16
101	3903	0	16
101	3904	0	16
101	3905	0	16
101	3906	0	16
101	3907	0	16
101	3908	0	16
101	3909	0	16
101	3910	0	16
101	3911	0	16
101	3912	0	16
101	3913	0	16
101	3914	0	16
101	3915	0	16
101	3916	0	16
101	3917	0	16
101	3918	0	16
101	3919	0	16
101	3920	0	16
101	3921	0	16
101	3922	0	16
101	3923	0	16
101	3924	0	16
101	3925	0	16
101	3926	0	16
101	3927	0	16
101	3928	0	16
101	3929	0	16
101	3930	0	16
101	3931	0	16
101	3932	0	16
101	3933	0	16
101	3934	0	16
101	3935	0	16
101	3936	0	16
101	3937	0	16
101	3938	0	16
101	3939	0	16
101	3940	0	16
101	3941	0	16
101	3942	0	16
101	3943	0	16
101	3944	0	16
101	3945	0	16
101	3946	0	16
101	3947	0	16
101	3948	0	16
101	3949	0	16
101	3950	0	16
101	3951	0	16
101	3952	0	16
101	3953	0	16
101	3954	0	16
101	3955	0	16
101	3956	0	16
101	3957	0	16
101	3958	0	16
101	3959	0	16
101	3960	0	16
101	3961	0	16
101	3962	0	16
101	3963	0	16
101	3964	0	16
101	3965	0	16
101	3966	0	16
101	3967	0	16
101	3968	0	16
101	3969	0	16
101	3970	0	16
101	3971	0	16
101	3972	0	16
101	3973	0	16
101	3974	0	16
101	3975	0	16
101	3976	0	16
92	3845	1	6
92	3846	1	6
92	3847	1	6
92	3848	1	6
90	3419	1	14
90	3420	1	14
90	3421	1	14
94	3404	5	5
94	3405	5	5
82	3708	1	6
82	3709	1	6
82	3710	1	6
84	3433	1	13
84	3434	1	13
\.


--
-- Data for Name: TimeSlot; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."TimeSlot" (slot_id, slot_date, start_time, end_time, bookable) FROM stdin;
3257	2026-12-06	08:00:00	08:30:00	t
3258	2026-12-06	08:30:00	09:00:00	t
3259	2026-12-06	09:00:00	09:30:00	t
3260	2026-12-06	09:30:00	10:00:00	t
3261	2026-12-06	10:00:00	10:30:00	t
3262	2026-12-06	10:30:00	11:00:00	t
3263	2026-12-06	11:00:00	11:30:00	t
3264	2026-12-06	11:30:00	12:00:00	t
3265	2026-12-06	12:00:00	12:30:00	t
3266	2026-12-06	12:30:00	13:00:00	t
3267	2026-12-06	13:00:00	13:30:00	t
3268	2026-12-06	13:30:00	14:00:00	t
3269	2026-12-06	14:00:00	14:30:00	t
3270	2026-12-06	14:30:00	15:00:00	t
3271	2026-12-06	15:00:00	15:30:00	t
3272	2026-12-06	15:30:00	16:00:00	t
3273	2026-12-06	16:00:00	16:30:00	t
3274	2026-12-06	16:30:00	17:00:00	t
3275	2026-12-06	17:00:00	17:30:00	t
3276	2026-12-06	17:30:00	18:00:00	t
3277	2026-12-06	18:00:00	18:30:00	t
3278	2026-12-06	18:30:00	19:00:00	t
3279	2026-12-06	19:00:00	19:30:00	t
3280	2026-12-06	19:30:00	20:00:00	t
3281	2026-12-07	08:00:00	08:30:00	t
3282	2026-12-07	08:30:00	09:00:00	t
3283	2026-12-07	09:00:00	09:30:00	t
3284	2026-12-07	09:30:00	10:00:00	t
3285	2026-12-07	10:00:00	10:30:00	t
3286	2026-12-07	10:30:00	11:00:00	t
3287	2026-12-07	11:00:00	11:30:00	t
3288	2026-12-07	11:30:00	12:00:00	t
3289	2026-12-07	12:00:00	12:30:00	t
3290	2026-12-07	12:30:00	13:00:00	t
3291	2026-12-07	13:00:00	13:30:00	t
3292	2026-12-07	13:30:00	14:00:00	t
3293	2026-12-07	14:00:00	14:30:00	t
3294	2026-12-07	14:30:00	15:00:00	t
3295	2026-12-07	15:00:00	15:30:00	t
3296	2026-12-07	15:30:00	16:00:00	t
3297	2026-12-07	16:00:00	16:30:00	t
3298	2026-12-07	16:30:00	17:00:00	t
3299	2026-12-07	17:00:00	17:30:00	t
3300	2026-12-07	17:30:00	18:00:00	t
3301	2026-12-07	18:00:00	18:30:00	t
3302	2026-12-07	18:30:00	19:00:00	t
3303	2026-12-07	19:00:00	19:30:00	t
3304	2026-12-07	19:30:00	20:00:00	t
3305	2026-12-08	08:00:00	08:30:00	t
3306	2026-12-08	08:30:00	09:00:00	t
3307	2026-12-08	09:00:00	09:30:00	t
3308	2026-12-08	09:30:00	10:00:00	t
3309	2026-12-08	10:00:00	10:30:00	t
3310	2026-12-08	10:30:00	11:00:00	t
3311	2026-12-08	11:00:00	11:30:00	t
3312	2026-12-08	11:30:00	12:00:00	t
3313	2026-12-08	12:00:00	12:30:00	t
3314	2026-12-08	12:30:00	13:00:00	t
3315	2026-12-08	13:00:00	13:30:00	t
3316	2026-12-08	13:30:00	14:00:00	t
3317	2026-12-08	14:00:00	14:30:00	t
3318	2026-12-08	14:30:00	15:00:00	t
3319	2026-12-08	15:00:00	15:30:00	t
3320	2026-12-08	15:30:00	16:00:00	t
3321	2026-12-08	16:00:00	16:30:00	t
3322	2026-12-08	16:30:00	17:00:00	t
3323	2026-12-08	17:00:00	17:30:00	t
3324	2026-12-08	17:30:00	18:00:00	t
3325	2026-12-08	18:00:00	18:30:00	t
3326	2026-12-08	18:30:00	19:00:00	t
3327	2026-12-08	19:00:00	19:30:00	t
3328	2026-12-08	19:30:00	20:00:00	t
3329	2026-12-09	08:00:00	08:30:00	t
3330	2026-12-09	08:30:00	09:00:00	t
3331	2026-12-09	09:00:00	09:30:00	t
3332	2026-12-09	09:30:00	10:00:00	t
3333	2026-12-09	10:00:00	10:30:00	t
3334	2026-12-09	10:30:00	11:00:00	t
3335	2026-12-09	11:00:00	11:30:00	t
3336	2026-12-09	11:30:00	12:00:00	t
3337	2026-12-09	12:00:00	12:30:00	t
3338	2026-12-09	12:30:00	13:00:00	t
3339	2026-12-09	13:00:00	13:30:00	t
3340	2026-12-09	13:30:00	14:00:00	t
3341	2026-12-09	14:00:00	14:30:00	t
3342	2026-12-09	14:30:00	15:00:00	t
3343	2026-12-09	15:00:00	15:30:00	t
3344	2026-12-09	15:30:00	16:00:00	t
3345	2026-12-09	16:00:00	16:30:00	t
3346	2026-12-09	16:30:00	17:00:00	t
3347	2026-12-09	17:00:00	17:30:00	t
3348	2026-12-09	17:30:00	18:00:00	t
3349	2026-12-09	18:00:00	18:30:00	t
3350	2026-12-09	18:30:00	19:00:00	t
3351	2026-12-09	19:00:00	19:30:00	t
3352	2026-12-09	19:30:00	20:00:00	t
3353	2026-12-10	08:00:00	08:30:00	t
3354	2026-12-10	08:30:00	09:00:00	t
3355	2026-12-10	09:00:00	09:30:00	t
3356	2026-12-10	09:30:00	10:00:00	t
3357	2026-12-10	10:00:00	10:30:00	t
3358	2026-12-10	10:30:00	11:00:00	t
3359	2026-12-10	11:00:00	11:30:00	t
3360	2026-12-10	11:30:00	12:00:00	t
3361	2026-12-10	12:00:00	12:30:00	t
3362	2026-12-10	12:30:00	13:00:00	t
3363	2026-12-10	13:00:00	13:30:00	t
3364	2026-12-10	13:30:00	14:00:00	t
3365	2026-12-10	14:00:00	14:30:00	t
3366	2026-12-10	14:30:00	15:00:00	t
3367	2026-12-10	15:00:00	15:30:00	t
3368	2026-12-10	15:30:00	16:00:00	t
3369	2026-12-10	16:00:00	16:30:00	t
3370	2026-12-10	16:30:00	17:00:00	t
3371	2026-12-10	17:00:00	17:30:00	t
3372	2026-12-10	17:30:00	18:00:00	t
3373	2026-12-10	18:00:00	18:30:00	t
3374	2026-12-10	18:30:00	19:00:00	t
3375	2026-12-10	19:00:00	19:30:00	t
3376	2026-12-10	19:30:00	20:00:00	t
3377	2026-12-11	08:00:00	08:30:00	t
3378	2026-12-11	08:30:00	09:00:00	t
3379	2026-12-11	09:00:00	09:30:00	t
3380	2026-12-11	09:30:00	10:00:00	t
3381	2026-12-11	10:00:00	10:30:00	t
3382	2026-12-11	10:30:00	11:00:00	t
3383	2026-12-11	11:00:00	11:30:00	t
3384	2026-12-11	11:30:00	12:00:00	t
3385	2026-12-11	12:00:00	12:30:00	t
3386	2026-12-11	12:30:00	13:00:00	t
3387	2026-12-11	13:00:00	13:30:00	t
3388	2026-12-11	13:30:00	14:00:00	t
3389	2026-12-11	14:00:00	14:30:00	t
3390	2026-12-11	14:30:00	15:00:00	t
3391	2026-12-11	15:00:00	15:30:00	t
3392	2026-12-11	15:30:00	16:00:00	t
3393	2026-12-11	16:00:00	16:30:00	t
3394	2026-12-11	16:30:00	17:00:00	t
3395	2026-12-11	17:00:00	17:30:00	t
3396	2026-12-11	17:30:00	18:00:00	t
3397	2026-12-11	18:00:00	18:30:00	t
3398	2026-12-11	18:30:00	19:00:00	t
3399	2026-12-11	19:00:00	19:30:00	t
3400	2026-12-11	19:30:00	20:00:00	t
3401	2026-12-12	08:00:00	08:30:00	t
3402	2026-12-12	08:30:00	09:00:00	t
3403	2026-12-12	09:00:00	09:30:00	t
3404	2026-12-12	09:30:00	10:00:00	t
3405	2026-12-12	10:00:00	10:30:00	t
3406	2026-12-12	10:30:00	11:00:00	t
3407	2026-12-12	11:00:00	11:30:00	t
3408	2026-12-12	11:30:00	12:00:00	t
3409	2026-12-12	12:00:00	12:30:00	t
3410	2026-12-12	12:30:00	13:00:00	t
3411	2026-12-12	13:00:00	13:30:00	t
3412	2026-12-12	13:30:00	14:00:00	t
3413	2026-12-12	14:00:00	14:30:00	t
3414	2026-12-12	14:30:00	15:00:00	t
3415	2026-12-12	15:00:00	15:30:00	t
3416	2026-12-12	15:30:00	16:00:00	t
3417	2026-12-12	16:00:00	16:30:00	t
3418	2026-12-12	16:30:00	17:00:00	t
3419	2026-12-12	17:00:00	17:30:00	t
3420	2026-12-12	17:30:00	18:00:00	t
3421	2026-12-12	18:00:00	18:30:00	t
3422	2026-12-12	18:30:00	19:00:00	t
3423	2026-12-12	19:00:00	19:30:00	t
3424	2026-12-12	19:30:00	20:00:00	t
3425	2026-12-13	08:00:00	08:30:00	t
3426	2026-12-13	08:30:00	09:00:00	t
3427	2026-12-13	09:00:00	09:30:00	t
3428	2026-12-13	09:30:00	10:00:00	t
3429	2026-12-13	10:00:00	10:30:00	t
3430	2026-12-13	10:30:00	11:00:00	t
3431	2026-12-13	11:00:00	11:30:00	t
3432	2026-12-13	11:30:00	12:00:00	t
3433	2026-12-13	12:00:00	12:30:00	t
3434	2026-12-13	12:30:00	13:00:00	t
3435	2026-12-13	13:00:00	13:30:00	t
3436	2026-12-13	13:30:00	14:00:00	t
3437	2026-12-13	14:00:00	14:30:00	t
3438	2026-12-13	14:30:00	15:00:00	t
3439	2026-12-13	15:00:00	15:30:00	t
3440	2026-12-13	15:30:00	16:00:00	t
3441	2026-12-13	16:00:00	16:30:00	t
3442	2026-12-13	16:30:00	17:00:00	t
3443	2026-12-13	17:00:00	17:30:00	t
3444	2026-12-13	17:30:00	18:00:00	t
3445	2026-12-13	18:00:00	18:30:00	t
3446	2026-12-13	18:30:00	19:00:00	t
3447	2026-12-13	19:00:00	19:30:00	t
3448	2026-12-13	19:30:00	20:00:00	t
3449	2026-12-14	08:00:00	08:30:00	t
3450	2026-12-14	08:30:00	09:00:00	t
3451	2026-12-14	09:00:00	09:30:00	t
3452	2026-12-14	09:30:00	10:00:00	t
3453	2026-12-14	10:00:00	10:30:00	t
3454	2026-12-14	10:30:00	11:00:00	t
3455	2026-12-14	11:00:00	11:30:00	t
3456	2026-12-14	11:30:00	12:00:00	t
3457	2026-12-14	12:00:00	12:30:00	t
3458	2026-12-14	12:30:00	13:00:00	t
3459	2026-12-14	13:00:00	13:30:00	t
3460	2026-12-14	13:30:00	14:00:00	t
3461	2026-12-14	14:00:00	14:30:00	t
3462	2026-12-14	14:30:00	15:00:00	t
3463	2026-12-14	15:00:00	15:30:00	t
3464	2026-12-14	15:30:00	16:00:00	t
3465	2026-12-14	16:00:00	16:30:00	t
3466	2026-12-14	16:30:00	17:00:00	t
3467	2026-12-14	17:00:00	17:30:00	t
3468	2026-12-14	17:30:00	18:00:00	t
3469	2026-12-14	18:00:00	18:30:00	t
3470	2026-12-14	18:30:00	19:00:00	t
3471	2026-12-14	19:00:00	19:30:00	t
3472	2026-12-14	19:30:00	20:00:00	t
3473	2026-12-15	08:00:00	08:30:00	t
3474	2026-12-15	08:30:00	09:00:00	t
3475	2026-12-15	09:00:00	09:30:00	t
3476	2026-12-15	09:30:00	10:00:00	t
3477	2026-12-15	10:00:00	10:30:00	t
3478	2026-12-15	10:30:00	11:00:00	t
3479	2026-12-15	11:00:00	11:30:00	t
3480	2026-12-15	11:30:00	12:00:00	t
3481	2026-12-15	12:00:00	12:30:00	t
3482	2026-12-15	12:30:00	13:00:00	t
3483	2026-12-15	13:00:00	13:30:00	t
3484	2026-12-15	13:30:00	14:00:00	t
3485	2026-12-15	14:00:00	14:30:00	t
3486	2026-12-15	14:30:00	15:00:00	t
3487	2026-12-15	15:00:00	15:30:00	t
3488	2026-12-15	15:30:00	16:00:00	t
3489	2026-12-15	16:00:00	16:30:00	t
3490	2026-12-15	16:30:00	17:00:00	t
3491	2026-12-15	17:00:00	17:30:00	t
3492	2026-12-15	17:30:00	18:00:00	t
3493	2026-12-15	18:00:00	18:30:00	t
3494	2026-12-15	18:30:00	19:00:00	t
3495	2026-12-15	19:00:00	19:30:00	t
3496	2026-12-15	19:30:00	20:00:00	t
3497	2026-12-16	08:00:00	08:30:00	t
3498	2026-12-16	08:30:00	09:00:00	t
3499	2026-12-16	09:00:00	09:30:00	t
3500	2026-12-16	09:30:00	10:00:00	t
3501	2026-12-16	10:00:00	10:30:00	t
3502	2026-12-16	10:30:00	11:00:00	t
3503	2026-12-16	11:00:00	11:30:00	t
3504	2026-12-16	11:30:00	12:00:00	t
3505	2026-12-16	12:00:00	12:30:00	t
3506	2026-12-16	12:30:00	13:00:00	t
3507	2026-12-16	13:00:00	13:30:00	t
3508	2026-12-16	13:30:00	14:00:00	t
3509	2026-12-16	14:00:00	14:30:00	t
3510	2026-12-16	14:30:00	15:00:00	t
3511	2026-12-16	15:00:00	15:30:00	t
3512	2026-12-16	15:30:00	16:00:00	t
3513	2026-12-16	16:00:00	16:30:00	t
3514	2026-12-16	16:30:00	17:00:00	t
3515	2026-12-16	17:00:00	17:30:00	t
3516	2026-12-16	17:30:00	18:00:00	t
3517	2026-12-16	18:00:00	18:30:00	t
3518	2026-12-16	18:30:00	19:00:00	t
3519	2026-12-16	19:00:00	19:30:00	t
3520	2026-12-16	19:30:00	20:00:00	t
3521	2026-12-17	08:00:00	08:30:00	t
3522	2026-12-17	08:30:00	09:00:00	t
3523	2026-12-17	09:00:00	09:30:00	t
3524	2026-12-17	09:30:00	10:00:00	t
3525	2026-12-17	10:00:00	10:30:00	t
3526	2026-12-17	10:30:00	11:00:00	t
3527	2026-12-17	11:00:00	11:30:00	t
3528	2026-12-17	11:30:00	12:00:00	t
3529	2026-12-17	12:00:00	12:30:00	t
3530	2026-12-17	12:30:00	13:00:00	t
3531	2026-12-17	13:00:00	13:30:00	t
3532	2026-12-17	13:30:00	14:00:00	t
3533	2026-12-17	14:00:00	14:30:00	t
3534	2026-12-17	14:30:00	15:00:00	t
3535	2026-12-17	15:00:00	15:30:00	t
3536	2026-12-17	15:30:00	16:00:00	t
3537	2026-12-17	16:00:00	16:30:00	t
3538	2026-12-17	16:30:00	17:00:00	t
3539	2026-12-17	17:00:00	17:30:00	t
3540	2026-12-17	17:30:00	18:00:00	t
3541	2026-12-17	18:00:00	18:30:00	t
3542	2026-12-17	18:30:00	19:00:00	t
3543	2026-12-17	19:00:00	19:30:00	t
3544	2026-12-17	19:30:00	20:00:00	t
3545	2026-12-18	08:00:00	08:30:00	t
3546	2026-12-18	08:30:00	09:00:00	t
3547	2026-12-18	09:00:00	09:30:00	t
3548	2026-12-18	09:30:00	10:00:00	t
3549	2026-12-18	10:00:00	10:30:00	t
3550	2026-12-18	10:30:00	11:00:00	t
3551	2026-12-18	11:00:00	11:30:00	t
3552	2026-12-18	11:30:00	12:00:00	t
3553	2026-12-18	12:00:00	12:30:00	t
3554	2026-12-18	12:30:00	13:00:00	t
3555	2026-12-18	13:00:00	13:30:00	t
3556	2026-12-18	13:30:00	14:00:00	t
3557	2026-12-18	14:00:00	14:30:00	t
3558	2026-12-18	14:30:00	15:00:00	t
3559	2026-12-18	15:00:00	15:30:00	t
3560	2026-12-18	15:30:00	16:00:00	t
3561	2026-12-18	16:00:00	16:30:00	t
3562	2026-12-18	16:30:00	17:00:00	t
3563	2026-12-18	17:00:00	17:30:00	t
3564	2026-12-18	17:30:00	18:00:00	t
3565	2026-12-18	18:00:00	18:30:00	t
3566	2026-12-18	18:30:00	19:00:00	t
3567	2026-12-18	19:00:00	19:30:00	t
3568	2026-12-18	19:30:00	20:00:00	t
3569	2026-12-19	08:00:00	08:30:00	t
3570	2026-12-19	08:30:00	09:00:00	t
3571	2026-12-19	09:00:00	09:30:00	t
3572	2026-12-19	09:30:00	10:00:00	t
3573	2026-12-19	10:00:00	10:30:00	t
3574	2026-12-19	10:30:00	11:00:00	t
3575	2026-12-19	11:00:00	11:30:00	t
3576	2026-12-19	11:30:00	12:00:00	t
3577	2026-12-19	12:00:00	12:30:00	t
3578	2026-12-19	12:30:00	13:00:00	t
3579	2026-12-19	13:00:00	13:30:00	t
3580	2026-12-19	13:30:00	14:00:00	t
3581	2026-12-19	14:00:00	14:30:00	t
3582	2026-12-19	14:30:00	15:00:00	t
3583	2026-12-19	15:00:00	15:30:00	t
3584	2026-12-19	15:30:00	16:00:00	t
3585	2026-12-19	16:00:00	16:30:00	t
3586	2026-12-19	16:30:00	17:00:00	t
3587	2026-12-19	17:00:00	17:30:00	t
3588	2026-12-19	17:30:00	18:00:00	t
3589	2026-12-19	18:00:00	18:30:00	t
3590	2026-12-19	18:30:00	19:00:00	t
3591	2026-12-19	19:00:00	19:30:00	t
3592	2026-12-19	19:30:00	20:00:00	t
3593	2026-12-20	08:00:00	08:30:00	t
3594	2026-12-20	08:30:00	09:00:00	t
3595	2026-12-20	09:00:00	09:30:00	t
3596	2026-12-20	09:30:00	10:00:00	t
3597	2026-12-20	10:00:00	10:30:00	t
3598	2026-12-20	10:30:00	11:00:00	t
3599	2026-12-20	11:00:00	11:30:00	t
3600	2026-12-20	11:30:00	12:00:00	t
3601	2026-12-20	12:00:00	12:30:00	t
3602	2026-12-20	12:30:00	13:00:00	t
3603	2026-12-20	13:00:00	13:30:00	t
3604	2026-12-20	13:30:00	14:00:00	t
3605	2026-12-20	14:00:00	14:30:00	t
3606	2026-12-20	14:30:00	15:00:00	t
3607	2026-12-20	15:00:00	15:30:00	t
3608	2026-12-20	15:30:00	16:00:00	t
3609	2026-12-20	16:00:00	16:30:00	t
3610	2026-12-20	16:30:00	17:00:00	t
3611	2026-12-20	17:00:00	17:30:00	t
3612	2026-12-20	17:30:00	18:00:00	t
3613	2026-12-20	18:00:00	18:30:00	t
3614	2026-12-20	18:30:00	19:00:00	t
3615	2026-12-20	19:00:00	19:30:00	t
3616	2026-12-20	19:30:00	20:00:00	t
3617	2026-12-21	08:00:00	08:30:00	t
3618	2026-12-21	08:30:00	09:00:00	t
3619	2026-12-21	09:00:00	09:30:00	t
3620	2026-12-21	09:30:00	10:00:00	t
3621	2026-12-21	10:00:00	10:30:00	t
3622	2026-12-21	10:30:00	11:00:00	t
3623	2026-12-21	11:00:00	11:30:00	t
3624	2026-12-21	11:30:00	12:00:00	t
3625	2026-12-21	12:00:00	12:30:00	t
3626	2026-12-21	12:30:00	13:00:00	t
3627	2026-12-21	13:00:00	13:30:00	t
3628	2026-12-21	13:30:00	14:00:00	t
3629	2026-12-21	14:00:00	14:30:00	t
3630	2026-12-21	14:30:00	15:00:00	t
3631	2026-12-21	15:00:00	15:30:00	t
3632	2026-12-21	15:30:00	16:00:00	t
3633	2026-12-21	16:00:00	16:30:00	t
3634	2026-12-21	16:30:00	17:00:00	t
3635	2026-12-21	17:00:00	17:30:00	t
3636	2026-12-21	17:30:00	18:00:00	t
3637	2026-12-21	18:00:00	18:30:00	t
3638	2026-12-21	18:30:00	19:00:00	t
3639	2026-12-21	19:00:00	19:30:00	t
3640	2026-12-21	19:30:00	20:00:00	t
3641	2026-12-22	08:00:00	08:30:00	t
3642	2026-12-22	08:30:00	09:00:00	t
3643	2026-12-22	09:00:00	09:30:00	t
3644	2026-12-22	09:30:00	10:00:00	t
3645	2026-12-22	10:00:00	10:30:00	t
3646	2026-12-22	10:30:00	11:00:00	t
3647	2026-12-22	11:00:00	11:30:00	t
3648	2026-12-22	11:30:00	12:00:00	t
3649	2026-12-22	12:00:00	12:30:00	t
3650	2026-12-22	12:30:00	13:00:00	t
3651	2026-12-22	13:00:00	13:30:00	t
3652	2026-12-22	13:30:00	14:00:00	t
3653	2026-12-22	14:00:00	14:30:00	t
3654	2026-12-22	14:30:00	15:00:00	t
3655	2026-12-22	15:00:00	15:30:00	t
3656	2026-12-22	15:30:00	16:00:00	t
3657	2026-12-22	16:00:00	16:30:00	t
3658	2026-12-22	16:30:00	17:00:00	t
3659	2026-12-22	17:00:00	17:30:00	t
3660	2026-12-22	17:30:00	18:00:00	t
3661	2026-12-22	18:00:00	18:30:00	t
3662	2026-12-22	18:30:00	19:00:00	t
3663	2026-12-22	19:00:00	19:30:00	t
3664	2026-12-22	19:30:00	20:00:00	t
3665	2026-12-23	08:00:00	08:30:00	t
3666	2026-12-23	08:30:00	09:00:00	t
3667	2026-12-23	09:00:00	09:30:00	t
3668	2026-12-23	09:30:00	10:00:00	t
3669	2026-12-23	10:00:00	10:30:00	t
3670	2026-12-23	10:30:00	11:00:00	t
3671	2026-12-23	11:00:00	11:30:00	t
3672	2026-12-23	11:30:00	12:00:00	t
3673	2026-12-23	12:00:00	12:30:00	t
3674	2026-12-23	12:30:00	13:00:00	t
3675	2026-12-23	13:00:00	13:30:00	t
3676	2026-12-23	13:30:00	14:00:00	t
3677	2026-12-23	14:00:00	14:30:00	t
3678	2026-12-23	14:30:00	15:00:00	t
3679	2026-12-23	15:00:00	15:30:00	t
3680	2026-12-23	15:30:00	16:00:00	t
3681	2026-12-23	16:00:00	16:30:00	t
3682	2026-12-23	16:30:00	17:00:00	t
3683	2026-12-23	17:00:00	17:30:00	t
3684	2026-12-23	17:30:00	18:00:00	t
3685	2026-12-23	18:00:00	18:30:00	t
3686	2026-12-23	18:30:00	19:00:00	t
3687	2026-12-23	19:00:00	19:30:00	t
3688	2026-12-23	19:30:00	20:00:00	t
3689	2026-12-24	08:00:00	08:30:00	t
3690	2026-12-24	08:30:00	09:00:00	t
3691	2026-12-24	09:00:00	09:30:00	t
3692	2026-12-24	09:30:00	10:00:00	t
3693	2026-12-24	10:00:00	10:30:00	t
3694	2026-12-24	10:30:00	11:00:00	t
3695	2026-12-24	11:00:00	11:30:00	t
3696	2026-12-24	11:30:00	12:00:00	t
3697	2026-12-24	12:00:00	12:30:00	t
3698	2026-12-24	12:30:00	13:00:00	t
3699	2026-12-24	13:00:00	13:30:00	t
3700	2026-12-24	13:30:00	14:00:00	t
3701	2026-12-24	14:00:00	14:30:00	t
3702	2026-12-24	14:30:00	15:00:00	t
3703	2026-12-24	15:00:00	15:30:00	t
3704	2026-12-24	15:30:00	16:00:00	t
3705	2026-12-24	16:00:00	16:30:00	t
3706	2026-12-24	16:30:00	17:00:00	t
3707	2026-12-24	17:00:00	17:30:00	t
3708	2026-12-24	17:30:00	18:00:00	t
3709	2026-12-24	18:00:00	18:30:00	t
3710	2026-12-24	18:30:00	19:00:00	t
3711	2026-12-24	19:00:00	19:30:00	t
3712	2026-12-24	19:30:00	20:00:00	t
3713	2026-12-25	08:00:00	08:30:00	t
3714	2026-12-25	08:30:00	09:00:00	t
3715	2026-12-25	09:00:00	09:30:00	t
3716	2026-12-25	09:30:00	10:00:00	t
3717	2026-12-25	10:00:00	10:30:00	t
3718	2026-12-25	10:30:00	11:00:00	t
3719	2026-12-25	11:00:00	11:30:00	t
3720	2026-12-25	11:30:00	12:00:00	t
3721	2026-12-25	12:00:00	12:30:00	t
3722	2026-12-25	12:30:00	13:00:00	t
3723	2026-12-25	13:00:00	13:30:00	t
3724	2026-12-25	13:30:00	14:00:00	t
3725	2026-12-25	14:00:00	14:30:00	t
3726	2026-12-25	14:30:00	15:00:00	t
3727	2026-12-25	15:00:00	15:30:00	t
3728	2026-12-25	15:30:00	16:00:00	t
3729	2026-12-25	16:00:00	16:30:00	t
3730	2026-12-25	16:30:00	17:00:00	t
3731	2026-12-25	17:00:00	17:30:00	t
3732	2026-12-25	17:30:00	18:00:00	t
3733	2026-12-25	18:00:00	18:30:00	t
3734	2026-12-25	18:30:00	19:00:00	t
3735	2026-12-25	19:00:00	19:30:00	t
3736	2026-12-25	19:30:00	20:00:00	t
3737	2026-12-26	08:00:00	08:30:00	t
3738	2026-12-26	08:30:00	09:00:00	t
3739	2026-12-26	09:00:00	09:30:00	t
3740	2026-12-26	09:30:00	10:00:00	t
3741	2026-12-26	10:00:00	10:30:00	t
3742	2026-12-26	10:30:00	11:00:00	t
3743	2026-12-26	11:00:00	11:30:00	t
3744	2026-12-26	11:30:00	12:00:00	t
3745	2026-12-26	12:00:00	12:30:00	t
3746	2026-12-26	12:30:00	13:00:00	t
3747	2026-12-26	13:00:00	13:30:00	t
3748	2026-12-26	13:30:00	14:00:00	t
3749	2026-12-26	14:00:00	14:30:00	t
3750	2026-12-26	14:30:00	15:00:00	t
3751	2026-12-26	15:00:00	15:30:00	t
3752	2026-12-26	15:30:00	16:00:00	t
3753	2026-12-26	16:00:00	16:30:00	t
3754	2026-12-26	16:30:00	17:00:00	t
3755	2026-12-26	17:00:00	17:30:00	t
3756	2026-12-26	17:30:00	18:00:00	t
3757	2026-12-26	18:00:00	18:30:00	t
3758	2026-12-26	18:30:00	19:00:00	t
3759	2026-12-26	19:00:00	19:30:00	t
3760	2026-12-26	19:30:00	20:00:00	t
3761	2026-12-27	08:00:00	08:30:00	t
3762	2026-12-27	08:30:00	09:00:00	t
3763	2026-12-27	09:00:00	09:30:00	t
3764	2026-12-27	09:30:00	10:00:00	t
3765	2026-12-27	10:00:00	10:30:00	t
3766	2026-12-27	10:30:00	11:00:00	t
3767	2026-12-27	11:00:00	11:30:00	t
3768	2026-12-27	11:30:00	12:00:00	t
3769	2026-12-27	12:00:00	12:30:00	t
3770	2026-12-27	12:30:00	13:00:00	t
3771	2026-12-27	13:00:00	13:30:00	t
3772	2026-12-27	13:30:00	14:00:00	t
3773	2026-12-27	14:00:00	14:30:00	t
3774	2026-12-27	14:30:00	15:00:00	t
3775	2026-12-27	15:00:00	15:30:00	t
3776	2026-12-27	15:30:00	16:00:00	t
3777	2026-12-27	16:00:00	16:30:00	t
3778	2026-12-27	16:30:00	17:00:00	t
3779	2026-12-27	17:00:00	17:30:00	t
3780	2026-12-27	17:30:00	18:00:00	t
3781	2026-12-27	18:00:00	18:30:00	t
3782	2026-12-27	18:30:00	19:00:00	t
3783	2026-12-27	19:00:00	19:30:00	t
3784	2026-12-27	19:30:00	20:00:00	t
3785	2026-12-28	08:00:00	08:30:00	t
3786	2026-12-28	08:30:00	09:00:00	t
3787	2026-12-28	09:00:00	09:30:00	t
3788	2026-12-28	09:30:00	10:00:00	t
3789	2026-12-28	10:00:00	10:30:00	t
3790	2026-12-28	10:30:00	11:00:00	t
3791	2026-12-28	11:00:00	11:30:00	t
3792	2026-12-28	11:30:00	12:00:00	t
3793	2026-12-28	12:00:00	12:30:00	t
3794	2026-12-28	12:30:00	13:00:00	t
3795	2026-12-28	13:00:00	13:30:00	t
3796	2026-12-28	13:30:00	14:00:00	t
3797	2026-12-28	14:00:00	14:30:00	t
3798	2026-12-28	14:30:00	15:00:00	t
3799	2026-12-28	15:00:00	15:30:00	t
3800	2026-12-28	15:30:00	16:00:00	t
3801	2026-12-28	16:00:00	16:30:00	t
3802	2026-12-28	16:30:00	17:00:00	t
3803	2026-12-28	17:00:00	17:30:00	t
3804	2026-12-28	17:30:00	18:00:00	t
3805	2026-12-28	18:00:00	18:30:00	t
3806	2026-12-28	18:30:00	19:00:00	t
3807	2026-12-28	19:00:00	19:30:00	t
3808	2026-12-28	19:30:00	20:00:00	t
3809	2026-12-29	08:00:00	08:30:00	t
3810	2026-12-29	08:30:00	09:00:00	t
3811	2026-12-29	09:00:00	09:30:00	t
3812	2026-12-29	09:30:00	10:00:00	t
3813	2026-12-29	10:00:00	10:30:00	t
3814	2026-12-29	10:30:00	11:00:00	t
3815	2026-12-29	11:00:00	11:30:00	t
3816	2026-12-29	11:30:00	12:00:00	t
3817	2026-12-29	12:00:00	12:30:00	t
3818	2026-12-29	12:30:00	13:00:00	t
3819	2026-12-29	13:00:00	13:30:00	t
3820	2026-12-29	13:30:00	14:00:00	t
3821	2026-12-29	14:00:00	14:30:00	t
3822	2026-12-29	14:30:00	15:00:00	t
3823	2026-12-29	15:00:00	15:30:00	t
3824	2026-12-29	15:30:00	16:00:00	t
3825	2026-12-29	16:00:00	16:30:00	t
3826	2026-12-29	16:30:00	17:00:00	t
3827	2026-12-29	17:00:00	17:30:00	t
3828	2026-12-29	17:30:00	18:00:00	t
3829	2026-12-29	18:00:00	18:30:00	t
3830	2026-12-29	18:30:00	19:00:00	t
3831	2026-12-29	19:00:00	19:30:00	t
3832	2026-12-29	19:30:00	20:00:00	t
3833	2026-12-30	08:00:00	08:30:00	t
3834	2026-12-30	08:30:00	09:00:00	t
3835	2026-12-30	09:00:00	09:30:00	t
3836	2026-12-30	09:30:00	10:00:00	t
3837	2026-12-30	10:00:00	10:30:00	t
3838	2026-12-30	10:30:00	11:00:00	t
3839	2026-12-30	11:00:00	11:30:00	t
3840	2026-12-30	11:30:00	12:00:00	t
3841	2026-12-30	12:00:00	12:30:00	t
3842	2026-12-30	12:30:00	13:00:00	t
3843	2026-12-30	13:00:00	13:30:00	t
3844	2026-12-30	13:30:00	14:00:00	t
3845	2026-12-30	14:00:00	14:30:00	t
3846	2026-12-30	14:30:00	15:00:00	t
3847	2026-12-30	15:00:00	15:30:00	t
3848	2026-12-30	15:30:00	16:00:00	t
3849	2026-12-30	16:00:00	16:30:00	t
3850	2026-12-30	16:30:00	17:00:00	t
3851	2026-12-30	17:00:00	17:30:00	t
3852	2026-12-30	17:30:00	18:00:00	t
3853	2026-12-30	18:00:00	18:30:00	t
3854	2026-12-30	18:30:00	19:00:00	t
3855	2026-12-30	19:00:00	19:30:00	t
3856	2026-12-30	19:30:00	20:00:00	t
3857	2026-12-31	08:00:00	08:30:00	t
3858	2026-12-31	08:30:00	09:00:00	t
3859	2026-12-31	09:00:00	09:30:00	t
3860	2026-12-31	09:30:00	10:00:00	t
3861	2026-12-31	10:00:00	10:30:00	t
3862	2026-12-31	10:30:00	11:00:00	t
3863	2026-12-31	11:00:00	11:30:00	t
3864	2026-12-31	11:30:00	12:00:00	t
3865	2026-12-31	12:00:00	12:30:00	t
3866	2026-12-31	12:30:00	13:00:00	t
3867	2026-12-31	13:00:00	13:30:00	t
3868	2026-12-31	13:30:00	14:00:00	t
3869	2026-12-31	14:00:00	14:30:00	t
3870	2026-12-31	14:30:00	15:00:00	t
3871	2026-12-31	15:00:00	15:30:00	t
3872	2026-12-31	15:30:00	16:00:00	t
3873	2026-12-31	16:00:00	16:30:00	t
3874	2026-12-31	16:30:00	17:00:00	t
3875	2026-12-31	17:00:00	17:30:00	t
3876	2026-12-31	17:30:00	18:00:00	t
3877	2026-12-31	18:00:00	18:30:00	t
3878	2026-12-31	18:30:00	19:00:00	t
3879	2026-12-31	19:00:00	19:30:00	t
3880	2026-12-31	19:30:00	20:00:00	t
3881	2027-01-01	08:00:00	08:30:00	t
3882	2027-01-01	08:30:00	09:00:00	t
3883	2027-01-01	09:00:00	09:30:00	t
3884	2027-01-01	09:30:00	10:00:00	t
3885	2027-01-01	10:00:00	10:30:00	t
3886	2027-01-01	10:30:00	11:00:00	t
3887	2027-01-01	11:00:00	11:30:00	t
3888	2027-01-01	11:30:00	12:00:00	t
3889	2027-01-01	12:00:00	12:30:00	t
3890	2027-01-01	12:30:00	13:00:00	t
3891	2027-01-01	13:00:00	13:30:00	t
3892	2027-01-01	13:30:00	14:00:00	t
3893	2027-01-01	14:00:00	14:30:00	t
3894	2027-01-01	14:30:00	15:00:00	t
3895	2027-01-01	15:00:00	15:30:00	t
3896	2027-01-01	15:30:00	16:00:00	t
3897	2027-01-01	16:00:00	16:30:00	t
3898	2027-01-01	16:30:00	17:00:00	t
3899	2027-01-01	17:00:00	17:30:00	t
3900	2027-01-01	17:30:00	18:00:00	t
3901	2027-01-01	18:00:00	18:30:00	t
3902	2027-01-01	18:30:00	19:00:00	t
3903	2027-01-01	19:00:00	19:30:00	t
3904	2027-01-01	19:30:00	20:00:00	t
3905	2027-01-02	08:00:00	08:30:00	t
3906	2027-01-02	08:30:00	09:00:00	t
3907	2027-01-02	09:00:00	09:30:00	t
3908	2027-01-02	09:30:00	10:00:00	t
3909	2027-01-02	10:00:00	10:30:00	t
3910	2027-01-02	10:30:00	11:00:00	t
3911	2027-01-02	11:00:00	11:30:00	t
3912	2027-01-02	11:30:00	12:00:00	t
3913	2027-01-02	12:00:00	12:30:00	t
3914	2027-01-02	12:30:00	13:00:00	t
3915	2027-01-02	13:00:00	13:30:00	t
3916	2027-01-02	13:30:00	14:00:00	t
3917	2027-01-02	14:00:00	14:30:00	t
3918	2027-01-02	14:30:00	15:00:00	t
3919	2027-01-02	15:00:00	15:30:00	t
3920	2027-01-02	15:30:00	16:00:00	t
3921	2027-01-02	16:00:00	16:30:00	t
3922	2027-01-02	16:30:00	17:00:00	t
3923	2027-01-02	17:00:00	17:30:00	t
3924	2027-01-02	17:30:00	18:00:00	t
3925	2027-01-02	18:00:00	18:30:00	t
3926	2027-01-02	18:30:00	19:00:00	t
3927	2027-01-02	19:00:00	19:30:00	t
3928	2027-01-02	19:30:00	20:00:00	t
3929	2027-01-03	08:00:00	08:30:00	t
3930	2027-01-03	08:30:00	09:00:00	t
3931	2027-01-03	09:00:00	09:30:00	t
3932	2027-01-03	09:30:00	10:00:00	t
3933	2027-01-03	10:00:00	10:30:00	t
3934	2027-01-03	10:30:00	11:00:00	t
3935	2027-01-03	11:00:00	11:30:00	t
3936	2027-01-03	11:30:00	12:00:00	t
3937	2027-01-03	12:00:00	12:30:00	t
3938	2027-01-03	12:30:00	13:00:00	t
3939	2027-01-03	13:00:00	13:30:00	t
3940	2027-01-03	13:30:00	14:00:00	t
3941	2027-01-03	14:00:00	14:30:00	t
3942	2027-01-03	14:30:00	15:00:00	t
3943	2027-01-03	15:00:00	15:30:00	t
3944	2027-01-03	15:30:00	16:00:00	t
3945	2027-01-03	16:00:00	16:30:00	t
3946	2027-01-03	16:30:00	17:00:00	t
3947	2027-01-03	17:00:00	17:30:00	t
3948	2027-01-03	17:30:00	18:00:00	t
3949	2027-01-03	18:00:00	18:30:00	t
3950	2027-01-03	18:30:00	19:00:00	t
3951	2027-01-03	19:00:00	19:30:00	t
3952	2027-01-03	19:30:00	20:00:00	t
3953	2027-01-04	08:00:00	08:30:00	t
3954	2027-01-04	08:30:00	09:00:00	t
3955	2027-01-04	09:00:00	09:30:00	t
3956	2027-01-04	09:30:00	10:00:00	t
3957	2027-01-04	10:00:00	10:30:00	t
3958	2027-01-04	10:30:00	11:00:00	t
3959	2027-01-04	11:00:00	11:30:00	t
3960	2027-01-04	11:30:00	12:00:00	t
3961	2027-01-04	12:00:00	12:30:00	t
3962	2027-01-04	12:30:00	13:00:00	t
3963	2027-01-04	13:00:00	13:30:00	t
3964	2027-01-04	13:30:00	14:00:00	t
3965	2027-01-04	14:00:00	14:30:00	t
3966	2027-01-04	14:30:00	15:00:00	t
3967	2027-01-04	15:00:00	15:30:00	t
3968	2027-01-04	15:30:00	16:00:00	t
3969	2027-01-04	16:00:00	16:30:00	t
3970	2027-01-04	16:30:00	17:00:00	t
3971	2027-01-04	17:00:00	17:30:00	t
3972	2027-01-04	17:30:00	18:00:00	t
3973	2027-01-04	18:00:00	18:30:00	t
3974	2027-01-04	18:30:00	19:00:00	t
3975	2027-01-04	19:00:00	19:30:00	t
3976	2027-01-04	19:30:00	20:00:00	t
\.


--
-- Data for Name: User; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."User" (user_id, name) FROM stdin;
82886308	William Wright
80126886	Erica Bradley
16267222	Kimberly Thomas
55538495	Linda Black
21269228	Ronald Davis
37632313	Jason Mccann
79126676	Melissa Mccarthy
54450628	Terrence Anderson
61767807	Meghan Freeman
16983588	Justin Solis
68802694	Edgar Moore
66881325	Rachel Doyle
70812743	Daniel Adams
61005046	Patrick Johnson
26450190	Catherine Greene
84172652	Elizabeth Bell
78160538	Michael Rodriguez
20067100	Erin Reese
80307285	Jennifer Miranda
51715330	Anita Lopez
63876488	Isaiah Owens
92525367	Catherine Mcfarland
18531197	Kimberly Wiggins
82080394	Suzanne Fisher
98395328	Heather Hendrix
20904537	Lisa Reid
57216530	Alicia Roberts
50360778	Jillian Lambert
19802646	Kim Walters
39683201	Gregory Hancock
43277680	Joe Cooper
42746590	Dr. Laura Arnold
74859189	Tammy Hamilton
78338649	Jessica Vasquez
12010721	Mindy Flores
96853925	Dakota Martin
47728028	Linda Davis
40733287	James Chapman
31705099	Sarah White
55176465	Justin Harris
45274287	Patricia Ferguson
60698791	Tina Huffman
14376413	William Tapia
33594895	Anne Ryan
64306345	Brandon Boyd
62382520	Daniel Hill
11295246	Robert Sanchez
44970423	Trevor Williams
80370216	Johnny Bean
90812691	Chelsea Garcia
18683546	Brian Johnson PhD
62146063	Rebecca Hess
98478303	Matthew Calhoun
43818413	Patricia Garcia
63488982	Aaron Graves
54375191	Robert Ramsey
67656321	Matthew Lawrence
28218507	Jennifer Hill
66673492	Whitney Harrington
80210917	Christopher Bird
16701869	Max Hernandez
68855564	Richard Nolan
14080230	Rebecca Arroyo
84850991	Heather Casey
25417252	William Rios
71410592	Melissa Glenn
79751452	Nancy Mendoza
42165519	Rachel Maddox
81628927	Marissa Davis
74896754	Shannon Blair
39947286	Gerald Howard
82775727	Richard Vasquez
75019459	Katie Tyler
81477885	Carl York
65841886	Betty Patton
60677762	Danielle Martinez
47234837	Adrienne White
61261850	David Lucas
94762054	Carrie Gray
81902193	Stephanie Smith
87652815	Chelsey Morris
56740999	Stephanie White
54718597	Melissa Kennedy
74044945	William Mitchell
52804890	Kendra Henderson
44425593	Erica Moore
43627181	Taylor Perez
50522678	Jeffrey Smith
41914194	Lisa Hawkins
53913278	April Webb
22503129	Jorge Grimes
11540194	Jonathan Norman
23912794	Paula Conner
70333245	Brittany Brown
39938795	Tammy Lopez
66980463	Justin Mendoza
93770324	Evelyn Little
73331208	Kirk Quinn
16681029	Adam Fisher
10685907	James Lee
65022871	Jennifer Nelson
59285441	Patrick Petersen
63295186	Matthew Porter
33036717	Kathryn Taylor
78494885	Angelica Ward
90644047	Matthew Estrada
71134811	Amanda Lewis
55642833	Gabriela Love
36902743	Kim Fleming
20391602	Carol Sanders
58256326	David Clayton
94455242	John Jones
51258627	Jeremiah Jones
68837599	Tanya Anderson
73390092	Valerie Lopez
25185934	Bethany Henderson
70105147	Christopher Kim
98778237	Sarah Snyder
14146629	Eugene Porter
17400988	Trevor Simpson
44093620	Kathy Miranda
29760999	Megan Bauer DVM
71840865	Laura Hancock
79285723	Cynthia Dean
96447491	Mark Smith
73963334	Terri Villegas
48097566	Brandon Jenkins II
82634548	Mrs. Teresa Arroyo
90724089	Patricia Romero
69280190	Jason Guerrero
32652240	Joshua Gonzalez
99547020	Johnny Barnett
30257118	James Ayala
92906930	Cynthia Johnson
62713259	Sandra Johnson
45152315	David King
86776982	Melinda Martinez
65352429	Douglas Schroeder
69261468	Brittney Martinez
76513610	Amanda Jones
13969989	Eric Rice
48471378	Russell Hampton
62143388	Wayne Robinson
85561188	Sherry Nunez
65788339	Amanda Mcdowell
79127735	Heather Barnett
57571314	Douglas Bradford
17559205	Antonio Carey
57295442	Amber Smith
37649055	Kristi Gallagher
31776422	Holly Lane
39521934	Stephanie Sheppard
59492517	Erica Lucas
64197951	William Bailey
63244221	Joseph Jones
47878324	Tiffany King
93357752	Mary Combs
49129624	Cole Hill
94983913	Tanya Cameron
51672413	Jordan Brown
89726626	Jonathan Johnson
38757188	Brianna Bush
94264592	Kayla Evans
49609426	Angelica Hardy
56570362	Jaime Hughes
57924586	Eric Patterson
27399335	John Diaz
65350393	Whitney Estrada
57578110	Randall Williams
86628731	David Roberts
61059397	Shannon Anderson
45248502	Patty Kelley
81836194	Rachael Wallace
52316972	Katherine Young
15922512	Jorge Perez
96599382	Melanie Butler
89854255	Pedro Aguilar
81451854	Carlos Walters
85706202	John Stewart
52278741	Trevor Gomez
17409335	Billy Guerrero
62324775	Jasmine Kim MD
89766059	David Watkins
46890643	Vanessa Cook
21866938	Ashley Taylor
45555575	Mr. Steven Olson
92737819	Sonya Reed
19245673	Holly Nelson
60036469	Briana Charles
35216040	Emily Boyd
97618649	Anna Weiss
37877614	Larry Stevens
93709433	Sarah Knox
43044411	Jasmine Griffin
23444185	Robert Gonzalez
20533689	Susan Williams
33871682	Charles Rogers
99107606	Robert Mathews
59462331	Brandi Howard
67299477	Angel Hughes
44785523	Joshua Thornton
52700879	William Jacobs
80525627	Alexis Tyler
24903713	Ronald Cohen
88728971	Gary Dillon
32435187	Savannah Thompson
98803840	Jason Johnson
84877458	Lisa Oconnell
88154785	Adriana Brown
18055832	Patrick Kennedy
48146264	Kara Sanchez
65702368	Madison Mcgee
13708837	Sherri Lee
72269016	Diana Stein
51504813	Tyler Gomez
72365148	Pamela Smith
36984043	Savannah Gibson
48848885	Rachel Baker
82492500	Christopher Dunn
84038469	Shane Burns
35966242	Steven Owens
52682594	Alyssa Smith
78544339	Emma Johnson
29141663	Dr. Ryan Jones DVM
93660885	Tyler Singh
50327643	Pamela Davis
64214235	Daniel Stanley
34999269	Jennifer Sanchez DVM
15776372	Dustin Fisher
69581094	Anna Stewart
52850458	Lindsey Davis
32189633	Brooke Livingston
38451981	Linda Guzman
66318864	Paula Wiggins
45053994	Anthony Rose
40734186	Denise Frank
16511356	David Tucker
79928311	James Harrison
18913601	Scott Perez
50194853	Michael Williams
86124597	Kimberly Pierce
16506920	Vanessa Yoder
43164053	Pedro Hernandez
61724253	Megan Lopez
88177441	Benjamin Bird
14300911	Noah Davis
49120753	Jodi Webster
67126436	Kristen Bell
21083334	Justin Jones
53060951	Darlene Watson
22234922	Mrs. Rebecca Robles
76738362	Veronica Turner
12269478	Sarah Miller
54945013	Michele Harris
99391024	Michael Stanley
78667992	Kathryn Jackson
78978632	Carlos Lopez
77427989	Mary Conway
68909680	Mary Johnson
43860805	Michelle Lewis
25316094	Dennis Smith
29867144	Steven Cannon
49235539	Jerry Wood
37406729	Jennifer Franklin
57104882	Troy Fox
22815569	Laura Love
64559352	Tricia Smith
32284136	Gregory Miller
15315195	Jeremy Perez
79538370	Deborah Joyce
31789235	Brittany Mcdaniel
43441172	Daniel Hill
89463286	Jennifer Mason
19208088	Jon Huffman
80562269	Jessica Reyes
53971868	Austin Hernandez
99506360	Justin Bauer
57343177	Rodney Burton
34591528	Shane Mason
30769898	Charles Knight
41647201	Catherine Mooney
27129415	Christopher Salazar
29380865	Edward Lewis
33876648	Tanner Roman
57542737	Michael White
56880841	Eric Kent
65973398	Daniel Anderson
12303760	Thomas Mcdonald
20249542	Dylan Reese
62870455	Michelle Walters
33263188	Amanda Nixon
54297567	Katherine Bennett
70223704	Christopher Clark
55369816	Holly Keller
89737294	Brenda Reed
74783874	Rebecca Sherman
39171832	Lauren Gillespie
64391064	Mary Luna
96216651	Amber Mitchell
27658468	Jeremy Fox
26505298	Matthew Russell
91297196	Melissa Whitaker
71354989	Eduardo Allen
11730496	Kristen Kaufman
61984533	Meghan Byrd
42526579	Virginia Smith
33556075	Sarah Gomez
51627568	Cassidy Williams
38628453	Anne Sutton
83626577	Tony Allen
63282864	Joshua Dorsey
28391849	Robert Burton
51525730	Andrew Fitzgerald
81355057	Dakota Nguyen
50173253	Patrick Rodriguez
64531401	Thomas Escobar
42650061	David Todd
46355528	Valerie Knight
26676038	Megan Hansen
90708345	Jonathan Lee
45276682	Renee Hartman
68014344	David Campbell
18206421	Jason Hall
17787254	Justin Williams
64292847	Catherine Valdez
23734533	Kelsey Kent
51565000	Megan Harris
77826225	Laurie Bond
62093554	Anthony Peters
61951642	Anna Horn
50712563	Matthew Stewart
89748136	Alex Cole
98501521	Mrs. Taylor Farley
78485893	Allison Smith
37764970	Jared Randall
47035615	Edward White
59019057	Lorraine Martinez
16363924	Richard Johnson
98870794	Courtney Barton
12418171	Andrew Smith
98725695	Amanda Smith
42124354	Larry Valdez
52799773	Kristen Ford
95459948	Roger Lawson
82915340	Daniel Conner
21319988	Kathleen Maxwell
94327834	Jonathan Sullivan
83338133	Linda Johnson
14360225	Donald Miller
54134872	Daniel Evans
65512585	Teresa Nelson
41856902	Lydia Everett
18762139	James Estrada DDS
87804728	Matthew Norris
43727299	Emily Gonzalez
11748748	Amber Lewis
98195010	Cathy Brown
46022481	Billy Knight
90448455	Anthony Stein
35378694	Jessica White
73041778	Brian Stone
72628885	Antonio Hernandez
59931989	Debra Johnson
75473544	Rebecca Moore
25972654	Victoria Bond
82689442	Katie Johnson
79733124	Alexandria Sweeney
31149559	Joanne Goodwin
39558668	Victor Ramirez
45807998	Tara Allison
93829615	Joseph Austin
46852098	Matthew Williams
23375776	Edgar Woods
12453778	Lawrence Griffin
62541773	Ashley Wells
67680200	James Gonzalez
23613131	Donna Campbell
11477177	Richard Velazquez
90053684	Cynthia Nelson
70620076	Julie Dean
93958750	Jane Leon
36968730	Eddie Johnson
95656962	Michelle Nash
95322777	Elizabeth Rodgers
92043337	Lisa Castaneda
91193847	Tracey Munoz
96004507	Joe Hernandez
53650171	Pamela Young
74546727	Travis Fox
99181357	Meredith Anderson
95707617	Kristin Patterson
29034678	Richard Stephens
12288699	Brady George
10313425	Jeffrey Ramirez
79126300	Tina Wolf
31567071	Robert Mccall
87920037	Erin Lynch
99638623	Christina Marquez
12112061	George Johnson
53220005	Alyssa Jensen
86468219	Robert Harrington
98415438	Jessica Lowe
52627403	Scott Wilson
85555023	Jon Moore
25693143	Ann Conway
19011619	Martha Reed
56410954	Brenda Price
50092996	David Morris
90134292	Michael Pugh
10462564	Elizabeth Alexander
61706381	Lauren Mitchell
90452474	Ralph Irwin
30989328	Karen Griffith
19564371	William Perez
46082172	David Holland
52981016	Tara Lopez MD
64786782	Robert Lang
47928290	Kristen Hatfield
24594873	Julie Thompson
70136706	Elizabeth Nixon
71733478	Jennifer Lee
82317081	Samuel Waller
44841312	David Harris
49304092	Jo Colon
66451316	Lance Kirk
31217149	Alicia Miller
40957780	Larry Alexander
56334013	Steven Bowers
92326175	Melissa Park
21471862	Elizabeth Horne
85160327	Harold Cannon
70162498	Jane Wilson
52933112	Kimberly Anderson
20302425	Brian Maldonado
26864754	Brian Terrell
77915489	Mark Banks
68244557	Garrett Thomas
84313433	Lisa Hansen
51298922	Victoria Taylor
50955319	William Chapman
81489257	Frances Vega
23223577	Stephanie Hickman
58276390	Travis Mccall
72944193	Brian Mccoy
15828448	Scott Whitehead
12435522	Dylan Campbell
90116996	Maria Fletcher
86976078	Brandy Hanson
64202409	Christopher Gonzalez
53306624	Elizabeth Saunders
40314769	Valerie Potter
73715467	Amy Mendoza
33272751	Samantha Allison
79694627	Jeffrey Thompson
34593320	Jeffrey Walker
81451776	Calvin Rios
43499060	Matthew Richardson
73638158	Barbara Ibarra
35225551	Harold Ortiz
93892071	Chloe Nunez
74504935	Justin Schmitt
84485097	Sarah Holland
71944576	Angel Zhang
85810645	Michael Burgess
32713751	Michael Pratt
50595244	Tiffany Ochoa
62002564	Aaron Orr
41958100	Catherine Hernandez
83649101	Anthony Peterson
36373078	Tristan Stevens
66538206	Mariah Cooper
47760837	Diana Williamson
91164295	Dr. Pamela Allen
61374773	Amanda Johnson
87719587	Jeremy Garcia
36660773	Ashley Conrad
93993584	Angela Olson
59675681	Julie Navarro
72125089	Jacob Underwood
84374108	Richard Chapman
74448338	Diane Williams
82712204	Tristan Cruz
29592901	Sandra Huynh
48043571	Melissa Gates
74100706	Dawn Becker
23307021	Crystal Rhodes
27429455	Charles Taylor
78883227	Eric Bailey
83903867	Joseph Hopkins
67629404	Ashley Green
44429609	Donna Gilbert
50946596	Kayla Clements
27286582	Anthony Sharp
11110891	Jason Baldwin
54289520	Sherri Johnson
54796500	Jeffrey Smith
99778782	Dana Johnson
96322300	Jeffrey Riley
53593919	Dawn Richards
65342228	Michael Ramos
\.


--
-- Data for Name: Venue; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Venue" (venue_id, type_id, venue_name, capacity) FROM stdin;
82	51	Venue_type	6
83	48	Venue_deep	14
84	55	Venue_Mrs	13
85	51	Venue_decision	12
86	55	Venue_dinner	16
87	54	Venue_plant	8
88	51	Venue_water	19
89	49	Venue_measure	20
90	49	Venue_different	14
91	48	Venue_write	15
92	54	Venue_baby	6
93	50	Venue_move	5
94	54	Venue_among	5
95	55	Venue_check	6
96	54	Venue_indeed	18
97	52	Venue_shake	11
98	55	Venue_since	9
99	50	Venue_give	18
100	55	Venue_mean	19
101	53	Venue_event	16
\.


--
-- Data for Name: Waitlist; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public."Waitlist" (waitlist_id, booking_id, venue_id, slot_id, "position", joined_at, promoted_at) FROM stdin;
\.


--
-- Name: Booking_booking_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Booking_booking_id_seq"', 3281, true);


--
-- Name: NotificationList_notification_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."NotificationList_notification_id_seq"', 4, true);


--
-- Name: ResourceType_type_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."ResourceType_type_id_seq"', 55, true);


--
-- Name: TimeSlot_slot_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."TimeSlot_slot_id_seq"', 3976, true);


--
-- Name: Venue_venue_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public."Venue_venue_id_seq"', 101, true);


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

\unrestrict 0eToVQmtMwraA8HDxpf5HoqDy8hrsjNblu5iDHcZS0xaMNPenSwAuAjM9jOuWTk

