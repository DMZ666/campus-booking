# Part 5 — 前端展示层与演示（分工⑤）

校园资源预约系统的展示层。基于分工③的 FastAPI 构建，覆盖课件第 7 讲的三层架构应用部分。

## 目录结构

```
part5/
├── README.md                 本文件
├── server.py                 静态服务器 + API 层（LIVE 代理 / DEMO 内置数据）
├── demo_api.py               内置演示数据源（无数据库时自动启用）
├── start_demo.bat            一键启动演示模式（Windows）
├── start_live.py             一键启动真实链路：数据库检查 + FastAPI + 展示层
├── sql/
│   └── 99_demo_identity.sql  真实库补一个干净演示身份（LIVE 模式必须）
├── tools/
│   ├── start_postgres.bat    启动本机便携版 PostgreSQL
│   ├── stop_postgres.bat     停止 PostgreSQL
│   └── reset_db.bat          重置数据库到干净种子状态
├── web/
│   ├── index.html            单页应用入口
│   └── assets/
│       ├── style.css         样式
│       ├── api.js            API 封装（8 个端点）
│       └── app.js            路由 + 7 个页面 + 交互逻辑
└── docs/
    ├── DEMO_SCRIPT.md        5 分钟分镜式演示脚本（含兜底方案）
    ├── DEFENSE_GUIDE.md      答辩动线 + 11 个高频问答
    └── BACKEND_PATCH.md      真实链路必需的后端两行修复
```

## 快速启动

### 方式 A：只做演示（推荐先用，无需数据库和 FastAPI）

**Windows 最简单**：双击 `start_demo.bat`，它会自动启动服务器并打开浏览器。
> 不要直接双击 `web/index.html`——用 `file://` 打开时浏览器无法请求 `/api`，必然报错。

命令行等价写法：

```bash
cd part5
python server.py
```

终端会打印 `Mode: DEMO (built-in data; no PostgreSQL or FastAPI needed)` 和实际地址。
`demo_api.py` 内置了与 `03_seed_demo.sql` 一致的场地、容量、课程占用、团体预约和
候补队列，实现了相同的 8 个 API 与错误码，所有页面和交互都能完整演示。

```bash
python server.py --demo    # 强制演示模式，即使 8000 上有服务也不代理
```

> 演示模式是**展示层的兜底**，不是后端替代品：业务规则只是触发器的简化模拟。

### 方式 B：完整链路（数据库 + 真实后端）

**本机已经装好了**，当前状态：PostgreSQL 16.4 便携版在
`C:\Users\pc\WorkBuddy\2026-12-04-18-35-29\_runtime`（数据目录 `pgdata`），
Python 依赖（fastapi 0.165 / psycopg2 2.9.13）已 pip 安装。

**开机后恢复现场的顺序**：

1. 双击 `tools/start_postgres.bat` → 启动 5432 端口的 PostgreSQL
2. （若数据被改乱）双击 `tools/reset_db.bat` → 恢复到干净种子状态
3. 在 `part5` 目录运行 `python start_live.py` → 自动启动 FastAPI(8000) 和展示层，并打开浏览器

`start_live.py` 会自动定位 `part3_backend`、设置正确的 `DB_*` 环境变量
（后端的 `config.py` 只读 `os.getenv`，**不读 `.env` 文件**；而且队友的
`.env.example` 里 `DB_IGVQ` 是笔误，实际应为 `DB_HOST`）。

> **后端补丁（必做）**：真实链路下 `/api/bookings/mine` 和 `/api/notifications`
> 原来会 500，因为 `tsrange` 被 psycopg2 映射成对象而 Pydantic 声明为 `str`。
> 本机已修复 `part3_backend/app/repository.py` 的两条 SELECT（加 `::text`）。
> 详见 `docs/BACKEND_PATCH.md`。若队友重新导出干净源码，需重新打补丁。

单独启动展示层：

```bash
cd part5
python server.py          # 自动探测 8000：通 -> LIVE 代理，不通 -> DEMO 内置数据
```

> **模式选择**：启动时请求 `http://127.0.0.1:8000/health`，1.5 秒内响应就进入 LIVE 模式，
> 否则进入 DEMO 模式。切换模式需要重启 `server.py`。`python server.py --live` 可强制代理模式
> （后端不可用时请求返回 503）。
>
> **端口策略**：默认先尝试 **8080**。若被系统进程占用（部分 Windows 环境中
> `ApplicationWebServer.exe` 会占用 8080），自动顺延到下一个空闲端口并打印实际地址，
> 例如 `http://127.0.0.1:8081`。`python server.py 8081` 可强制指定端口，此时不回退。

浏览器打开终端打印的地址。页脚显示 **「API connected · localhost:8000」** 表示真实后端链路通了；
显示 **「Demo mode · built-in data (FastAPI offline)」** 表示正在用内置演示数据，页面同样可正常操作。

### 为什么需要 server.py

分工③的 FastAPI 默认没有开启 CORS。如果直接用 `file://` 打开 HTML 或用另一个端口托管，浏览器会因为同源策略拦掉 `/api` 请求。本脚本把静态文件和 API 放在同一个 origin 下，因此**不需要修改任何队友的代码**，也不需要安装 Node/npm 依赖。LIVE 模式下它转发给 FastAPI；DEMO 模式下它直接调用 `demo_api.py`。

## 排障：页面显示 "Cannot reach the API layer"

这个提示只可能由两种打开方式引起，服务本身通常没问题：

1. **双击了 `web/index.html`**（最常见）。`file://` 页面不能请求 `/api`。现在页面会自动显示一张英文指引卡，点其中的
   `Open http://127.0.0.1:8081` 即可跳转；但前提是先启动服务器。
2. **打开了错误的地址或端口**。8080 被系统进程占用，本项目的实际地址是终端打印的 `http://127.0.0.1:8081`。
   如果打开的页面报 "Backend returned a non-JSON response"，说明该地址不是本项目的服务器。

自检顺序：

```bash
curl http://127.0.0.1:8000/health   # FastAPI -> {"status":"ok"}
curl http://127.0.0.1:8081/health   # 展示层 -> {"status":"ok"}（DEMO 模式会多一个 mode 字段）
```

如果 8000 无响应，运行 `python start_live.py`；如果 8081 无响应，在 `part5` 目录运行 `python server.py --open`。

## 功能页面

| 页面 | 说明 | 使用的 API |
|---|---|---|
| 概览 | 统计卡片 + 今日可约场地 | `/health` `/api/slots` |
| 资源浏览 | 7 类资源筛选，点击进入预约 | `/api/venues` |
| 创建预约 | 半小时时段网格、余量、冲突提示、候补选项 | `/api/venues` `/api/slots` `POST /api/bookings` |
| 我的预约 | 状态展示、取消（释放座位并触发晋升） | `/api/bookings/mine` `POST /api/bookings/{id}/cancel` |
| 我的候补 | FIFO 位置、前面还有几人 | `/api/bookings/waitlist` |
| 通知 | 晋升 / 团体挤占记录 | `/api/notifications` |
| 数据洞察 | 实时空位可视化 + Q1–Q4 分析查询与索引对比 | `/api/slots` |

## 三层架构边界

```
展示层 (Part 5)     本目录：只提交参数、展示状态与错误码
   ↓ HTTP/JSON
业务逻辑层 (Part 3) FastAPI：参数化、事务边界、错误翻译
   ↓ SQL
数据层 (Part 1/2)   表、约束、触发器、视图——所有业务规则的唯一真相来源
```

**展示层不做任何业务判断**：能否预约、是否冲突、是否晋升，一律由数据库触发器和后端决定。前端只把 error code 翻译成人话提示（映射表见 `app.js` 的 `ERROR_HINT`）。

## 演示数据里的关键场景

种子数据 `03_seed_demo.sql` 刻意构造了这些场景，Demo 脚本正是围绕它们设计的：

- 第 3 天 Seminar Room A 的 **14:00 时段 6 个座位被约满**，14:30 余 4、15:00 余 5 → 演示 `FULLY_BOOKED` 与成功预约
- 用户 20230007 / 20230008 已是该时段的候补第 1、2 位，而 6 人场地的队列上限是 `ceil(6×20%) = 2` → 再入队会得到 `WAITLIST_FULL`，正好演示队列上限
- 想演示 `FULLY_BOOKED` 请先切到干净的演示身份 **New Student (20230009)**；用已在此时段有预约的身份会先触发 `OVERLAP`（真实触发器把 Waitlisted 也视为占用）
- 取消预约 #1（Chen Yi）会释放 1 个座位并自动把候补第 1 位（Zhou Qi）晋升为 `Promoted`，同时写 `WAITLIST_PROMOTED` 通知
- 第 7 天有一个团体预约挤占了个人预约 #14 → 演示 `GROUP_DISPLACE` 通知
- 第 1 天 Computer Lab A 的 08:00–09:30 有课，第 2 天 Lecture Hall 101 的 14:00–15:30 有课 → 演示 `COURSE_CONFLICT`
- 身份 `00000001`（Admin）用于团体预约视角

## 已验证

- JavaScript 与 Python 语法检查通过
- 静态文件、GET/POST 代理链路验证通过
- 7 个页面在无头浏览器中渲染正常（模拟后端数据）
- 修复过一处遮罩层 `hidden` 属性被 CSS 覆盖的渲染问题

## 与分工④的衔接

数据洞察页展示了 Q1–Q4 的 SQL 和基准结果，但当前 API 尚未暴露分析查询端点（分工④也建议日期边界必须参数化）。页面里给出了后续接入方案：`GET /api/analytics/{query}?from=...&to=...`，在 repository 层用 `%s` 传参，复用现有的防注入与只读事务机制。
