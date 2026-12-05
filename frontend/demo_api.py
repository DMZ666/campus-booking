"""Built-in demo data source for Role 5.

Purpose
-------
The real backend (Role 3, FastAPI on :8000) needs PostgreSQL and dependencies
that are not always available on the machine used for the presentation.
This module implements the *same HTTP contract* with in-memory data so that
the whole frontend can still be demonstrated end to end.

It is deliberately NOT a replacement for the real backend:
  - business rules are simplified versions of the triggers in 02_triggers.sql;
  - data is seeded from 03_seed_demo.sql (same venues, same capacity, same
    "Seminar Room A 14:00 on day +3 is full" demo scenario);
  - all error codes and Chinese messages match app/errors.py exactly, so the
    frontend's translation layer behaves identically.

Switch to the real backend at any time by starting FastAPI and restarting
server.py, or force it with: python server.py --live
"""

from datetime import date, datetime, time, timedelta
import math
import re

TODAY = date.today()

RESOURCE_TYPES = [
    (1, "Outdoor Space", True, False),
    (2, "Gymnasium", True, False),
    (3, "Computer Classroom", True, True),
    (4, "Multimedia Classroom", False, True),
    (5, "Study Room", False, False),
    (6, "Seminar Room", True, False),
    (7, "Live Studio", True, False),
]

VENUES = [
    (1, 2, "Basketball Hall", 20),
    (2, 3, "Computer Lab A", 40),
    (3, 3, "Computer Lab B", 40),
    (4, 4, "Lecture Hall 101", 100),
    (5, 5, "Study Room 1", 50),
    (6, 6, "Seminar Room A", 6),
    (7, 7, "Live Studio 1", 4),
    (8, 7, "Live Studio 2", 4),
]

USERS = {
    "20230001": "Chen Yi", "20230002": "Li Er", "20230003": "Zhang San",
    "20230004": "Wang Si", "20230005": "Zhao Wu", "20230006": "Sun Liu",
    "20230007": "Zhou Qi", "20230008": "Wu Ba", "20230009": "New Student",
    "00000001": "Admin",
}

ACTIVE = ("Confirmed", "Promoted", "Waitlisted")
HOLDING = ("Confirmed", "Promoted", "Completed")


class DemoError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def _d(offset):
    return TODAY + timedelta(days=offset)


def _range_text(d, start, end):
    """A readable slot range, identical to what the UI renders from a tsrange."""
    return "%s %s:00 - %s:00" % (d.isoformat(), start, end)


def _minutes(t):
    parts = [int(x) for x in str(t).split(":")]
    h, m = parts[0], parts[1]
    s = parts[2] if len(parts) > 2 else 0
    return h * 60 + m + (1 if s else 0)


def _span(date_s, start_s, end_s):
    """Return the list of half-hour slot keys covered by [start, end)."""
    keys = []
    cur = _minutes(start_s)
    end = _minutes(end_s)
    while cur < end:
        keys.append((date_s, "%02d:%02d" % (cur // 60, cur % 60)))
        cur += 30
    return keys


class DemoAPI:
    def __init__(self):
        self._slots = {}
        self.bookings = {}
        self.waitlist = {}
        self._notifications = {}
        self._next_booking = 1
        self._next_waitlist = 1
        self._next_notification = 1
        self._build_slots()
        self._seed()

    # ---------- setup ----------

    def _build_slots(self):
        """15 days x 32 bookable half-hours x 8 venues, mirroring 03_seed_demo.sql."""
        slot_id = 1
        type_by_id = {t[0]: t for t in RESOURCE_TYPES}
        for day_offset in range(-1, 15):
            d = _d(day_offset)
            for h in range(14, 46):  # 07:00 .. 22:30, 48 slots/day in the real schema
                start = "%02d:%02d" % (h // 2, (h % 2) * 30)
                end_min = h * 30 + 30
                end = "%02d:%02d" % (end_min // 60, end_min % 60)
                for venue_id, type_id, venue_name, capacity in VENUES:
                    self._slots[(venue_id, d.isoformat(), start)] = {
                        "slot_id": slot_id,
                        "venue_id": venue_id,
                        "venue_name": venue_name,
                        "type_name": type_by_id[type_id][1],
                        "slot_date": d.isoformat(),
                        "start_time": start,
                        "end_time": end,
                        "capacity": capacity,
                        "remaining": capacity,
                        "has_course": False,
                        "group_occupied": False,
                        "booked": 0,
                    }
                    slot_id += 1

    def _add_booking(self, bid, user, venue_id, day_offset, start, end,
                     status="Confirmed", booking_type="INDIVIDUAL",
                     created_days_ago=1):
        d = _d(day_offset)
        self.bookings[bid] = {
            "booking_id": bid,
            "user_id": user,
            "name": USERS.get(user, user),
            "venue_id": venue_id,
            "venue_name": self._venue_name(venue_id),
            "type_name": self._type_name(venue_id),
            "booking_type": booking_type,
            "status": status,
            "slot_date": d.isoformat(),
            "start_time": start,
            "end_time": end,
            "slot_range": _range_text(d, start, end),
            "created_at": (datetime.now() - timedelta(days=created_days_ago)).isoformat(timespec="seconds"),
        }
        if status in HOLDING:
            units = self._venue_capacity(venue_id) if booking_type == "GROUP" else 1
            for key in _span(d.isoformat(), start, end):
                s = self._slots.get((venue_id,) + key)
                if s:
                    s["booked"] += units
        if bid >= self._next_booking:
            self._next_booking = bid + 1

    def _seed(self):
        # CourseSchedule: booked time is marked "busy" in the view.
        for start in ("08:00", "08:30", "09:00", "09:30"):
            self._slots[(2, _d(1).isoformat(), start)]["has_course"] = True
        for start in ("14:00", "14:30", "15:00", "15:30"):
            self._slots[(4, _d(2).isoformat(), start)]["has_course"] = True

        # Bookings 1-6 fill Seminar Room A at 14:00 on day +3.
        self._add_booking(1, "20230001", 6, 3, "14:00", "16:00")
        self._add_booking(2, "20230002", 6, 3, "14:00", "15:00")
        self._add_booking(3, "20230003", 6, 3, "14:00", "14:30")
        self._add_booking(4, "20230004", 6, 3, "14:00", "14:30")
        self._add_booking(5, "20230005", 6, 3, "14:00", "14:30")
        self._add_booking(6, "20230006", 6, 3, "14:00", "14:30")
        # 7 and 8 are explicit waitlist submissions at the full slot.
        self._add_booking(7, "20230007", 6, 3, "14:00", "14:30", status="Waitlisted")
        self._add_booking(8, "20230008", 6, 3, "14:00", "14:30", status="Waitlisted")
        # Ordinary / cancelled / completed / promoted records.
        self._add_booking(9, "20230001", 5, 3, "09:00", "10:30")
        self._add_booking(10, "20230002", 1, 4, "16:00", "17:00")
        self._add_booking(11, "20230003", 6, 5, "10:00", "10:30", status="Cancelled")
        self._add_booking(12, "20230004", 4, -1, "09:00", "10:30", status="Completed")
        self._add_booking(13, "20230005", 6, 5, "10:00", "10:30", status="Promoted")
        self._add_booking(14, "20230006", 6, 7, "09:30", "10:30", status="Cancelled")
        self._add_booking(15, "00000001", 6, 7, "09:00", "11:00", booking_type="GROUP")

        # Group booking 15 occupies the whole range.
        for key in _span(_d(7).isoformat(), "09:00", "11:00"):
            s = self._slots.get((6,) + key)
            if s:
                s["group_occupied"] = True

        # FIFO queues at the full 14:00 slot (positions 1 and 2).
        self._enqueue(7, 6, _d(3).isoformat(), "14:00")
        self._enqueue(8, 6, _d(3).isoformat(), "14:00")
        # Historical already-promoted record (position NULL, hidden from the view).
        wid = self._next_waitlist
        self.waitlist[wid] = {
            "waitlist_id": wid, "booking_id": 13, "user_id": "20230005",
            "venue_id": 6, "slot_date": _d(5).isoformat(), "start_time": "10:00",
            "position": None, "joined_at": datetime.now() - timedelta(days=1),
            "promoted_at": datetime.now() - timedelta(hours=2),
        }
        self._next_waitlist += 1

        self._notify("20230006", 6, _range_text(_d(7), "09:00", "11:00"),
                     "GROUP_DISPLACE", days_ago=1)
        self._notify("20230005", 6, _range_text(_d(5), "10:00", "10:30"),
                     "WAITLIST_PROMOTED", days_ago=0)

        self._recalculate()

    # ---------- helpers ----------

    def _venue(self, venue_id):
        for v in VENUES:
            if v[0] == venue_id:
                return v
        return None

    def _venue_name(self, venue_id):
        v = self._venue(venue_id)
        return v[2] if v else str(venue_id)

    def _type_name(self, venue_id):
        v = self._venue(venue_id)
        return next((t[1] for t in RESOURCE_TYPES if t[0] == v[1]), "") if v else ""

    def _venue_capacity(self, venue_id):
        v = self._venue(venue_id)
        return v[3] if v else 0

    def _duration_limited(self, venue_id):
        v = self._venue(venue_id)
        return next((t[2] for t in RESOURCE_TYPES if t[0] == v[1]), False) if v else False

    def _enqueue(self, booking_id, venue_id, slot_date, start_time):
        wid = self._next_waitlist
        self.waitlist[wid] = {
            "waitlist_id": wid, "booking_id": booking_id,
            "user_id": self.bookings[booking_id]["user_id"],
            "venue_id": venue_id, "slot_date": slot_date, "start_time": start_time,
            "position": None, "joined_at": datetime.now(),
            "promoted_at": None,
        }
        self._next_waitlist += 1
        return wid

    def _notify(self, user_id, venue_id, booking_time, reason, days_ago=0):
        nid = self._next_notification
        self._notifications[nid] = {
            "notification_id": nid,
            "user_id": user_id,
            "venue_id": venue_id,
            "venue_name": self._venue_name(venue_id),
            "booking_time": booking_time,
            "reason": reason,
            "created_at": (datetime.now() - timedelta(days=days_ago)).isoformat(timespec="seconds"),
        }
        self._next_notification += 1

    def _recalculate(self):
        """Refresh remaining seats and FIFO positions after any state change."""
        for s in self._slots.values():
            s["remaining"] = s["capacity"] - s["booked"]
        groups = {}
        for w in self.waitlist.values():
            if w["promoted_at"] is None:
                groups.setdefault((w["venue_id"], w["slot_date"], w["start_time"]), []).append(w)
        for group in groups.values():
            group.sort(key=lambda x: (x["joined_at"], x["waitlist_id"]))
            for i, w in enumerate(group, 1):
                w["position"] = i

    # ---------- public API ----------

    def health(self):
        return {"status": "ok", "mode": "demo",
                "note": "Built-in demo data; FastAPI on port 8000 is not running"}

    def venues(self):
        return [
            {"venue_id": v[0], "venue_name": v[2], "type_name": self._type_name(v[0]), "capacity": v[3]}
            for v in VENUES
        ]

    def slots(self, venue_id=None, date_from=None, date_to=None, only_available=True):
        rows = []
        for s in self._slots.values():
            if s["slot_date"] < TODAY.isoformat() or s["slot_date"] > _d(14).isoformat():
                continue
            if venue_id is not None and s["venue_id"] != venue_id:
                continue
            if date_from and s["slot_date"] < date_from:
                continue
            if date_to and s["slot_date"] > date_to:
                continue
            if only_available and not (s["remaining"] > 0 and not s["has_course"] and not s["group_occupied"]):
                continue
            rows.append({k: s[k] for k in (
                "venue_id", "venue_name", "type_name", "slot_id", "slot_date",
                "start_time", "end_time", "capacity", "remaining", "has_course", "group_occupied")})
        rows.sort(key=lambda x: (x["venue_id"], x["slot_date"], x["start_time"]))
        return rows

    def my_bookings(self, user_id):
        rows = []
        for b in self.bookings.values():
            if b["user_id"] != user_id:
                continue
            pos = None
            for w in self.waitlist.values():
                if w["booking_id"] == b["booking_id"] and w["position"] is not None:
                    pos = w["position"]
            rows.append({
                "booking_id": b["booking_id"], "user_id": b["user_id"], "name": b["name"],
                "venue_name": b["venue_name"], "type_name": b["type_name"],
                "booking_type": b["booking_type"], "status": b["status"],
                "slot_range": b["slot_range"], "created_at": b["created_at"],
                "waitlist_position": pos,
            })
        rows.sort(key=lambda x: x["created_at"], reverse=True)
        return rows

    def my_waitlist(self, user_id):
        rows = []
        for w in self.waitlist.values():
            if w["user_id"] != user_id or w["position"] is None:
                continue
            ahead = sum(1 for x in self.waitlist.values()
                        if x["position"] is not None
                        and (x["venue_id"], x["slot_date"], x["start_time"])
                        == (w["venue_id"], w["slot_date"], w["start_time"])
                        and x["position"] < w["position"])
            rows.append({
                "waitlist_id": w["waitlist_id"], "user_id": user_id,
                "name": self.bookings[w["booking_id"]]["name"],
                "venue_name": self._venue_name(w["venue_id"]),
                "slot_date": w["slot_date"], "start_time": w["start_time"],
                "position": w["position"], "ahead_of_me": ahead,
            })
        rows.sort(key=lambda x: x["position"])
        return rows

    def notifications(self, user_id):
        rows = [
            {"notification_id": n["notification_id"], "user_id": n["user_id"],
             "venue_name": n["venue_name"], "booking_time": n["booking_time"],
             "reason": n["reason"], "created_at": n["created_at"]}
            for n in self._notifications.values() if n["user_id"] == user_id
        ]
        rows.sort(key=lambda x: x["created_at"], reverse=True)
        return rows

    def create_booking(self, body):
        user = str(body.get("user_id", ""))
        if not re.fullmatch(r"\d+", user):
            raise DemoError(422, "VALIDATION", "Invalid user id")
        venue_id = int(body.get("venue_id", 0))
        if not self._venue(venue_id):
            raise DemoError(400, "FK_FAILED", "引用的场地或用户不存在")
        try:
            d = date.fromisoformat(str(body.get("slot_date", "")))
            start = str(body.get("start_time", ""))
            end = str(body.get("end_time", ""))
            datetime.strptime(start, "%H:%M:%S")
            datetime.strptime(end, "%H:%M:%S")
        except (ValueError, TypeError):
            raise DemoError(400, "CHECK_FAILED", "违反数据库约束，请检查输入")
        start, end = start[:5], end[:5]
        want_waitlist = bool(body.get("want_waitlist", False))

        if d < TODAY or d > _d(14):
            raise DemoError(400, "NOT_BOOKABLE", "所选时段不可预约")
        if _minutes(end) <= _minutes(start):
            raise DemoError(400, "CHECK_FAILED", "违反数据库约束，请检查输入")
        if _minutes(start) % 30 or _minutes(end) % 30:
            raise DemoError(400, "BAD_ALIGNMENT", "起止时间必须对齐到整点或半点")
        if self._duration_limited(venue_id) and _minutes(end) - _minutes(start) > 180:
            raise DemoError(400, "DURATION_LIMIT", "该资源类型单次预约最多 3 小时")

        active = [b for b in self.bookings.values()
                  if b["user_id"] == user and b["status"] in ACTIVE]
        if len(active) >= 3:
            raise DemoError(400, "QUOTA_EXCEEDED", "该用户已有 3 个进行中的预约")
        for b in active:
            if b["slot_date"] == d.isoformat() and _minutes(start) < _minutes(b["end_time"]) and _minutes(end) > _minutes(b["start_time"]):
                raise DemoError(400, "OVERLAP", "与其已有预约时间冲突")

        keys = _span(d.isoformat(), start, end)
        slot_objs = [self._slots.get((venue_id,) + k) for k in keys]
        if any(s is None for s in slot_objs):
            raise DemoError(400, "NOT_BOOKABLE", "所选时段不可预约")
        if any(s["has_course"] for s in slot_objs):
            raise DemoError(400, "COURSE_CONFLICT", "该时段有课程占用")
        if any(s["group_occupied"] for s in slot_objs):
            raise DemoError(400, "GROUP_OCCUPIED", "该时段被团体预约占用")

        full = [s for s in slot_objs if s["remaining"] <= 0]
        if full and not want_waitlist:
            raise DemoError(400, "FULLY_BOOKED", "所选时段已约满，可加入候补")
        if not full and want_waitlist:
            raise DemoError(400, "NO_NEED_WAITLIST", "仍有空位，请直接预约")

        bid = self._next_booking
        self._next_booking += 1
        self._add_booking(bid, user, venue_id, (d - TODAY).days, start, end,
                          status="Waitlisted" if want_waitlist else "Confirmed",
                          created_days_ago=0)

        if want_waitlist:
            for s in full:
                cap = math.ceil(s["capacity"] * 0.20)
                queued = sum(1 for w in self.waitlist.values()
                             if w["venue_id"] == venue_id and w["slot_date"] == s["slot_date"]
                             and w["start_time"] == s["start_time"] and w["position"] is not None)
                if queued >= cap:
                    self.bookings.pop(bid, None)
                    raise DemoError(400, "WAITLIST_FULL", "候补队列已满")
            self._enqueue(bid, venue_id, d.isoformat(), start)
            status, message = "Waitlisted", "已加入候补队列"
        else:
            for s in slot_objs:
                s["booked"] += 1
            status, message = "Confirmed", "预约成功"

        self._recalculate()
        return {"booking_id": bid, "status": status, "message": message}

    def cancel_booking(self, booking_id, user_id):
        b = self.bookings.get(int(booking_id))
        if not b or b["user_id"] != str(user_id) or b["status"] not in ACTIVE:
            raise DemoError(404, "NOT_FOUND", "预约不存在或无权限取消")

        was_holding = b["status"] in ("Confirmed", "Promoted")
        b["status"] = "Cancelled"
        for wid, w in list(self.waitlist.items()):
            if w["booking_id"] == b["booking_id"]:
                self.waitlist.pop(wid, None)
        if was_holding:
            units = self._venue_capacity(b["venue_id"]) if b["booking_type"] == "GROUP" else 1
            for key in _span(b["slot_date"], b["start_time"], b["end_time"]):
                s = self._slots.get((b["venue_id"],) + key)
                if s:
                    s["booked"] = max(0, s["booked"] - units)
        self._recalculate()

        # Trigger simulation: promote the first eligible waiter into the freed seat.
        if was_holding:
            candidates = [w for w in self.waitlist.values() if w["position"] is not None]
            candidates.sort(key=lambda x: (x["joined_at"], x["waitlist_id"]))
            for w in candidates:
                cb = self.bookings.get(w["booking_id"])
                if not cb or cb["status"] != "Waitlisted":
                    continue
                keys = _span(cb["slot_date"], cb["start_time"], cb["end_time"])
                objs = [self._slots.get((cb["venue_id"],) + k) for k in keys]
                if any(s is None or s["remaining"] <= 0 or s["has_course"] or s["group_occupied"] for s in objs):
                    continue
                cb["status"] = "Promoted"
                w["position"] = None
                w["promoted_at"] = datetime.now()
                for s in objs:
                    s["booked"] += 1
                self._notify(cb["user_id"], cb["venue_id"], cb["slot_range"],
                             "WAITLIST_PROMOTED")
                self._recalculate()
                break

        return {"booking_id": b["booking_id"], "status": "Cancelled",
                "message": "已取消预约"}
