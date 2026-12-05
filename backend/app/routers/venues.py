"""场地与空闲时段 API。"""

from datetime import date

from fastapi import APIRouter, Query

from .. import services
from ..models import VenueOut, SlotOut

router = APIRouter(prefix="/api", tags=["venues"])


@router.get("/venues", response_model=list[VenueOut])
def list_venues():
    """所有可预约场地。"""
    return services.list_venues()


@router.get("/slots", response_model=list[SlotOut])
def query_slots(
    venue_id: int | None = Query(None, gt=0),
    date_from: date | None = None,
    date_to: date | None = None,
    only_available: bool = True,
):
    """查询空闲时段（走 v_slot_remaining 视图）。

    only_available=false 时返回全部时段（含已满/有课/团体占用），便于前端灰显。
    """
    return services.query_slots(venue_id, date_from, date_to, only_available)
