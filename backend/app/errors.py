"""把数据库抛出的业务异常翻译成稳定的错误码。

课程相关性：
- 课件第 7 讲 SQL injection 一节要求输入不可信、错误信息不泄漏内部细节；
  这里只把已知的 RAISE EXCEPTION 文案映射成业务码，未知异常统一 500 文案。
- 课件第 12 讲事务：序列化失败单独映射，提示客户端可重试。
"""

from dataclasses import dataclass


@dataclass
class ApiError(Exception):
    status_code: int
    code: str
    message: str


def translate_db_error(exc: Exception) -> ApiError:
    """Map a psycopg2 error message (from DB triggers/CHECK) to an API error."""
    text = str(exc)
    low = text.lower()

    # Transaction isolation failures (12 讲 concurrency control)
    if "serialization failure" in low or "could not serialize access" in low:
        return ApiError(409, "RETRY_TRANSACTION", "并发冲突，请重试该操作")

    # Business rules raised by 02_triggers.sql
    rules = [
        ("already holds 3 active bookings", "QUOTA_EXCEEDED", "该用户已有 3 个进行中的预约"),
        ("overlaps with one of your active bookings", "OVERLAP", "与其已有预约时间冲突"),
        ("at most 3 hours", "DURATION_LIMIT", "该资源类型单次预约最多 3 小时"),
        ("conflicts with a scheduled course", "COURSE_CONFLICT", "该时段有课程占用"),
        ("occupied by a group booking", "GROUP_OCCUPIED", "该时段被团体预约占用"),
        ("fully booked", "FULLY_BOOKED", "所选时段已约满，可加入候补"),
        ("of them taken", "PARTIAL_FULL", "所选时段部分已满，请缩短时段或改约"),
        ("adjust the range", "PARTIAL_FULL", "所选时段部分已满，请缩短时段或改约"),
        ("waitlist queue is full", "WAITLIST_FULL", "候补队列已满"),
        ("still has free slots", "NO_NEED_WAITLIST", "仍有空位，请直接预约"),
        ("not enough capacity", "NOT_ENOUGH_CAPACITY", "容量不足，预约失败"),
        ("non-bookable time slots", "NOT_BOOKABLE", "所选时段不可预约"),
        ("cannot span two days", "CROSS_DAY", "单次预约不能跨天"),
        ("hour- or half-hour aligned", "BAD_ALIGNMENT", "起止时间必须对齐到整点或半点"),
        ("without approval", "NOT_APPROVED", "团体预约未获批准"),
        # 团体提前 3 天是 CHECK 约束，PG 报的是约束名，不是自然语言文案
        ("booking_group_3_days_ahead", "LEAD_TIME", "团体预约需至少提前 3 天"),
        ("violates check constraint", "CHECK_FAILED", "违反数据库约束，请检查输入"),
        ("foreign key constraint", "FK_FAILED", "引用的场地或用户不存在"),
    ]
    for needle, code, msg in rules:
        if needle in low:
            return ApiError(400, code, msg)

    return ApiError(500, "INTERNAL_ERROR", "服务器内部错误，请稍后重试")
