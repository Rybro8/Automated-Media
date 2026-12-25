import os
import sys
import http.server
import json
import urllib.request
import urllib.parse

QBT_URL = os.environ["QBT_URL"]
QBT_USER = os.environ["QBT_USER"]
QBT_PASS = os.environ["QBT_PASS"]

DOWNLOADING_STATES = {"downloading", "metaDL", "stalledDL", "checkingDL", "forcedDL", "queuedDL", "allocating"}
SEEDING_STATES = {"uploading", "stalledUP", "checkingUP", "forcedUP", "queuedUP"}
PAUSED_STATES = {"pausedDL", "pausedUP", "stoppedDL", "stoppedUP"}   # qBittorrent 5 says "stopped"
# the names Radarr, Sonarr and Lidarr use by default count too
CATEGORIES = {"movies": "movies", "radarr": "movies", "tv": "tv", "tv-sonarr": "tv", "sonarr": "tv",
              "music": "music", "lidarr": "music"}
ERROR_STATES = {"error", "missingFiles", "unknown"}


def qbt_login():
    data = urllib.parse.urlencode({"username": QBT_USER, "password": QBT_PASS}).encode()
    req = urllib.request.Request(
        f"{QBT_URL}/api/v2/auth/login",
        data=data,
        headers={"Referer": QBT_URL, "Content-Type": "application/x-www-form-urlencoded"},
    )
    resp = urllib.request.urlopen(req, timeout=10)
    cookie = resp.headers.get("Set-Cookie", "")
    return cookie.split(";")[0] if cookie else ""


def qbt_get(path, cookie):
    req = urllib.request.Request(f"{QBT_URL}{path}", headers={"Cookie": cookie})
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read())


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 10   # an idle connection must not keep a thread forever

    def do_GET(self):
        try:
            cookie = qbt_login()
            torrents = qbt_get("/api/v2/torrents/info", cookie)

            counts = {"downloading": 0, "seeding": 0, "paused": 0, "failed": 0, "other": 0}
            categories = {"movies": 0, "tv": 0, "music": 0}

            for t in torrents:
                state = t.get("state", "")
                if state in DOWNLOADING_STATES:
                    counts["downloading"] += 1
                elif state in SEEDING_STATES:
                    counts["seeding"] += 1
                elif state in PAUSED_STATES:
                    counts["paused"] += 1
                elif state in ERROR_STATES:
                    counts["failed"] += 1
                else:
                    counts["other"] += 1

                cat = CATEGORIES.get(t.get("category", "").lower())
                if cat in categories:
                    categories[cat] += 1

            result = {
                "total": len(torrents),
                **counts,
                **categories,
            }
            body = json.dumps(result).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except Exception as e:
            # Details go to the container log only; clients get a generic message
            # (exception text can include the qBittorrent URL and other internals).
            print(f"qbt-stats-api: upstream error: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
            body = json.dumps({"error": "upstream unavailable"}).encode()
            self.send_response(500)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
