#!/bin/bash
# Writes the list of packages that `apt-get upgrade` (what apt-apply.sh runs)
# would actually install. Uses a simulation so phased, held and kept-back
# packages are excluded - `apt list --upgradable` counted those, which made the
# update bot prompt for upgrades that then installed nothing.
#
# Runs as root but writes into a directory owned by the unprivileged nas user,
# so (like apt-apply.sh) the file is created fresh with O_EXCL|O_NOFOLLOW through
# a directory descriptor and renamed into place. A symlink planted in that
# directory cannot redirect root's write to another file.
set -euo pipefail
OUT_DIR=/home/nas/appdata/update-bot/data
[ -d "$OUT_DIR" ] && [ ! -L "$OUT_DIR" ] || { echo "missing or symlinked $OUT_DIR" >&2; exit 1; }

apt-get update -qq > /dev/null 2>&1 || true

# a broken apt must fail here, not be reported as "no updates"
SIM=$(apt-get -s upgrade 2>/dev/null)
PACKAGES=$(printf '%s\n' "$SIM" | awk '/^Inst /{print $2}' | sort -u)
DEFERRED=$(printf '%s\n' "$SIM" | awk '/deferred due to phasing/{f=1;next} f&&/^  /{for(i=1;i<=NF;i++)print $i;next} {f=0}' | sort -u)

PACKAGES="$PACKAGES" DEFERRED="$DEFERRED" python3 -I - "$OUT_DIR" <<'PY'
import json, os, secrets, sys
from datetime import datetime, timezone
pk = [p for p in os.environ["PACKAGES"].split() if p]
df = [p for p in os.environ["DEFERRED"].split() if p]
data = (json.dumps({"checked_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                    "count": len(pk), "packages": pk, "deferred_phasing": df}) + "\n").encode()
dfd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp = f".apt_status.{secrets.token_hex(8)}"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dfd)
try:
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]
    os.fchmod(fd, 0o644)
finally:
    os.close(fd)
os.rename(tmp, "apt_status.json", src_dir_fd=dfd, dst_dir_fd=dfd)
os.close(dfd)
PY
