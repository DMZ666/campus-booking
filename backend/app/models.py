"""Pydantic request / response models.

字段严格对齐 part2 的 schema：
- Booking.slot_range 由日期 + 起止时间拼成，用 mk_range() 在库里构造 TSRANGE
- booking_type: INDIVIDUAL / GROUP
- status: Confirmed / Waitlisted / Cancelled / Completed / Promoted
"""

from datetime import date, datetime, time
from typing import Optional

from pydantic import BaseModel, Field, field_validator, model_validator


# ---------- Request models ----------

class BookingCreate(BaseModel):
    """创建预约请求。

    want_waitlist=true 时以 'Waitlisted' 状态插入，
    由 booking_enqueue 触发器自动排队；否则以 'Confirmed' 插入。
    """

    user_id: str = Field(..., pattern=r"^[0-9]+$", description="学号，纯数字")
    venue_id: int = Field(..., gt=0)
    slot_date: date
    start_time: time
    end_time: time
    want_waitlist: bool = False

    @field_validator("end_time")
    @classmethod
    def end_after_start(cls, v: time, info) -> time:
        start = info.data.get("start_time")
        if start is not None and v <= start:
            raise ValueError("end_time 必须晚于 start_time")
        return v


class CancelRequest(BaseModel):
    """取消预约请求（只改 status，不删行，保留审计轨迹）。"""

    user_id: str = Field(..., pattern=r"^[0-9]+$")


class SlotQuery(BaseModel):
    """查询可预约时段。"""

    venue_id: Optional[int] = None
    date_from: Optional[date] = None
    date_to: Optional[date] = None
    only_available: bool = True


# ---------- Response models ----------

class VenueOut(BaseModel):
    venue_id: int
    venue_name: str
    type_name: str
    capacity: int


class SlotOut(BaseModel):
    venue_id: int
    venue_name: str
    type_name: str
    slot_id: int
    slot_date: date
    start_time: str
    end_time: str
    capacity: int
    remaining: int
    has_course: bool
    group_occupied: bool


class BookingOut(BaseModel):
    booking_id: int
    user_id: str
    name: str
    venue_name: str
    type_name: str
    booking_type: str
    status: str
    slot_range: str
    created_at: datetime
    waitlist_position: Optional[int] = None


class WaitlistOut(BaseModel):
    waitlist_id: int
    user_id: str
    name: str
    venue_name: str
    slot_date: str
    start_time: str
    position: int
    ahead_of_me: int


class NotificationOut(BaseModel):
    notification_id: int
    user_id: str
    venue_name: str
    booking_time: str
    reason: str
    created_at: datetime


class BookingResult(BaseModel):
    """创建/取消预约的返回结果。"""

    booking_id: int
    status: str
    message: str
