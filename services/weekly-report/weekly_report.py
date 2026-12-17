import json
import os
import shutil
import time
import urllib.request
from datetime import datetime, timezone, timedelta

DISCORD_WEBHOOK = os.environ["DISCORD_WEBHOOK"]
SEERR_URL = os.environ["SEERR_URL"]
SEERR_KEY = os.environ["SEERR_KEY"]
DIUN_LOGS = os.environ.get("DIUN_LOGS", "http://socket-proxy-logs:2375/containers/diun/logs")

DATA_DIR = "/data"
HISTORY_FILE = f"{DATA_DIR}/storage_history.jsonl"
STATE_FILE = f"{DATA_DIR}/report_state.json"

MOUNT = "/mnt/data"
CHECK_INTERVAL = 3600  # check every hour whether daily/weekly jobs are due


def http_get_json(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read())


def diun_log(since_unix):
    """Diun's log through the docker filter (~/stacks/socket-proxy), which allows nothing else."""
    with urllib.request.urlopen(f"{DIUN_LOGS}?since={since_unix}", timeout=30) as r:
        return r.read().decode(errors="replace")


def notify_discord(embed):
    body = json.dumps({"embeds": [embed]}).encode()
    req = urllib.request.Request(
        DISCORD_WEBHOOK,
        data=body,
        headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"},
    )
    try:
        urllib.request.urlopen(req, timeout=10).close()
        return True
    except Exception as e:
        print(f"discord notify failed: {type(e).__name__}", flush=True)
        return False


def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE) as f:
                return json.load(f)
        except Exception:
            pass
    return {"last_snapshot": 0, "last_report": 0}


def save_state(state):
    with open(STATE_FILE + ".tmp", "w") as f:
        json.dump(state, f)
    os.replace(STATE_FILE + ".tmp", STATE_FILE)


def take_snapshot():
    usage = shutil.disk_usage(MOUNT)
    entry = {
        "date": datetime.now(timezone.utc).isoformat(),
        "used_gb": round(usage.used / 1024**3, 2),
        "total_gb": round(usage.total / 1024**3, 2),
        "pct": round(usage.used / usage.total * 100, 2),
    }
    with open(HISTORY_FILE, "a") as f:
        f.write(json.dumps(entry) + "\n")
    print(f"snapshot: {entry}", flush=True)


def get_storage_delta():
    if not os.path.exists(HISTORY_FILE):
        return None
    with open(HISTORY_FILE) as f:
        lines = []
        for line in f:
            try:
                lines.append(json.loads(line))
            except ValueError:
                pass   # a line cut off by a crash must not break every later report
    if not lines:
        return None
    now = lines[-1]
    cutoff = datetime.now(timezone.utc) - timedelta(days=7)
    week_ago = None
    for entry in lines:
        entry_date = datetime.fromisoformat(entry["date"])
        if entry_date <= cutoff:
            week_ago = entry
        else:
            break
    if week_ago is None:
        week_ago = lines[0]
    return week_ago, now


def get_seerr_requests():
    try:
        data = http_get_json(
            f"{SEERR_URL}/api/v1/request?take=100&filter=all&sort=added",
            headers={"X-Api-Key": SEERR_KEY},
        )
    except Exception as e:
        print(f"seerr fetch failed: {e}", flush=True)
        return None

    cutoff = datetime.now(timezone.utc) - timedelta(days=7)
    counts = {}
    for r in data.get("results", []):
        created = r.get("createdAt")
        if not created:
            continue
        try:
            created_dt = datetime.fromisoformat(created.replace("Z", "+00:00"))
        except Exception:
            continue
        if created_dt < cutoff:
            continue
        media_type = r.get("media", {}).get("mediaType", "unknown")
        counts[media_type] = counts.get(media_type, 0) + 1
    return counts


def get_update_count():
    since_unix = int((datetime.now(timezone.utc) - timedelta(days=7)).timestamp())
    try:
        return diun_log(since_unix).count("Image update found")
    except Exception as e:
        print(f"diun log fetch failed: {e}", flush=True)
        return None


def run_weekly_report():
    print("running weekly report", flush=True)
    requests = get_seerr_requests()
    storage = get_storage_delta()
    update_count = get_update_count()

    if requests is None:
        req_lines = "Seerr didn't answer"
    else:
        req_lines = "\n".join(f"**{k.title()}**: {v}" for k, v in requests.items()) or "No requests this week"

    fields = [{"name": "Media Requests (7d)", "value": req_lines, "inline": False}]

    if storage:
        week_ago, now = storage
        delta_gb = now["used_gb"] - week_ago["used_gb"]
        sign = "+" if delta_gb >= 0 else ""
        fields.append({
            "name": "Storage Change (7d)",
            "value": f"{sign}{delta_gb:.1f} GB ({week_ago['pct']:.1f}% → {now['pct']:.1f}%)\nNow: {now['used_gb']:.1f} / {now['total_gb']:.1f} GB",
            "inline": False,
        })

    if update_count is not None:
        fields.append({
            "name": "Container Updates Available (7d)",
            "value": f"{update_count} update(s) detected by Diun — check #updates for details",
            "inline": False,
        })

    embed = {
        "title": "Weekly Homelab Report",
        "color": 0x00F3FF,
        "fields": fields,
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }
    return notify_discord(embed)


def main():
    state = load_state()
    print("weekly report service started", flush=True)
    while True:
        now = time.time()
        if now - state.get("last_snapshot", 0) >= 86400:
            try:
                take_snapshot()
            except Exception as e:
                print(f"snapshot error: {e}", flush=True)
            state["last_snapshot"] = now
            save_state(state)

        if now - state.get("last_report", 0) >= 7 * 86400:
            try:
                if run_weekly_report():   # not sent = try again next hour
                    state["last_report"] = now
                    save_state(state)
            except Exception as e:
                print(f"report error: {e}", flush=True)

        time.sleep(CHECK_INTERVAL)


if __name__ == "__main__":
    main()
