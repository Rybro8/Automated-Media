# Home NAS: Docker media + automation stack

Configuration needed to rebuild my home NAS from a fresh Ubuntu install: compose
stacks, the small Python services, Homepage dashboard config and host-level
update/backup units. **No secrets are included.** Every stack that needs them has a
`.env.example` listing the variable names.

## Hardware / base
- Ubuntu Server 26.04 LTS, dual Xeon E5-2670, 128 GB RAM
- OS on a SATA SSD; data on 2× 8 TB in **mdadm RAID1** mounted at `/mnt/data`
- Docker CE with `live-restore: true` (`config/docker/daemon.json`)
- Remote access via Tailscale; public services only through a Cloudflare Tunnel (no open ports)

## Quick start (installer)
On a fresh Ubuntu/Debian machine or VM:

```sh
git clone <this repo> nas && cd nas
sudo ./install.sh
```

The installer:
1. Asks which parts you want: media server, *arr apps, VPN + torrent client, dashboard,
   Portainer, update control, storage monitors, Scrutiny, weekly report, Cloudflare Tunnel,
   power-loss alert.
2. Installs whatever is missing, and only what the parts you picked need:
   - **Base packages:** `curl`, `ca-certificates`, `gnupg`, `python3`, `openssl`, `iproute2`, `git`.
   - **Docker CE and the compose v2 plugin.** If Docker came from the distro package without
     compose, it adds the right package or Docker's official plugin binary.
   - **Kernel modules:** `tun` for the VPN container and `md_mod` for the RAID monitor, both
     loaded at boot. If either isn't available (e.g. a container without TUN), it tells you what
     to change or skips that one service.
   - **Tailscale (optional),** including the login step.
3. Asks for time zone, folders and IPs, with detected defaults. Then it enables Docker's `live-restore`.
4. Asks for each external token only if you picked the part that needs it, with
   step-by-step instructions on where to get it: VPN WireGuard key, Discord webhooks,
   Discord bot token and your user ID, Cloudflare Tunnel token. Input is checked as you go.
5. Starts the apps, then **reads the API keys Sonarr/Radarr/Lidarr/Prowlarr/Bazarr
   generate on first start**, and walks you through the ones that need a click
   (Jellyfin's key and Seerr's sign-in; Seerr's own key is read for you). You pick the
   qBittorrent username and password and the installer writes them into qBittorrent's config (stored hashed, as qBittorrent does), then checks
   that you can log in with them. You don't need the temporary password from the logs.
6. Writes every `.env` (mode `600`), starts the dashboard and automation, and installs
   the host units (apt approval, power-loss alert). Portainer's admin password is set
   before it first starts, so there's no unclaimed setup page that anyone on the LAN
   could take over (it controls the Docker socket).

Re-run it any time to add parts or change a key. Existing values are kept unless you
type a new one. App settings (Sonarr, Radarr, Prowlarr, Jellyfin…) stay in your app config
folder. Homepage and Diun files you've changed are kept, with the installer's version saved
next to them as `.new`. Compose files and helper scripts you changed are replaced, with a
dated `.bak-` copy next to them. `./install.sh --render-only /tmp/out` writes the templated files
without touching Docker or the system, so you can check what it would do first.

The installer doesn't partition disks. On a real NAS, create and mount your
data disk/RAID at `/mnt/data` (or the path you give it) first. On a test VM it
just uses a folder.

## Layout
```
stacks/          one folder per compose project (lives in ~/stacks/<name> on the box)
  arr/           sonarr, radarr, lidarr, bazarr, prowlarr, flaresolverr
  media/         jellyfin, seerr
  pirate/        gluetun (WireGuard VPN) + qbittorrent routed through it
  homepage/      Homepage dashboard
  socket-proxy/  two read-only Docker socket proxies (see docs/docker-socket-proxy-*)
  updates/       watchtower (rolling restarts, VPN stack excluded) + diun
  automation/    the homegrown Python services below + Discord update-bot
  cloudflared/   Cloudflare Tunnel
  portainer/     Portainer CE (Docker web UI, https :9443; admin password pre-set)
  scrutiny/      Scrutiny S.M.A.R.T. disk health (:8081)
services/        source for the automation containers (python:3-alpine, mounted read-only)
config/          Homepage YAML, Diun config, Docker daemon.json
host/            apt check/apply bot (systemd path+timer), power-status check, backup units
install.sh       interactive installer (see Quick start)
docs/            server analysis, socket-proxy change log
```

## Manual install
What the installer does, by hand:

1. Install Ubuntu, create the RAID1 array, mount at `/mnt/data`, install Docker CE.
   Copy `config/docker/daemon.json` to `/etc/docker/` and restart docker.
2. Clone this repo to `~/nas` and copy `stacks/*` to `~/stacks/` (the `automation`
   and `cloudflared` compose paths expect `~/appdata/automation` and `~/cloudflared`;
   adjust or symlink).
3. Copy `services/<name>/*.py` to `~/appdata/<name>/` and `config/homepage/*` to
   `~/appdata/homemanager/`, `config/diun/diun.yml` to `~/appdata/diun/`.
4. Create the `.env` files (see [Configuration & secrets](#configuration--secrets)).
5. Replace the host-specific placeholders (`grep -rn '<[A-Z_]*>' .`):
   | Placeholder | Meaning |
   |---|---|
   | `<NAS_LAN_IP>` | the NAS's LAN address |
   | `<NAS_TAILSCALE_IP>` | its Tailscale address |
   | `<ROUTER_IP>` | LAN gateway |
   | `jellyfin.example.com` | your public Jellyfin hostname (Cloudflare Tunnel) |
6. Bring stacks up in order: `socket-proxy`, `pirate`, `arr`, `media`, `homepage`,
   `automation`, `updates`, `cloudflared`, `scrutiny`, `portainer` (`docker compose up -d` in each).
   Before starting `portainer`, put its admin password in `~/stacks/portainer/admin_password`
   (mode `600`). It's set on first start, so the open setup page never appears on the LAN.
7. Host units: copy `host/bin/apt-*.sh` to `/usr/local/bin/` (root-owned, 755) and the
   `apt-*` units to `/etc/systemd/system/`, set `DATA_DIR`/`OUT_DIR` and the `.path` unit to
   your `~/appdata/update-bot/data`, then `systemctl enable --now apt-check.timer apt-apply.path`.
   Copy `power-status.service`, its `power-status.service.d/`
   drop-in and `host/bin/power-status-check.sh` into place, then enable it.
   `nas-backup.service` runs `/usr/local/sbin/nas-backup.sh`, a short restic wrapper you
   write for your own backup target.

## Design choices
- **Portainer owns the running stacks, this repo can rebuild them:** the installer starts
  Portainer first and creates every other stack through its API, so you can edit, stop and
  redeploy them there. `~/stacks/<name>` keeps a copy of what was deployed. If you changed a
  stack in Portainer, re-running the installer asks before replacing it. Without Portainer
  the installer uses plain `docker compose`.
- **Updates only on approval:** Watchtower has no schedule. The Discord update-bot
  asks first, waits for container updates to finish, and only then lets the
  apt check/apply units run. That way a docker-ce upgrade never restarts dockerd
  mid-update. Watchtower restarts containers one at a time, and the VPN stack
  is excluded from it.
- **No raw Docker socket for read-only consumers:** Homepage, Diun and the
  weekly report go through read-only socket proxies. Only tools that must change
  containers (watchtower, update-bot, portainer) mount the real socket.
- **Internal APIs stay off the LAN:** the RAID-status and torrent-stats APIs (8010, 8011)
  and Watchtower's update API (8012) listen only on the Docker bridge (`172.17.0.1`).
  The dashboard and bot can reach them; other machines on your network can't.
- **Scrutiny has no login:** anyone on the same network as the NAS can open port 8081 and
  see disk models, serial numbers and health. That's accepted here for a trusted home
  network. Keep guests and untrusted devices on a guest network that can't reach the NAS,
  and don't forward the port or add it to the Cloudflare Tunnel. The container also has
  direct access to the disks.
- **Root never writes through links in user-owned folders:** `apt-check.sh` and
  `apt-apply.sh` run as root but report into the bot's folder. They create files with
  `O_NOFOLLOW`/`O_EXCL` through a directory handle, so a planted symlink can't redirect
  the write.
- **`apt-apply.sh` restarts socket consumers** if a docker-ce upgrade replaced
  the socket. With `live-restore` the containers would otherwise keep a dead socket.

## Configuration & secrets
Everything a running stack needs is here except the values that are unique to
each install: passwords, API keys, tokens and webhooks. Those go in a `.env` file
next to each `docker-compose.yml`. Compose reads it automatically and fills in the
`${VARIABLE}` references in the compose file. The installer hands the same values to
Portainer, where they show under the stack's environment variables.
Required variables use `${VAR:?…}`, so a missing one stops `docker compose up`
with a clear message instead of starting half-configured.

Each stack that needs secrets ships a **`.env.example`** with every variable name and
an empty value:

```sh
cd ~/stacks/updates
cp .env.example .env    # then fill in the values
chmod 600 .env          # readable only by you
docker compose up -d
```

| Stack | What goes in `.env` |
|---|---|
| `automation` | qBittorrent login, Seerr API key, Discord bot token + webhooks, Watchtower API token, approver Discord user IDs |
| `homepage` | API keys for the dashboard widgets (Jellyfin, Seerr, *arr apps, qBittorrent) |
| `pirate` | your VPN provider's WireGuard private key and address |
| `updates` | Watchtower HTTP API token (same value as in `automation`), Diun Discord webhook |
| `cloudflared` | your Cloudflare Tunnel token |

Most of these values come from the apps themselves on first start. Each *arr app
has its API key under Settings → General. Jellyfin's is made in Jellyfin: Dashboard → API Keys.
Seerr shows two: Settings → General is Seerr's own (the one to use for `SEERR_KEY`), while the
one under Settings → Jellyfin is Jellyfin's key, which Seerr fills in itself. Discord webhooks and the
bot token come from your server and the Discord developer portal.

The host-level power-loss alert works the same way. Put
`POWER_STATUS_WEBHOOK=<your Discord webhook>` in `/etc/power-status.env`
(`root:root`, mode `600`); the systemd drop-in loads it.

`.gitignore` blocks `.env` files, so real values can't be committed by accident.
App databases and media aren't in the repo because the apps create them on first run.
