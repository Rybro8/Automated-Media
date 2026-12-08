# NAS Server Analysis — <NAS_LAN_IP>

**Date:** 2026-09-14
**Access:** SSH key `~/.ssh/id_ed25519`, user `nas` (view-only — no passwordless sudo)
**Host alias:** `nas` (defined in `~/.ssh/config`)

## 1. Identity & OS

| Field | Value |
|---|---|
| Hostname | `nas` |
| OS | Ubuntu 26.04.1 LTS (Resolute Raccoon) |
| Kernel | 7.0.0-30-generic (x86_64) |
| Uptime | 16 days, 23h (load avg 1.97 / 2.24 / 2.15) |
| Timezone | Etc/UTC, clock synchronized |
| Pending package updates | 7 |

## 2. Hardware

| Component | Detail |
|---|---|
| CPU | 2× Intel Xeon E5-2670 @ 2.60GHz (dual socket, 16 cores / 32 threads total) |
| RAM | 121 GiB total (4.6 GiB used, 117 GiB in buff/cache — healthy) |
| Swap | 8 GiB (901 MiB used) |
| Boot/OS disk | `sda` — 476.9 GB SATA SSD (partitioned: `/boot/efi` 1G, `/` 475.9G) |
| Data disks | `sdb` + `sdc` — 2× Seagate ST8000DM004-2CX1/2U91, 8TB each (SATA) |
| Data array | `md127` — mdadm **RAID1**, 7.3 TB usable, mounted at `/mnt/data` |

**RAID health:** `[UU]` — both members active and in sync. No degraded state.

## 3. Storage Usage

| Mount | Size | Used | Avail | Use% |
|---|---|---|---|---|
| `/` (sda2) | 468G | 29G | 416G | 7% |
| `/mnt/data` (md127, RAID1) | 7.3T | 906G | 6.0T | 13% |
| `/boot/efi` | 1.1G | 6.4M | 1.1G | 1% |

Breakdown of `/mnt/data`:
- `media/` — 836G
- `downloads/` — 70G

Plenty of headroom on both the OS disk and the data array.

## 4. Network

- **LAN:** `enp2s0` — static `<NAS_LAN_IP>/24`, gateway `<ROUTER_IP>` (this is the primary LAN NIC; `eno1` is present but down/unused).
- **Tailscale (VPN mesh):** `tailscale0` — `<NAS_TAILSCALE_IP>`, node advertises as an **exit node**. Other tailnet peers omitted.
  - ⚠️ Tailscale reports a health warning: *"Subnet routing is enabled, but IP forwarding is disabled."* — if subnet routes are meant to be advertised through this node, IP forwarding needs enabling (`net.ipv4.ip_forward=1` / `net.ipv6.conf.all.forwarding=1`), otherwise routed traffic will silently fail.
- **Docker networking:** default bridge (`docker0`, 172.17.0.0/16) plus 4 custom bridge networks (`br-4e769bc24331`, `br-a19bf46aeb7e`, `br-abb93d448c9b`, `br-c99520546b3a` — this last one is down/unused) and ~19 active `veth` pairs, consistent with the ~21 running containers.

## 5. Services / Docker Stack

Docker Engine is running with **21 containers**, all `Up`. This is a self-hosted media/automation ("*arr") stack:

| Container | Image | Port(s) | Role |
|---|---|---|---|
| jellyfin | linuxserver/jellyfin | 8096 | Media server |
| seerr | ghcr.io/seerr-team/seerr | 5055 | Media request UI (Jellyseerr/Overseerr fork) |
| radarr | linuxserver/radarr | 7878 | Movie collection manager |
| sonarr | linuxserver/sonarr | 8989 | TV collection manager |
| lidarr | linuxserver/lidarr | 8686 | Music collection manager |
| bazarr | linuxserver/bazarr | 6767 | Subtitle manager |
| prowlarr | linuxserver/prowlarr | 9696 | Indexer manager (feeds *arr apps) |
| flaresolverr | flaresolverr/flaresolverr | 8191 | Cloudflare-bypass proxy for indexers |
| qbittorrent | linuxserver/qbittorrent | (none published — routed through gluetun) | Torrent client |
| gluetun | qmcgaw/gluetun | 8080 (+ internal 1080/8388/8888) | VPN gateway container (**Mullvad**, WireGuard, US servers) — routes qBittorrent's traffic |
| portainer | portainer/portainer-ce | 8000, 9443 | Docker management UI |
| homepage | gethomepage/homepage | 3000 | Dashboard/landing page |
| scrutiny | analogj/scrutiny | 8086, 8081 | S.M.A.R.T. disk health monitoring |
| watchtower | containrrr/watchtower | 8012 | Auto-updates container images |
| diun | crazymax/diun | — | Docker image update notifier |
| cloudflared (zealous_ardinghelli) | cloudflare/cloudflared | — | Cloudflare Tunnel (has its own compose file at `~/cloudflared/docker-compose.yml`) |
| mdstat-api | python:3-alpine | 8010 | Custom script — likely exposes `/proc/mdstat` (RAID status) via API |
| qbt-stats-api | python:3-alpine | 8011 | Custom script — qBittorrent stats API |
| qbt-seed-watcher | python:3-alpine | — | Custom script — seed ratio/cleanup watcher |
| storage-watcher | python:3-alpine | — | Custom script — storage monitoring |
| weekly-report | python:3-alpine | — | Custom script — scheduled reporting |
| update-bot | python:3-alpine | — | Custom script — update automation |

The five `python:3-alpine` "custom script" containers appear to be a small homegrown automation layer around the media stack (stats APIs + watchers + reporting). No source was inspected (out of scope for a view-only pass) — names are inferred from container naming alone.

Other locally-run (non-Docker) services: `sshd` (22), and `systemd-resolved` (127.0.0.53/127.0.0.54, DNS stub).

## 6. Security Posture Observations

| Area | Finding |
|---|---|
| SSH auth | ✅ Hardened via `/etc/ssh/sshd_config.d/10-hardening.conf`: `PasswordAuthentication no`, `PubkeyAuthentication yes`, `PermitRootLogin prohibit-password`, `KbdInteractiveAuthentication no`. Key-only login enforced. |
| SSH exposure | ⚠️ `sshd` listens on `0.0.0.0:22` (all interfaces), not just Tailscale — reachable from the LAN directly. Combined with key-only auth this is low risk, but confirm the router isn't also port-forwarding 22 to the WAN. |
| sudo | The `nas` account is in the `sudo` group but has **no passwordless sudo** — every privileged command prompted for a password during this session, confirming it behaves as intended "view-only" access for automated/remote use. |
| docker group membership | ⚠️ `nas` is also in the `docker` group. This is effectively root-equivalent (anyone in `docker` can mount the host filesystem via a container), so "view-only" is only true as long as this key is only ever used for read-only inspection — the account itself could self-escalate to root via `docker run -v /:/host ...`. Worth knowing if this key/account is ever shared more broadly. |
| Firewall (ufw) | Could not confirm — requires root, and no passwordless sudo was available to check `ufw status`. Recommend verifying a host firewall is active given the number of services bound to `0.0.0.0`. |
| fail2ban | **Inactive.** With SSH and ~10 web UIs exposed on the LAN (and possibly beyond), consider enabling fail2ban or equivalent for brute-force protection, at least for any service reachable outside the LAN. |
| Pending updates | 7 packages have available upgrades — nothing urgent flagged by name, but worth a routine `apt upgrade`. |
| Remote access | Tailscale (WireGuard-based mesh VPN) is the primary remote-access path, plus a Cloudflare Tunnel (`cloudflared`) for what is presumably public-facing access to specific services (e.g., seerr/jellyfin) without opening router ports. |

## 7. Summary

This is a healthy, well-maintained home media server: 32-thread Xeon dual-socket host, 121GB RAM, RAID1-protected 7.3TB media array (13% used, no degradation), running a full Servarr stack (Sonarr/Radarr/Lidarr/Prowlarr/Bazarr) in front of Jellyfin, with qBittorrent routed through a dedicated VPN container (gluetun → Mullvad WireGuard), Portainer for container management, Scrutiny for disk health, and a homegrown Python-based monitoring/reporting layer. Remote access is via Tailscale (with this node acting as an exit node) and a Cloudflare Tunnel. SSH is properly hardened to key-only auth. The main gaps worth a look: confirm host firewall status, consider enabling fail2ban, and resolve the Tailscale IP-forwarding warning if subnet routing is actually needed.
