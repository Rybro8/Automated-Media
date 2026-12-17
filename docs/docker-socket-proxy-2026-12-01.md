# Docker socket proxy + stale-socket fix — 2026-12-01

> **Superseded 2026-12-17.** "GET only" wasn't enough: container details include every
> environment variable, so homepage, diun and weekly-report could read all passwords. Both
> proxies are now `services/docker-filter`, and update-bot no longer has the socket.

## Problem
Homepage widgets errored with `connect ECONNREFUSED /var/run/docker.sock`.
The approved apt upgrade on 2026-11-29 23:33 UTC (apt-apply.sh) upgraded docker-ce,
which recreated `/run/docker.sock`. Because `live-restore: true` keeps containers
running across daemon restarts, every container that bind-mounts the socket kept
the old, dead socket: homepage, diun (silently reported "No image found" every run),
weekly-report, update-bot, watchtower, portainer.

## Changes
- New stack `~/stacks/socket-proxy` (lscr.io/linuxserver/socket-proxy), two instances,
  no published ports, each on its own `internal: true` network, read-only rootfs,
  all caps dropped, no-new-privileges. Healthcheck pings the daemon and kills
  haproxy on failure, so the restart policy re-mounts a fresh socket.
  - `socket-proxy` (GET only: containers, images) → homepage, diun
  - `socket-proxy-logs` (GET only: containers, logs) → weekly-report
- homepage, diun, weekly-report no longer mount the raw socket (raw socket = root on host).
  - homepage: `~/appdata/homemanager/docker.yaml` → `host: socket-proxy, port: 2375`
  - diun: `DIUN_PROVIDERS_DOCKER_ENDPOINT=tcp://socket-proxy:2375`
  - weekly-report: `DOCKER_HOST=tcp://socket-proxy-logs:2375`, now on `automation_default` + `socket-proxy-logs` instead of the default bridge
- watchtower, update-bot, portainer keep the raw socket (they need write access;
  a proxy would not meaningfully reduce what they can do).
- `/usr/local/bin/apt-apply.sh` (installed 2026-12-02 00:16 UTC): after apt, if the
  socket inode changed, restart every running container that mounts `/var/run/docker.sock`.
- Backups: `*.pre-socket-proxy-2026-12-01` next to each edited compose file;
  homepage's docker.yaml backup is `~/stacks/homepage/homemanager-docker.yaml.pre-socket-proxy-2026-12-01`.

## Known leftovers
- Watchtower's API (token-protected) is published only on the docker0 bridge (172.17.0.1:8012); update-bot calls it there.
