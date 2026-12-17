import asyncio
import json
import os
import re
import subprocess
import urllib.request
from datetime import datetime, timezone, timedelta

import discord
from discord.ext import tasks

BOT_TOKEN = os.environ["BOT_TOKEN"]
CHANNEL_NAME = "updates"

WATCHTOWER_URL = os.environ["WATCHTOWER_URL"]
WATCHTOWER_TOKEN = os.environ["WATCHTOWER_TOKEN"]
# How long to wait for a Watchtower run to finish. Must cover pulling every
# image: a short timeout lets apt start mid-update.
WATCHTOWER_TIMEOUT = int(os.environ.get("WATCHTOWER_TIMEOUT", "3600"))
# Stacks Watchtower must not touch (gluetun + qbittorrent share a network
# namespace). Updated after Watchtower finishes: through Portainer when it owns the
# stacks (so edits made there are kept), otherwise with docker compose.
COMPOSE_STACKS = [s for s in os.environ.get("COMPOSE_STACKS", "/stacks/pirate").split(",") if s]

DATA_DIR = "/data"
STATE_FILE = f"{DATA_DIR}/bot_state.json"
APT_STATUS_FILE = "/host-data/apt_status.json"
APPLY_TRIGGER = "/host-data/apply_trigger"
APPLY_RESULT = "/host-data/apply_result.json"

# Discord user IDs allowed to press Approve/Deny (comma-separated). Approve
# runs Watchtower + a root apt upgrade; Deny snoozes prompts for a day. Empty
# means nobody can press them (fail closed).
APPROVER_IDS = {int(x) for x in os.environ.get("APPROVER_IDS", "").replace(" ", "").split(",") if x}

CHECK_INTERVAL_HOURS = 6
SNOOZE_HOURS = 24

intents = discord.Intents.default()
client = discord.Client(intents=intents)


def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE) as f:
                return json.load(f)
        except Exception:
            pass
    return {"last_diun_check": 0, "snoozed_until": 0, "pending_message_id": None}


def save_state(state):
    with open(STATE_FILE, "w") as f:
        json.dump(state, f)


# Diun colors its log output; strip terminal escape codes before parsing so
# image names are clean and the match does not depend on where colors land.
ANSI_ESCAPE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def _get_container_updates_sync(since_unix):
    try:
        result = subprocess.run(
            ["docker", "logs", "--since", str(int(since_unix)), "diun"],
            capture_output=True, text=True, timeout=30,
        )
        logs = ANSI_ESCAPE.sub("", result.stdout + result.stderr)
    except Exception as e:
        print(f"diun log check failed: {e}", flush=True)
        return []

    images = []
    for line in logs.splitlines():
        if "Image update found" in line and "image=" in line:
            img = line.split("image=")[1].split()[0]
            images.append(img)
    return images


async def get_container_updates(since_unix):
    return await asyncio.get_event_loop().run_in_executor(
        None, _get_container_updates_sync, since_unix
    )


def get_os_updates():
    if not os.path.exists(APT_STATUS_FILE):
        return 0, []
    try:
        with open(APT_STATUS_FILE) as f:
            data = json.load(f)
        return data.get("count", 0), data.get("packages", [])
    except Exception as e:
        print(f"apt status read failed: {e}", flush=True)
        return 0, []


def update_compose_stacks():
    """Pull + redeploy each COMPOSE_STACKS stack. Returns (ok, msg)."""
    done = []
    for path in COMPOSE_STACKS:
        name = os.path.basename(path.rstrip("/"))
        base = ["docker", "compose", "-p", name, "--project-directory", path,
                "-f", f"{path}/docker-compose.yml"]
        steps = ((["pull"], 1800), (["up", "-d"], 600))
        if os.environ.get("PT_TOKEN"):
            base = ["python", "/app/portainer_stacks.py"]
            steps = ((["redeploy", name], 2400),)
        for args, timeout in steps:
            try:
                r = subprocess.run(base + args, capture_output=True, text=True, timeout=timeout)
            except Exception as e:
                return False, f"Stack {name}: FAILED ({' '.join(args)}) - {e}"
            if r.returncode != 0:
                tail = (r.stderr or r.stdout).strip().splitlines()
                detail = tail[-1] if tail else f"exit {r.returncode}"
                return False, f"Stack {name}: FAILED ({' '.join(args)}) - {detail}"
        done.append(name)
    if not done:
        return True, "Compose stacks: none configured"
    return True, f"Compose stacks updated: {', '.join(done)}"


async def is_approver(interaction: discord.Interaction) -> bool:
    """True if the clicker is allowlisted; otherwise tell them privately and log it."""
    user = interaction.user
    if user.id in APPROVER_IDS:
        return True
    print(f"rejected button press from {user} (id={user.id})", flush=True)
    await interaction.response.send_message(
        "You are not allowed to approve or deny updates on this server.", ephemeral=True
    )
    return False


class UpdateView(discord.ui.View):
    def __init__(self, container_updates, os_count, os_packages):
        super().__init__(timeout=None)
        self.container_updates = container_updates
        self.os_count = os_count
        self.os_packages = os_packages

    @discord.ui.button(label="Approve", style=discord.ButtonStyle.success, custom_id="update_approve")
    async def approve(self, interaction: discord.Interaction, button: discord.ui.Button):
        if not await is_approver(interaction):
            return
        await interaction.response.defer()
        for child in self.children:
            child.disabled = True
        embed = interaction.message.embeds[0]
        embed.color = 0x00FF00
        embed.set_footer(text=f"Approved by {interaction.user.display_name} — running now...")
        await interaction.message.edit(embed=embed, view=self)

        results = []
        containers_ok = True
        loop = asyncio.get_event_loop()

        if self.container_updates:
            # Block until Watchtower has really finished. apt may upgrade
            # docker-ce, which restarts dockerd; doing that mid-update leaves
            # containers removed but never recreated.
            try:
                req = urllib.request.Request(
                    WATCHTOWER_URL, method="POST",
                    headers={"Authorization": f"Bearer {WATCHTOWER_TOKEN}"},
                )
                await loop.run_in_executor(
                    None, lambda: urllib.request.urlopen(req, timeout=WATCHTOWER_TIMEOUT)
                )
                results.append(f"Containers: updated {len(self.container_updates)} image(s) via Watchtower")
            except Exception as e:
                containers_ok = False
                results.append(f"Containers: FAILED — {e}")

            if containers_ok:
                ok, msg = await loop.run_in_executor(None, update_compose_stacks)
                containers_ok = ok
                results.append(msg)

        if self.os_count and not containers_ok:
            results.append(
                "OS packages: SKIPPED — container updates did not finish cleanly, and apt "
                "can restart Docker. Check the containers, then approve again."
            )
        elif self.os_count:
            open(APPLY_TRIGGER, "w").close()
            waited = 0
            status = "unknown"
            while waited < 600:
                await asyncio.sleep(10)
                waited += 10
                if os.path.exists(APPLY_RESULT):
                    try:
                        with open(APPLY_RESULT) as f:
                            r = json.load(f)
                        if r.get("status") in ("success", "failed"):
                            status = r.get("status")
                            break
                    except Exception:
                        pass
            results.append(f"OS packages: apt-get upgrade -> {status}")

        embed.set_footer(text=f"Approved by {interaction.user.display_name}")
        embed.add_field(name="Result", value="\n".join(results) or "Nothing to do", inline=False)
        await interaction.message.edit(embed=embed, view=self)

    @discord.ui.button(label="Deny", style=discord.ButtonStyle.danger, custom_id="update_deny")
    async def deny(self, interaction: discord.Interaction, button: discord.ui.Button):
        if not await is_approver(interaction):
            return
        for child in self.children:
            child.disabled = True
        embed = interaction.message.embeds[0]
        embed.color = 0xFF003C
        embed.set_footer(text=f"Denied by {interaction.user.display_name} — will ask again in {SNOOZE_HOURS}h")
        await interaction.response.edit_message(embed=embed, view=self)

        state = load_state()
        state["snoozed_until"] = datetime.now(timezone.utc).timestamp() + SNOOZE_HOURS * 3600
        save_state(state)


@tasks.loop(hours=CHECK_INTERVAL_HOURS)
async def check_updates():
    print("check_updates: starting", flush=True)
    state = load_state()
    now = datetime.now(timezone.utc).timestamp()

    if now < state.get("snoozed_until", 0):
        print("snoozed, skipping check", flush=True)
        return

    since = state.get("last_diun_check", 0) or (now - CHECK_INTERVAL_HOURS * 3600)
    print(f"check_updates: fetching diun logs since {since}", flush=True)
    container_updates = await get_container_updates(since)
    print(f"check_updates: container_updates={container_updates}", flush=True)
    os_count, os_packages = get_os_updates()
    print(f"check_updates: os_count={os_count}", flush=True)

    state["last_diun_check"] = now
    save_state(state)

    if not container_updates and not os_count:
        print("no updates pending", flush=True)
        return

    channel = discord.utils.get(client.get_all_channels(), name=CHANNEL_NAME)
    if channel is None:
        print(f"channel #{CHANNEL_NAME} not found", flush=True)
        return

    fields = []
    if container_updates:
        fields.append({
            "name": f"Container Updates ({len(container_updates)})",
            "value": "\n".join(f"- {i}" for i in container_updates[:15]) or "none",
        })
    if os_count:
        pkg_preview = ", ".join(os_packages[:10])
        if len(os_packages) > 10:
            pkg_preview += f", +{len(os_packages) - 10} more"
        fields.append({
            "name": f"OS Package Updates ({os_count})",
            "value": pkg_preview,
        })

    embed = discord.Embed(
        title="Updates Available — Approve to Apply",
        color=0xF6F000,
        timestamp=datetime.now(timezone.utc),
    )
    for f in fields:
        embed.add_field(name=f["name"], value=f["value"][:1024], inline=False)

    view = UpdateView(container_updates, os_count, os_packages)
    await channel.send(embed=embed, view=view)


async def report_orphaned_apply():
    """If the container/daemon restarted mid-poll (e.g. docker-ce itself got
    upgraded), the approve() handler's wait loop never got to report back.
    Catch that on startup and post the result now instead of losing it."""
    if not os.path.exists(APPLY_RESULT):
        return
    try:
        with open(APPLY_RESULT) as f:
            result = json.load(f)
    except Exception:
        return

    finished_at = result.get("finished_at")
    if not finished_at or result.get("status") == "running":
        return

    state = load_state()
    if state.get("last_reported_apply") == finished_at:
        return  # already reported this one

    channel = discord.utils.get(client.get_all_channels(), name=CHANNEL_NAME)
    if channel is None:
        return

    status = result.get("status", "unknown")
    color = 0x00FF00 if status == "success" else 0xFF003C
    embed = discord.Embed(
        title="Update Result (recovered after restart)",
        description=f"apt-get upgrade finished with status **{status}** while the bot was restarting — likely the Docker daemon bounced as part of the upgrade itself.",
        color=color,
    )
    await channel.send(embed=embed)

    state["last_reported_apply"] = finished_at
    save_state(state)


@client.event
async def on_ready():
    if not APPROVER_IDS:
        print("WARNING: APPROVER_IDS is empty - nobody can approve updates", flush=True)
    else:
        print(f"approvers: {sorted(APPROVER_IDS)}", flush=True)
    print(f"Logged in as {client.user}", flush=True)
    await report_orphaned_apply()
    print(f"on_ready: check_updates.is_running()={check_updates.is_running()}", flush=True)
    if not check_updates.is_running():
        check_updates.start()
        print("on_ready: check_updates.start() called", flush=True)


if __name__ == "__main__":
    client.run(BOT_TOKEN)
