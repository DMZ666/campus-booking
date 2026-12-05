"""FastAPI entry point.

启动： uvicorn app.main:app --reload --port 8000
文档： http://localhost:8000/docs  （Swagger 自动生成，答辩录屏可直接演示）
"""

from contextlib import asynccontextmanager

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from .database import close_pool, init_pool
from .errors import ApiError
from .routers import bookings, venues


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_pool()
    yield
    close_pool()


app = FastAPI(
    title="Campus Resource Booking API",
    version="1.0.0",
    description="三层架构的业务逻辑层；SQL 全部参数化，事务边界显式控制。",
    lifespan=lifespan,
)


@app.exception_handler(ApiError)
async def api_error_handler(request: Request, exc: ApiError):
    return JSONResponse(
        status_code=exc.status_code,
        content={"code": exc.code, "message": exc.message},
    )


@app.get("/health", tags=["meta"])
def health():
    return {"status": "ok"}


app.include_router(venues.router)
app.include_router(bookings.router)
