@echo off
chcp 65001 >nul
set "PGROOT=C:\Users\pc\WorkBuddy\2026-12-04-18-35-29\_runtime"
set "PGBIN=%PGROOT%\pg\pgsql\bin"

echo Stopping PostgreSQL ...
"%PGBIN%\pg_ctl.exe" -D "%PGROOT%\pgdata" -m fast stop
pause
