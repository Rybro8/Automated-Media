import json
import time
import urllib.request
import urllib.parse
import os

QBT_URL = os.environ["QBT_URL"]
QBT_USER = os.environ["QBT_USER"]
QBT_PASS = os.environ["QBT_PASS"]
DISCORD_WEBHOOK = os.environ["DISCORD_WEBHOOK"]

STATE_FILE = "/data/seed_state.json"
POLL_SECONDS = 30

ACTIVE_SEED_STATES = {"uploading", "stalledUP", "queuedUP", "forcedUP", "checkingUP"}
FINISHED_SEED_STATES = {"pausedUP"}
# Must match qBittorrent's "Excluded file names" list.
DANGEROUS_EXTS = (".exe", ".scr", ".bat", ".cmd", ".com", ".lnk", ".msi", ".vbs", ".ps1", ".pif", ".jar", ".zipx")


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


def qbt_post(path, cookie, fields):
    data = urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(
        f"{QBT_URL}{path}",
        data=data,
        headers={"Cookie": cookie, "Referer": QBT_URL, "Content-Type": "application/x-www-form-urlencoded"},
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return resp.read()


def is_junk(t, cookie):
    # Every file was skipped by the excluded-names filter: nothing selected, but metadata is known.
    if t.get("total_size", 0) <= 0 or t.get("size", 0) != 0:
        return False
    files = qbt_get(f"/api/v2/torrents/files?hash={t['hash']}", cookie)
    if not files or any(f.get("priority", 0) != 0 for f in files):
        return False
    return any(f.get("name", "").lower().endswith(DANGEROUS_EXTS) for f in files)


def notify_blocked(torrent, files_desc):
    embed = {
        "title": "Blocked junk torrent (removed)",
        "description": torrent.get("name", "unknown"),
        "color": 0xFF3B30,
        "fields": [
            {"name": "Category", "value": torrent.get("category") or "uncategorized", "inline": True},
            {"name": "Files", "value": files_desc[:1000] or "-", "inline": False},
        ],
        "footer": {"text": "Every file matched qBittorrent's excluded names (executables). Check Sonarr/Radarr for a re-grab."},
    }
    body = json.dumps({"embeds": [embed]}).encode()
    req = urllib.request.Request(
        DISCORD_WEBHOOK,
        data=body,
        headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"},
    )
    try:
        urllib.request.urlopen(req, timeout=10)
    except Exception as e:
        print(f"discord notify failed: {e}", flush=True)


def notify_discord(torrent, removed=False):
    ratio = round(torrent.get("ratio", 0), 2)
    size_gb = round(torrent.get("size", 0) / 1024 / 1024 / 1024, 2)
    category = torrent.get("category") or "uncategorized"
    title = "Finished Seeding (removed from client)" if removed else "Finished Seeding"
    embed = {
        "title": title,
        "description": torrent.get("name", "unknown"),
        "color": 0x00F3FF,
        "fields": [
            {"name": "Category", "value": category, "inline": True},
            {"name": "Size", "value": f"{size_gb} GB", "inline": True},
            {"name": "Final Ratio", "value": str(ratio), "inline": True},
        ],
    }
    if removed:
        embed["footer"] = {"text": "Torrent disappeared from qBittorrent — likely hit its seed limit, but could also be a manual delete."}
    body = json.dumps({"embeds": [embed]}).encode()
    req = urllib.request.Request(
        DISCORD_WEBHOOK,
        data=body,
        headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"},
    )
    try:
        urllib.request.urlopen(req, timeout=10)
    except Exception as e:
        print(f"discord notify failed: {e}", flush=True)


def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE) as f:
                return json.load(f)
        except Exception:
            return {}
    return {}


def save_state(state):
    with open(STATE_FILE, "w") as f:
        json.dump(state, f)


def main():
    prev = load_state()
    prev_states = prev.get("states", {})
    prev_info = prev.get("info", {})
    print("qbt seed watcher started", flush=True)
    while True:
        try:
            cookie = qbt_login()
            torrents = qbt_get("/api/v2/torrents/info", cookie)
            new_states = {}
            new_info = {}
            seen_hashes = set()

            for t in torrents:
                h = t.get("hash")
                state = t.get("state")

                try:
                    if is_junk(t, cookie):
                        files = qbt_get(f"/api/v2/torrents/files?hash={h}", cookie)
                        qbt_post("/api/v2/torrents/delete", cookie, {"hashes": h, "deleteFiles": "true"})
                        print(f"removed junk torrent: {t.get('name')}", flush=True)
                        notify_blocked(t, ", ".join(f.get("name", "") for f in files))
                        continue
                except Exception as e:
                    print(f"junk check failed for {t.get('name')}: {e}", flush=True)
                new_states[h] = state
                new_info[h] = t
                seen_hashes.add(h)

                old_state = prev_states.get(h)
                if old_state in ACTIVE_SEED_STATES and state in FINISHED_SEED_STATES:
                    print(f"finished seeding (paused): {t.get('name')}", flush=True)
                    notify_discord(t, removed=False)

            # Torrents present last poll but gone now: either seed-limit-triggered
            # removal or a manual delete. We can't fully distinguish, but only
            # torrents that were actively/finished seeding (not still downloading)
            # are treated as a seeding-finished signal.
            for h, old_state in prev_states.items():
                if h not in seen_hashes and (old_state in ACTIVE_SEED_STATES or old_state in FINISHED_SEED_STATES):
                    info = prev_info.get(h, {})
                    print(f"finished seeding (removed): {info.get('name')}", flush=True)
                    notify_discord(info, removed=True)

            prev_states = new_states
            prev_info = new_info
            save_state({"states": prev_states, "info": prev_info})
        except Exception as e:
            print(f"poll error: {e}", flush=True)

        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
