"""预约相关 API：创建、取消、我的预约、我的候补、通知。"""

from datetime import date

from fastapi import APIRouter, Query

from .. import services
from ..models import BookingCreate, BookingResult, BookingOut, CancelRequest, WaitlistOut, NotificationOut

router = APIRouter(prefix="/api", tags=["bookings"])


@router.post("/bookings", response_model=BookingResult)
def create_booking(body: BookingCreate):
    """创建预约；业务规则由数据库触发器保证，本层只传参数。"""
    return services.create_booking(
        body.user_id, body.venue_id, body.slot_date,
        body.start_time, body.end_time, body.want_waitlist,
    )


@router.post("/bookings/{booking_id}/cancel", response_model=BookingResult)
def cancel_booking(booking_id: int, body: CancelRequest):
    """取消预约；释放容量与候补晋升由数据库触发器完成。"""
    return services.cancel_booking(booking_id, body.user_id)


@router.get("/bookings/mine", response_model=list[BookingOut])
def my_bookings(user_id: str = Query(..., pattern=r"^[0-9]+$")):
    """我的预约（走 v_user_bookings 视图）。"""
    return services.my_bookings(user_id)


@router.get("/bookings/waitlist", response_model=list[WaitlistOut])
def my_waitlist(user_id: str = Query(..., pattern=r"^[0-9]+$")):
    """我的候补位置（走 v_waitlist_position 视图）。"""
    return services.my_waitlist(user_id)


@router.get("/notifications", response_model=list[NotificationOut])
def my_notifications(user_id: str = Query(..., pattern=r"^[0-9]+$")):
    """我的通知（候补晋升 / 团体挤占 / 候补清除）。"""
    return services.my_notifications(user_id)
