"""Connection pool + explicit transaction boundary.

课件第 12 讲：事务边界由应用显式控制。
- 默认 READ COMMITTED（PostgreSQL 默认隔离级别）
- 并发抢位演示用 transaction(isolation="SERIALIZABLE") 验证修复效果
- 任何异常都 ROLLBACK，绝不把半个事务写进库
"""

from contextlib import contextmanager
from typing import Iterator

import psycopg2
from psycopg2.extras import RealDictCursor
from psycopg2.pool import ThreadedConnectionPool

from .config import settings

_pool: ThreadedConnectionPool | None = None


def init_pool() -> None:
    """Create the pool once at startup."""
    global _pool
    if _pool is None:
        _pool = ThreadedConnectionPool(
            settings.pool_min, settings.pool_max, settings.dsn
        )


def close_pool() -> None:
    global _pool
    if _pool is not None:
        _pool.closeall()
        _pool = None


def get_pool() -> ThreadedConnectionPool:
    if _pool is None:
        init_pool()
    assert _pool is not None
    return _pool


@contextmanager
def transaction(isolation: str | None = None) -> Iterator:
    """Yield a connection inside an explicit transaction.

    Usage:
        with transaction() as cur:
            cur.execute("SELECT ...")   # parameterized by caller
        # -> COMMIT on clean exit, ROLLBACK on any exception

    isolation: pass "SERIALIZABLE" (or "REPEATABLE READ") to override the
               session default. Used by the concurrency demo for the fix path.
    """
    conn = get_pool().getconn()
    try:
        conn.autocommit = False
        if isolation:
            conn.set_session(isolation_level=isolation, readonly=False)
        cur = conn.cursor(cursor_factory=RealDictCursor)
        try:
            yield cur
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            cur.close()
    finally:
        # reset in case the caller changed it, so pooled conns are clean
        try:
            conn.set_session(isolation_level="READ COMMITTED", readonly=False)
            conn.autocommit = False
        except Exception:
            pass
        get_pool().putconn(conn)


@contextmanager
def readonly() -> Iterator:
    """Read-only query; still uses a connection but no explicit writes."""
    conn = get_pool().getconn()
    try:
        cur = conn.cursor(cursor_factory=RealDictCursor)
        try:
            yield cur
        finally:
            cur.close()
    finally:
        get_pool().putconn(conn)
