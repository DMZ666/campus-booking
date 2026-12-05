---
<center>

# Campus-Venue Reservation System

## Group Project Report

### Storing and Retrieving Data

</center>

## 1. Group Information

| No.  | Name        | Student ID | Major                                 |
| :--- | :---------- | :--------- | :------------------------------------ |
| 1    | Ziang Zhang | 72640330   | Mathematics and Applied Mathematics   |
| 2    | Minzhi Dong | 72642220   | Information Security                  |
| 3    | Wei Ding    | 72642163   | Mathematics and Applied Mathematics   |
| 4    | Yuru Zeng   | 72642034   | Environmental Science                 |
| 5    | Zengyu Tian | 72642243   | Information Countermeasure Technology |
| 6    | Xin Xie     | 72642311   | Statistics                            |

## 2. Contribution Statement

Ziang Zhang: Handled requirement analysis, constructed the ER diagram, listed functional dependencies, and completed BCNF decomposition for the schema.

Minzhi Dong: Implemented DDL table definitions, integrity constraints, waitlist promotion triggers and supporting database views.

Wei Ding: Developed business logic and safe parameterized queries, managed transaction boundaries, and resolved lost-update anomalies.

Yuru Zeng: Designed analytical queries and indexes, compared execution plans, and prepared the query optimisation analysis.

Zengyu Tian: Built the demonstration interface, prepared the demo script and organised the presentation flow.

Xin Xie: Produced synthetic test datasets, ran parallel performance benchmark tests, consolidated the full report and proofread its English content.

## 3. Project Overview
### 3.1 Problem Statement

Campus venues lack a unified reservation system. Manual booking brings scheduling conflicts, unfair resource allocation, and no built‑in waiting‑queue mechanism. This project implements a relational‑database‑based platform for campus‑resource booking to resolve these pain points.

### 3.2 Application Goals

This system supports individual and group bookings for seven categories of campus resources.

- Users log in with campus accounts; student IDs are fetched automatically.
- Group‑booking approval is handled offline; the system only stores approval results, and group bookings must be submitted at least three days in advance.
- Enforce business rules: half‑hour minimum booking unit, maximum 3 active bookings per user, duration limits for certain resource types, and course‑conflict checking for computer labs and multimedia classrooms.
- Implement a FIFO waitlist. Seat release and queue promotion are triggered only by manual cancellation. Expired no‑show bookings will not free up resources.
- Maintain log‑only notification records for displaced or waitlist‑promoted users; real‑world message push is out‑of‑scope.

### 3.3 Target Users

Primary users are campus students and staff who book on‑campus facilities. System administrators can analyse venue‑usage data for capacity‑planning decisions.

## 4. Technical Design
### 4.1 Technology Stack
The full‑stack campus resource reservation system uses the following set of software components.
- **Database**: PostgreSQL 15+, providing relational tables, CHECK constraints, triggers and database views for core business‑rule enforcement.
- **Backend**: FastAPI (Python). It implements REST‑style API endpoints, three‑layer application architecture, transaction management and parameterised SQL execution.
- **Frontend**: Plain HTML, CSS and vanilla JavaScript for browser‑side user interface. A lightweight custom Python proxy server handles API request forwarding to resolve CORS restrictions, with no Node.js or npm dependencies required.
- **Supporting tools**:
  - Python scripts for synthetic test‑data generation and scalability benchmark experiments;
  - Git and GitHub for source‑code version‑control and project deliverable hosting.

### 4.2 Software Architecture

The system adopts a three‑layer architecture built with FastAPI.
- Router layer (`routers`): exposes REST API endpoints and handles HTTP requests.
- Service layer (`services`): defines business‑logic workflows and manages transaction boundaries.
- Repository layer (`repository`): executes parameterized SQL statements against PostgreSQL.

Most core business constraints such as booking admission, waitlist promotion and group‑booking displacement are implemented inside database triggers instead of backend code. The backend focuses on parameterised query execution, transaction control and error translation for client‑side feedback.

SQL injection risks are mitigated by consistently using parameter‑based placeholders. Demonstration scripts compare unsafe string‑concatenated SQL and safe parameterised queries.

Concurrency anomalies including lost‑update are analysed. Experiments illustrate two repair approaches: row‑level locking with `SELECT FOR UPDATE` and the `SERIALIZABLE` isolation level with retry logic. In this project, atomic trigger‑based database operations are adopted to avoid lost‑update issues at source. A transaction context manager guarantees automatic roll‑back when exceptions occur.

### 4.3 Three‑Layer System Architecture

The system follows a standard three‑layer architecture, consisting of the presentation layer, service layer and repository layer.

- **Presentation Layer**
  This layer corresponds to the frontend web application implemented in Part 5. It provides interactive web pages for end‑users, collects user input, sends HTTP requests to backend API endpoints and renders returned results and error hints. No core business logic is executed here; business validation is fully delegated to lower layers. Cross‑origin‑resource‑sharing issues are resolved by a lightweight Python proxy server, eliminating the requirement for additional Node‑based runtime dependencies.

- **Service Layer (FastAPI Backend)**
  Built with FastAPI, this layer exposes REST‑style API routes, manages transaction boundaries, handles parameterised SQL invocation, and translates database‑level error codes into user‑friendly feedback. It sits as the intermediate bridge between web frontend and the underlying PostgreSQL database.

- **Repository & Database Layer**
  This layer contains PostgreSQL relational tables, integrity constraints, database triggers and views. All critical business rules such as booking conflict detection, wait‑list promotion and group‑booking displacement are enforced at the database level. The repository module executes parameterised SQL statements to avoid SQL‑injection risks.

Communication flows top‑down: user operations from the presentation layer are transmitted via JSON‑based HTTP requests to the service layer. The service layer invokes SQL operations in the repository layer, and database computation results propagate back upwards to the web interface.

## 5. Database Design
### 5.1 ER‑Diagram

![](assets/er‑diagram.png)

Figure 1 Entity‑Relationship diagram for the campus resource‑reservation system

This ER model contains nine entities: User, Booking, Venue, ResourceType, TimeSlot, BookingSlot, Waitlist, NotificationList and CourseSchedule.
- `User` represents students with automatically retrieved student IDs.
- `ResourceType` defines the seven categories of bookable campus resources and their corresponding business constraints such as duration limits and course‑conflict checking rules.
- `Venue` belongs to one resource type and has a fixed capacity.
- `TimeSlot` represents the half‑hour time units for booking.
- `Booking` records individual or group reservations, with attributes for booking type, status and approval result for group bookings. The associative entity `BookingSlot` links bookings to their occupied time slots.
- `Waitlist` implements the FIFO waiting queue when a venue slot is full.
- `NotificationList` keeps event logs for displaced users or users promoted from the waitlist, without real message delivery.
- `CourseSchedule` tracks time slots occupied by courses for conflict checking in eligible venues.

All cardinalities follow the business rules specified in the requirement document `demand.md`.

### 5.2 Relational Schema

The relational schema is converted directly from the entity‑relationship diagram shown in Section 5.1. It contains nine relations with defined primary keys (PK), foreign keys (FK), and descriptive attributes. Composite primary keys are applied for associative tables representing many‑to‑many relationships. Foreign‑key constraints are defined to maintain referential integrity across tables.

| Relation         | Brief Description                                            | Primary Key             |
| ---------------- | ------------------------------------------------------------ | ----------------------- |
| User             | Stores basic information for campus booking users            | `user_id`               |
| ResourceType     | Defines seven resource categories and type‑level business flags | `type_id`               |
| Venue            | Individual bookable venue with capacity and resource‑type reference | `venue_id`              |
| TimeSlot         | Half‑hour atomic booking time unit                           | `slot_id`               |
| CourseSchedule   | Records course‑occupied slots for conflict checking          | `(venue_id, slot_id)`   |
| Booking          | Core record for individual or group reservations             | `booking_id`            |
| BookingSlot      | Associative table linking each booking to its covered time slots | `(booking_id, slot_id)` |
| Waitlist         | FIFO queue record for over‑subscribed venue‑slot combinations | `waitlist_id`           |
| NotificationList | Event log for displacement and waitlist‑promotion events     | `notification_id`       |

Foreign‑key references connect child tables to their corresponding parent tables, for example `Venue.type_id` references `ResourceType.type_id`, and `Booking.user_id` references `User.user_id`. Full foreign‑key mapping is defined in the modelling document.

Several business‑level rules such as maximum active bookings per user, booking‑duration limits and waitlist‑size caps cannot be fully expressed by simple relational‑schema constraints. These rules are enforced later through `CHECK` constraints, database triggers or backend application logic.

### 5.3 Normalization Analysis

Normalization is applied to eliminate update anomalies caused by partial dependencies and transitive dependencies. This analysis follows the standard sequence: 1NF → 2NF → 3NF → BCNF.

All tables satisfy 1NF, with atomic attributes and no repeating‑group multivalued fields. Most relations already meet BCNF directly based on their primary‑key design.

Only the original `NotificationList` contained a transitive dependency:
`notification_id → venue_id`, and `venue_id → venue_name`.
Here, `venue_name` transitively depends on the primary key, violating 3NF and BCNF.

To resolve this anomaly, decomposition is performed:
- `NotificationList(notification_id, user_id, venue_id, booking_time, reason, created_at)`
- `Venue(venue_id, type_id, venue_name, capacity)` remains unchanged.

Venue‑name information is retrieved by joining `NotificationList` with `Venue` on `venue_id`.
- This decomposition is lossless‑join: joining the two reconstructed relations can restore original information.
- This decomposition preserves functional dependencies: the dependency `venue_id → venue_name` still resides in the `Venue` table.

After decomposition, all nine relations satisfy the BCNF normal form.

> An optional denormalized alternative is discussed in the modelling document: retain redundant `venue_name` inside `NotificationList` to keep historical snapshot information even if venue names get modified, at the cost of introducing update‑anomaly risks. This project chooses the normalized BCNF design as the main solution.

The final normal‑form status for every relation is summarised in the table below:

| Relation         | Primary Key             | Normal Form |
| ---------------- | ----------------------- | ----------- |
| User             | `user_id`               | BCNF        |
| ResourceType     | `type_id`               | BCNF        |
| Venue            | `venue_id`              | BCNF        |
| TimeSlot         | `slot_id`               | BCNF        |
| CourseSchedule   | `(venue_id, slot_id)`   | BCNF        |
| Booking          | `booking_id`            | BCNF        |
| BookingSlot      | `(booking_id, slot_id)` | BCNF        |
| Waitlist         | `waitlist_id`           | BCNF        |
| NotificationList | `notification_id`       | BCNF        |

### 5.4 Indexing Strategy

Besides primary‑key indexes automatically created by PostgreSQL, additional indexes are introduced only where benchmark measurements demonstrate measurable benefits for the target analytical queries. Blind index creation is avoided, since extra indexes increase write‑time overhead for insert, update and delete operations.

Four covering indexes are implemented to enable index‑only scans, reducing expensive heap‑table fetches for Q1, Q2 and Q4 analytical queries:

- `ix_timeslot_date_cover_role4` on `TimeSlot(slot_date, start_time)` including `slot_id, bookable`
  Used by Q1 and Q2; filters records by date range and avoids heap access for required columns.

- `ix_bookingslot_slot_cover_role4` on `BookingSlot(slot_id)` including `booking_id`
  Optimises the join path from `TimeSlot` to `BookingSlot` by supplying `booking_id` directly from the index.

- `ix_booking_active_venue_cover_role4` partial index on `Booking(venue_id, booking_id)` including `booking_type`
  Only includes bookings with status `Confirmed`, `Promoted` or `Completed`. Excludes cancelled and waitlisted records to shrink index size for Q1 and Q2.

- `ix_booking_created_cover_role4` on `Booking(created_at)` including `booking_id, venue_id, status, booking_type, slot_range`
  Supports Q4’s time‑window filter on booking creation time, retrieving all required columns without visiting the base table.

Two candidate indexes designed for Q3 waitlist‑history aggregation were tested and subsequently rejected. Q3 scans nearly the full history of wait‑list entries with low predicate selectivity; PostgreSQL chooses a sequential scan as the optimal plan. Adding these candidate indexes would bring no performance gain for this query and would add maintenance cost for write operations. Existing primary‑key and operational queue indexes remain in place for point‑lookup workloads such as fetching the front of the waitlist.

Index effectiveness is verified by comparing median execution latency, p95 latency and shared‑buffer block reads from benchmark runs. Detailed benchmark measurements are presented in Section 6.2 Query Efficiency Evaluation.

### 5.5 Sample Meaningful Queries

Four read‑only analytical queries are developed to support operational monitoring and capacity‑planning for campus resources. All queries adopt a common `params` CTE to centralise the time‑window configuration, so observation periods can be adjusted in one location without modifying the main query logic. String concatenation of user‑supplied input is avoided to mitigate SQL‑injection risks.

- **Q1 Peak demand by date and hour**: Calculates seat utilisation across date‑hour pairs within the most recent 30‑day window. It distinguishes real seat consumption: only bookings with status `Confirmed`, `Promoted` and `Completed` occupy venue seats, while `Cancelled` and `Waitlisted` records do not consume physical resources.

- **Q2 Venue utilisation ranking**: Evaluates venue usage over the past 90 days using two complementary metrics: time fill rate and seat utilisation. Dual metrics prevent biased ranking caused by large differences in venue capacity.

- **Q3 Waitlist health analysis**: Examines queue pressure for each venue‑slot, including waitlist cap, current queue size, average waiting time and promotion conversion rate. This query processes nearly full historical waitlist records, for which sequential scan is the optimal execution plan.

- **Q4 Booking lifecycle by resource type**: Aggregates booking statistics grouped by resource type over a 90‑day window. Outputs contain booking volume, average booking duration, average lead time and the percentage distribution of each booking status, assisting resource‑allocation decision‑making.

The full SQL implementation files are stored in the project GitHub repository. Benchmark performance results for these four queries are discussed in Section 6.2 Query Efficiency Evaluation.

## 6. Evaluation and Results
### 6.1 Test Dataset Setup
Two synthetic datasets, `small` and `large`, are prepared within the `public` schema with all business‑logic triggers and database constraints fully enabled. Both datasets respect foreign‑key constraints and the defined business rules of the booking system.

The small‑scale dataset is designed for manual functional testing and demonstration. It contains representative records covering individual bookings, group bookings and typical constraint‑violation scenarios. Under suitable random conditions, this dataset may generate waitlist promotion and notification events to verify trigger behaviour and core business logic.

The large‑scale dataset is generated using `generate_dataset_large_improved.py`. To guarantee a clean and reproducible setup, the following truncate statement is executed in psql before each run of the generator.

Two sampling approaches for large‑scale booking generation are compared: an initial prototype with fully random timestamps and the refined final implementation.

| Implementation   | Confirmed booking time                  | Cancelled booking time | Behaviour                                                    |
| :--------------- | :-------------------------------------- | :--------------------- | :----------------------------------------------------------- |
| Prototype        | Fully random hour                       | Fully random hour      | Severe time‑slot clustering, resulting in high rejection rates from conflict triggers |
| Improved (final) | Sampled from discrete, spread‑out hours | Fully random hour      | Reduced time clustering, lowering the rejection rate for confirmed booking candidates |

No pre‑validation for booking conflicts is implemented in the Python script. All business rule validation is delegated to PostgreSQL triggers, and conflicting records are rejected and discarded by the database.

Even with the improved sampling strategy, random insertion rarely fills venue slots to capacity and creates persistent `Waitlist` entries. The resulting large dataset contains zero rows in `Waitlist` and one row in `NotificationList`.
This single notification record originates from a group‑booking displacement event, which does not involve waitlist logic. Our database design retains waitlist records after promotion rather than deleting them. The absence of waitlist rows is simply because random‑generated bookings seldom fully occupy venue slots to trigger queue insertion.

Dataset summary for final large dataset:

- ResourceType: 8 rows
- Venue: 20 rows
- TimeSlot: 720 rows
- User: 500 rows
- Booking: 1000 rows (majority are Cancelled; a smaller fraction are successfully persisted Confirmed entries, and some Confirmed candidates are rejected by triggers)
- BookingSlot: 3411 rows
- SlotInventory: 14400 rows
- Waitlist: 0 rows
- NotificationList: 1 row

This zero‑row waitlist is an artefact of random synthetic data generation and does not reflect system functional correctness; waitlist logic is validated on the small test dataset.

The large dataset is exported as the SQL dump `dataset_large.sql` and committed to the repository. The small dataset is reserved for manual trigger demonstration, while the large dataset supports the scalability and parallel‑performance experiment in Section 6.3.
Neither dataset in the public schema is used for the index‑performance benchmark in Section 6.2; that experiment uses a separate trigger‑free `role4_bench` dataset provided by Role 4.

All test data is synthetic, as real campus booking traffic is unavailable. The generation script is included to support reproducibility.

### 6.2 Query Efficiency Evaluation

Query‑efficiency benchmarking is conducted on the isolated `role4_bench` schema provided by Role 4. Application‑level business triggers are disabled within this schema to facilitate large‑volume synthetic data generation for read‑query evaluation. Functional validation of trigger‑based business rules relies on the `small` and `large` datasets in the `public` schema from Section 6.1, which are not used for this index‑performance benchmark.

The benchmark dataset is deterministically generated with 90 000 booking records. To stabilise measurement results, PostgreSQL parallel workers and JIT compilation are disabled. `VACUUM (ANALYZE)` is executed before each test round to update planner statistics. Each query runs once for cache warm‑up and then nine times for timing. We compare two scenarios: baseline with only primary‑key and foreign‑key indexes, and optimised with four custom‑designed covering and partial indexes.

| Query                | Before median | After median |  Change | Before p95 | After p95 |
| -------------------- | ------------: | -----------: | ------: | ---------: | --------: |
| Q1 peak demand       |      74.74 ms |     86.13 ms | +15.2%* |  100.37 ms |  98.82 ms |
| Q2 venue utilization |     184.01 ms |    140.89 ms |  -23.4% |  215.67 ms | 190.74 ms |
| Q3 waitlist health   |      24.73 ms |     27.79 ms | +12.3%* |   27.39 ms |  31.47 ms |
| Q4 booking lifecycle |      89.03 ms |     73.64 ms |  -17.3% |   92.94 ms |  83.25 ms |

\* Starred changes represent run‑to‑run experimental variation instead of reliable performance improvement.

| Query | Shared blocks before | Shared blocks after |
| ----- | -------------------: | ------------------: |
| Q1    |                21751 |                4652 |
| Q2    |                64099 |               13414 |
| Q3    |                  977 |                 977 |
| Q4    |                  932 |                 383 |

Four read‑only analytical queries support operational resource‑planning. They adopt a unified `params` CTE to configure time windows and avoid unsafe string concatenation. After testing, four covering and partial indexes are retained to enable index‑only scans and reduce heap‑table fetches for Q1, Q2 and Q4. Two candidate indexes for Q3 are discarded because they bring no read‑side benefit and add unnecessary write overhead.

Q2 and Q4 obtain clear performance gains: index‑only scans lower both execution latency and I/O consumption. Q1 achieves significant reduction in shared‑block reads, but its heavy multi‑dimensional aggregation is CPU‑bound, so stable end‑to‑end speed‑up cannot be observed. Q3 processes nearly complete waitlist history with low predicate selectivity; PostgreSQL keeps sequential‑scan execution plans regardless of additional indexes.

Index optimisation involves inherent trade‑offs: analytical read performance improves, while write operations (`INSERT`, `UPDATE`, `DELETE`) suffer extra index‑maintenance cost. This experiment demonstrates that indexes should only be kept when execution‑plan evidence confirms tangible benefits. Full raw execution‑plan outputs and benchmark logs are stored in the `results/` directory on GitHub.

### 6.3 Scalability & Parallel Performance
This section evaluates parallel performance and scalability of query execution in PostgreSQL. We examine intra‑query parallelism by varying the allowed number of parallel workers for a single query. The speed‑up ratio compares execution time under the serial setting against settings with parallel workers:

\(Speed-up = \frac{Serial\ Execution\ Time}{Parallel\ Execution\ Time}\)

The parameter `max_parallel_workers_per_gather` controls the maximum number of background worker processes that a single `Gather` or `Gather Merge` node may launch to split the work of one SQL query. Four representative queries from the campus resource reservation system are benchmarked under worker limits of 0, 1, 2, 4 and 6. Each reported value is the median of five runs after one warm‑up run, to reduce the impact of transient system noise.

| max_parallel_workers_per_gather | Q1    | Q2    | Q3    | Q4    |
| :------------------------------ | :---- | :---- | :---- | :---- |
| 0                               | 1.955 | 1.056 | 0.769 | 1.565 |
| 1                               | 2.530 | 1.448 | 1.121 | 1.945 |
| 2                               | 1.969 | 1.046 | 0.754 | 1.367 |
| 4                               | 1.999 | 1.121 | 0.714 | 1.551 |
| 6                               | 2.839 | 1.639 | 0.995 | 2.233 |

Median query latency is plotted against the parallel worker limit (Figure 2). All queries finish within a few milliseconds. Latency does not consistently decrease as the worker count rises; instead, values fluctuate within a narrow range. The configuration with six parallel workers yields the slowest result for every query. Consequently, the computed speed‑up ratio stays at or below one for all tested configurations, meaning no performance benefit is obtained by enabling parallel workers.

To investigate why parallel workers brought no improvement, `EXPLAIN ANALYZE` was executed for query Q1 to inspect its complete 47‑line execution plan. Manual inspection of the raw output confirms serial execution, with no `Gather` or parallel‑worker operators present. The full plan text is stored within the project GitHub repository. Raising the allowed worker count only introduces extra scheduling and coordination overhead, which explains the variability and the performance degradation at higher limits. Intra‑query parallelism is mainly beneficial for large sequential scans and heavy aggregation workloads, which do not appear in these reservation queries.

![](assets/parallel_latency_plot.png)


Figure 2 Query Latency versus `max_parallel_workers_per_gather` for Q1‑Q4 analytical queries.

## 7. Challenges and Lessons Learned
### 7.1 Key Challenges
Several practical obstacles were encountered during implementation of the campus‑reservation system.

First, debugging complex database triggers proved difficult. Core business logic such as wait‑list promotion and group‑booking displacement was enforced at the database level. Trigger‑raised error messages were not always human‑readable, making it time‑consuming to locate logic bugs compared with application‑level code.

Second, handling concurrency anomalies including lost‑update was challenging. Initial attempts to solve race conditions purely in the FastAPI application layer revealed risks of race conditions under high‑concurrency access. We eventually adopted atomic trigger‑based operations inside PostgreSQL to eliminate these anomalies.

Third, generating valid large‑scale synthetic test data was non‑trivial. Random‑timestamp insertion frequently triggered booking‑conflict checks from database triggers and caused many records to be rejected. Even after improving the sampling logic, random data rarely produced persistent wait‑list entries, creating edge‑case test‑data limitations.

Finally, performance tuning brought unexpected results. We expected PostgreSQL intra‑query parallelism to accelerate analytical queries. However, our benchmark showed that enabling parallel workers introduced scheduling overhead without measurable speed‑up. Meanwhile, some candidate indexes did not bring read‑performance benefits but increased write‑operation maintenance cost.

### 7.2 Lessons Learned
From these difficulties, several important practical lessons were obtained.

1. There are trade‑offs when placing business logic inside database triggers. Triggers guarantee atomicity and data consistency, yet debugging becomes harder. Teams should reserve sufficient time for trigger testing.
2. Concurrency problems cannot always be fully solved at the application layer. For critical race‑sensitive operations, leveraging database‑native atomic mechanisms is more reliable.
3. Indexes are not universally beneficial. New indexes must be validated with real benchmark results rather than added based only on theoretical analysis; unnecessary indexes degrade write‑performance.
4. Synthetic test datasets require careful design. Purely random generation may fail to exercise certain business scenarios. Small hand‑crafted datasets remain vital for validating corner‑case logic such as wait‑queue promotion.
5. Not every database feature yields expected performance gains. Parallel‑query capabilities work best for heavy large‑scan workloads; they may produce overhead for short, aggregation‑light analytical queries.

## 8. Links to Deliverables

- Source Code: [https://github.com/DMZ666/campus-booking](https://github.com/DMZ666/campus-booking)
- Supplementary Materials: [Baidu Pan](https://pan.baidu.com/s/18rNhrOffIBVkhsLrgJWZng?pwd=afn9)