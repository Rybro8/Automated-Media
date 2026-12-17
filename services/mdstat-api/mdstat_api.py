"""RAID status from /proc/mdstat as JSON, for the dashboard."""
import http.server
import json
import re

MDSTAT = "/host/mdstat"
LEVEL = re.compile(r"^(raid\d+|linear|multipath|faulty)$")


def parse(text):
    """One entry per array. Anything that isn't active with every disk up is DEGRADED."""
    arrays = []
    for block in re.split(r"^(?=md\S+\s*:)", text, flags=re.M)[1:]:
        header, _, rest = block.partition("\n")
        name, _, words = header.partition(":")
        words = words.split()
        state = words[0] if words else "unknown"
        disks = re.search(r"\[(\d+)/(\d+)\]\s*\[([U_]+)\]", rest)
        degraded = state != "active" or "(F)" in header or bool(disks and "_" in disks[3])
        arrays.append({
            "name": name.strip(),
            "state": state,
            "level": next((w for w in words if LEVEL.match(w)), "unknown"),
            "total_devices": int(disks[1]) if disks else None,
            "active_devices": int(disks[2]) if disks else None,
            "status_string": disks[3] if disks else "",
            "degraded": degraded,
            "health": "DEGRADED" if degraded else "HEALTHY",
        })
    return arrays


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 10   # an idle connection must not keep a thread forever

    def do_GET(self):
        try:
            with open(MDSTAT) as f:
                arrays = parse(f.read())
            status, result = 200, arrays[0] if len(arrays) == 1 else {"arrays": arrays}
        except OSError as e:
            print(f"can't read {MDSTAT}: {e}", flush=True)
            status, result = 500, {"error": "mdstat unavailable", "health": "UNKNOWN"}
        body = json.dumps(result).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
