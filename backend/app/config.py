"""Configuration loaded from environment variables.

课件第 7 讲：应用连接 DBMS 时不把口令写死在代码里，
而是通过配置/环境变量传入（避免凭证泄漏、便于部署）。
"""

import os
from dataclasses import dataclass

from dotenv import load_dotenv

# 让项目根目录的 .env 真正生效：原来只读 shell 环境变量，
# 复制 .env.example 为 .env 后仍不生效。override=False：已 export 的变量优先。
load_dotenv(
    dotenv_path=os.path.join(os.path.dirname(os.path.dirname(__file__)), ".env"),
    override=False,
)


@dataclass(frozen=True)
class Settings:
    db_host: str = os.getenv("DB_HOST", "localhost")
    db_port: int = int(os.getenv("DB_PORT", "5432"))
    db_name: str = os.getenv("DB_NAME", "campus_booking")
    db_user: str = os.getenv("DB_USER", "postgres")
    db_password: str = os.getenv("DB_PASSWORD", "postgres")
    pool_min: int = int(os.getenv("DB_POOL_MIN", "1"))
    pool_max: int = int(os.getenv("DB_POOL_MAX", "10"))

    @property
    def dsn(self) -> str:
        """libpq connection string used by psycopg2."""
        return (
            f"host={self.db_host} port={self.db_port} "
            f"dbname={self.db_name} user={self.db_user} "
            f"password={self.db_password}"
        )


settings = Settings()
