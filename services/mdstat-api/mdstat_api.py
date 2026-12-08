import http.server
import json
import re

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open("/host/mdstat") as f:
            content = f.read()

        lines = content.split("\n")
        header_idxs = [i for i, l in enumerate(lines) if re.match(r"^md\d+\s*:", l)]

        arrays = []
        for n, idx in enumerate(header_idxs):
            end = header_idxs[n + 1] if n + 1 < len(header_idxs) else len(lines)
            block_lines = lines[idx:end]
            header = block_lines[0]
            name, rest = header.split(":", 1)
            name = name.strip()
            parts = rest.strip().split()
            state = parts[0] if parts else "unknown"
            level = parts[1] if len(parts) > 1 else "unknown"

            status_line = next((l for l in block_lines[1:] if "[" in l and "/" in l), "")
            m = re.search(r"\[(\d+)/(\d+)\]\s*\[([U_]+)\]", status_line)
            if m:
                total, active, ustring = int(m.group(1)), int(m.group(2)), m.group(3)
                degraded = "_" in ustring
            else:
                total, active, ustring, degraded = None, None, "", False

            arrays.append({
                "name": name,
                "state": state,
                "level": level,
                "total_devices": total,
                "active_devices": active,
                "status_string": ustring,
                "degraded": degraded,
                "health": "DEGRADED" if degraded else "HEALTHY",
            })

        result = arrays[0] if len(arrays) == 1 else {"arrays": arrays}

        body = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass

if __name__ == "__main__":
    http.server.HTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
