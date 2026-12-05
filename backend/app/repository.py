"""Repository layer: ALL SQL is parameterized with %s placeholders.

课件第 7 讲 SQL Injection 一节的落地：
错误写法  ->  "SELECT ... WHERE user_id = '" + user_id + "'"
正确写法  ->  cur.execute("SELECT ... WHERE user_id = %s", (user_id,))
本文件只出现正确写法；占位符的值永远由 psycopg2 绑定，绝不进 SQL 文本。

依赖 part2 的 SQL：
- 视图 v_slot_remaining / v_user_bookings / v_waitlist_position（04_views.sql）
- 函数 mk_range(d, t1, t2)（01_schema.sql）
- 触发器负责容量、候补、团体挤占（02_triggers.sql）——应用层不重复实现
"""

from datetime import date, time
from typing import Any

from psycopg2.extras import RealDictCursor


# ---------- 场地 / 时段 ----------

def list_venues(cur) -> list[dict[str, Any]]:
    cur.execute(
        """
        SELECT v.venue_id, v.venue_name, rt.type_name, v.capacity
        FROM "Venue" v
        JOIN "ResourceType" rt ON rt.type_id = v.type_id
        ORDER BY v.venue_id
        """
    )
    return cur.fetchall()


def query_slots(
    cur,
    venue_id: int | None = None,
    date_from: date | None = None,
    date_to: date | None = None,
    only_available: bool = True,
) -> list[dict[str, Any]]:
    """查询空闲时段，走 04_views.sql 的 v_slot_remaining 视图。"""
    where: list[str] = []
    params: list[Any] = []

    if venue_id is not None:
        where.append("venue_id = %s")
        params.append(venue_id)
    if date_from is not None:
        where.append("slot_date >= %s")
        params.append(date_from)
    if date_to is not None:
        where.append("slot_date <= %s")
        params.append(date_to)
    if only_available:
        where.append("remaining > 0 AND has_course = false AND group_occupied = false")

    sql = "SELECT * FROM v_slot_remaining"
    if where:
        sql += " WHERE " + " AND ".join(where)
    sql += " ORDER BY venue_id, slot_date, start_time"
    cur.execute(sql, params)
    return cur.fetchall()


# ---------- 预约写入 ----------

def insert_booking(
    cur,
    user_id: str,
    venue_id: int,
    slot_date: date,
    start_time: time,
    end_time: time,
    want_waitlist: bool,
) -> int:
    """插入预约。业务规则全部交给 02_triggers.sql 的触发器执行。

    注意 slot_range 用 mk_range(%s,%s,%s) 构造，三个值都是绑定参数；
    状态也用 %s 绑定。整条 SQL 没有任何字符串拼接。
    """
    status = "Waitlisted" if want_waitlist else "Confirmed"
    cur.execute(
        """
        INSERT INTO "Booking"
            (user_id, venue_id, booking_type, approval_result, status, slot_range)
        VALUES
            (%s, %s, 'INDIVIDUAL', NULL, %s, mk_range(%s, %s, %s))
        RETURNING booking_id
        """,
        (user_id, venue_id, status, slot_date, start_time, end_time),
    )
    return cur.fetchone()["booking_id"]


def cancel_booking(cur, booking_id: int, user_id: str) -> str:
    """取消预约：校验归属后改状态。释放容量/候补晋升由触发器完成。

    user_id 也是绑定参数，天然防注入。
    """
    cur.execute(
        """
        UPDATE "Booking"
           SET status = 'Cancelled'
         WHERE booking_id = %s AND user_id = %s
         RETURNING status
        """,
        (booking_id, user_id),
    )
    row = cur.fetchone()
    return row["status"] if row else "NOT_FOUND"


# ---------- 查询 ----------

def my_bookings(cur, user_id: str) -> list[dict[str, Any]]:
    # slot_range 是 TSRANGE：psycopg2 返回 Range 对象，Pydantic 用 str 接会 500。
    # 显式 ::text 转换，这是 Part 5 前端联调确认的补丁。
    cur.execute(
        """
        SELECT booking_id, user_id, name, venue_name, type_name,
               booking_type::text AS booking_type, status::text AS status,
               slot_range::text AS slot_range,
               created_at, waitlist_position
        FROM v_user_bookings
        WHERE user_id = %s
        ORDER BY created_at DESC
        """,
        (user_id,),
    )
    return cur.fetchall()


def my_waitlist(cur, user_id: str) -> list[dict[str, Any]]:
    cur.execute(
        "SELECT * FROM v_waitlist_position WHERE user_id = %s ORDER BY position",
        (user_id,),
    )
    return cur.fetchall()


def my_notifications(cur, user_id: str) -> list[dict[str, Any]]:
    cur.execute(
        """
        SELECT notification_id, user_id, venue_name,
               booking_time::text AS booking_time, reason, created_at
        FROM "NotificationList"
        WHERE user_id = %s
        ORDER BY created_at DESC
        """,
        (user_id,),
    )
    return cur.fetchall()


def booking_status(cur, booking_id: int) -> str | None:
    cur.execute(
        'SELECT status::text AS status FROM "Booking" WHERE booking_id = %s',
        (booking_id,),
    )
    row = cur.fetchone()
    return row["status"] if row else None
