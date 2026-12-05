"""One-command launcher for the REAL chain (PostgreSQL -> FastAPI -> Part 5).

Prerequisites
-------------
1. PostgreSQL is running on 127.0.0.1:5432 (portable copy started with
   _runtime/start_pg.bat, or any local install).
2. Database campus_booking has been initialised with part2's four SQL scripts.
3. pip install -r Part3_/part3_backend/requirements.txt

What it does
------------
- locates part3_backend automatically
- sets DB_* environment variables (config.py reads os.getenv, NOT a .env file)
- starts uvicorn on port 8000
- waits for /health, then starts server.py, which detects LIVE mode
- opens the browser at the correct port

Press Ctrl+C to stop both child processes.
"""

import os
import subprocess
import sys
import time
import urllib.request
import webbrowser
from pathlib import Path

HERE = Path(__file__).resolve().parent
BACKEND_CANDIDATES = [
    HERE.parent / "Part3_" / "part3_backend",
    HERE.parent / "part3_backend",
    Path("C:/Users/pc/Desktop/Part3_/part3_backend"),
]

DB_ENV = {
    "DB_HOST": "127.0.0.1",
    "DB_PORT": "5432",
    "DB_NAME": "campus_booking",
    "DB_USER": "postgres",
    "DB_PASSWORD": "postgres",
    "DB_POOL_MIN": "1",
    "DB_POOL_MAX": "10",
}


def find_backend():
    for p in BACKEND_CANDIDATES:
        if (p / "app" / "main.py").exists():
            return p
    print("Cannot find part3_backend. Expected one of:")
    for p in BACKEND_CANDIDATES:
        print("  " + str(p))
    sys.exit(1)


def wait_for(url, timeout=25):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2) as r:
                if r.status == 200:
                    return True
        except Exception:
            time.sleep(0.4)
    return False


def main():
    backend = find_backend()
    env = os.environ.copy()
    env.update(DB_ENV)

    print("Backend:  " + str(backend))
    print("Database: %s:%s/%s user=%s" %
          (DB_ENV["DB_HOST"], DB_ENV["DB_PORT"], DB_ENV["DB_NAME"], DB_ENV["DB_USER"]))

    import socket
    s = socket.socket()
    s.settimeout(2)
    try:
        s.connect((DB_ENV["DB_HOST"], int(DB_ENV["DB_PORT"])))
    except Exception:
        print("PostgreSQL is not reachable on 127.0.0.1:5432.")
        print("Start it first (see _runtime/start_pg.bat), then run this again.")
        sys.exit(1)
    finally:
        s.close()

    print("Starting FastAPI on port 8000 ...")
    api = subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "app.main:app", "--port", "8000"],
        cwd=str(backend), env=env,
    )

    if not wait_for("http://127.0.0.1:8000/health", timeout=30):
        api.terminate()
        print("FastAPI did not become healthy. Check the terminal output above.")
        sys.exit(1)
    print("FastAPI is healthy: http://127.0.0.1:8000/docs")

    print("Starting Part 5 server ...")
    web = subprocess.Popen([sys.executable, str(HERE / "server.py"), "--open"],
                           cwd=str(HERE), env=env)

    try:
        api.wait()
    except KeyboardInterrupt:
        pass
    finally:
        for p in (web, api):
            if p.poll() is None:
                p.terminate()
        print("\nStopped.")


if __name__ == "__main__":
    main()
