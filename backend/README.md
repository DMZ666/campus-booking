# Part 3 — 后端与事务层（分工③）

校园资源预约系统的业务逻辑层。基于分工②的数据库（PostgreSQL）构建，
覆盖课件第 7 讲（三层架构 / SQL 注入）与第 12 讲（事务 / 并发控制）。

## 目录

```
part3_backend/
├── app/
│   ├── config.py       配置（环境变量，口令不写死）
│   ├── database.py     连接池 + 显式事务边界（transaction()）
│   ├── models.py       Pydantic 请求/响应模型
│   ├── errors.py       DB 异常 -> API 错误码
│   ├── repository.py   全部参数化 SQL（%s 占位符）
│   ├── services.py     业务逻辑层 + 事务边界
│   ├── main.py         FastAPI 入口
│   └── routers/        venues.py / bookings.py
├── demo/
│   ├── sql_injection_demo.py   注入对照实验（第 7 讲）
│   └── concurrency_demo.py     并发抢位 lost update + 修复（第 12 讲）
├── requirements.txt
└── .env.example
```

## 与分工②的依赖关系

本层**不重复实现**任何业务规则，全部交给 `part2(1)/sql/` 的触发器：

| 规则 | 由谁保证 |
|---|---|
| 容量不超卖、时段冲突、时长限制、课程冲突 | `02_triggers.sql` 的 `booking_admission()` |
| 候补排队 / 队列上限 | `booking_enqueue()` |
| 取消释放容量、候补自动晋升 | `booking_after_update()` + `try_promote()` |
| 团体预约挤占个人预约 | `booking_group_displace()` |
| 空位 / 我的预约 / 候补位置 | `04_views.sql` 的三个视图 |

本层只做三件事：**参数化传值、划定事务边界、把错误翻译成客户端能懂的码**。

## 运行步骤

```bash
# 0. 先由分工②初始化数据库（按顺序）：
psql -U postgres -d campus_booking -f 01_schema.sql
psql -U postgres -d campus_booking -f 02_triggers.sql
psql -U postgres -d campus_booking -f 03_seed_demo.sql
psql -U postgres -d campus_booking -f 04_views.sql
# （05_tests.sql 是约束测试，按需运行）

# 1. 安装本层依赖
pip install -r requirements.txt

# 2. 配置连接
cp .env.example .env   # 修改 DB_PASSWORD 等
# config.py 用 python-dotenv 自动读取 backend/.env，无需手动 export。
# 若 shell 里已 export DB_*，则以 shell 环境变量为准（override=False）。

# 3. 启动服务
uvicorn app.main:app --reload --port 8000
# 打开 http://localhost:8000/docs 看 Swagger 自动文档
```

## API 一览

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 健康检查 |
| GET | `/api/venues` | 场地列表 |
| GET | `/api/slots` | 空闲时段（可加 `venue_id`、`date_from`、`date_to`、`only_available`） |
| POST | `/api/bookings` | 创建预约（body 见 `BookingCreate`） |
| POST | `/api/bookings/{id}/cancel` | 取消预约（body 带 `user_id`） |
| GET | `/api/bookings/mine?user_id=...` | 我的预约 |
| GET | `/api/bookings/waitlist?user_id=...` | 我的候补位置 |
| GET | `/api/notifications?user_id=...` | 我的通知 |

## 两个演示脚本（视频可直接录）

```bash
python demo/sql_injection_demo.py     # 第 7 讲：拼接 vs 参数化
python demo/concurrency_demo.py       # 第 12 讲：lost update 及两种修复
```

- **注入演示**：课件同款 payload `' OR True -- `。拼接写法泄漏全表用户，
  参数化写法返回 0 行——证明"数据与代码分离"。
- **并发演示**：两个线程抢最后一个名额。
  A 段复现 lost update（两人都成功、名额超卖），
  B 段用 `SELECT FOR UPDATE` 修复，C 段用 `SERIALIZABLE` + 重试修复。
  结论点明本项目用触发器的单条原子 UPDATE 从源头规避。

## 报告里可写的对应点

- 三层架构：`app/routers`（展示）→ `app/services`（业务）→ `app/repository`（数据）
- 防注入：所有 SQL 用 `%s`，`sql_injection_demo.py` 有对照证据
- 事务边界：`database.py` 的 `transaction()` 上下文管理器，异常必回滚
- 并发控制：`concurrency_demo.py` 的 A/B/C 三段实验
