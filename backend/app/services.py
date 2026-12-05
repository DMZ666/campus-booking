"""Business-logic layer with explicit transaction boundaries.

课件第 12 讲：
- 一个业务动作 = 一个事务（BEGIN ... COMMIT / ROLLBACK）
- 并发冲突（serialization_failure）映射到 409，提示客户端重试
课件第 7 讲：
- 三层架构里业务逻辑层不直接碰 SQL，只调 repository 的参数化方法
"""

from datetime import date, time

import psycopg2

from . import repository as repo
from .database import transaction, readonly
from .errors import ApiError, translate_db_error


def _run_write(fn):
    """把一次写操作包进事务；统一翻译数据库异常。"""
    try:
        with transaction() as cur:
            return fn(cur)
    except psycopg2.Error as exc:
        raise translate_db_error(exc)
    except ApiError:
        raise


def create_booking(
    user_id: str,
    venue_id: int,
    slot_date: date,
    start_time: time,
    end_time: time,
    want_waitlist: bool,
) -> dict:
    def work(cur):
        booking_id = repo.insert_booking(
            cur, user_id, venue_id, slot_date, start_time, end_time, want_waitlist
        )
        status = repo.booking_status(cur, booking_id)
        msg = "已加入候补队列" if status == "Waitlisted" else "预约成功"
        return {"booking_id": booking_id, "status": status, "message": msg}

    return _run_write(work)


def cancel_booking(booking_id: int, user_id: str) -> dict:
    def work(cur):
        status = repo.cancel_booking(cur, booking_id, user_id)
        if status == "NOT_FOUND":
            raise ApiError(404, "NOT_FOUND", "预约不存在或无权限取消")
        return {"booking_id": booking_id, "status": status, "message": "已取消预约"}

    return _run_write(work)


def list_venues() -> list[dict]:
    with readonly() as cur:
        return repo.list_venues(cur)


def query_slots(
    venue_id: int | None,
    date_from: date | None,
    date_to: date | None,
    only_available: bool,
) -> list[dict]:
    with readonly() as cur:
        return repo.query_slots(cur, venue_id, date_from, date_to, only_available)


def my_bookings(user_id: str) -> list[dict]:
    with readonly() as cur:
        return repo.my_bookings(cur, user_id)


def my_waitlist(user_id: str) -> list[dict]:
    with readonly() as cur:
        return repo.my_waitlist(cur, user_id)


def my_notifications(user_id: str) -> list[dict]:
    with readonly() as cur:
        return repo.my_notifications(cur, user_id)
