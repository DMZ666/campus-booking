# generate_dataset.py FINAL
import pg8000
import random
from faker import Faker
from datetime import date, time, datetime, timedelta

DB_CFG = {
    "host": "localhost",
    "port": 5432,
    "database": "booking_system",
    "user": "postgres",
    "password": "480690"
}
fake = Faker()

MODE = "large"   # "small" or "large"
if MODE == "small":
    N_TYPE = 3
    N_VENUE = 4
    N_USER = 10
    N_BOOKING = 20
    SLOT_START_DAY_OFFSET = 2
    SLOT_DAYS = 7
else:
    N_TYPE = 8
    N_VENUE = 20
    N_USER = 500
    N_BOOKING = 1000
    SLOT_START_DAY_OFFSET = 2
    SLOT_DAYS = 30
# ==============================================

def get_conn():
    return pg8000.connect(**DB_CFG)

def seed_resource_type(n):
    conn = get_conn()
    cur = conn.cursor()
    for _ in range(n):
        cur.execute("""
            INSERT INTO "ResourceType"(type_name, duration_limited, course_conflict)
            VALUES (%s, %s, %s)
            ON CONFLICT(type_name) DO NOTHING;
        """, (fake.word(), random.choice([True, False]), random.choice([True, False])))
    conn.commit()
    cur.close()
    conn.close()

def seed_venue(n_venue):
    conn = get_conn()
    cur = conn.cursor()
    cur.execute('SELECT type_id FROM "ResourceType";')
    type_ids = [r[0] for r in cur.fetchall()]
    for _ in range(n_venue):
        t = random.choice(type_ids)
        cap = random.randint(5, 20)
        cur.execute("""
            INSERT INTO "Venue"(type_id, venue_name, capacity)
            VALUES (%s, %s, %s)
            ON CONFLICT(type_id, venue_name) DO NOTHING;
        """, (t, f"Venue_{fake.word()}", cap))
    conn.commit()
    cur.close()
    conn.close()

def seed_timeslot():
    conn = get_conn()
    cur = conn.cursor()
    base_date = date.today() + timedelta(days=SLOT_START_DAY_OFFSET)
    for day_off in range(SLOT_DAYS):
        d = base_date + timedelta(days=day_off)
        hour = 8
        minute = 0
        while hour < 20:
            s = time(hour, minute)
            if minute == 0:
                e = time(hour, 30)
            else:
                e = time(hour + 1, 0)
            bookable = True
            cur.execute("""
                INSERT INTO "TimeSlot"(slot_date, start_time, end_time, bookable)
                VALUES (%s, %s, %s, %s)
                ON CONFLICT(slot_date, start_time) DO NOTHING;
            """, (d, s, e, bookable))
            minute += 30
            if minute >= 60:
                minute = 0
                hour += 1
    conn.commit()
    cur.close()
    conn.close()

def seed_course_schedule():
    conn = get_conn()
    cur = conn.cursor()
    cur.execute('SELECT venue_id FROM "Venue";')
    vids = [r[0] for r in cur.fetchall()]
    cur.execute('SELECT slot_id FROM "TimeSlot";')
    sids = [r[0] for r in cur.fetchall()]
    for v in vids:
        sample = random.sample(sids, k=min(8, len(sids)))
        for s in sample:
            cur.execute("""
                INSERT INTO "CourseSchedule"(venue_id, slot_id, occupied)
                VALUES (%s, %s, false)
                ON CONFLICT DO NOTHING;
            """, (v, s))
    conn.commit()
    cur.close()
    conn.close()

def seed_user(n_user):
    conn = get_conn()
    cur = conn.cursor()
    for _ in range(n_user):
        uid = str(random.randint(10000000, 99999999))
        nm = fake.name()
        cur.execute("""
            INSERT INTO "User"(user_id, name)
            VALUES (%s, %s)
            ON CONFLICT(user_id) DO NOTHING;
        """, (uid, nm))
    conn.commit()
    cur.close()
    conn.close()

def seed_slot_inventory():
    conn = get_conn()
    cur = conn.cursor()
    cur.execute('SELECT venue_id, capacity FROM "Venue";')
    venue_list = cur.fetchall()
    cur.execute('SELECT slot_id FROM "TimeSlot";')
    slot_list = [r[0] for r in cur.fetchall()]
    for vid, cap in venue_list:
        for sid in slot_list:
            cur.execute("""
                INSERT INTO "SlotInventory"(venue_id, slot_id, booked_count, capacity)
                VALUES (%s, %s, 0, %s)
                ON CONFLICT DO NOTHING;
            """, (vid, sid, cap))
    conn.commit()
    cur.close()
    conn.close()

def seed_booking(n_booking):
    conn = get_conn()
    cur = conn.cursor()
    cur.execute('SELECT user_id FROM "User";')
    user_list = [r[0] for r in cur.fetchall()]
    cur.execute('SELECT venue_id FROM "Venue";')
    venue_list = [r[0] for r in cur.fetchall()]

    cur.execute("SELECT NOW();")
    db_now_aware = cur.fetchone()[0]
    db_now = db_now_aware.replace(tzinfo=None)
    group_min_start = db_now + timedelta(days=3)

    base_date = date.today() + timedelta(days=SLOT_START_DAY_OFFSET)

    insert_ok = 0
    for _ in range(n_booking * 3):
        if insert_ok >= n_booking:
            break
        uid = random.choice(user_list)
        vid = random.choice(venue_list)
        btype = random.choice(["INDIVIDUAL", "GROUP"])
        appr = None

        if MODE == "small":
            cancel_prob = 0.70
        else:
            cancel_prob = 0.85

        if random.random() < cancel_prob:
            status = "Cancelled"
        else:
            status = "Confirmed"

        if btype == "GROUP":
            appr = random.choice(["APPROVED", "REJECTED"])
            if appr == "REJECTED":
                status = "Cancelled"

    
        valid = False
        start_dt = None
        end_dt = None
        for _retry in range(100):
            day_off = random.randint(0, SLOT_DAYS -1)
            book_day = base_date + timedelta(days=day_off)
            start_h = random.randint(8,18)
            start_m = random.choice([0,30])
            candidate_start = datetime.combine(book_day, time(start_h, start_m))
            half_blocks = random.randint(1,6)
            candidate_end = candidate_start + timedelta(minutes=half_blocks*30)
            if btype == "GROUP":
                if candidate_start >= group_min_start:
                    start_dt, end_dt = candidate_start, candidate_end
                    valid = True
                    break
            else:
                start_dt, end_dt = candidate_start, candidate_end
                valid = True
                break
        if not valid:
            continue
        try:
            cur.execute("""
                INSERT INTO "Booking"(user_id, venue_id, booking_type, approval_result, status, slot_range)
                VALUES (%s, %s, %s, %s, %s, TSRANGE(%s, %s, '[)'))
            """, (uid, vid, btype, appr, status, start_dt, end_dt))
            insert_ok +=1
        except Exception:       
            conn.rollback()
    conn.commit()
    cur.close()
    conn.close()


if __name__ == "__main__":
    print(f"==== Start generating dataset: {MODE} ====")
    seed_resource_type(N_TYPE)
    seed_venue(N_VENUE)
    seed_timeslot()
    seed_course_schedule()
    seed_user(N_USER)
    seed_slot_inventory()
    seed_booking(N_BOOKING)
    print("✅ Dataset generation finished.")
    print("Hint: BookingSlot / Waitlist filled automatically by trigger.")
import pg8000
conn = pg8000.connect(host="localhost",port=5432,database="booking_system",user="postgres",password="480690")
cur=conn.cursor()
tables = ["ResourceType","Venue","TimeSlot","User","Booking","BookingSlot","SlotInventory","Waitlist","NotificationList"]
for t in tables:
    cur.execute(f'SELECT count(*) FROM "{t}"')
    cnt = cur.fetchone()[0]
    print(f"{t:20s} : {cnt} rows")
cur.close()
conn.close()


