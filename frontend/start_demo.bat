@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo Starting CampusBook presentation layer...
echo Keep this window open. Press Ctrl+C to stop the server.
echo.
python server.py --open
if errorlevel 1 (
  echo.
  echo Failed to start. Check that Python is installed and on PATH.
  pause
)
