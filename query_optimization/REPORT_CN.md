# 校园资源预约系统：查询与优化报告

## 1. 工作范围

本报告完成校园资源预约项目中角色 4 的“查询与优化”部分。报告内容建立在
Part 1 的关系模式、Part 2 的 DDL、触发器、种子数据和视图，以及 Part 3 的
后端查询接口之上。

本部分包含四项交付物：

1. 4 个只读分析型查询，用于回答运营和规划问题；
2. 根据实际执行计划筛选出的 4 个索引；
3. 可重复运行的前后对比基准实验；
4. 对无收益索引的测试和否决说明。

分析查询位于 `queries/`，保留索引定义位于
`indexes/01_create_indexes.sql`，原始执行计划位于 `results/`。

## 2. 分析型查询设计

所有查询都使用显式的 `params` CTE，把统计时间窗口集中在一个位置修改。
查询没有把用户输入拼接进 SQL。如果后续通过 API 暴露日期范围，必须使用
`%s` 占位符绑定参数，不能直接拼接字符串。

### Q1：按日期和小时统计峰值需求

文件：`queries/q1_peak_demand.sql`

目的：找出需求最高的“日期 × 小时”组合，并计算可用座位库存中实际被占用的
比例。

业务口径：

- 普通个人预约在每个覆盖的半小时时段占用 1 个座位；
- 团体预约在每个覆盖的半小时时段占用场地全部容量；
- 计入占用的状态为 `Confirmed`、`Promoted` 和 `Completed`；
- `Cancelled` 和 `Waitlisted` 不计入实际座位占用。

核心指标：

```text
座位利用率
= 已占用座位半小时数 / 可预约座位半小时数
```

查询按利用率降序返回最多 50 条“日期 × 小时”结果。这样既能直接用于展示，
又保留了完整的分组聚合过程。

### Q2：场地利用率排名

文件：`queries/q2_venue_utilization.sql`

目的：比较各场地在 90 天窗口内的使用强度。

查询同时报告两个指标：

```text
时段填充率 = 已占用半小时时段数 / 可预约半小时时段数
座位利用率 = 已占用座位半小时数 / 可用座位半小时数
```

这两个指标回答的问题不同。小型研讨室可能只被预订了少量时段，但座位利用率
很高；大型多媒体教室可能时段填充率较高，但座位利用率很低。同时报告两个指标，
可以避免仅按容量大小对场地进行片面排名。

### Q3：候补压力和候补转化

文件：`queries/q3_waitlist_health.sql`

目的：按场地展示候补队列压力以及候补晋升情况。

查询输出包括：

- 由需求规则推导出的单时段候补上限 `ceil(capacity * 20%)`；
- 当前仍在排队的记录数；
- 当前最长候补位置；
- 当前候补者的平均等待时间；
- 已晋升数量和晋升率；
- 从加入候补到晋升的平均等待时间。

晋升率只用于描述观测结果，不代表某一次取消一定由候补机制造成。该指标的含义
是：在保留下来的候补记录中，`promoted_at` 有值的记录所占比例。

### Q4：按资源类型统计预约生命周期

文件：`queries/q4_booking_lifecycle.sql`

目的：比较不同资源类型的预约结果、预约时长和提前预订时间。

统计单位是 90 天窗口内创建的每一条预约。查询输出预约数量、平均时长、平均
提前量，以及 `Confirmed`、`Cancelled`、`Waitlisted`、`Promoted` 和
`Completed` 各状态所占比例。

该查询可用于判断哪些资源类型需要增加容量、加强候补监控，或者进一步分析取消
行为的成因。

## 3. 索引设计

基础模式已经具有主键索引、`Booking(user_id,status)`、`Booking(venue_id)`、
`BookingSlot(slot_id)` 和候补队列索引。角色 4 只在执行计划证明有实际收益时
新增 4 个索引。

### 3.1 TimeSlot 日期覆盖索引

```sql
CREATE INDEX ix_timeslot_date_cover_role4
    ON "TimeSlot" (slot_date, start_time)
    INCLUDE (slot_id, bookable);
```

Q1 和 Q2 首先通过 `slot_date` 缩小统计范围。原有唯一索引可以支持日期范围条件，
但读取 `slot_id` 和 `bookable` 时仍需访问堆表。覆盖索引允许执行 index-only
scan，从而消除这些回表访问。

### 3.2 BookingSlot 覆盖索引

```sql
CREATE INDEX ix_bookingslot_slot_cover_role4
    ON "BookingSlot" (slot_id)
    INCLUDE (booking_id);
```

查询的连接方向为 `TimeSlot -> BookingSlot -> Booking`。原有
`bookingslot_slot_idx` 只包含 `slot_id`，但查询还需要 `booking_id`。把
`booking_id` 放入 INCLUDE 后，重复连接从“索引扫描 + 堆表读取”变为
index-only scan。

### 3.3 活跃预约覆盖索引

```sql
CREATE INDEX ix_booking_active_venue_cover_role4
    ON "Booking" (venue_id, booking_id)
    INCLUDE (booking_type)
    WHERE status IN ('Confirmed', 'Promoted', 'Completed');
```

Q1 和 Q2 不需要已取消或仍处于候补状态的预约。部分索引条件将这些记录排除在
索引之外。`venue_id` 和 `booking_id` 支持连接，INCLUDE 中的
`booking_type` 则避免在计算团体容量时回表。

### 3.4 预约创建时间覆盖索引

```sql
CREATE INDEX ix_booking_created_cover_role4
    ON "Booking" (created_at)
    INCLUDE (booking_id, venue_id, status, booking_type, slot_range);
```

Q4 使用 `created_at` 过滤，并只读取少量列。覆盖索引可以支持有界
index-only scan。由于 `slot_range` 是较宽的值，该索引只有在日期条件具有足够
选择性时才有收益。这一点经过实际计划验证，而不是仅凭索引结构推断。

### 3.5 测试后被否决的索引

详细记录见 `indexes/03_rejected_indexes.md`。本次测试了两个 Q3 候选索引：

- 活跃候补队列的部分覆盖索引；
- 基于历史 `joined_at` 的覆盖索引。

Q3 需要聚合几乎全部候补历史。PostgreSQL 正确选择了顺序扫描，加索引前后实际
计划保持一致，`shared hit` 均为 `977`。现有 `waitlist_queue_idx` 已经能够
支持队列头查找和晋升时的点查询，因此额外增加两个索引只会增加写入维护成本，
不会改善该分析查询，最终不予保留。

## 4. 基准实验方法

### 4.1 数据集

基准数据放在隔离 schema `role4_bench` 中，包含：

- 90,000 条预约，其中 88,800 条个人预约、1,200 条团体预约；
- 5,000 名学生；
- 7 种资源类型，共 45 个场地；
- 365 天 × 48 个半小时时段；
- 226,280 条 `BookingSlot` 记录；
- 6,000 条保留的候补记录。

数据生成器使用 PostgreSQL 确定性哈希，因此重复运行会得到相同行数。隔离的
基准 schema 不创建应用触发器，因为本实验关注读取计划，而不是触发器行为。

### 4.2 控制变量

最终对比使用以下设置：

```sql
SET max_parallel_workers_per_gather = 0;
SET jit = off;
```

这两项设置分别消除并行工作进程启动和 JIT 编译带来的波动。每组实验开始前
执行 `VACUUM (ANALYZE)` 刷新统计信息。每条查询先预热 1 次，再记录 9 次执行
时间。测试环境为 PostgreSQL 17.12。

### 4.3 实测结果

| 查询 | 加索引前中位数 | 加索引后中位数 | 变化 | 加索引前 p95 | 加索引后 p95 |
|---|---:|---:|---:|---:|---:|
| Q1 峰值需求 | 74.74 ms | 86.13 ms | +15.2%* | 100.37 ms | 98.82 ms |
| Q2 场地利用率 | 184.01 ms | 140.89 ms | -23.4% | 215.67 ms | 190.74 ms |
| Q3 候补健康度 | 24.73 ms | 27.79 ms | +12.3%* | 27.39 ms | 31.47 ms |
| Q4 预约生命周期 | 89.03 ms | 73.64 ms | -17.3% | 92.94 ms | 83.25 ms |

\* Q1 属于 I/O 优化，其多路聚合在本地小数据集上仍然主要受 CPU 限制。最终
一轮实验中，Q1 的中位时间没有下降，因此本报告不把它表述为稳定的延迟收益。
Q3 没有新增有效索引，执行计划也没有变化。带星号的变化视为运行波动，除非
共享块数量或计划成本能够支持“确有改善”的结论。

共享缓冲区访问情况如下：

| 查询 | 加索引前共享块 | 加索引后共享块 |
|---|---:|---:|
| Q1 | 21,751 | 4,652 |
| Q2 | 64,099 | 13,414 |
| Q3 | 977 | 977 |
| Q4 | 932 | 383 |

Q3 的共享块数量完全不变，这是“保留索引没有改变该查询计划”的有力证据。

## 5. 执行计划分析

### 5.1 Q1：减少堆表读取

加索引前，PostgreSQL 使用：

```text
Bitmap Index Scan on slot_unique
Bitmap Heap Scan on TimeSlot
Seq Scan on Booking (67,800 active rows)
Index Scan using bookingslot_slot_idx (1,440 loops)
```

加索引后，计划变为：

```text
Index Only Scan using ix_timeslot_date_cover_role4  (Heap Fetches: 0)
Index Only Scan using ix_booking_active_venue_cover_role4
Index Only Scan using ix_bookingslot_slot_cover_role4 (Heap Fetches: 0)
```

连接仍然采用 hash join，因为最终仍需要对 13,094 条预约时段记录做聚合。
改善来自减少堆表读取，而不是通过改写 SQL 改变结果含义。共享块访问从
21,751 降到 4,652。Q1 的中位时间没有稳定下降，因为多路聚合同样消耗大量
CPU；但 I/O 降幅明显，而且同一组索引在 Q2 上产生了清晰的延迟改善。

### 5.2 Q2：避免重复回表

加索引前，Q2 顺序扫描 `Booking`，然后对 `BookingSlot` 做索引扫描，并为每条
记录读取堆表以获得 `booking_id`。加索引后，两条高数据量输入路径都变为
index-only scan，覆盖索引包含聚合和团体容量计算所需的全部列。

查询仍需要对 40,927 条连接结果排序，以便按场地和不同时段分组。这一排序是
查询语义所要求的。单独增加索引无法在不改变查询逻辑的情况下消除聚合排序，
而当前收益来自 I/O 数量下降。

### 5.3 Q3：顺序扫描才是正确计划

Q3 需要扫描几乎全部候补历史，再与预约、场地和资源类型连接。由于条件选择性
接近 1，使用普通索引扫描会增加随机访问，而不会明显减少工作量。最终计划为：

```text
Seq Scan on Waitlist
Seq Scan on Booking
Hash Join
HashAggregate
Sort
```

这说明“建索引”并不天然等于“优化”。现有队列索引对写入路径、队列头查询和
晋升点查询仍然有价值，但不应该强行用于全历史聚合。

### 5.4 Q4：有界生命周期扫描

加索引前，Q4 顺序扫描 `Booking`，并丢弃 44,029 条位于 90 天窗口之外的记录。
加索引后，PostgreSQL 使用：

```text
Index Only Scan using ix_booking_created_cover_role4
Index Cond: created_at in the last 90 days
Heap Fetches: 0
```

索引扫描返回 45,971 条窗口内记录，共享块访问从 932 降到 383。这正是覆盖索引
适合的场景：先通过索引缩小时间窗口，再从索引中读取查询需要的列。

## 6. 优化原理讨论

分析查询的主要复杂度来自相关预约时段记录数量，而不是最外层的排序：

```text
全表扫描：  O(N)
有界扫描：  O(log N + k)
聚合：      O(k)
```

索引减少了访问的堆页数量和进入连接的数据量，但不会改变聚合本身的渐进复杂度。
因此 Q1 和 Q2 在加索引后仍然需要 hash join 和 sort，这是正常且必要的。

本次优化遵循四条原则：

1. 先选择能够回答真实规划问题的查询；
2. 增加索引前先测量原计划；
3. 只增加服务于查询谓词、连接条件或投影列的索引；
4. 重新执行 `EXPLAIN (ANALYZE, BUFFERS)`，删除没有改善最终计划的候选索引。

## 7. 复现方法

在项目根目录执行：

```powershell
$env:PGOPTIONS = '-c search_path=role4_bench,public'

psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/00_init_schema.sql
psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/01_generate_data.sql
psql -U postgres -d campus_booking -f role4_query_optimization/benchmark/02_analyze.sql

psql -U postgres -d campus_booking -f role4_query_optimization/indexes/02_drop_indexes.sql
python role4_query_optimization/scripts/run_explain.py --label before

psql -U postgres -d campus_booking -f role4_query_optimization/indexes/01_create_indexes.sql
python role4_query_optimization/scripts/run_explain.py --label after
```

`PGOPTIONS` 让索引脚本作用于 `role4_bench`，Python 基准脚本内部也设置相同的
`search_path`。如果要在正式的 `public` schema 安装索引，应先清除或取消
`PGOPTIONS`。

脚本输出文件为：

- `results/before_plans.json`
- `results/before_plans.txt`
- `results/after_plans.json`
- `results/after_plans.txt`

## 8. 报告与答辩要点

- 4 个查询分别覆盖需求、容量使用、候补队列和预约生命周期，能够同时支持日常
  运营与规划。
- 优化的重点不是“多建索引”，而是把高数据量连接从需要回表的扫描转换为
  index-only scan，同时保持聚合口径不变。
- Q2 同时报告时段填充率和座位利用率，因为场地容量差异很大，单独使用一个
  指标容易得出片面结论。
- Q3 说明索引也可能被合理否决。对于低选择性的历史聚合，PostgreSQL 选择
  顺序扫描是正确行为。
- Q1 区分了物理 I/O 与端到端延迟：堆表访问大幅减少，但 CPU 密集的多路聚合
  在本地小数据集上没有表现出稳定加速。
- 对比证据包含中位耗时、p95、共享缓冲块和实际计划节点，比只引用估算成本
  更有说服力。
- 测试环境为本地 PostgreSQL 17.12，关闭并行 gather worker 和 JIT，以减少
  前后对比中的环境波动。

## 9. 局限性

- 基准数据是合成的，适合比较访问路径，不适合对真实学生需求作政策结论。
- 执行时间会受 CPU 调度和缓存状态影响，因此报告同时给出 p95、共享块和计划
  节点，避免只依赖单一中位数。
- 分析查询目前在 `params` CTE 中使用常量。接入 API 后，日期上界和下界必须
  通过绑定参数传入。
- Q1 的状态过滤不把候补记录计入座位占用。这符合物理容量口径，但不能把它
  解释为某个时段的全部潜在需求。
