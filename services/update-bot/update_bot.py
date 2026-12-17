"""Discord bot that asks before anything on the NAS is updated.

It finds pending updates (image updates in diun's log, apt packages in apt_status.json),
posts them in #updates and, when an approver presses Approve, writes apply_trigger.
The host's apt-apply service does the rest and answers in apply_result.json.

The bot itself has no access to Docker, Portainer or Watchtower: whoever takes it over
can ask for the pending updates to be installed, and nothing else.
"""
import asyncio
import hashlib
import json
import os
import re
import secrets
import time
import urllib.request

import discord
from discord.ext import tasks

BOT_TOKEN = os.environ["BOT_TOKEN"]
# Discord user IDs allowed to press the buttons. Empty = nobody (fail closed).
APPROVER_IDS = {int(x) for x in re.findall(r"\d+", os.environ.get("APPROVER_IDS", ""))}
CHANNEL_NAME = "updates"
CHANNEL_ID = int(os.environ.get("CHANNEL_ID") or 0)   # optional, instead of the name
DIUN_LOGS = os.environ.get("DIUN_LOGS", "http://socket-proxy-logs:2375/containers/diun/logs")

STATE_FILE = "/data/bot_state.json"
APT_STATUS = "/host-data/apt_status.json"
APPLY_TRIGGER = "/host-data/apply_trigger"
APPLY_RESULT = "/host-data/apply_result.json"

CHECK_HOURS = 6
SNOOZE = REPEAT_AFTER = 24 * 3600
FORGET_AFTER = 30 * 24 * 3600  # images updated some other way (installer, Portainer) drop off
PICKUP_LIMIT = 180          # the host starts within seconds, or something is wrong with it
RUN_LIMIT = 4 * 3600

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
IMAGE = re.compile(r"Image update found.*?\bimage=\"?([\w./:@-]+)")


def log(text):
    print(text, flush=True)


# ---------------------------------------------------------------- files
def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else default
    except FileNotFoundError:
        return default
    except (OSError, ValueError) as e:
        log(f"can't read {path}: {e}")
        return default


def write_json(path, data):
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(path + ".tmp", path)


class State(dict):
    """Kept on disk, so nothing is lost when the bot restarts:
    last_check     diun's log was read up to here
    images         image updates nobody has installed yet, and when diun reported them
    snoozed_until  no prompts before this time (Deny)
    prompt         the newest message with buttons: id, channel, posted, hash, containers, os
    run            an approved update in progress: id, message, channel, started, by
    """
    def save(self):
        write_json(STATE_FILE, self)


state = State(read_json(STATE_FILE, {}))


# ---------------------------------------------------------------- what's pending
def log_text(raw):
    """Docker sends log lines in frames: 1 byte stream, 3 zero bytes, 4 bytes length, text."""
    out, i = [], 0
    while raw[i:i + 1] in (b"\0", b"\1", b"\2") and raw[i + 1:i + 4] == b"\0\0\0":
        size = int.from_bytes(raw[i + 4:i + 8], "big")
        out.append(raw[i + 8:i + 8 + size])
        i += 8 + size
    return (b"".join(out) + raw[i:]).decode(errors="replace")


def new_images(since):
    with urllib.request.urlopen(f"{DIUN_LOGS}?since={int(since)}", timeout=30) as r:
        return IMAGE.findall(ANSI.sub("", log_text(r.read())))


def os_packages():
    packages = read_json(APT_STATUS, {}).get("packages", [])
    return [str(p) for p in packages] if isinstance(packages, list) else []


def preview(items, limit):
    text = "\n".join(f"- `{str(i)[:100].replace('`', '')}`" for i in items[:limit])
    return (text + (f"\n+{len(items) - limit} more" if len(items) > limit else ""))[:1024]


# ---------------------------------------------------------------- Discord
def find_channel():
    if CHANNEL_ID:
        return client.get_channel(CHANNEL_ID)
    found = [c for c in client.get_all_channels()
             if c.name == CHANNEL_NAME and isinstance(c, discord.TextChannel)]
    if len(found) > 1:
        # never guess: someone else's server could have an #updates channel too
        log("more than one #updates channel, set CHANNEL_ID to one of: "
            + ", ".join(f"{c.id} ({c.guild.name})" for c in found))
        return None
    if not found:
        log(f"channel #{CHANNEL_NAME} not found")
    return found[0] if found else None


async def edit_message(channel_id, message_id, color, footer, result=None):
    try:
        message = await client.get_partial_messageable(channel_id).fetch_message(message_id)
        embed = message.embeds[0]
        embed.color = color
        embed.set_footer(text=footer)
        if result:
            embed.add_field(name="Result", value=result[:1024], inline=False)
        await message.edit(embed=embed, view=None)
        return True
    except (discord.NotFound, IndexError):
        return True    # the message was deleted: nothing to retry
    except Exception as e:
        log(f"can't edit message {message_id}: {type(e).__name__}: {e}")
        return False


class UpdateView(discord.ui.View):
    """The buttons. Registered at startup, so they keep working after a restart."""

    def __init__(self):
        super().__init__(timeout=None)

    async def interaction_check(self, interaction):
        refusal = None
        if interaction.user.id not in APPROVER_IDS:
            log(f"rejected button press from {interaction.user} (id={interaction.user.id})")
            refusal = "You are not allowed to approve or deny updates on this server."
        elif state.get("run"):
            refusal = "An update is already running."
        elif interaction.message.id != (state.get("prompt") or {}).get("id"):
            refusal = "This message is out of date. Use the newest one."
        if refusal:
            await interaction.response.send_message(refusal, ephemeral=True)
        return refusal is None

    @discord.ui.button(label="Approve", style=discord.ButtonStyle.success, custom_id="update_approve")
    async def approve(self, interaction, button):
        # no await before the state is saved: a second click can't slip in between
        prompt, rid = state["prompt"], secrets.token_hex(16)
        state["run"] = {"id": rid, "message": prompt["id"], "channel": prompt["channel"],
                        "started": time.time(), "by": interaction.user.display_name}
        state["prompt"] = None
        state.save()
        write_json(APPLY_TRIGGER, {"id": rid, "containers": prompt["containers"], "os": prompt["os"]})
        log(f"approved by {interaction.user} (id={interaction.user.id})")
        await interaction.response.defer()
        await edit_message(prompt["channel"], prompt["id"], 0xF6F000,
                           f"Approved by {interaction.user.display_name} — running now...")

    @discord.ui.button(label="Deny", style=discord.ButtonStyle.danger, custom_id="update_deny")
    async def deny(self, interaction, button):
        prompt = state["prompt"]
        state["prompt"] = None
        state["snoozed_until"] = time.time() + SNOOZE
        state.save()
        await interaction.response.defer()
        await edit_message(prompt["channel"], prompt["id"], 0xFF003C,
                           f"Denied by {interaction.user.display_name} — will ask again in {SNOOZE // 3600}h")


async def check_once():
    now = time.time()
    since = state.get("last_check") or state.get("last_diun_check") or now - CHECK_HOURS * 3600
    try:
        found = await asyncio.to_thread(new_images, since)
        known = {i: t for i, t in state.get("images", {}).items() if now - t < FORGET_AFTER}
        state["images"] = {**known, **{i: now for i in found}}
        state["last_check"] = now
        state.save()
    except OSError as e:
        log(f"can't read diun's log, trying again next time: {e}")

    images, packages = sorted(state.get("images", {})), os_packages()
    log(f"pending: {len(images)} image(s), {len(packages)} package(s)")
    if not (images or packages) or state.get("run") or now < state.get("snoozed_until", 0):
        return
    digest = hashlib.sha256(json.dumps([images, packages]).encode()).hexdigest()
    prompt = state.get("prompt") or {}
    if prompt.get("hash") == digest and now - prompt.get("posted", 0) < REPEAT_AFTER:
        return   # the same question is still open

    channel = find_channel()
    if channel is None:
        return
    embed = discord.Embed(title="Updates Available — Approve to Apply", color=0xF6F000,
                          timestamp=discord.utils.utcnow())
    if images:
        embed.add_field(name=f"Container Updates ({len(images)})", value=preview(images, 12), inline=False)
    if packages:
        embed.add_field(name=f"OS Package Updates ({len(packages)})", value=preview(packages, 12), inline=False)
    message = await channel.send(embed=embed, view=UpdateView())
    state["prompt"] = {"id": message.id, "channel": channel.id, "posted": now, "hash": digest,
                       "containers": bool(images), "os": bool(packages)}
    state["asked_images"] = images
    state.save()
    if prompt:
        await edit_message(prompt["channel"], prompt["id"], 0x808080, "Replaced by a newer message")


@tasks.loop(hours=CHECK_HOURS)
async def check_updates():
    try:
        await check_once()
    except Exception as e:   # one Discord hiccup must not end the loop
        log(f"check failed: {type(e).__name__}: {e}")


@tasks.loop(seconds=10)
async def follow_run():
    """Reports an approved update when the host is done, also if the bot restarted meanwhile."""
    run = state.get("run")
    if not run:
        return
    result = read_json(APPLY_RESULT, {})
    mine = result.get("id") == run["id"]   # anything else is left over from an earlier run
    age = time.time() - run["started"]
    if mine and result.get("status") in ("success", "failed"):
        ok = result["status"] == "success"
        steps = [s for s in result.get("steps", []) if isinstance(s, dict)]
        text = "\n".join(f"{'✅' if s.get('ok') else '❌'} {s.get('name')}: {s.get('detail')}" for s in steps)
        if all(s.get("ok") for s in steps if s.get("name") != "OS packages"):
            asked = set(state.get("asked_images", []))
            state["images"] = {i: t for i, t in state.get("images", {}).items()
                               if i not in asked or t > run["started"]}
    elif not mine and age > PICKUP_LIMIT:
        ok, text = False, "❌ The NAS didn't pick this up. Check: systemctl status apt-apply.path apt-apply.service"
        try:
            os.unlink(APPLY_TRIGGER)
        except OSError:
            pass
    elif age > RUN_LIMIT:
        ok, text = False, "❌ No result after 4 hours. Check: journalctl -u apt-apply.service"
    else:
        return
    told = await edit_message(run["channel"], run["message"], 0x00FF00 if ok else 0xFF003C,
                              f"Approved by {run['by']}", text or "Nothing to do")
    run["tries"] = run.get("tries", 0) + 1
    if told or run["tries"] >= 60:     # Discord unreachable: keep trying for a while
        log(f"run finished: {text}")
        state["run"] = None
    state.save()


class Client(discord.Client):
    async def setup_hook(self):
        self.add_view(UpdateView())

    async def on_ready(self):
        log(f"logged in as {self.user}; approvers: {sorted(APPROVER_IDS) or 'NOBODY (set APPROVER_IDS)'}")
        for loop in (check_updates, follow_run):
            if not loop.is_running():
                loop.start()


client = Client(intents=discord.Intents.default(), allowed_mentions=discord.AllowedMentions.none())

if __name__ == "__main__":
    client.run(BOT_TOKEN, log_level=30)
