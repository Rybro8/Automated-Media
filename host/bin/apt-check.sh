#!/bin/bash
# Writes the list of packages that `apt-get upgrade` (what apt-apply.sh runs)
# would actually install. Uses a simulation so phased, held and kept-back
# packages are excluded - `apt list --upgradable` counted those, which made the
# update bot prompt for upgrades that then installed nothing.
set -euo pipefail
OUT_DIR=/home/nas/appdata/update-bot/data
mkdir -p "$OUT_DIR"

apt-get update -qq > /dev/null 2>&1 || true

SIM=$(apt-get -s upgrade 2>/dev/null || true)
PACKAGES=$(printf '%s\n' "$SIM" | awk '/^Inst /{print $2}' | sort -u)
DEFERRED=$(printf '%s\n' "$SIM" | awk '/deferred due to phasing/{f=1;next} f&&/^  /{for(i=1;i<=NF;i++)print $i;next} {f=0}' | sort -u)

TMP=$(mktemp "$OUT_DIR/.apt_status.XXXXXX")
PACKAGES="$PACKAGES" DEFERRED="$DEFERRED" python3 - "$TMP" <<'PY'
import json, os, sys
from datetime import datetime, timezone
pk = [p for p in os.environ["PACKAGES"].split() if p]
df = [p for p in os.environ["DEFERRED"].split() if p]
with open(sys.argv[1], "w") as f:
    json.dump({"checked_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
               "count": len(pk), "packages": pk, "deferred_phasing": df}, f)
    f.write("\n")
PY
chmod 644 "$TMP"
mv "$TMP" "$OUT_DIR/apt_status.json"
