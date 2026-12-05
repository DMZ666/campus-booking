import pg8000
import csv
import statistics
import time

DB_CFG = {
    "host": "localhost",
    "port": 5432,
    "database": "booking_system",
    "user": "postgres",
    "password": "480690"
}

PARALLEL_VALUES = [0, 1, 2, 4, 6]
QUERIES = [
    ("Q1", "queries/q1_peak_demand.sql"),
    ("Q2", "queries/q2_venue_utilization.sql"),
    ("Q3", "queries/q3_waitlist_health.sql"),
    ("Q4", "queries/q4_booking_lifecycle.sql"),
]
REPEAT = 5
WARMUP = 1


def run_query(cur, sql_text):
    cur.execute(sql_text)
    cur.fetchall()


def measure_one(cur, sql_text):
    for _ in range(WARMUP):
        run_query(cur, sql_text)
    timings = []
    for _ in range(REPEAT):
        t0 = time.perf_counter()
        run_query(cur, sql_text)
        t1 = time.perf_counter()
        timings.append((t1 - t0) * 1000)
    return statistics.median(timings)


def load_sql(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


def main():
    rows = []
    for par in PARALLEL_VALUES:
        print(f"\n===== max_parallel_workers_per_gather = {par} =====")
        conn = pg8000.connect(**DB_CFG)
        conn.autocommit = True
        cur = conn.cursor()
        cur.execute("SET jit = off;")
        cur.execute(f"SET max_parallel_workers_per_gather = {par};")
        cur.close()

        cur_test = conn.cursor()
        for qname, qpath in QUERIES:
            sql = load_sql(qpath)
            med_ms = measure_one(cur_test, sql)
            rows.append({
                "parallel_workers": par,
                "query": qname,
                "median_ms": med_ms
            })
            print(f"{qname:3s} | median = {med_ms:.2f} ms")
        cur_test.close()
        conn.close()

    with open("parallel_result.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, ["parallel_workers", "query", "median_ms"])
        w.writeheader()
        w.writerows(rows)
    print("\n✅ Saved result to parallel_result.csv")


if __name__ == "__main__":
    main()


