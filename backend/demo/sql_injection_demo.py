"""SQL 注入对照实验（课件第 7 讲 SQL Injection!!）。

运行： python demo/sql_injection_demo.py
前提： part2 的 01/02/03 SQL 已导入数据库。

课件原例：
    symbol = "RHAT' OR True -- "
    SELECT * FROM stocks WHERE symbol = 'RHAT' OR True -- '

本脚本把它搬到你组的项目里：用恶意 user_id 查询 "User" 表。
- 错误写法：字符串拼接 -> 恶意输入变成 SQL 代码，泄露全部用户
- 正确写法：%s 参数绑定 -> 恶意输入只是普通字符串，查不到任何用户
"""

import os

import psycopg2

DSN = (
    f"host={os.getenv('DB_HOST', 'localhost')} "
    f"port={os.getenv('DB_PORT', '5432')} "
    f"dbname={os.getenv('DB_NAME', 'campus_booking')} "
    f"user={os.getenv('DB_USER', 'postgres')} "
    f"password={os.getenv('DB_PASSWORD', 'postgres')}"
)

# 课件同款 payload：让 WHERE 条件恒真，再把后面的引号注释掉
PAYLOAD = "' OR True -- "


def main() -> None:
    conn = psycopg2.connect(DSN)
    cur = conn.cursor()

    # ---------- 错误示范：字符串拼接（演示用，实际代码禁止） ----------
    bad_sql = f'SELECT user_id, name FROM "User" WHERE user_id = \'{PAYLOAD}\''
    print("=" * 70)
    print("[BAD ] 字符串拼接生成的 SQL：")
    print("      ", bad_sql)
    cur.execute(bad_sql)
    leaked = cur.fetchall()
    print(f"[BAD ] 返回 {len(leaked)} 行（全表泄漏！）-> {leaked[:3]} ...")

    # ---------- 正确示范：参数化查询 ----------
    good_sql = 'SELECT user_id, name FROM "User" WHERE user_id = %s'
    cur.execute(good_sql, (PAYLOAD,))
    safe = cur.fetchall()
    print("-" * 70)
    print("[GOOD] 参数化查询的 SQL：")
    print("      ", good_sql, " 参数 =", (PAYLOAD,))
    print(f"[GOOD] 返回 {len(safe)} 行（注入无效，payload 被当成普通字符串）")

    # ---------- 正常输入在两种写法下结果一致 ----------
    normal = "20230001"
    cur.execute(good_sql, (normal,))
    print("-" * 70)
    print(f"[GOOD] 正常输入 {normal} -> {cur.fetchall()}")

    cur.close()
    conn.close()
    print("=" * 70)
    print("结论：参数化查询让数据与代码分离，是防注入的根本手段。")


if __name__ == "__main__":
    main()
