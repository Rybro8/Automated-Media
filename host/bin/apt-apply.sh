#!/bin/bash
# Applies the updates approved in Discord. Started by apt-apply.path when update-bot
# creates apply_trigger. In this order, so apt can't restart Docker mid-update:
#   1. Watchtower updates the containers   2. Watchtower itself and the VPN stack are
#   redeployed with new images   3. apt-get upgrade
#
# The bot has no access to Docker, Portainer or Watchtower. It can only ask for this
# fixed list of steps; the tokens are in root-only /etc/nas-stack/updater.env.
#
# Runs as root but reports into a folder the bot can write to, so nothing in there is
# trusted: the trigger is read without following links and only checked for a request id
# and two flags, and results are created fresh (O_EXCL|O_NOFOLLOW) and renamed into place.
# The full apt log is root-owned /var/log/apt-apply.log.
set -uo pipefail
umask 077
DATA_DIR=/home/nas/appdata/update-bot/data
STACKS=/home/nas/stacks
CONF=/etc/nas-stack/updater.env
LIB=/usr/local/lib/nas-stack/portainer_stacks.py
LOG=/var/log/apt-apply.log
WORK=$(mktemp -d) || exit 1
trap 'rm -rf -- "$WORK"' EXIT

# --- read the request: prints "<id> <containers 0|1> <os 0|1>". Anything that isn't
# exactly what the bot writes does nothing.
REQUEST=$(python3 -I - "$DATA_DIR/apply_trigger" <<'PY'
import json, os, re, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    r = json.loads(os.read(fd, 1000)) if stat.S_ISREG(os.fstat(fd).st_mode) else {}
    if re.fullmatch(r"[0-9a-f]{8,64}", str(r["id"])):
        print(r["id"], int(r["containers"] is True), int(r["os"] is True))
except (OSError, ValueError, KeyError, TypeError, AttributeError):
    pass
PY
)
read -r ID WANT_CONTAINERS WANT_OS <<< "$REQUEST"
rm -rf -- "$DATA_DIR/apply_trigger"
if [ -e "$DATA_DIR/apply_trigger" ] || [ -L "$DATA_DIR/apply_trigger" ]; then
  echo "can't remove $DATA_DIR/apply_trigger" >&2; exit 1
fi

# publish <running|done>: writes apply_result.json from the steps recorded so far
publish() {
  python3 -I - "$DATA_DIR" "$ID" "$1" "$WORK/steps" <<'PY'
import datetime, json, os, secrets, sys
d, rid, phase, steps_file = sys.argv[1:5]
steps = []
if os.path.exists(steps_file):
    with open(steps_file, encoding="utf-8", errors="replace") as f:
        for line in f:
            name, ok, detail = line.rstrip("\n").split("\t", 2)
            steps.append({"name": name, "ok": ok == "1", "detail": detail[:300]})
now = datetime.datetime.now().astimezone().isoformat()
status = "running" if phase == "running" else "success" if all(s["ok"] for s in steps) else "failed"
data = json.dumps({"id": rid, "status": status, "steps": steps,
                   "started_at" if phase == "running" else "finished_at": now}).encode()
dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp = f".apply_result.{secrets.token_hex(8)}"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dfd)
with os.fdopen(fd, "wb") as f:
    f.write(data)
    os.fchmod(f.fileno(), 0o644)
os.rename(tmp, "apply_result.json", src_dir_fd=dfd, dst_dir_fd=dfd)
PY
}
record() { # record <name> <1|0> <detail>
  printf '%s\t%s\t%s\n' "$1" "$2" "$(printf '%s' "$3" | tr -c '[:print:]' ' ')" >> "$WORK/steps"
}
setting() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | head -1; }

update_containers() {
  local url token code detail
  url=$(setting WATCHTOWER_URL); token=$(setting WATCHTOWER_TOKEN)
  if [ -z "$url" ] || [ -z "$token" ]; then
    record Containers 0 "no Watchtower settings in $CONF; re-run install.sh"; return 1
  fi
  # the token goes in on stdin, so it never shows in the process list
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
    curl -sS --config - --max-time 3600 -X POST -o "$WORK/watchtower" -w '%{http_code}' "$url" 2>> "$LOG")
  detail=$(python3 -I - "$WORK/watchtower" <<'PY'
import json, sys
try:
    s = json.load(open(sys.argv[1]))["summary"]
    print("%d updated, %d failed" % (s["updated"], s["failed"]))
    sys.exit(1 if s["failed"] else 0)
except (OSError, ValueError, KeyError, TypeError):
    print("Watchtower run finished")
PY
); local failed=$?
  if [ "$code" != 200 ]; then record Containers 0 "Watchtower answered HTTP ${code:-none}"; return 1; fi
  if [ "$failed" != 0 ]; then record Containers 0 "$detail"; return 1; fi
  record Containers 1 "$detail"
}

# update_stack <stack> <label>: for what Watchtower must not touch: itself (it would cut off
# the request it's answering) and gluetun + qbittorrent (they share a network namespace).
update_stack() {
  local dir=$STACKS/$1 token url out
  [ -f "$dir/docker-compose.yml" ] || return 0
  token=$(setting PORTAINER_TOKEN); url=$(setting PORTAINER_URL)
  if [ -n "$token" ]; then     # Portainer owns the stacks: this keeps edits made there
    for _ in $(seq 1 60); do   # Watchtower may have just updated Portainer itself
      curl -sk -o /dev/null --max-time 5 "$url/api/system/status" && break; sleep 2
    done
    out=$(PT_URL=$url PT_TOKEN=$token PT_CERT=$(setting PORTAINER_CERT) \
      timeout 2400 python3 -I "$LIB" redeploy "$1" 2>&1)
  else
    out=$( { docker compose -p "$1" --project-directory "$dir" -f "$dir/docker-compose.yml" pull -q &&
             docker compose -p "$1" --project-directory "$dir" -f "$dir/docker-compose.yml" up -d; } 2>&1)
  fi
  if [ $? != 0 ]; then
    printf '%s\n' "$out" >> "$LOG"
    record "$2" 0 "$(printf '%s\n' "$out" | tail -1)"; return 1
  fi
  record "$2" 1 "up to date"
}

upgrade_os() {
  local sock_before sock_after id
  sock_before=$(stat -Lc %i /run/docker.sock 2>/dev/null || echo none)
  # keep your own version of changed config files instead of stopping at a question
  if DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
       -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y >> "$LOG" 2>&1
  then record "OS packages" 1 "apt-get upgrade finished"
  else record "OS packages" 0 "apt-get upgrade failed, see $LOG"; fi

  # A docker-ce upgrade recreates /run/docker.sock. With live-restore the containers keep
  # running, but those that bind-mount the socket hold the old, dead one: restart them.
  sock_after=$(stat -Lc %i /run/docker.sock 2>/dev/null || echo none)
  if [ "$sock_before" != "$sock_after" ]; then
    {
      echo "docker.sock changed; restarting the containers that mount it"
      for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
      for id in $(docker ps -q); do
        docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$id" | grep -Eq '(^| )(/var)?/run/docker\.sock ' &&
          docker restart "$id"
      done
    } >> "$LOG" 2>&1
  fi
  systemctl start --no-block apt-check.service 2>/dev/null   # refresh the pending list
}

sleep 2   # caps how often a misbehaving bot can start this
if [ -z "$ID" ]; then echo "ignored a request the bot didn't write" >&2; exit 0; fi
: > "$LOG"
publish running
ok=1
if [ "$WANT_CONTAINERS" = 1 ]; then update_containers && update_stack updates Watchtower && update_stack pirate "VPN stack" || ok=0; fi
if [ "$WANT_OS" = 1 ]; then
  if [ "$ok" = 1 ]; then upgrade_os
  else record "OS packages" 0 "skipped: the container updates failed, and apt can restart Docker"; fi
fi
publish done
