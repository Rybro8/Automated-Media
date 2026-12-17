import json
import os
import shutil
import time
import urllib.request

DISCORD_WEBHOOK = os.environ["DISCORD_WEBHOOK"]
STATE_FILE = "/data/storage_state.json"
POLL_SECONDS = 3600  # hourly

ALERT_THRESHOLD = 80.0
RESET_THRESHOLD = 75.0  # must drop below this before re-alerting

VOLUMES = {
    "/mnt/data": "Media Storage (RAID1)",
    "/": "OS Drive",
}


def notify_discord(mount, label, pct, used_gb, total_gb):
    embed = {
        "title": "Storage Threshold Alert",
        "description": f"**{label}** (`{mount}`) is at **{pct:.1f}%** used",
        "color": 0xFF003C,
        "fields": [
            {"name": "Used", "value": f"{used_gb:.1f} GB", "inline": True},
            {"name": "Total", "value": f"{total_gb:.1f} GB", "inline": True},
        ],
    }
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
            return {}
    return {}


def save_state(state):
    with open(STATE_FILE + ".tmp", "w") as f:
        json.dump(state, f)
    os.replace(STATE_FILE + ".tmp", STATE_FILE)


def main():
    state = load_state()
    print("storage watcher started", flush=True)
    while True:
        try:
            for mount, label in VOLUMES.items():
                usage = shutil.disk_usage(mount)
                pct = usage.used / usage.total * 100
                used_gb = usage.used / 1024**3
                total_gb = usage.total / 1024**3

                alerted = state.get(mount, False)

                if pct >= ALERT_THRESHOLD and not alerted:
                    print(f"{mount} crossed {ALERT_THRESHOLD}%: {pct:.1f}%", flush=True)
                    # not sent = not alerted: try again next hour
                    state[mount] = notify_discord(mount, label, pct, used_gb, total_gb)
                elif pct < RESET_THRESHOLD and alerted:
                    state[mount] = False

            save_state(state)
        except Exception as e:
            print(f"poll error: {e}", flush=True)

        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
