@echo off
chcp 65001 >nul
set "PGROOT=C:\Users\pc\WorkBuddy\2026-12-04-18-35-29\_runtime"
set "PGBIN=%PGROOT%\pg\pgsql\bin"

if not exist "%PGBIN%\pg_ctl.exe" (
  echo PostgreSQL binaries not found at:
  echo   %PGBIN%
  echo.
  echo The portable PostgreSQL package should be at %PGROOT%.
  pause
  exit /b 1
)

echo Starting PostgreSQL on 127.0.0.1:5432 ...
"%PGBIN%\pg_ctl.exe" -D "%PGROOT%\pgdata" -o "-p 5432 -h 127.0.0.1" -l "%PGROOT%\pglog.txt" start
timeout /t 2 >nul
"%PGBIN%\psql.exe" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -c "SELECT current_database(), version();"
echo.
echo PostgreSQL is ready. Now run: python start_live.py
pause
