"""并发抢位演示：lost update 复现 + 两种修复（课件第 12 讲）。

运行： python demo/concurrency_demo.py
前提： PostgreSQL 可连接（本脚本自建 demo_counter 表，不依赖 part2 数据，
      最后自动清理）。

剧情映射：
    计数器 value = 剩余名额，两个线程 = 两个同时抢最后一个名额的用户。
    每人都做「读剩余名额 -> 判断有位 -> 写入占用」，这就是经典的 read-modify-write。

三段实验：
  A. READ COMMITTED  + 应用层读改写  -> lost update（两个都成功，名额被超卖）
  B. SELECT ... FOR UPDATE 行锁      -> 串行化，修复
  C. SERIALIZABLE 隔离级别 + 重试    -> 修复（课件讲的 isolation level）

最后给出映射到本项目的结论：
  part2 的 booking_admission 触发器用单条原子 UPDATE
  （ON CONFLICT ... DO UPDATE SET booked_count = booked_count + 1
   WHERE booked_count < capacity），把「读改写」压进一条语句，天然无此窗口。
"""

import os
import threading
import time

import psycopg2

DSN = (
    f"host={os.getenv('DB_HOST', 'localhost')} "
    f"port={os.getenv('DB_PORT', '5432')} "
    f"dbname={os.getenv('DB_NAME', 'campus_booking')} "
    f"user={os.getenv('DB_USER', 'postgres')} "
    f"password={os.getenv('DB_PASSWORD', 'postgres')}"
)


def connect():
    return psycopg2.connect(DSN)


def reset(cur) -> None:
    cur.execute("DROP TABLE IF EXISTS demo_counter")
    cur.execute("CREATE TABLE demo_counter (id INT PRIMARY KEY, value INT NOT NULL)")
    cur.execute("INSERT INTO demo_counter (id, value) VALUES (1, 0)")
    cur.connection.commit()


def get_value(cur) -> int:
    cur.execute("SELECT value FROM demo_counter WHERE id = %s", (1,))
    return cur.fetchone()[0]


def banner(title: str) -> None:
    print("\n" + "=" * 72)
    print(title)
    print("=" * 72)


# ---------- A. lost update ----------
def experiment_a() -> None:
    banner("A. READ COMMITTED + 应用层读改写  ->  lost update（错误示范）")
    conn = connect()
    cur = conn.cursor()
    reset(cur)
    cur.close()
    conn.close()

    barrier_read = threading.Barrier(2)
    barrier_write = threading.Barrier(2)
    results: list[str] = []

    def worker(name: str) -> None:
        c = connect(); c.autocommit = False
        cur = c.cursor()
        cur.execute("SELECT value FROM demo_counter WHERE id = %s", (1,))
        seen = cur.fetchone()[0]
        barrier_read.wait()                      # 确保两人都读到同一个旧值
        barrier_write.wait()                     # 确保两人同时进入写阶段
        cur.execute("UPDATE demo_counter SET value = %s WHERE id = %s", (seen + 1, 1))
        c.commit()
        results.append(f"{name}: 读到 {seen} -> 写入 {seen + 1}")
        cur.close(); c.close()

    t1 = threading.Thread(target=worker, args=("用户A",))
    t2 = threading.Thread(target=worker, args=("用户B",))
    t1.start(); t2.start(); t1.join(); t2.join()

    for r in results:
        print("   ", r)
    c = connect(); cur = c.cursor()
    final = get_value(cur)
    cur.close(); c.close()
    print(f"   两个用户都『成功』，但最终 value = {final}（正确应为 2）")
    print("   >>> 名额被超卖：两人都以为自己抢到了同一个位子。")


# ---------- B. SELECT FOR UPDATE ----------
def experiment_b() -> None:
    banner("B. SELECT ... FOR UPDATE 行锁  ->  修复（悲观锁）")
    conn = connect(); cur = conn.cursor()
    reset(cur); cur.close(); conn.close()

    def worker(name: str, delay: float) -> None:
        c = connect(); c.autocommit = False
        cur = c.cursor()
        cur.execute("SELECT value FROM demo_counter WHERE id = %s FOR UPDATE", (1,))
        seen = cur.fetchone()[0]
        time.sleep(delay)                         # 模拟业务处理，拉长持锁窗口
        cur.execute("UPDATE demo_counter SET value = %s WHERE id = %s", (seen + 1, 1))
        c.commit()
        print(f"    {name}: 持锁读到 {seen} -> 写入 {seen + 1}")
        cur.close(); c.close()

    t1 = threading.Thread(target=worker, args=("用户A", 0.4))
    t2 = threading.Thread(target=worker, args=("用户B", 0.0))
    t1.start(); time.sleep(0.05); t2.start()      # A 先拿锁，B 阻塞等待
    t1.join(); t2.join()

    c = connect(); cur = c.cursor()
    print(f"    最终 value = {get_value(cur)}（正确为 2）")
    cur.close(); c.close()


# ---------- C. SERIALIZABLE + 重试 ----------
def experiment_c() -> None:
    banner("C. SERIALIZABLE 隔离级别 + 冲突重试  ->  修复（课件 isolation level）")
    conn = connect(); cur = conn.cursor()
    reset(cur); cur.close(); conn.close()

    barrier = threading.Barrier(2)
    attempts: dict[str, int] = {"用户A": 0, "用户B": 0}

    def worker(name: str) -> None:
        c = connect(); c.autocommit = False
        c.set_session(isolation_level="SERIALIZABLE", readonly=False)
        cur = c.cursor()
        while True:
            attempts[name] += 1
            try:
                cur.execute("SELECT value FROM demo_counter WHERE id = %s", (1,))
                seen = cur.fetchone()[0]
                barrier.wait(timeout=5)           # 第一次同时读，制造冲突窗口
                cur.execute("UPDATE demo_counter SET value = %s WHERE id = %s", (seen + 1, 1))
                c.commit()
                print(f"    {name}: 第 {attempts[name]} 次尝试成功，写入 {seen + 1}")
                break
            except psycopg2.errors.SerializationFailure:
                c.rollback()
                print(f"    {name}: 检测到序列化冲突，回滚并重试（第 {attempts[name]} 次）")
            except threading.BrokenBarrierError:
                # 重试时另一端已不在 barrier，直接继续本次事务
                cur.execute("UPDATE demo_counter SET value = %s WHERE id = %s", (seen + 1, 1))
                c.commit()
                print(f"    {name}: 重试后写入 {seen + 1}")
                break
        cur.close(); c.close()

    t1 = threading.Thread(target=worker, args=("用户A",))
    t2 = threading.Thread(target=worker, args=("用户B",))
    t1.start(); t2.start(); t1.join(); t2.join()

    c = connect(); cur = c.cursor()
    print(f"    最终 value = {get_value(cur)}（正确为 2）")
    cur.close(); c.close()


def main() -> None:
    try:
        test = connect(); test.close()
    except psycopg2.OperationalError as e:
        print("无法连接 PostgreSQL，请先启动数据库并配置 .env：", e)
        return

    experiment_a()
    experiment_b()
    experiment_c()

    conn = connect(); cur = conn.cursor()
    cur.execute("DROP TABLE IF EXISTS demo_counter")
    conn.commit(); cur.close(); conn.close()

    banner("结论")
    print("  1. 应用层『读-判断-写』在并发下会 lost update -> 名额超卖（A）")
    print("  2. FOR UPDATE 行锁或 SERIALIZABLE 隔离级别都能修复（B / C）")
    print("  3. 本项目把该逻辑做成触发器的单条原子 UPDATE，从源头避免该窗口")


if __name__ == "__main__":
    main()
