@echo off
chcp 65001 >nul
set "PGROOT=C:\Users\pc\WorkBuddy\2026-12-04-18-35-29\_runtime"
set "PSQL=%PGROOT%\pg\pgsql\bin\psql.exe"
set "SQLDIR=C:\Users\pc\Desktop\part2\sql"
set "PART5=C:\Users\pc\WorkBuddy\2026-12-04-18-35-29\part5"

echo WARNING: this drops all tables and reloads the seed data.
echo Press Ctrl+C to cancel, or any key to continue.
pause >nul

"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;"
if errorlevel 1 goto :fail

"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -f "%SQLDIR%\01_schema.sql"
if errorlevel 1 goto :fail
"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -f "%SQLDIR%\02_triggers.sql"
if errorlevel 1 goto :fail
"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -f "%SQLDIR%\03_seed_demo.sql"
if errorlevel 1 goto :fail
"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -f "%SQLDIR%\04_views.sql"
if errorlevel 1 goto :fail
"%PSQL%" -h 127.0.0.1 -p 5432 -U postgres -d campus_booking -v ON_ERROR_STOP=1 -f "%PART5%\sql\99_demo_identity.sql"
if errorlevel 1 goto :fail

echo.
echo Database reset to the clean seed state.
pause
exit /b 0

:fail
echo.
echo FAILED. Check the SQL output above.
pause
exit /b 1
