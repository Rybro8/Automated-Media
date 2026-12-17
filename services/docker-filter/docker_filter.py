"""Read-only Docker API filter, so dashboards never see the real socket or other apps' secrets.

A plain "GET only" socket proxy isn't enough: GET /containers/<id>/json returns every
environment variable of that container, i.e. all passwords and tokens on this machine.
This one answers a short list of paths and rebuilds container details from a list of
harmless fields, so anything not listed here (Env above all) is never passed on.

  MODE=status     container list, status and stats + image info   (Homepage, Diun)
  MODE=logs       logs of the containers named in LOGS_OF only     (weekly-report, update-bot)
"""
import http.client
import http.server
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse

SOCK = "/var/run/docker.sock"
MODE = os.environ["MODE"]
LOGS_OF = {n for n in os.environ.get("LOGS_OF", "").split(",") if n}
MAX_LOG_LINES = 20000
NAME = r"[A-Za-z0-9][A-Za-z0-9_.-]*"
VERSION = re.compile(r"^/v1\.\d+(?=/)")

if MODE not in ("status", "logs"):
    sys.exit("MODE must be status or logs")


def pick(src, *keys):
    return {k: src[k] for k in keys if k in (src or {})}


def safe_labels(labels):
    """Compose's own labels are left out: they hold a hash made from the passwords, and paths."""
    return {k: v for k, v in (labels or {}).items() if not k.startswith("com.docker.compose.")}


def safe_container(c):
    """Container details without environment, command line, mounts or health check output."""
    out = pick(c, "Id", "Created", "Name", "Image", "RestartCount", "Platform")
    state = c.get("State") or {}
    out["State"] = pick(state, "Status", "Running", "Paused", "Restarting", "OOMKilled", "Dead",
                        "ExitCode", "StartedAt", "FinishedAt")
    if state.get("Health"):
        out["State"]["Health"] = pick(state["Health"], "Status", "FailingStreak")
    config = c.get("Config") or {}
    out["Config"] = {**pick(config, "Image", "Tty"), "Labels": safe_labels(config.get("Labels"))}
    return out


def safe_list(items):
    keys = ("Id", "Names", "Image", "ImageID", "Created", "State", "Status", "Ports")
    return [{**pick(c, *keys), "Labels": safe_labels(c.get("Labels"))} for c in items]


def safe_image(i):
    return pick(i, "Id", "RepoTags", "RepoDigests", "Created", "Architecture", "Variant", "Os", "Size")


def same(x):
    return x


def route(path, query):
    """Return (upstream path with query, filter for the JSON answer or None for raw), or None to refuse."""
    path = VERSION.sub("", path)
    if path in ("/_ping", "/version"):
        return path, None
    if MODE == "logs":
        m = re.fullmatch(rf"/containers/({NAME})/logs", path)
        if not m or m[1] not in LOGS_OF:
            return None
        since = (query.get("since") or ["0"])[0]
        if not re.fullmatch(r"\d{1,12}", since):
            return None
        return f"{path}?stdout=1&stderr=1&since={since}&tail={MAX_LOG_LINES}", None
    if path == "/containers/json":
        args = {"all": "1"} if (query.get("all") or ["0"])[0] in ("1", "true") else {}
        if "filters" in query:
            # only by status: searching by label would let a caller test guesses of the hash
            # that safe_labels() leaves out
            try:
                wanted = json.loads(query["filters"][0])
            except ValueError:
                return None
            if not isinstance(wanted, dict) or set(wanted) - {"status"}:
                return None
            args["filters"] = json.dumps(wanted)
        return path + "?" + urllib.parse.urlencode(args), safe_list
    if re.fullmatch(rf"/containers/{NAME}/json", path):
        return path, safe_container
    if re.fullmatch(rf"/containers/{NAME}/stats", path):
        return path + "?stream=0", same
    if path == "/images/json":
        return path, lambda items: [safe_image(i) for i in items]
    if re.fullmatch(r"/images/[A-Za-z0-9][A-Za-z0-9_.:/@-]*/json", path) and ".." not in path:
        return path, safe_image
    return None


class Docker(http.client.HTTPConnection):
    def __init__(self, timeout=30):
        super().__init__("docker", timeout=timeout)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(SOCK)


def ask_docker(path, timeout=30):
    con = Docker(timeout)
    try:
        con.request("GET", path)
        r = con.getresponse()
        return r.status, r.getheader("Content-Type", "application/json"), r.read()
    finally:
        con.close()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 60

    def answer(self, status, ctype, body):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def refuse(self, status, text):
        self.answer(status, "application/json", json.dumps({"message": text}).encode())

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        target = route(url.path, urllib.parse.parse_qs(url.query))
        if target is None:
            print(f"refused: {self.command} {url.path[:200]!r} from {self.client_address[0]}", flush=True)
            return self.refuse(403, "not allowed by docker-filter")
        path, clean = target
        try:
            status, ctype, body = ask_docker(path)
            if clean and status == 200:
                body = json.dumps(clean(json.loads(body))).encode()
            elif clean:
                body = json.dumps({"message": f"docker answered {status}"}).encode()
        except (OSError, http.client.HTTPException, ValueError) as e:
            print(f"docker error: {type(e).__name__}: {e}", flush=True)
            return self.refuse(502, "docker is not answering")
        self.answer(status, ctype, body)

    do_HEAD = do_GET

    def log_message(self, *args):
        pass


def watch_socket():
    """A docker-ce upgrade replaces the socket and a running container keeps the dead one.
    Exit when that happens: the restart policy starts us again with the new socket."""
    failures = 0
    while True:
        time.sleep(30)
        try:
            failures = 0 if ask_docker("/_ping", 10)[0] == 200 else failures + 1
        except (OSError, http.client.HTTPException):
            failures += 1
        if failures >= 2:
            print("docker socket is dead, restarting", flush=True)
            os._exit(1)


if __name__ == "__main__":
    threading.Thread(target=watch_socket, daemon=True).start()
    http.server.ThreadingHTTPServer(("0.0.0.0", 2375), Handler).serve_forever()
