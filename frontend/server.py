"""Part 5 demo server: static file host + API layer.

Two modes, chosen automatically at startup:

  LIVE  - FastAPI is reachable on :8000, every /api request is proxied verbatim.
  DEMO  - FastAPI is not running, requests are answered by demo_api.py which
          implements the same contract with seed data from 03_seed_demo.sql.

Why this exists:
  The FastAPI backend (Role 3) does not enable CORS. Serving the HTML and the
  API from one origin avoids CORS without touching the teammate's code, and
  the demo mode keeps the presentation layer usable even when PostgreSQL or
  the backend dependencies are not installed on the presentation machine.

Run:
  python server.py              # auto-detect backend; port 8080, then 8081...
  python server.py --demo       # force built-in demo data
  python server.py --live       # force the :8000 proxy (fails loudly if absent)
  python server.py 18080        # force a port (no fallback)
  python server.py 18080 --demo # both

Start the real backend for LIVE mode:
  cd part3_backend && uvicorn app.main:app --reload --port 8000
"""

import http.server
import json
import socket
import socketserver
import sys
import urllib.error
import webbrowser
import urllib.parse
import urllib.request
from pathlib import Path

import demo_api

BACKEND = "http://127.0.0.1:8000"
WEB_ROOT = Path(__file__).resolve().parent / "web"
DEFAULT_PORT = 8080
MODE = "demo"       # set in main()
DEMO = None         # DemoAPI instance, created in main()

MIME = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".ico": "image/x-icon",
}


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(WEB_ROOT), **kwargs)

    def log_message(self, fmt, *args):
        print("[%s] %s" % (self.log_date_time_string(), fmt % args), flush=True)

    def _send_json(self, status, payload):
        payload = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(payload)

    def _proxy(self):
        """Forward the request to FastAPI and pass the response back verbatim."""
        path = self.path
        length = int(self.headers.get("Content-Length", 0) or 0)
        body = self.rfile.read(length) if length else None

        req = urllib.request.Request(BACKEND + path, data=body, method=self.command)
        if body is not None:
            req.add_header("Content-Type", self.headers.get("Content-Type", "application/json"))

        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                payload = resp.read()
                self.send_response(resp.status)
                self.send_header("Content-Type", resp.headers.get("Content-Type", "application/json"))
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
        except urllib.error.HTTPError as exc:
            payload = exc.read()
            self.send_response(exc.code)
            self.send_header("Content-Type", exc.headers.get("Content-Type", "application/json"))
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except Exception as exc:
            self._send_json(503, {
                "code": "BACKEND_UNAVAILABLE",
                "message": "Cannot reach FastAPI on port 8000: " + str(exc),
            })

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            return json.loads(raw.decode("utf-8") or "{}")
        except (ValueError, UnicodeDecodeError):
            return {}

    def _handle_demo(self):
        """Answer with the built-in data source, using the real API's error shape."""
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path.rstrip("/") or "/"
        query = urllib.parse.parse_qs(parsed.query)
        q = lambda name, default=None: query.get(name, [default])[0]

        try:
            if path == "/health" and self.command == "GET":
                result = DEMO.health()
            elif path == "/api/venues" and self.command == "GET":
                result = DEMO.venues()
            elif path == "/api/slots" and self.command == "GET":
                vid = q("venue_id")
                result = DEMO.slots(
                    venue_id=int(vid) if vid else None,
                    date_from=q("date_from"), date_to=q("date_to"),
                    only_available=str(q("only_available", "true")).lower() != "false",
                )
            elif path == "/api/bookings/mine" and self.command == "GET":
                result = DEMO.my_bookings(q("user_id", ""))
            elif path == "/api/bookings/waitlist" and self.command == "GET":
                result = DEMO.my_waitlist(q("user_id", ""))
            elif path == "/api/notifications" and self.command == "GET":
                result = DEMO.notifications(q("user_id", ""))
            elif path == "/api/bookings" and self.command == "POST":
                result = DEMO.create_booking(self._read_body())
            elif path.startswith("/api/bookings/") and path.endswith("/cancel") and self.command == "POST":
                bid = path[len("/api/bookings/"):-len("/cancel")]
                result = DEMO.cancel_booking(bid, self._read_body().get("user_id", ""))
            else:
                return self._send_json(404, {"code": "NOT_FOUND",
                                             "message": "Unknown demo endpoint: " + path})
            self._send_json(200, result)
        except demo_api.DemoError as exc:
            self._send_json(exc.status, {"code": exc.code, "message": exc.message})
        except (ValueError, TypeError):
            self._send_json(400, {"code": "CHECK_FAILED", "message": "违反数据库约束，请检查输入"})
        except Exception as exc:
            self._send_json(500, {"code": "INTERNAL_ERROR", "message": str(exc)})

    def _api(self):
        if MODE == "demo":
            self._handle_demo()
        else:
            self._proxy()

    def do_GET(self):
        if self.path.startswith("/api/") or self.path == "/health":
            self._api()
        else:
            super().do_GET()

    def do_POST(self):
        if self.path.startswith("/api/"):
            self._api()
        else:
            self.send_error(405)

    def guess_type(self, path):
        return MIME.get(Path(path).suffix.lower(), "application/octet-stream")


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def port_is_free(port):
    """Return True when we can bind 127.0.0.1:port right now."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        sock.bind(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        sock.close()


def resolve_port(preferred, allow_fallback):
    """Try the preferred port first, then walk forward until one is free."""
    if port_is_free(preferred):
        return preferred, None
    if not allow_fallback:
        return None, "Port %d is already in use." % preferred

    candidate = preferred + 1
    while candidate <= preferred + 20:
        if port_is_free(candidate):
            return candidate, "Port %d is in use; using %d instead." % (preferred, candidate)
        candidate += 1
    return None, "No free port found in range %d-%d." % (preferred, candidate - 1)


def backend_is_up():
    try:
        with urllib.request.urlopen(BACKEND + "/health", timeout=1.5) as resp:
            return resp.status == 200
    except Exception:
        return False


def parse_args(argv):
    preferred = DEFAULT_PORT
    allow_fallback = True
    force = None
    open_browser = False
    for arg in argv:
        if arg == "--demo":
            force = "demo"
        elif arg == "--live":
            force = "live"
        elif arg in ("--open", "-o"):
            open_browser = True
        elif arg.isdigit():
            preferred = int(arg)
            allow_fallback = False
        else:
            print("Ignoring unknown argument: " + arg)
    return preferred, allow_fallback, force, open_browser


def main():
    global MODE, DEMO
    preferred, allow_fallback, force, open_browser = parse_args(sys.argv[1:])

    if not WEB_ROOT.exists():
        print("Cannot find web directory: " + str(WEB_ROOT))
        sys.exit(1)

    up = backend_is_up()
    if force:
        MODE = force
    else:
        MODE = "live" if up else "demo"

    if MODE == "live" and not up:
        print("Warning: --live was requested but FastAPI is not answering on port 8000.")
        print("         Start it with: uvicorn app.main:app --port 8000")
        print("         Requests will return 503 until it is available.")

    port, notice = resolve_port(preferred, allow_fallback)
    if port is None:
        print("Startup failed: " + notice)
        print("Choose another port, e.g.  python server.py 18080")
        sys.exit(1)

    if MODE == "demo":
        DEMO = demo_api.DemoAPI()
        print("Mode:     DEMO  (built-in data; no PostgreSQL or FastAPI needed)")
        print("          FastAPI was not detected on port 8000. Start it and restart")
        print("          this server to switch to LIVE mode automatically.")
    else:
        print("Mode:     LIVE  (proxying to FastAPI on port 8000)")

    if notice:
        print("Notice:   " + notice)
    url = "http://127.0.0.1:%d" % port
    print("Open:     " + url)
    print("Press Ctrl+C to stop")
    if open_browser:
        webbrowser.open(url)
    with Server(("127.0.0.1", port), Handler) as httpd:
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            print("\nStopped")


if __name__ == "__main__":
    main()
