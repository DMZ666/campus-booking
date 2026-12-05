"""Capture analytical-query execution plans before/after Role 4 indexes.

Usage:
    python scripts/run_explain.py --label before
    python scripts/run_explain.py --label after

Environment variables follow libpq conventions. The benchmark defaults to the
workspace-local PostgreSQL instance used while preparing this deliverable.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import time
from pathlib import Path

import psycopg


ROOT = Path(__file__).resolve().parents[1]
QUERIES = (
    ("q1", "Peak demand by date and hour", ROOT / "queries" / "q1_peak_demand.sql"),
    ("q2", "Venue utilization ranking", ROOT / "queries" / "q2_venue_utilization.sql"),
    ("q3", "Waitlist pressure and conversion", ROOT / "queries" / "q3_waitlist_health.sql"),
    ("q4", "Booking lifecycle by resource type", ROOT / "queries" / "q4_booking_lifecycle.sql"),
)


def connection_string() -> str:
    return os.getenv(
        "DATABASE_URL",
        "host=localhost port=55432 dbname=campus_booking user=postgres",
    )


def p95(values: list[float]) -> float:
    ordered = sorted(values)
    index = max(0, min(len(ordered) - 1, int(round(0.95 * (len(ordered) - 1)))))
    return ordered[index]


def plan_summary(plan: dict) -> dict:
    node = plan["Plan"]
    return {
        "root_node": node["Node Type"],
        "planning_time_ms": plan.get("Planning Time"),
        "execution_time_ms": plan.get("Execution Time"),
        "shared_hit_blocks": node.get("Shared Hit Blocks"),
        "shared_read_blocks": node.get("Shared Read Blocks"),
        "total_rows": node.get("Actual Rows"),
        "full_json": plan,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--label", choices=("before", "after"), required=True)
    parser.add_argument("--runs", type=int, default=9)
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=ROOT / "results",
    )
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    summary: dict[str, dict] = {}
    server_version = None
    with psycopg.connect(connection_string(), autocommit=True) as conn:
        server_version = conn.info.server_version
        with conn.cursor() as cur:
            cur.execute("SET search_path TO role4_bench, public")
            cur.execute("SET statement_timeout = '120s'")
            # Keep plans directly comparable on small local servers.
            cur.execute("SET max_parallel_workers_per_gather = 0")
            cur.execute("SET jit = off")

            for query_id, title, path in QUERIES:
                sql = path.read_text(encoding="utf-8").strip().rstrip(";")

                # Warm shared buffers and JIT-independent catalog caches.
                cur.execute(sql)
                cur.fetchall()

                cur.execute(
                    "EXPLAIN (ANALYZE, BUFFERS, VERBOSE, FORMAT JSON) " + sql
                )
                plan = cur.fetchone()[0][0]
                if isinstance(plan, str):
                    plan = json.loads(plan)

                wall_ms: list[float] = []
                row_count = None
                for _ in range(args.runs):
                    started = time.perf_counter()
                    cur.execute(sql)
                    rows = cur.fetchall()
                    wall_ms.append((time.perf_counter() - started) * 1000.0)
                    row_count = len(rows)

                item = plan_summary(plan)
                item.update(
                    {
                        "query_id": query_id,
                        "title": title,
                        "sql": sql,
                        "rows_returned": row_count,
                        "wall_median_ms": round(statistics.median(wall_ms), 3),
                        "wall_p95_ms": round(p95(wall_ms), 3),
                        "wall_runs_ms": [round(v, 3) for v in wall_ms],
                    }
                )
                summary[query_id] = item

    payload = {
        "label": args.label,
        "postgres_version": server_version,
        "queries": summary,
    }
    json_path = args.out_dir / f"{args.label}_plans.json"
    json_path.write_text(
        json.dumps(payload, indent=2, default=str) + "\n",
        encoding="utf-8",
    )

    # psql-like text plan is easier to paste into a report.
    text_lines = [
        f"Role 4 benchmark: {args.label}",
        f"PostgreSQL server version: {server_version}",
        "",
    ]
    with psycopg.connect(connection_string(), autocommit=True) as conn:
        with conn.cursor() as cur:
            cur.execute("SET search_path TO role4_bench, public")
            cur.execute("SET max_parallel_workers_per_gather = 0")
            cur.execute("SET jit = off")
            for query_id, title, path in QUERIES:
                sql = path.read_text(encoding="utf-8").strip().rstrip(";")
                text_lines.extend(
                    (
                        "=" * 78,
                        f"{query_id.upper()}: {title}",
                        "=" * 78,
                    )
                )
                cur.execute(
                    "EXPLAIN (ANALYZE, BUFFERS, VERBOSE) " + sql
                )
                text_lines.extend(row[0] for row in cur.fetchall())
                text_lines.append("")
    text_path = args.out_dir / f"{args.label}_plans.txt"
    text_path.write_text("\n".join(text_lines) + "\n", encoding="utf-8")

    for query_id, item in summary.items():
        print(
            f"{query_id.upper()} {item['wall_median_ms']:9.3f} ms "
            f"median, {item['execution_time_ms']:9.3f} ms server, "
            f"root={item['root_node']}"
        )
    print(f"Wrote {json_path} and {text_path}")


if __name__ == "__main__":
    main()
