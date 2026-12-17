import json
import re
import time
import urllib.error
import urllib.request
import urllib.parse
import os

QBT_URL = os.environ["QBT_URL"]
QBT_USER = os.environ["QBT_USER"]
QBT_PASS = os.environ["QBT_PASS"]
DISCORD_WEBHOOK = os.environ["DISCORD_WEBHOOK"]

STATE_FILE = "/data/seed_state.json"
POLL_SECONDS = 30
MAX_WAIT = 1800   # back off while qBittorrent refuses the login, or it bans our address

ACTIVE_SEED_STATES = {"uploading", "stalledUP", "queuedUP", "forcedUP", "checkingUP"}
FINISHED_SEED_STATES = {"pausedUP", "stoppedUP"}   # qBittorrent 5 says "stopped"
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


def junk_files(t, cookie):
    """File names if this torrent is junk, else None. Deleting is permanent, so all must hold:
    nothing selected, nothing downloaded yet, and every single file is a dangerous type
    (that's what qBittorrent's excluded-names filter leaves behind)."""
    if t.get("total_size", 0) <= 0 or t.get("size", 0) != 0 or t.get("completed", 0) != 0:
        return None
    files = qbt_get(f"/api/v2/torrents/files?hash={t['hash']}", cookie)
    if not files or any(f.get("priority", 0) != 0 or f.get("progress", 0) > 0 for f in files):
        return None
    names = [f.get("name", "") for f in files]
    return names if all(n.lower().endswith(DANGEROUS_EXTS) for n in names) else None


def plain(text):
    """Torrent names come from strangers: no Discord links or formatting."""
    return re.sub(r"([\\*_~`|>\[\]()#])", r"\\\1", str(text)).replace("://", ":// ")[:1000]


def post_embed(embed):
    req = urllib.request.Request(
        DISCORD_WEBHOOK,
        data=json.dumps({"embeds": [embed], "allowed_mentions": {"parse": []}}).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"},
    )
    try:
        urllib.request.urlopen(req, timeout=10).close()
    except Exception as e:
        print(f"discord notify failed: {type(e).__name__}", flush=True)


def notify_blocked(torrent, names):
    post_embed({
        "title": "Blocked junk torrent (removed)",
        "description": plain(torrent.get("name", "unknown")),
        "color": 0xFF3B30,
        "fields": [
            {"name": "Category", "value": plain(torrent.get("category") or "uncategorized"), "inline": True},
            {"name": "Files", "value": plain(", ".join(names)) or "-", "inline": False},
        ],
        "footer": {"text": "Every file matched qBittorrent's excluded names (executables). Check Sonarr/Radarr for a re-grab."},
    })


def notify_seeded(torrent, removed=False):
    embed = {
        "title": "Finished Seeding (removed from client)" if removed else "Finished Seeding",
        "description": plain(torrent.get("name", "unknown")),
        "color": 0x00F3FF,
        "fields": [
            {"name": "Category", "value": plain(torrent.get("category") or "uncategorized"), "inline": True},
            {"name": "Size", "value": f"{torrent.get('size', 0) / 1024 ** 3:.2f} GB", "inline": True},
            {"name": "Final Ratio", "value": f"{torrent.get('ratio', 0):.2f}", "inline": True},
        ],
    }
    if removed:
        embed["footer"] = {"text": "Torrent disappeared from qBittorrent — likely hit its seed limit, but could also be a manual delete."}
    post_embed(embed)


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
    prev = load_state()
    prev_states = prev.get("states", {})
    prev_info = prev.get("info", {})
    wait = POLL_SECONDS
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
                    names = junk_files(t, cookie)
                    if names:
                        qbt_post("/api/v2/torrents/delete", cookie, {"hashes": h, "deleteFiles": "true"})
                        print(f"removed junk torrent: {t.get('name')}", flush=True)
                        notify_blocked(t, names)
                        continue
                except Exception as e:
                    print(f"junk check failed for {t.get('name')}: {e}", flush=True)
                new_states[h] = state
                # only what the alert needs: the full record has tracker links with your passkey
                new_info[h] = {k: t.get(k) for k in ("name", "category") if t.get(k)}
                new_info[h].update(size=t.get("size") or 0, ratio=round(t.get("ratio") or 0, 2))
                seen_hashes.add(h)

                old_state = prev_states.get(h)
                if old_state in ACTIVE_SEED_STATES and state in FINISHED_SEED_STATES:
                    print(f"finished seeding (paused): {t.get('name')}", flush=True)
                    notify_seeded(t)

            # Torrents present last poll but gone now: either seed-limit-triggered
            # removal or a manual delete. We can't fully distinguish, but only
            # torrents that were actively/finished seeding (not still downloading)
            # are treated as a seeding-finished signal.
            for h, old_state in prev_states.items():
                if h not in seen_hashes and (old_state in ACTIVE_SEED_STATES or old_state in FINISHED_SEED_STATES):
                    info = prev_info.get(h, {})
                    print(f"finished seeding (removed): {info.get('name')}", flush=True)
                    notify_seeded(info, removed=True)

            if (new_states, new_info) != (prev_states, prev_info):
                save_state({"states": new_states, "info": new_info})
            prev_states, prev_info = new_states, new_info
            wait = POLL_SECONDS
        except urllib.error.HTTPError as e:
            if e.code in (401, 403):
                wait = min(wait * 2, MAX_WAIT)
            print(f"poll error: {e}; next try in {wait}s", flush=True)
        except Exception as e:
            print(f"poll error: {e}", flush=True)

        time.sleep(wait)


if __name__ == "__main__":
    main()
