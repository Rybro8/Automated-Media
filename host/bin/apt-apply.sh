#!/bin/bash
# Runs the bot-approved `apt-get upgrade` (started by apt-apply.path when
# update-bot creates apply_trigger).
#
# Runs as root but reports into a directory owned by the unprivileged nas user,
# so every file written there is created fresh with O_EXCL|O_NOFOLLOW through
# the open descriptor and then renamed into place. A symlink planted in that
# directory therefore cannot redirect root's writes to another file. The full
# apt log is kept in root-owned /var/log/apt-apply.log; a copy is published for
# the bot.
set -uo pipefail
DATA_DIR=/home/nas/appdata/update-bot/data
LOG=/var/log/apt-apply.log

# publish NAME < content  - atomically (re)place DATA_DIR/NAME, mode 644.
# The code is passed with -c so stdin stays free for the content.
PUBLISH_PY='
import os, secrets, sys
d, name = sys.argv[1], sys.argv[2]
data = sys.stdin.buffer.read()
dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp = f".{name}.{secrets.token_hex(8)}"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dfd)
try:
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]
    os.fchmod(fd, 0o644)
finally:
    os.close(fd)
os.rename(tmp, name, src_dir_fd=dfd, dst_dir_fd=dfd)
os.close(dfd)
'
publish() {
  python3 -c "$PUBLISH_PY" "$DATA_DIR" "$1"
}

rm -f -- "$DATA_DIR/apply_trigger"
# Remember the Docker socket; a docker-ce upgrade recreates it (see the end).
SOCK_INODE_BEFORE=$(stat -Lc %i /run/docker.sock 2>/dev/null || echo none)
printf '{"status": "running", "started_at": "%s"}\n' "$(date -Iseconds)" | publish apply_result.json

DEBIAN_FRONTEND=noninteractive apt-get upgrade -y > "$LOG" 2>&1
EXIT_CODE=$?

publish apply_output.log < "$LOG"

python3 - "$EXIT_CODE" "$LOG" <<'PY' | publish apply_result.json
import datetime, json, sys
exit_code = int(sys.argv[1])
with open(sys.argv[2], errors="replace") as f:
    tail = "".join(f.readlines()[-30:])
print(json.dumps({
    "status": "success" if exit_code == 0 else "failed",
    "finished_at": datetime.datetime.now().astimezone().isoformat(),
    "exit_code": exit_code,
    "output_tail": tail,
}))
PY

# A docker-ce upgrade recreates /run/docker.sock. With live-restore the
# containers keep running, but any that bind-mount the socket still hold the
# old, dead one (2026-11-29: homepage/diun/update-bot/watchtower/portainer all
# lost Docker access). Restart exactly those so they pick up the new socket.
# Runs after apply_result.json is published, and waits so update-bot (which
# polls every 10s) records the result before it is restarted itself.
SOCK_INODE_AFTER=$(stat -Lc %i /run/docker.sock 2>/dev/null || echo none)
if [ "$SOCK_INODE_BEFORE" != "$SOCK_INODE_AFTER" ]; then
  {
    echo "docker.sock changed ($SOCK_INODE_BEFORE -> $SOCK_INODE_AFTER); restarting socket consumers"
    for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
    sleep 30
    for id in $(docker ps -q); do
      if docker inspect -f '{{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}y{{end}}{{end}}' "$id" | grep -q y; then
        docker restart "$id"
      fi
    done
  } >> "$LOG" 2>&1
fi

exit "$EXIT_CODE"
