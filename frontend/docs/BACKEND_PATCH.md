# 真实链路必需的后端补丁

在真机跑通 LIVE 模式时发现分工③后端有一处响应模型与驱动返回类型不匹配，
导致「我的预约」和「通知」两个接口返回 500。补丁只改 `app/repository.py`
的两条 SELECT，**不改触发器、不改业务规则、不改 API 契约**。

已在本机应用到：`C:\Users\pc\Desktop\Part3_\part3_backend\app\repository.py`

## 问题

`Booking.slot_range` 是 PostgreSQL 的 `tsrange`。psycopg2 把它映射成
`psycopg2.extras.DateTimeRange` 对象，而 `BookingOut.slot_range` 声明为 `str`。
Pydantic v2 在序列化响应时报：

```
fastapi.exceptions.ResponseValidationError: 1 validation error:
  {'type': 'string_type', 'loc': ('response', 0, 'slot_range'),
   'msg': 'Input should be a valid string',
   'input': DateTimeRange(datetime.datetime(...), datetime.datetime(...), '[)')}
```

`NotificationOut.booking_time` 同理。

## 修复 1：`my_bookings()`

```diff
-    cur.execute(
-        "SELECT * FROM v_user_bookings WHERE user_id = %s ORDER BY created_at DESC",
-        (user_id,),
-    )
+    cur.execute(
+        """
+        SELECT booking_id, user_id, name, venue_name, type_name,
+               booking_type, status,
+               slot_range::text AS slot_range,
+               created_at, waitlist_position
+        FROM v_user_bookings
+        WHERE user_id = %s
+        ORDER BY created_at DESC
+        """,
+        (user_id,),
+    )
```

## 修复 2：`my_notifications()`

```diff
-        SELECT notification_id, user_id, venue_name, booking_time, reason, created_at
+        SELECT notification_id, user_id, venue_name,
+               booking_time::text AS booking_time, reason, created_at
```

## 后果与验证

- 前端 `fmtRange()` 已支持解析 `["2026-12-07 14:00:00","2026-12-07 14:30:00")` 格式，
  展示为 `2026-12-07 14:00 - 14:30`，无需改前端。
- 补丁后实测：`/api/bookings/mine`、`/api/notifications` 均返回 200。
- 如果队友后续重新导出干净的 Part3 源码，需要重新打这两个补丁，
  否则真实链路下这两个页面会显示 500。
