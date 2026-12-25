#!/usr/bin/env bash
# Interactive installer for this NAS stack.
#
#   git clone <this repo> && cd <repo>
#   sudo ./install.sh
#
# Asks which parts you want, walks you through getting every API key / token
# (step by step, only for what you picked), writes the .env files (mode 600),
# and starts the stacks in the right order. Safe to re-run: existing .env values
# and folders are offered as defaults, and running stacks are just updated.
#
#   sudo ./install.sh --render-only /tmp/out   # write rendered files only (no docker, no root)
set -Eeuo pipefail
((BASH_VERSINFO[0] >= 4)) || { echo "needs bash 4 or newer"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RENDER_ONLY=""
[[ "${1:-}" == "--render-only" ]] && RENDER_ONLY="${2:?usage: --render-only <dir>}"
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

# ---------------------------------------------------------------- ui helpers
if [[ -t 1 ]]; then B=$'\e[1m'; D=$'\e[2m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else B='' D='' G='' Y='' R='' C='' N=''; fi
say()   { printf '%s\n' "$*"; }
step()  { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
ok()    { printf '%s  ✓ %s%s\n' "$G" "$*" "$N"; }
warn()  { printf '%s  ! %s%s\n' "$Y" "$*" "$N"; }
die()   { printf '%s  ✗ %s%s\n' "$R" "$*" "$N" >&2; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

# guide "Title" "step 1" "step 2" ...  -> numbered how-to box
guide() {
  local title=$1; shift; local i=1
  printf '\n%s┌─ How to get: %s%s\n' "$Y" "$title" "$N"
  for s in "$@"; do printf '%s│%s  %d. %s\n' "$Y" "$N" "$i" "$s"; i=$((i+1)); done
  printf '%s└─%s\n' "$Y" "$N"
}
pause() { [[ -n "$RENDER_ONLY" ]] && return; read -rp "  Press Enter when done… " _ </dev/tty; }

# yesno "question" [y|n]
yesno() {
  local q=$1 def=${2:-y} a hint="[Y/n]"; [[ $def == n ]] && hint="[y/N]"
  [[ -n "$RENDER_ONLY" ]] && { [[ $def == y ]]; return; }
  while true; do
    read -rp "  $q $hint " a </dev/tty; a=${a:-$def}
    case ${a,,} in y|yes) return 0;; n|no) return 1;; esac
  done
}

declare -A V=()   # every collected value, keyed by .env variable name

# ask KEY "prompt" [default]          visible input
# ask_secret KEY "prompt" [regex] [nospace|raw]   hidden input; keeps the current value on Enter
ask() {
  local key=$1 prompt=$2 def=${V[$1]:-${3:-}} a
  if [[ -n "$RENDER_ONLY" ]]; then V[$key]=$def; return; fi
  read -rp "  $prompt${def:+ ${D}[$def]${N}}: " a </dev/tty
  V[$key]=${a:-$def}
}
ask_secret() {
  local key=$1 prompt=$2 re=${3:-} nospace=${4:-} cur=${V[$1]:-} a
  if [[ -n "$RENDER_ONLY" ]]; then V[$key]=${cur:-RENDERED_${key}}; return; fi
  while true; do
    IFS= read -rsp "  $prompt${cur:+ ${D}[Enter = keep current]${N}}: " a </dev/tty; echo
    a=${a:-$cur}
    # tokens are pasted, so stray spaces are stripped; a password is refused instead,
    # since silently dropping its spaces would make the real login differ from what you typed
    # ("raw" = an existing password, taken exactly as typed)
    if [[ $nospace == nospace && $a =~ [[:space:]] ]]; then warn "no spaces in this password, please"; continue; fi
    [[ $nospace == raw ]] || a=${a//[[:space:]]/}
    if [[ -z $a ]]; then warn "required. Paste it, or Ctrl+C to stop and come back later"; continue; fi
    if [[ -n $re && ! $a =~ $re ]]; then warn "that doesn't look right. Check the steps above and try again"; continue; fi
    V[$key]=$a; return
  done
}
# ask_req KEY "prompt" regex "example" [default]   visible input that must match regex; re-asks
ask_req() {
  local key=$1 prompt=$2 re=$3 ex=$4 cur=${V[$1]:-${5:-}} a
  if [[ -n "$RENDER_ONLY" ]]; then V[$key]=${cur:-$ex}; return; fi
  while true; do
    read -rp "  $prompt${cur:+ ${D}[$cur]${N}}: " a </dev/tty; a=${a:-$cur}; a=${a//[[:space:]]/}
    [[ $a =~ $re ]] && { V[$key]=$a; return; }
    warn "expected something like: $ex"
  done
}
# The VPN container only accepts its own country names, and they differ per provider (Mullvad has
# "USA", Proton VPN "United States"). So ask the container's image which names it knows.
COUNTRIES=()
load_countries() { # load_countries <provider>   -> COUNTRIES; stays empty if the provider has no country list
  local img; COUNTRIES=()
  img=$(sed -n 's/^    image: *\(.*gluetun.*\)$/\1/p' "$REPO/stacks/pirate/docker-compose.yml" | head -1)
  say "  Getting the list of countries for $1…"
  docker pull -q "$img" >/dev/null 2>&1 || true   # needed later anyway
  # names with other characters (Cote d'Ivoire) can't be stored in the .env files, so they're left out
  mapfile -t COUNTRIES < <({ docker run --rm --network none "$img" format-servers "-$1" -format json 2>/dev/null || true; } | python3 -I -c '
import json, re, sys
try:
    names = {s.get("country") or "" for s in json.load(sys.stdin) if s.get("vpn") == "wireguard"}
except (ValueError, AttributeError, TypeError):
    names = set()
print("\n".join(sorted(n for n in names if re.fullmatch(r"[A-Za-z][A-Za-z .()-]*", n))))' | sed '/^$/d')
}
country_id() { # the same id for every way to write a country: case, spaces and dots don't matter
  local c=${1,,}; c=${c//[[:space:].]/}
  case $c in us|usa|america|unitedstates|unitedstatesofamerica) c=usa ;;
             uk|gb|greatbritain|unitedkingdom) c=uk ;; esac
  printf '%s' "$c"
}
match_countries() { # match_countries "a, b"   -> MATCHED (as the provider spells them) or UNKNOWN
  local part name id parts; MATCHED='' UNKNOWN=''
  IFS=, read -ra parts <<<"$1"
  for part in ${parts[@]+"${parts[@]}"}; do
    read -r part <<<"$part"   # trims
    [[ -n $part ]] || continue
    if ((${#COUNTRIES[@]})); then
      id=$(country_id "$part"); UNKNOWN=$part
      for name in "${COUNTRIES[@]}"; do [[ $(country_id "$name") == "$id" ]] && { part=$name; UNKNOWN=''; break; }; done
      [[ -z $UNKNOWN ]] || return 1
    elif [[ ! $part =~ ^[A-Za-z][A-Za-z\ .\(\)-]*$ ]]; then UNKNOWN=$part; return 1; fi
    MATCHED+=${MATCHED:+,}$part
  done
  [[ -n $MATCHED ]]
}
ask_country() { # -> V[VPN_COUNTRY]
  local cur=${V[VPN_COUNTRY]:-USA} a
  if [[ -n "$RENDER_ONLY" ]]; then V[VPN_COUNTRY]=$cur; return; fi
  load_countries "${V[VPN_PROVIDER]}"
  if match_countries "$cur"; then cur=$MATCHED; else cur=''; fi   # also repairs a saved "UnitedStates"
  while true; do
    read -rp "  VPN server country (several: separate with commas)${cur:+ ${D}[$cur]${N}}: " a </dev/tty; a=${a:-$cur}
    if match_countries "$a"; then V[VPN_COUNTRY]=$MATCHED; ok "VPN country: $MATCHED"; return; fi
    if ((${#COUNTRIES[@]})); then
      warn "${V[VPN_PROVIDER]} has no servers in \"${UNKNOWN:-$a}\". Pick from:"
      printf '%s, ' "${COUNTRIES[@]}" | sed 's/, $//' | fold -s -w 76 | sed 's/^/      /'; echo
    else warn "expected something like: United States"; fi
  done
}
# pick a value already collected (e.g. reuse one webhook for several things)
ask_webhook() {
  local key=$1 what=$2 last=${LAST_WEBHOOK:-}
  if [[ -z ${V[$key]:-} && -n $last ]] && [[ -z "$RENDER_ONLY" ]] && yesno "Use the same webhook as before for $what?" y; then
    V[$key]=$last; return
  fi
  ask_secret "$key" "Discord webhook URL for $what" '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$'
  LAST_WEBHOOK=${V[$key]}
}

load_env() { # merge an existing .env into V (so re-runs keep values)
  local line k v
  [[ -f $1 ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == [A-Za-z_]*=* ]] || continue
    k=${line%%=*}; v=${line#*=}          # only the first "=" separates: keys often end in one
    [[ $v == \'*\' && ${#v} -gt 1 ]] && v=${v:1:${#v}-2}
    [[ $k =~ ^[A-Za-z0-9_]+$ && -n $v ]] && V[$k]=$v
  done < "$1"
  return 0
}
env_quote() { # single-quote values compose would otherwise change (it expands $ and cuts at #)
  if [[ $1 =~ ^[A-Za-z0-9_./:@%+=,?\&-]*$ ]]; then printf '%s' "$1"; else printf "'%s'" "$1"; fi
}
write_env() { # write_env <stack> KEY...   -> $STACKS/<stack>/.env, mode 600
  write_env_file "$STACKS/$1/.env" "${@:2}"; own "$STACKS/$1/.env"
}
# Settings the bot used to have. It must not get them back from an old .env.
RETIRED=" PORTAINER_URL PORTAINER_TOKEN WATCHTOWER_URL WATCHTOWER_TOKEN "
write_env_file() { # write_env_file <path> KEY...   other variables already in the file are kept
  local f=$1 k extra=(); shift
  if [[ -f $f ]]; then
    while IFS='=' read -r k _; do
      [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ && " $* " != *" $k "* && $RETIRED != *" $k "* && -n ${V[$k]:-} ]] && extra+=("$k")
    done < "$f"
    set -- "$@" ${extra[@]+"${extra[@]}"}
  fi
  # some values are read from files the apps can write: a line break would add extra settings
  for k in "$@"; do
    [[ ${V[$k]:-} != *[[:cntrl:]\']* && ${V[$k]:-} != *\\ ]] || die "$k contains a line break, a control character or a ' character, or ends in \\; not writing it to $f"
  done
  ( umask 077
    { echo "# Written by install.sh $(date -I). Mode 600, never commit."
      for k in "$@"; do printf '%s=%s\n' "$k" "$(env_quote "${V[$k]:-}")"; done; } > "$f.tmp" )
  chmod 600 "$f.tmp"; mv "$f.tmp" "$f"
}
own() { [[ -n "$RENDER_ONLY" ]] || chown -hRP "$PUID:$PGID" "$@"; }
mkown() { # mkown <dir>...   make folders for your user; what's already inside isn't touched
  local d
  for d in "$@"; do mkdir -p "$d"; [[ -n "$RENDER_ONLY" ]] || chown -h "$PUID:$PGID" "$d"; done
}

# as_apps <command>...: run it with only your user and group id, the way the apps get at the media
as_apps() { (cd / && setpriv --reuid "$PUID" --regid "$PGID" --clear-groups -- "$@"); }
# mkdata <dir>: a folder on the data disk. A network share (NFS) can refuse to change the owner, even
# for root, because the NAS decides that. That's fine as long as the apps can write there.
mkdata() {
  local t
  mkdir -p "$1" 2>/dev/null || as_apps mkdir -p "$1" || die "couldn't create $1 (message above). If it's on a NAS, check that the share allows writing"
  chown -h "$PUID:$PGID" "$1" 2>/dev/null && return 0
  if t=$(as_apps mktemp -d "$1/.nas-stack-test.XXXXXX" 2>/dev/null) && as_apps rmdir "$t"; then return 0; fi
  die "your user (uid $PUID) can't write to $1, and its owner can't be changed. If it's on a NAS, set the share's NFS squash option to map all users to admin, then re-run"
}

# pull_image <image>: registries sometimes refuse downloads for a moment (rate limits), so keep trying
# for about 5 minutes. With a version already here, that one is used after half a minute instead.
pull_image() {
  local try err delay=5 max=9
  docker image inspect "$1" >/dev/null 2>&1 && max=4
  for ((try=1; ; try++)); do
    { err=$(docker pull "$1" 2>&1 >&3) && return 0; } 3>&1
    err=${err##*$'\n'}
    [[ ! $err =~ (not\ found|manifest\ unknown|access\ denied|invalid\ reference|no\ space\ left) ]] && ((try < max)) || break
    warn "couldn't download $1 yet: $err"
    say "    Trying again in $delay seconds (try $((try+1)) of $max)"
    sleep "$delay"; delay=$((delay < 30 ? delay*2 : 60))
  done
  docker image inspect "$1" >/dev/null 2>&1 \
    || die "couldn't download $1: $err. Your choices are saved, so just re-run the installer later"
  warn "couldn't update $1 ($err); using the version already here"
}
pull_stack() { # pull_stack <stack>   one image at a time, which also asks less of the registry at once
  local imgs img
  imgs=$(cd "$STACKS/$1" && docker compose config --images | sort -u) || die "couldn't read the $1 stack's compose file (message above)"
  for img in $imgs; do pull_image "$img"; done
}
compose_up() { # compose_up <stack> [service...]
  [[ -n "$RENDER_ONLY" ]] && { ok "(render-only) would start $1 ${*:2}"; return; }
  pull_stack "$1"
  (cd "$STACKS/$1" && docker compose up -d "${@:2}") \
    && cp "$STACKS/$1/docker-compose.yml" "$STACKS/$1/.deployed.yml" && own "$STACKS/$1/.deployed.yml" \
    && ok "started $1${2:+ (${*:2})}"
}
pt() { # Portainer API helper; session token and password go through the environment
  PT_URL=https://127.0.0.1:9443 PT_CERT="$APPDATA/portainer/certs/cert.pem" PT_JWT="${PT_JWT:-}" \
    python3 "$REPO/host/lib/portainer_stacks.py" "$@"
}
leaky() { # leaky <stack> <compose file>   true for the unsafe versions from before 2026-12-17
  case $1 in
    socket-proxy) ! grep -q 'docker_filter\.py' "$2" ;;
    automation)   grep -q '/docker\.sock:' "$2" ;;
    *) return 1 ;;
  esac
}
# deploy <stack>: through Portainer, so it has full control of the stack (edit, stop,
# redeploy). A stack already started with plain docker compose is taken over in place.
# Falls back to docker compose when Portainer isn't part of the install.
deploy() {
  local s=$1 f="$STACKS/$1/docker-compose.yml" last="$STACKS/$1/.deployed.yml" st keep=''
  if [[ -n "$RENDER_ONLY" || -z ${PT_JWT:-} ]]; then compose_up "$s"; return; fi
  st=$(pt state "$s" "$last" "$last.pending") || die "couldn't ask Portainer about the $s stack"
  if [[ $st == edited ]]; then
    pt fetch "$s" > "$f.portainer" || die "couldn't read the $s stack from Portainer"
    warn "the $s stack was changed in Portainer since the installer last deployed it"
    if leaky "$s" "$f.portainer"; then
      say "    That version lets other containers read all your passwords or control Docker, and update approvals"
      say "    don't work with it any more. The installer's version fixes that."
      yesno "Replace it? (a copy of your version is kept)" y || keep=1
    else
      yesno "Replace it with the installer's version? (n = keep your Portainer version)" n || keep=1
    fi
    if [[ $keep ]]; then cp "$f.portainer" "$f"; own "$f"; else own "$f.portainer"; backup "$f.portainer"; fi
    rm -f "$f.portainer"
  fi
  pull_stack "$s"
  # recorded first, so a failed try isn't mistaken for your own edit later
  [[ $keep ]] || { cp "$f" "$last.pending"; own "$last.pending"; }
  pt deploy "$s" "$f" "$STACKS/$s/.env" || die "Portainer couldn't deploy $s (message above). Fix it and re-run the installer"
  [[ $keep ]] || mv "$last.pending" "$last"
  ok "started $s through Portainer"
}
foreign_container() { # foreign_container <name> [stack]   true if it exists but isn't from our stack
  local proj
  [[ -z "$RENDER_ONLY" ]] && docker inspect "$1" >/dev/null 2>&1 || return 1
  proj=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$1" 2>/dev/null || true)
  [[ $proj != "${2:-$1}" ]]
}
wait_file() { # wait_file <path> <seconds>   a regular file with something in it
  local i; for ((i=0; i<$2; i+=3)); do [[ -f $1 && -s $1 ]] && return 0; sleep 3; done; return 1
}

# ---------------------------------------------------------------- preflight
if [[ -z "$RENDER_ONLY" ]]; then
  [[ $EUID -eq 0 ]] || die "run with sudo:  sudo ./install.sh"
  TARGET_USER=${SUDO_USER:-}
  [[ -n $TARGET_USER && $TARGET_USER != root ]] || die "run as your normal user with sudo (not from a root shell), so files are owned by you"
  command -v apt-get >/dev/null || die "this installer expects Ubuntu/Debian"
  USER_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
else
  mkdir -p "$RENDER_ONLY"; TARGET_USER=nas; USER_HOME="$RENDER_ONLY/home/nas"
fi
PUID=$(id -u "$TARGET_USER" 2>/dev/null || echo 1000); PGID=$(id -g "$TARGET_USER" 2>/dev/null || echo 1000)

# Your choices from last time (folders, VPN provider, which parts), root-only.
CONF_DIR=$RENDER_ONLY/etc/nas-stack
SAVED="$CONF_DIR/install.env"
load_env "$SAVED"
part() { # part <P_NAME> "question" <y|n>   the default is last time's answer
  local def=${V[$1]:-$3}
  if yesno "$2" "$def"; then printf -v "$1" 1; V[$1]=y; else printf -v "$1" ''; V[$1]=n; fi
}

cat <<EOF

${B}NAS stack installer${N}
Sets up the Docker apps from this repo for ${B}$TARGET_USER${N} (uid $PUID).
You'll pick what you want, and for each thing that needs a password, API key
or token you'll get step-by-step instructions right when it's needed.
Nothing is sent anywhere. Secrets are only written to .env files (mode 600)
on this machine.
EOF

# ---------------------------------------------------------------- 1. choose parts
step "1/8  What do you want to install?"
say "  ${D}(the Docker socket proxy is always installed; other parts use it)${N}"
part P_MEDIA "Media server: Jellyfin + Seerr (requests)?" y
part P_ARR   "Media management: Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, FlareSolverr?" y
part P_VPN   "Torrenting through a VPN: Gluetun (WireGuard) + qBittorrent?" y
part P_HOME  "Homepage dashboard?" y
part P_PORT  "Portainer (web UI that deploys and manages all of these stacks)?" y
part P_UPD   "Update control: Watchtower + Diun + Discord approval bot + apt approval units?" y
part P_MON   "Storage/RAID monitors: mdstat-api + storage-watcher (Discord alerts)?" y
part P_SCRUT "Scrutiny (disk health / S.M.A.R.T. dashboard)?" y
P_WEEKLY=; [[ $P_MEDIA ]] && part P_WEEKLY "Weekly Discord report (storage, updates, Seerr requests)?" y
P_QBTX=;   [[ $P_VPN ]]   && part P_QBTX "qBittorrent helpers: seeding alerts + dashboard stats?" y
part P_CF    "Cloudflare Tunnel (public access to Jellyfin without opening ports)?" n
part P_PWR   "Power-loss alert (Discord message after an unclean shutdown)?" y

# ---------------------------------------------------------------- 2. dependencies
step "2/8  Dependencies"
MDSTAT_SKIP=
if [[ -z "$RENDER_ONLY" ]]; then
  have_pkg() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
  need=()
  # curl/ca-certificates/gnupg: Docker + Tailscale install scripts and the power alert
  # python3: daemon.json merge, apt-check/apt-apply   openssl: token generation
  # iproute2: LAN IP detection   git: pulling updates to this repo later
  for p in ca-certificates curl gnupg python3 openssl iproute2 git; do have_pkg "$p" || need+=("$p"); done
  if ((${#need[@]})); then
    say "  Missing packages: ${need[*]}"
    yesno "Install them with apt?" y || die "these are required"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}" >/dev/null
  fi
  ok "base packages present"

  # Docker Engine + the compose v2 plugin
  if ! command -v docker >/dev/null; then
    yesno "Docker isn't installed. Install Docker CE (official get.docker.com script)?" y || die "Docker is required"
    curl -fsSL https://get.docker.com | sh
  fi
  if ! docker compose version >/dev/null 2>&1; then
    say "  Docker is installed but 'docker compose' (v2) is missing."
    apt-get update -qq
    if apt-cache show docker-compose-plugin >/dev/null 2>&1; then cpkg=docker-compose-plugin   # docker-ce repo
    elif apt-cache show docker-compose-v2 >/dev/null 2>&1; then cpkg=docker-compose-v2      # Ubuntu's docker.io
    else cpkg=; fi
    if [[ -n $cpkg ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$cpkg" >/dev/null
    else
      # e.g. Debian's docker.io: no compose v2 package, so use Docker's documented
      # manual plugin install (official release binary for this CPU).
      arch=$(uname -m); case $arch in x86_64|aarch64|armv7l|ppc64le|s390x|riscv64) ;; *) die "no compose v2 build for CPU '$arch'";; esac
      say "  No compose v2 package in apt; downloading the official plugin from github.com/docker/compose"
      base="https://github.com/docker/compose/releases/latest/download/docker-compose-linux-${arch}"
      dl=$(mktemp -d)
      curl -fsSL -o "$dl/docker-compose" "$base"
      curl -fsSL -o "$dl/docker-compose.sha256" "$base.sha256"
      want=$(awk '{print $1}' "$dl/docker-compose.sha256"); got=$(sha256sum "$dl/docker-compose" | awk '{print $1}')
      [[ -n $want && $want == "$got" ]] || { rm -rf -- "${dl:?}"; die "compose download failed its SHA-256 check; not installing it"; }
      ok "compose plugin checksum verified"
      install -D -o root -g root -m 755 "$dl/docker-compose" /usr/local/lib/docker/cli-plugins/docker-compose
      rm -rf -- "${dl:?}"
    fi
    docker compose version >/dev/null 2>&1 || die "'docker compose' still isn't working; install Docker CE from https://get.docker.com"
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 || die "the Docker daemon isn't running (check: systemctl status docker)"
  if [[ -z $P_PORT ]] && docker inspect portainer >/dev/null 2>&1 && ! foreign_container portainer; then
    # its stacks must be changed through it: plain compose would overwrite your edits there
    P_PORT=1; V[P_PORT]=y; say "  Portainer is already installed and manages your stacks, so the installer will use it."
  fi
  ok "docker $(docker version -f '{{.Server.Version}}'), compose $(docker compose version --short)"

  # Kernel features the containers bind-mount
  if [[ $P_VPN ]]; then
    [[ -c /dev/net/tun ]] || modprobe tun 2>/dev/null || true
    [[ -c /dev/net/tun ]] || die "the VPN container needs /dev/net/tun and this machine doesn't provide it (Proxmox LXC: enable the TUN feature on the container; or skip the VPN part)"
    echo tun > /etc/modules-load.d/nas-tun.conf
    ok "/dev/net/tun available (tun module loads at boot)"
  fi
  if [[ $P_MON ]]; then
    [[ -e /proc/mdstat ]] || modprobe md_mod 2>/dev/null || true
    if [[ -e /proc/mdstat ]]; then
      echo md_mod > /etc/modules-load.d/nas-md.conf
      ok "/proc/mdstat available for the RAID monitor"
    else
      MDSTAT_SKIP=1; warn "no /proc/mdstat (md driver unavailable): skipping mdstat-api; storage-watcher still runs"
    fi
  fi

  # Tailscale (optional remote access; its IP is offered as a default next)
  if ! command -v tailscale >/dev/null; then
    if yesno "Install Tailscale for remote access (optional)?" n; then
      curl -fsSL https://tailscale.com/install.sh | sh
      guide "Tailscale login" "A login link will be printed below. Open it in a browser and sign in" "The installer continues once this machine shows up in your tailnet"
      tailscale up || warn "tailscale up didn't finish; run 'sudo tailscale up' later"
    fi
  elif ! tailscale ip -4 >/dev/null 2>&1; then
    yesno "Tailscale is installed but not logged in. Log in now?" y && { tailscale up || warn "run 'sudo tailscale up' later"; }
  fi
else
  ok "(render-only) skipping dependency checks"
fi

# ---------------------------------------------------------------- 3. settings
step "3/8  Basic settings"
DEF_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || echo America/New_York)
DEF_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
DEF_TS=$(tailscale ip -4 2>/dev/null | head -1 || true)
if [[ -z "$RENDER_ONLY" ]]; then
  # Installed before these settings were saved? Read them from the running containers, so
  # pressing Enter doesn't point your apps at new, empty folders.
  mount_of() { docker inspect -f "{{range .Mounts}}{{if eq .Destination \"$2\"}}{{.Source}}{{end}}{{end}}" "$1" 2>/dev/null || true; }
  for c in sonarr radarr prowlarr jellyfin qbittorrent; do
    m=$(mount_of $c /config); [[ -z ${V[APPDATA]:-} && $m == /*/$c ]] && V[APPDATA]=${m%/*}
  done
  for c in sonarr radarr qbittorrent; do
    m=$(mount_of $c /data); [[ -z ${V[DATA_DIR]:-} && $m == /* ]] && V[DATA_DIR]=$m
  done
  for c in portainer sonarr jellyfin homepage socket-proxy; do
    m=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' $c 2>/dev/null || true)
    [[ -z ${V[STACKS]:-} && $m == /*/* && -f $m/docker-compose.yml ]] && V[STACKS]=${m%/*}
  done
  vpn_env() { docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' gluetun 2>/dev/null | sed -n "s/^$1=//p" || true; }
  [[ ${V[VPN_PROVIDER]:-} ]] || V[VPN_PROVIDER]=$(vpn_env VPN_SERVICE_PROVIDER)
  [[ ${V[VPN_COUNTRY]:-} ]]  || V[VPN_COUNTRY]=$(vpn_env SERVER_COUNTRIES)
fi
PATH_RE='^/[A-Za-z0-9._/-]+$'; IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
ask_req TZ_NAME  "Time zone" '^[A-Za-z0-9_+/-]+$' America/New_York "${DEF_TZ:-America/New_York}"
ask_req DATA_DIR "Data/media folder (your big disk or RAID mount)" "$PATH_RE" /mnt/data /mnt/data
ask_req APPDATA  "App config folder" "$PATH_RE" "$USER_HOME/appdata" "$USER_HOME/appdata"
ask_req STACKS   "Compose stacks folder" "$PATH_RE" "$USER_HOME/stacks" "$USER_HOME/stacks"
ask_req LAN_IP   "This machine's LAN IP" "$IP_RE" 192.168.1.10 "${DEF_IP:-}"
ask_req TS_IP    "Tailscale IP (Enter = none, uses the LAN IP)" '^(([0-9]{1,3}\.){3}[0-9]{1,3})?$' "" "${DEF_TS:-}"
# docker0 bridge address: the internal APIs (8010-8012) listen only there, not on the LAN
DOCKER_GW=172.17.0.1
if [[ -z "$RENDER_ONLY" ]]; then
  DOCKER_GW=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)
  [[ $DOCKER_GW =~ $IP_RE ]] || DOCKER_GW=172.17.0.1
fi
TZ_NAME=${V[TZ_NAME]} DATA_DIR=${V[DATA_DIR]} APPDATA=${V[APPDATA]} STACKS=${V[STACKS]}
LAN_IP=${V[LAN_IP]} TS_IP=${V[TS_IP]:-${V[LAN_IP]}}
if [[ -z "$RENDER_ONLY" ]]; then
  # Real paths, and none inside the data folder: the download and media apps can write to all
  # of that, so they could read your passwords there or change files that root runs.
  DATA_DIR=$(realpath -m "$DATA_DIR"); APPDATA=$(realpath -m "$APPDATA"); STACKS=$(realpath -m "$STACKS")
  for d in "$DATA_DIR" "$APPDATA" "$STACKS"; do
    case $d in /|/home|/mnt|/media|/var|/opt|/root|/tmp|"$USER_HOME") die "$d holds other things too. Pick a separate folder, like /mnt/data or $USER_HOME/appdata";; esac
    case $d/ in /etc/*|/usr/*|/boot/*|/dev/*|/proc/*|/sys/*|/run/*|/bin/*|/sbin/*|/lib/*|/lib32/*|/lib64/*|/var/lib/docker/*) die "$d is a system folder; pick another one";; esac
  done
  for d in "$APPDATA" "$STACKS" "$REPO"; do
    [[ $d/ != "$DATA_DIR"/* ]] || die "$d is inside the data folder $DATA_DIR, which the download apps can write to. To move it without losing anything: stop the containers (docker stop \$(docker ps -q)), run 'sudo mv $d $USER_HOME/', then start the installer again and enter the new path"
    [[ $DATA_DIR/ != "$d"/* ]] || die "the data folder $DATA_DIR can't be inside $d"
  done
  [[ $APPDATA/ != "$STACKS"/* && $STACKS/ != "$APPDATA"/* ]] || die "the app config and stacks folders can't be inside each other"
  V[DATA_DIR]=$DATA_DIR V[APPDATA]=$APPDATA V[STACKS]=$STACKS
fi
if [[ -n "$RENDER_ONLY" ]]; then APPDATA="$RENDER_ONLY${APPDATA#$RENDER_ONLY}"; STACKS="$RENDER_ONLY${STACKS#$RENDER_ONLY}"; fi
GH_USER=""; [[ $P_HOME ]] && { ask_req GH_USER "GitHub username for the dashboard bookmark (optional)" '^[A-Za-z0-9-]{0,39}$' ""; GH_USER=${V[GH_USER]}; }

on_os_disk() { # true if this folder is (or would be created) on the same disk as /
  local d=$1; while [[ ! -e $d ]]; do d=$(dirname "$d"); done
  [[ $(stat -c %d "$d") == "$(stat -c %d /)" ]]
}
if [[ -z "$RENDER_ONLY" ]] && on_os_disk "$DATA_DIR"; then
  warn "$DATA_DIR is not on a separate disk. Fine for a test VM; on a real NAS mount your data disk/RAID there first."
  yesno "Continue anyway? (n if your data disk just isn't mounted right now)" n || exit 1
fi

# ---------------------------------------------------------------- 4. docker config + files
step "4/8  Docker config and files"
if [[ -z "$RENDER_ONLY" ]]; then
  usermod -aG docker "$TARGET_USER" && ok "$TARGET_USER is in the docker group (log out/in to use docker without sudo)"
  # live-restore: containers keep running while dockerd restarts (e.g. during docker-ce upgrades)
  python3 -I - <<'PY'
import json, os
p = "/etc/docker/daemon.json"
cfg = json.load(open(p)) if os.path.exists(p) and os.path.getsize(p) else {}
if cfg.get("live-restore") is not True:
    cfg["live-restore"] = True
    os.makedirs("/etc/docker", exist_ok=True)
    with open(p + ".tmp", "w") as f:
        json.dump(cfg, f, indent=2)
    os.replace(p + ".tmp", p)
    print("  set live-restore in /etc/docker/daemon.json")
PY
  systemctl reload docker 2>/dev/null || systemctl restart docker
fi

# Template a repo file for this machine: paths, uid/gid, time zone, IPs.
render() { # render <src> <dst>
  mkdir -p "$(dirname "$2")"
  sed -e "s#/home/nas/appdata#${APPDATA}#g" \
      -e "s#/home/nas/stacks#${STACKS}#g" \
      -e "s#/mnt/data#${DATA_DIR}#" \
      -e "s#PUID=1000#PUID=${PUID}#; s#PGID=1000#PGID=${PGID}#" \
      -e "s#user: \"1000:1000\"#user: \"${PUID}:${PGID}\"#" \
      -e "s#TZ=America/New_York#TZ=${TZ_NAME}#" \
      -e "s#<NAS_LAN_IP>#${LAN_IP}#g; s#<NAS_TAILSCALE_IP>#${TS_IP}#g" \
      -e "s#172\.17\.0\.1:#${DOCKER_GW}:#g" \
      -e "s#https://github.com/<your-username>#https://github.com/${GH_USER:-}#g" \
      "$1" > "$2"
}
# put_file <src> <dst>: copy into a folder a container can write to. A link planted at <dst>
# is replaced, never followed (this runs as root).
put_file() {
  [[ ! -L $(dirname "$2") ]] || die "$(dirname "$2") is a symlink; not writing through it"
  cp -T --remove-destination "$1" "$2"
}
# backup <file>: keep a dated copy of a file about to be replaced (once per version of it)
backup() {
  local b
  [[ -f $1 && ! -L $1 ]] || return 0
  for b in "$1".bak-*; do [[ -f $b ]] && cmp -s "$1" "$b" && return 0; done
  b="$1.bak-$(date +%Y%m%d-%H%M%S)"; cp -pP "$1" "$b"; say "  kept a copy of your previous version: $b"
}
render_stack() {
  local f="$STACKS/$1/docker-compose.yml"
  render "$REPO/stacks/$1/docker-compose.yml" "$f.tmp"
  # changed by hand (or not ours) since the last deploy: don't lose it
  cmp -s "$f" "$STACKS/$1/.deployed.yml" || cmp -s "$f" "$f.tmp" || backup "$f"
  mv "$f.tmp" "$f"; own "$STACKS/$1"; load_env "$STACKS/$1/.env"; return 0
}
# put_script <repo file> <dst> <container>...: a script containers run. Running containers keep
# the old file, so they're restarted after their deploy if it changed. The list is on disk, so
# it isn't forgotten if the installer stops halfway.
RESTART_LIST="$CONF_DIR/restart"; mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
put_script() {
  mkown "$(dirname "$2")"
  cmp -s "$1" "$2" && [[ ! -L $2 ]] && return 0
  printf '%s\n' "${@:3}" >> "$RESTART_LIST"
  backup "$2"; put_file "$1" "$2"; chmod 644 "$2"; own "$2"
}
restart_changed() { # restart_changed <container>...   those with a new script
  local c
  [[ -z "$RENDER_ONLY" ]] || return 0
  for c in "$@"; do
    grep -qsx "$c" "$RESTART_LIST" || continue
    docker restart "$c" >/dev/null || { warn "couldn't restart $c; re-run the installer to try again"; continue; }
    sed -i "/^$c\$/d" "$RESTART_LIST"; ok "restarted $c with its new version"
  done
}
# put_config <new> <dst> <record>: install a config file you may have customised. It's only
# replaced while it's still exactly what the installer last wrote (<record>); otherwise yours
# stays and the installer's version goes next to it as <dst>.new.
put_config() {
  mkdir -p "$(dirname "$2")" "$(dirname "$3")"
  if [[ ! -f $2 || -L $2 ]] || cmp -s "$1" "$2" || cmp -s "$2" "$3"; then
    put_file "$1" "$2"; cp "$1" "$3"; rm -f "$2.new"
  else
    put_file "$1" "$2.new"; say "  kept your own $2 (installer's version: $(basename "$2").new)"
  fi
  rm -f "$1"
}

mkown "$STACKS" "$APPDATA"
render_stack socket-proxy
[[ $P_MEDIA ]] && { render_stack media
  [[ -e /dev/dri || -n "$RENDER_ONLY" ]] || { sed -i '/^    devices:$/,+1d' "$STACKS/media/docker-compose.yml"; warn "no /dev/dri (no GPU in this VM): Jellyfin will transcode on the CPU"; }
  mkown "$APPDATA"/{jellyfin,seerr}; }
[[ $P_ARR ]]   && { render_stack arr; mkown "$APPDATA"/{prowlarr,sonarr,radarr,lidarr,bazarr}; }
[[ $P_VPN ]]   && { render_stack pirate; mkown "$APPDATA"/{gluetun,qbittorrent}; }
[[ $P_HOME ]]  && { render_stack homepage; mkown "$APPDATA"/{homemanager,homemanager-images}; }
[[ $P_UPD ]]   && { render_stack updates; mkown "$APPDATA"/diun{,/data}; own "$APPDATA/diun/data"
  render "$REPO/config/diun/diun.yml" "$STACKS/updates/.diun.tmp"
  put_config "$STACKS/updates/.diun.tmp" "$APPDATA/diun/diun.yml" "$STACKS/updates/.installed/diun.yml"; own "$APPDATA/diun/diun.yml"; }
flaresolverr_host() { # the address Prowlarr uses, unless it's already the internal one
  cd / && runuser -u "$TARGET_USER" -- timeout 20 python3 -I - "$APPDATA/prowlarr/prowlarr.db" <<'PY'
import json, sqlite3, sys
from urllib.parse import quote
try:
    db = sqlite3.connect("file:%s?mode=ro" % quote(sys.argv[1]), uri=True)
    for (settings,) in db.execute("SELECT Settings FROM IndexerProxies WHERE Implementation = 'FlareSolverr'"):
        host = str(json.loads(settings).get("host", ""))
        if "//flaresolverr:" not in host:
            print(ascii(host)[:100])
            break
except (sqlite3.Error, ValueError, TypeError, AttributeError):
    print("an address I couldn't read")
PY
}
if [[ $P_ARR && -f $APPDATA/prowlarr/prowlarr.db && -z "$RENDER_ONLY" ]] && old=$(flaresolverr_host) && [[ $old ]]; then
  # don't break a working setup: keep the port until Prowlarr uses the internal name
  sed -i 's/^    container_name: flaresolverr$/&\n    ports:\n      - "8191:8191"/' "$STACKS/arr/docker-compose.yml"
  warn "Prowlarr still reaches FlareSolverr at $old, so its port stays open on your network."
  say "    To close it: Prowlarr → Settings → Indexers → FlareSolverr → Host http://flaresolverr:8191 → Save, then re-run this."
fi
[[ $P_CF ]]    && render_stack cloudflared
[[ $P_PORT ]]  && { render_stack portainer; mkdir -p "$APPDATA/portainer"; }   # Portainer's own (root) data
if [[ $P_SCRUT ]] && foreign_container scrutiny; then
  warn "a 'scrutiny' container already exists that this installer didn't create; leaving it alone"
  P_SCRUT=
fi
if [[ $P_SCRUT && -z "$RENDER_ONLY" ]]; then
  # real disks only: no loop/zram/optical/virtio/removable devices
  DISKS=$(lsblk -dnro NAME,TYPE,RM | awk '$2=="disk" && $3==0 && $1 ~ /^(sd[a-z]+|nvme[0-9]+n1)$/ {sub(/n1$/, "", $1); print "/dev/" $1}')
  if [[ -z $DISKS ]]; then warn "no SATA/SAS/NVMe disks found: skipping Scrutiny"; P_SCRUT=; fi
fi
if [[ $P_SCRUT ]]; then
  render_stack scrutiny; mkdir -p "$APPDATA"/scrutiny/{config,influxdb}
  if [[ -z "$RENDER_ONLY" ]]; then
    f="$STACKS/scrutiny/docker-compose.yml"
    awk -v disks="$DISKS" '/^      - \/dev\/sda:/ {n=split(disks, d, "\n"); for (i=1; i<=n; i++) print "      - " d[i] ":" d[i]; next} {print}' "$f" > "$f.tmp"
    [[ $DISKS == *nvme* ]] && sed -i 's/^      - SYS_RAWIO$/&\n      - SYS_ADMIN/' "$f.tmp"
    mv "$f.tmp" "$f"; ok "Scrutiny will watch: ${DISKS//$'\n'/ }"
  fi
fi
# earlier versions gave the update bot a Portainer admin token
OLD_BOT_TOKEN=$(sed -n 's/^PORTAINER_TOKEN=//p' "$STACKS/automation/.env" 2>/dev/null || true)
OLD_TOKEN_HELP="the update bot's old Portainer admin token may still work. Delete it: log in to Portainer as the user you gave this installer before → My account → Access tokens → update-bot"
if [[ -z $P_UPD && -z "$RENDER_ONLY" ]] && docker inspect update-bot >/dev/null 2>&1; then
  die "the update bot is already installed, and this version changes how it works. Re-run and answer y to update control, or remove the bot first (docker rm -f update-bot)"
fi
[[ $P_UPD || -z $OLD_BOT_TOKEN ]] || warn "$OLD_TOKEN_HELP"
AUTO=()
[[ $P_MON ]]    && { [[ $MDSTAT_SKIP ]] || AUTO+=(mdstat-api); AUTO+=(storage-watcher); }
[[ $P_WEEKLY ]] && AUTO+=(weekly-report)
[[ $P_QBTX ]]   && AUTO+=(qbt-seed-watcher qbt-stats-api)
[[ $P_UPD ]]    && AUTO+=(update-bot)
if ((${#AUTO[@]})); then
  render_stack automation
  # Portainer deploys whole files, so leave out services that weren't picked
  # (but keep any that are already on this machine from an earlier run).
  f="$STACKS/automation/docker-compose.yml"; keep=" ${AUTO[*]} "
  if [[ -z "$RENDER_ONLY" ]]; then
    for s in mdstat-api storage-watcher weekly-report qbt-seed-watcher qbt-stats-api update-bot; do
      docker inspect "$s" >/dev/null 2>&1 && keep+="$s "
    done
  fi
  awk -v keep="$keep" '/^services:/ {s=1; print; next} /^[^ #]/ {s=0; skip=0}
    s && /^  [a-z0-9-]+:$/ {n=$1; sub(/:$/, "", n); skip = !index(keep, " " n " ")} !skip' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"; own "$f"
  for d in qbt-seed-watcher/data storage-watcher/data weekly-report/data update-bot/{botdata,data}; do
    mkown "$APPDATA/${d%/*}" "$APPDATA/$d"; own "$APPDATA/$d"   # these used to run as root
  done
fi
if [[ -z "$RENDER_ONLY" ]]; then
  # the apps can rename things in here; a link would send root, or Jellyfin, somewhere else
  for d in media media/movies media/tv media/music downloads .nas-usage; do
    [[ ! -L $DATA_DIR/$d ]] || die "$DATA_DIR/$d is a symlink. Use the real folder as data folder, or replace the link with a real folder"
    mkdata "$DATA_DIR/$d"
  done
fi
# a container of the same name from somewhere else would stop the install halfway
if [[ -z "$RENDER_ONLY" ]]; then
  clash=()
  for s in socket-proxy ${P_MEDIA:+media} ${P_ARR:+arr} ${P_VPN:+pirate} ${P_HOME:+homepage} ${P_UPD:+updates} ${P_CF:+cloudflared} ${AUTO[0]:+automation}; do
    for c in $(sed -n 's/^    container_name: *//p' "$STACKS/$s/docker-compose.yml"); do
      foreign_container "$c" "$s" && clash+=("$c")
    done
  done
  ((${#clash[@]} == 0)) || die "these containers already exist but belong to another setup: ${clash[*]}. Nothing was started. Stop and remove them first (docker rm -f <name>; their folders stay), then re-run"
fi
ok "compose files in $STACKS, app config in $APPDATA"

# ---------------------------------------------------------------- 5. secrets you get from outside
step "5/8  Accounts, tokens and webhooks"
say "  ${D}Re-running? Press Enter at any prompt to keep the value you already have.${N}"

if [[ $P_VPN ]]; then
  ask_req VPN_PROVIDER "VPN provider (gluetun name: mullvad, protonvpn, airvpn, …)" '^[a-z0-9_-]+$' mullvad mullvad
  ask_country
  sed -i -e "s#VPN_SERVICE_PROVIDER=mullvad#VPN_SERVICE_PROVIDER=${V[VPN_PROVIDER]}#" \
         -e "s#SERVER_COUNTRIES=USA#SERVER_COUNTRIES=${V[VPN_COUNTRY]}#" "$STACKS/pirate/docker-compose.yml"
  if [[ ${V[VPN_PROVIDER]} == mullvad ]]; then
    guide "WireGuard key + address (Mullvad)" \
      "Log in at https://mullvad.net/account" \
      "Go to Downloads → WireGuard configuration (Linux)" \
      "Click 'Generate key', pick any server/country, and download the .conf file" \
      "Open the .conf in a text editor. You need two lines from [Interface]:" \
      "  PrivateKey = …  (44 characters ending in '=')" \
      "  Address    = 10.x.x.x/32  (use only the IPv4 part, before any comma)"
  else
    guide "WireGuard key + address (${V[VPN_PROVIDER]})" \
      "Generate a WireGuard config in your VPN provider's account page" \
      "Copy PrivateKey and the IPv4 Address from its [Interface] section" \
      "Provider-specific notes: https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers"
  fi
  ask_secret WIREGUARD_PRIVATE_KEY "WireGuard PrivateKey" '^[A-Za-z0-9+/]{43}=$'
  ask_req WIREGUARD_ADDRESSES "WireGuard Address (IPv4/CIDR)" '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' 10.64.12.34/32
fi

[[ $P_PWR && -z "$RENDER_ONLY" ]] && load_env /etc/power-status.env
if [[ $P_UPD || $P_MON || $P_WEEKLY || $P_QBTX || $P_PWR ]]; then
  guide "Discord webhooks (alerts land in a Discord channel)" \
    "In your Discord server: Server Settings → Integrations → Webhooks → New Webhook" \
    "Pick the channel it should post in (one channel for everything is fine)" \
    "Click 'Copy Webhook URL'. It starts with https://discord.com/api/webhooks/" \
    "Repeat for each alert if you want them in separate channels"
  [[ $P_UPD ]]    && ask_webhook DIUN_DISCORD_WEBHOOK "new image notifications (Diun)"
  [[ $P_MON ]]    && ask_webhook STORAGE_WATCHER_DISCORD_WEBHOOK "disk-space alerts"
  [[ $P_QBTX ]]   && ask_webhook SEED_WATCHER_DISCORD_WEBHOOK "torrent seeding alerts"
  [[ $P_WEEKLY ]] && ask_webhook WEEKLY_REPORT_DISCORD_WEBHOOK "the weekly report"
  [[ $P_PWR ]]    && ask_webhook POWER_STATUS_WEBHOOK "power-loss alerts"
fi

if [[ $P_UPD ]]; then
  guide "Discord bot token (the update-approval bot)" \
    "Go to https://discord.com/developers/applications → New Application → name it" \
    "Open the Bot tab → Reset Token → Copy (shown once)" \
    "Open OAuth2 → URL Generator: tick scope 'bot', then permissions View Channels, Send Messages, Embed Links, Read Message History" \
    "Open the generated URL and add the bot to your server" \
    "Create a text channel named exactly #updates. The bot posts there" \
    "Back in the developer portal, Installation → Install Link: None, then Bot tab → turn off 'Public Bot', so nobody else can add it"
  ask_secret UPDATE_BOT_TOKEN "Bot token" '^[A-Za-z0-9._-]{50,}$'
  guide "Your Discord user ID (only these IDs can press Approve)" \
    "Discord → User Settings → Advanced → turn on Developer Mode" \
    "Right-click your own name → Copy User ID (a long number)" \
    "Several people? Separate the IDs with commas"
  ask_req APPROVER_IDS "Approver user ID(s)" '^[0-9]{15,20}(,[0-9]{15,20})*$' 123456789012345678
  # other containers could read the one made by earlier versions: make a new one once
  [[ -f $CONF_DIR/updater.env ]] || V[WATCHTOWER_HTTP_API_TOKEN]=$(openssl rand -hex 24)
  V[WATCHTOWER_HTTP_API_TOKEN]=${V[WATCHTOWER_HTTP_API_TOKEN]:-${V[WATCHTOWER_TOKEN]:-$(openssl rand -hex 24)}}
  V[WATCHTOWER_TOKEN]=${V[WATCHTOWER_HTTP_API_TOKEN]}
  ok "Watchtower API token ready (for Watchtower and the update script, not for the bot)"
fi

if [[ $P_CF ]]; then
  guide "Cloudflare Tunnel token (needs a domain on Cloudflare)" \
    "Go to https://one.dash.cloudflare.com → Networks → Tunnels → Create a tunnel → Cloudflared" \
    "Name it (e.g. 'nas') → Save" \
    "On 'Install and run a connector' pick Docker, then copy only the long token after '--token' (starts with eyJ)" \
    "Next → Public Hostname: subdomain 'jellyfin', your domain, Service HTTP → host.docker.internal:8096 → Save"
  ask_secret TUNNEL_TOKEN "Tunnel token" '^eyJ[A-Za-z0-9_=-]+$'
fi

# write_secret_file <path> <content>: mode 600, owned by the user, never written through a link
write_secret_file() {
  local f=$1 dir tmpf; dir=$(dirname "$f")
  [[ -L $f || -L $dir ]] && die "$f (or its folder) is a symlink; refusing to write a secret through it"
  tmpf=$(mktemp "$dir/.$(basename "$f").XXXXXX")   # created 600 with O_EXCL
  printf '%s' "$2" > "$tmpf"; chmod 600 "$tmpf"; own "$tmpf"
  mv -fT "$tmpf" "$f"
}

# Portainer's admin password is set before its first start, so its open
# "create the first admin" page (which controls the Docker socket) is never on the LAN.
# Once Portainer has its database it ignores the file, so the installer then swaps the
# real password for a random placeholder (compose still needs the file to exist).
PORTAINER_PW_FILE="$STACKS/portainer/admin_password"
PORTAINER_DB="$APPDATA/portainer/portainer.db"
if [[ $P_PORT ]] && foreign_container portainer; then
  warn "a 'portainer' container already exists that this installer didn't create; leaving it alone"
  say "  The stacks will be started with plain docker compose. To use this repo's Portainer instead: find the"
  say "  old one's data (docker inspect portainer → Mounts), copy it to $APPDATA/portainer,"
  say "  run 'docker rm -f portainer', then re-run the installer."
  P_PORT=
fi
if [[ $P_PORT ]]; then
  if [[ -e $PORTAINER_DB ]]; then
    write_secret_file "$PORTAINER_PW_FILE" "$(openssl rand -hex 24)"
    say "  Portainer is already set up. Enter its admin login so the installer can deploy your stacks through it."
    ask PT_USER "Portainer username" admin
    ask_secret PORTAINER_ADMIN_PASSWORD "Portainer password (used now, not saved)" '' raw
  else
    say "  Choose the password for Portainer's 'admin' user (12+ characters, no spaces)."
    ask_secret PORTAINER_ADMIN_PASSWORD "Portainer admin password" '^.{12,}$' nospace
    write_secret_file "$PORTAINER_PW_FILE" "${V[PORTAINER_ADMIN_PASSWORD]}"
    V[PT_USER]=admin
  fi
fi

# phase-1 .env files (the apps themselves don't need keys yet)
[[ $P_VPN ]] && write_env pirate WIREGUARD_PRIVATE_KEY WIREGUARD_ADDRESSES
[[ $P_UPD ]] && write_env updates WATCHTOWER_HTTP_API_TOKEN DIUN_DISCORD_WEBHOOK
[[ $P_CF ]]  && write_env cloudflared TUNNEL_TOKEN

# remember the choices for next time
mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
write_env_file "$SAVED" TZ_NAME DATA_DIR APPDATA STACKS GH_USER VPN_PROVIDER VPN_COUNTRY \
  P_MEDIA P_ARR P_VPN P_HOME P_PORT P_UPD P_MON P_SCRUT P_WEEKLY P_QBTX P_CF P_PWR

# ---------------------------------------------------------------- 6. start the apps
step "6/8  Starting the apps"
PT_JWT=
if [[ $P_PORT ]]; then
  compose_up portainer   # first and with plain compose: it deploys everything after it
  if [[ -z "$RENDER_ONLY" ]]; then
    # 204 = an admin exists. From then on Portainer never reads the file again,
    # so don't leave the real password lying on disk (or in backups of ~/stacks).
    for ((i=0; i<40; i++)); do
      [[ $(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1:9443/api/users/admin/check || true) == 204 ]] && break
      sleep 3
    done
    if ((i < 40)); then
      write_secret_file "$PORTAINER_PW_FILE" "$(openssl rand -hex 24)"
    else
      warn "couldn't confirm Portainer's admin yet; $PORTAINER_PW_FILE still holds the password (re-run the installer later to clear it)"
    fi
    for try in 1 2 3; do
      PT_JWT=$(PT_USER=${V[PT_USER]} PT_PASS=${V[PORTAINER_ADMIN_PASSWORD]} pt login) && break
      PT_JWT=
      ((try < 3)) || break
      warn "Portainer didn't accept that login. Try again"
      unset 'V[PORTAINER_ADMIN_PASSWORD]'
      ask PT_USER "Portainer username" admin
      ask_secret PORTAINER_ADMIN_PASSWORD "Portainer password" '' raw
    done
    if [[ -n $PT_JWT ]]; then ok "logged in to Portainer; it will deploy the stacks"
    else yesno "Couldn't log in to Portainer. Start the stacks with plain docker compose instead? That replaces changes you made in Portainer" n \
           || die "stopped. Re-run the installer once you have the Portainer login"; fi
  fi
fi
put_script "$REPO/services/docker-filter/docker_filter.py" "$APPDATA/docker-filter/docker_filter.py" socket-proxy socket-proxy-logs
deploy socket-proxy; restart_changed socket-proxy socket-proxy-logs
[[ $P_VPN ]]   && deploy pirate
[[ $P_ARR ]]   && deploy arr
[[ $P_MEDIA ]] && deploy media
[[ $P_UPD ]]   && deploy updates
[[ $P_CF ]]    && deploy cloudflared
if [[ $P_SCRUT ]]; then
  deploy scrutiny
  # first scan now; otherwise the page stays empty until midnight
  if [[ -z "$RENDER_ONLY" ]]; then
    for ((i=0; i<20; i++)); do curl -fs -o /dev/null "http://127.0.0.1:8081/api/health" && break; sleep 3; done
    if ! docker exec scrutiny /opt/scrutiny/bin/scrutiny-collector-metrics run >/dev/null 2>&1; then
      warn "first disk scan didn't finish; Scrutiny tries again at midnight (docker logs scrutiny)"
    elif curl -s http://127.0.0.1:8081/api/summary | grep -q '"summary":{}'; then
      warn "no disk reported S.M.A.R.T. data, so Scrutiny's page is empty (normal in a VM: virtual disks have none)"
    else ok "first disk scan done"; fi
  fi
fi

# ---------------------------------------------------------------- 7. keys the apps generate
own_url() { # own_url KEY <port>   follow a changed LAN IP, but keep an address you set yourself
  [[ -n ${V[$1]:-} && ! ${V[$1]} =~ ^http://([0-9]{1,3}\.){3}[0-9]{1,3}:$2$ ]] || V[$1]=http://$LAN_IP:$2
}
step "7/8  API keys from the apps"
APIKEY_RE='^[A-Za-z0-9_-]{20,}$'   # what a key read from an app's config must look like
arr_key() { # arr_key <app> -> reads <ApiKey> from the app's config.xml
  local f="$APPDATA/$1/config.xml"
  if [[ -n "$RENDER_ONLY" ]]; then echo "RENDERED_$1"; return; fi
  wait_file "$f" 120 || { warn "$1 hasn't written its config yet" >&2; return 0; }
  timeout 10 sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$f" | head -1
}
if [[ $P_ARR ]]; then
  say "  Sonarr, Radarr, Lidarr and Prowlarr create their API keys on first start. Reading them…"
  for app in sonarr radarr lidarr prowlarr; do
    k=$(arr_key $app); up=${app^^}
    if [[ $k =~ $APIKEY_RE || -n "$RENDER_ONLY" ]]; then V[HOMEPAGE_VAR_${up}_KEY]=$k; ok "$app key found"
    else guide "$app API key" "Open http://$LAN_IP:$(case $app in sonarr) echo 8989;; radarr) echo 7878;; lidarr) echo 8686;; prowlarr) echo 9696;; esac)" "Settings → General → Security → API Key → copy"
         ask_secret "HOMEPAGE_VAR_${up}_KEY" "$app API key" '^[a-f0-9]{32}$'; fi
  done
  bz="$APPDATA/bazarr/config/config.yaml"
  if [[ -z "$RENDER_ONLY" ]] && wait_file "$bz" 120; then
    k=$(timeout 10 awk '/^auth:/{f=1;next} f&&/^[^ ]/{f=0} f&&/apikey:/{print $2; exit}' "$bz" || true)
    [[ $k =~ $APIKEY_RE ]] && { V[HOMEPAGE_VAR_BAZARR_KEY]=$k; ok "bazarr key found"; }
  fi
  # These apps can run commands and delete media, and every container and device on your
  # network can reach them, so a login must be required from local addresses too.
  open_apps=()
  if [[ -z "$RENDER_ONLY" ]]; then
    for app in sonarr radarr lidarr prowlarr; do
      a=$(timeout 10 sed -n 's:.*<AuthenticationMethod>\(.*\)</AuthenticationMethod>.*:\1:p;s:.*<AuthenticationRequired>\(.*\)</AuthenticationRequired>.*:\1:p' "$APPDATA/$app/config.xml" 2>/dev/null || true)
      [[ $a == *None* || $a == *External* || $a == *DisabledForLocalAddresses* || -z $a ]] && open_apps+=("$app")
    done
    a=$(timeout 10 awk '/^auth:/{f=1;next} f&&/^[^ ]/{f=0} f&&/ type:/{print $2; exit}' "$bz" 2>/dev/null || true)
    [[ $a == form || $a == basic ]] || open_apps+=(bazarr)
  fi
  if ((${#open_apps[@]})); then
    warn "no login required yet, at least from your own network: ${open_apps[*]}"
    guide "Turn on logins (do this before anything else)" \
      "Sonarr :8989, Radarr :7878, Lidarr :8686, Prowlarr :9696: open each, set Authentication to Forms, Authentication Required to Enabled, and pick a username and password" \
      "Bazarr http://$LAN_IP:6767: Settings → General → Security → Authentication: Form, username and password → Save"
    pause
  fi
  [[ -n ${V[HOMEPAGE_VAR_BAZARR_KEY]:-} ]] || { guide "Bazarr API key" "Open http://$LAN_IP:6767" "Settings → General → Security → API Key → copy"; ask_secret HOMEPAGE_VAR_BAZARR_KEY "Bazarr API key" '^[a-f0-9]{32}$'; }
fi

# qBittorrent's temporary WebUI password changes every time the container starts
# (a re-run's `compose up` recreating it, a gluetun restart, a reboot), so the one
# read from the logs was often stale. Instead the installer writes the login you
# choose straight into qBittorrent.conf, as the PBKDF2 hash qBittorrent stores itself.
QBT_CONF="$APPDATA/qbittorrent/qBittorrent/qBittorrent.conf"
# qbt_set_login <user> <pass>   (qBittorrent is stopped while its config is edited)
#   0 = set and confirmed by logging in   1 = config not changed   2 = config changed, login not confirmed
qbt_set_login() {
  wait_file "$QBT_CONF" 180 || { warn "qBittorrent hasn't written $QBT_CONF yet (is the VPN up? docker logs gluetun)"; return 1; }
  docker stop qbittorrent >/dev/null || return 1
  if ! QBT_USER=$1 QBT_PASS=$2 timeout 30 python3 -I - "$QBT_CONF" <<'PY'
import base64, hashlib, os, stat, sys

# The qBittorrent folder is writable by the (internet-facing) container and this
# runs as root: never follow a link planted there. Read through O_NOFOLLOW, write a
# new file next to it and rename it over the old one (the rename replaces a link
# itself, never its target).
d, name = os.path.split(sys.argv[1])
try:
    dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
except OSError as e:
    sys.exit("  ! not editing %s: %s (a symlink there is refused on purpose)" % (sys.argv[1], e.strerror))
st = os.fstat(fd)
if not stat.S_ISREG(st.st_mode):
    sys.exit("qBittorrent.conf is not a regular file; not touching it")
with os.fdopen(fd, encoding="utf-8") as f:
    lines = f.read().splitlines()

def setkeys(section, values, replace_only=None, add_missing=True, drop=()):
    """Set key=value pairs in [section]. With replace_only, an existing key is only
    changed while it still holds one of the listed (default) values."""
    s = next((i for i, l in enumerate(lines) if l.strip() == "[%s]" % section), None)
    if s is None:
        if not add_missing:
            return
        if lines and lines[-1].strip():
            lines.append("")
        lines.append("[%s]" % section); s = len(lines) - 1
    e = next((i for i in range(s + 1, len(lines)) if lines[i].startswith("[")), len(lines))
    body = [l for l in lines[s + 1:e] if l.strip()]
    cur = dict(l.split("=", 1) for l in body if "=" in l)
    todo = {}
    for k, v in values.items():
        if k not in cur:
            if add_missing:
                todo[k] = v
        elif replace_only is None or cur[k] in replace_only[k]:
            todo[k] = v
    body = [l for l in body if l.split("=", 1)[0] not in todo and l.split("=", 1)[0] not in drop]
    lines[s + 1:e] = body + ["%s=%s" % kv for kv in todo.items()] + ([""] if e < len(lines) else [])

salt = os.urandom(16)
key = hashlib.pbkdf2_hmac("sha512", os.environ["QBT_PASS"].encode(), salt, 100000, 64)
login = {"Username": os.environ["QBT_USER"],
         "Password_PBKDF2": '"@ByteArray(%s:%s)"' % (base64.b64encode(salt).decode(), base64.b64encode(key).decode())}
legacy = tuple("WebUI\\" + k for k in ("Username", "Password_PBKDF2", "Password_ha1"))
if any(l.strip() == "[WebUI]" for l in lines):
    # qBittorrent 5.x (config migrated): [WebUI] Username= / Password_PBKDF2=. Old
    # [Preferences] WebUI\... copies are ignored there, so drop them to avoid confusion.
    setkeys("WebUI", login)
    setkeys("Preferences", {}, add_missing=False, drop=legacy)
else:
    # qBittorrent 4.x (or not migrated yet; 5.x moves these on its next start)
    setkeys("Preferences", {"WebUI\\" + k: v for k, v in login.items()}, drop=legacy[2:])
# Save paths: linuxserver's defaults (/downloads/...) aren't mounted here. qBittorrent
# 4.4+ reads [BitTorrent] Session\...; older ones [Preferences] Downloads\... .
# Only defaults are changed, so a path you picked yourself is kept.
dl, inc = "/data/downloads/", "/data/downloads/incomplete/"
setkeys("BitTorrent", {"Session\\DefaultSavePath": dl, "Session\\TempPath": inc},
        replace_only={"Session\\DefaultSavePath": {"/downloads/", "/downloads"},
                      "Session\\TempPath": {"/downloads/incomplete/", "/downloads/incomplete"}})
setkeys("Preferences", {"Downloads\\SavePath": dl, "Downloads\\TempPath": inc}, add_missing=False,
        replace_only={"Downloads\\SavePath": {"/downloads/", "/downloads"},
                      "Downloads\\TempPath": {"/downloads/incomplete/", "/downloads/incomplete"}})

tmp = ".%s.installer-tmp" % name
try:
    os.unlink(tmp, dir_fd=dfd)
except FileNotFoundError:
    pass
wfd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
with os.fdopen(wfd, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
    f.flush()
    os.fchown(f.fileno(), st.st_uid, st.st_gid)
    os.fchmod(f.fileno(), stat.S_IMODE(st.st_mode))
    os.fsync(f.fileno())
os.replace(tmp, name, src_dir_fd=dfd, dst_dir_fd=dfd)
PY
  then docker start qbittorrent >/dev/null; return 1; fi
  docker start qbittorrent >/dev/null || return 2
  # Confirm by logging in through the API (password on stdin, not in the process list).
  # Retry only while it isn't answering yet: every "Fails." counts toward qBittorrent's
  # 5-strikes IP ban, so stop at the first one.
  # qBittorrent 5.x: 204 = ok, 401 = wrong login, 403 = IP banned. Older: 200 with "Ok." / "Fails.".
  local i out code body
  for ((i=0; i<40; i++)); do
    out=$(printf '%s' "$2" | curl -s --max-time 5 -w '\n%{http_code}' --data-urlencode "username=$1" --data-urlencode "password@-" \
          "http://$LAN_IP:8080/api/v2/auth/login" || true)
    code=${out##*$'\n'}; body=${out%$'\n'*}
    case $code:$body in
      204:*|200:Ok.)  return 0 ;;
      401:*|200:Fails.) warn "qBittorrent rejected the new login"; return 2 ;;
      403:*)          warn "qBittorrent has blocked this IP after failed logins ('docker restart qbittorrent' clears it)"; return 2 ;;
    esac
    sleep 3   # 000 = not answering yet (VPN still connecting)
  done
  warn "qBittorrent's web page didn't answer within 2 minutes (VPN still connecting? docker logs gluetun)"; return 2
}
qbt_temp_pass() { # temporary password from the *current* container start only, waiting up to ~90s
  local since i p
  since=$(docker inspect -f '{{.State.StartedAt}}' qbittorrent 2>/dev/null) || return 0
  for ((i=0; i<30; i++)); do
    p=$(docker logs --since "$since" qbittorrent 2>&1 | sed -n 's/.*temporary password is provided for this session: *//p' | tail -1 | tr -cd '[:alnum:]')
    [[ -n $p ]] && { printf '%s' "$p"; return 0; }
    sleep 3
  done
}

if [[ $P_VPN ]]; then
  say "  Choose qBittorrent's web login. The installer sets it for you (no temporary password)."
  ask_req QBT_USER "qBittorrent username" '^[A-Za-z0-9][A-Za-z0-9._@-]*$' admin admin
  ask_secret QBT_PASS "qBittorrent password (6+ characters, no spaces or ', not ending in \\)" "^[^']{5,}[^'\\\\]\$" nospace
  rc=0
  if [[ -n "$RENDER_ONLY" ]]; then
    ok "(render-only) would write the qBittorrent login into qBittorrent.conf"
  else
    qbt_set_login "${V[QBT_USER]}" "${V[QBT_PASS]}" || rc=$?
  fi
  case $rc in
    0) [[ -n "$RENDER_ONLY" ]] || ok "qBittorrent login set and checked: http://$LAN_IP:8080 as ${V[QBT_USER]} (downloads go to /data/downloads)" ;;
    2) warn "The login is saved in qBittorrent's config but couldn't be confirmed yet."
       guide "qBittorrent login" \
         "Open http://$LAN_IP:8080 (give the VPN a minute)" \
         "Log in as '${V[QBT_USER]}' with the password you just chose. There's no temporary password any more" \
         "Blocked after wrong tries? 'docker restart qbittorrent' clears it" \
         "Still rejected? Re-run the installer; it rewrites the login"
       pause ;;
    *) warn "Couldn't set the qBittorrent login automatically. Set it by hand:"
       tmp=$(qbt_temp_pass)
       guide "qBittorrent login (you choose it)" \
         "Open http://$LAN_IP:8080 (it can take a minute while the VPN connects)" \
         "Log in as 'admin'${tmp:+ with the temporary password: $tmp}${tmp:- (no temporary password since this start, so one is probably already set; check with 'docker logs qbittorrent')}" \
         "The temporary password changes whenever the container restarts. If it's rejected, run 'docker logs qbittorrent' for the newest one" \
         "5 wrong tries block your IP for a while; 'docker restart qbittorrent' clears it (and prints a new temporary password)" \
         "Tools → Options → WebUI → Authentication: set username '${V[QBT_USER]}' and the password you just typed → Save" \
         "While there, Downloads → Default Save Path: /data/downloads"
       pause ;;
  esac
  V[HOMEPAGE_VAR_QBITTORRENT_PASSWORD]=${V[QBT_PASS]}
  own_url QBT_URL 8080
fi

if [[ $P_MEDIA ]]; then
  if [[ $P_HOME ]]; then
    guide "Jellyfin API key (copied from Jellyfin itself, not from Seerr)" \
      "Open http://$LAN_IP:8096 and finish the setup wizard (admin user; add libraries /data/media/movies, /data/media/tv, /data/media/music)" \
      "In Jellyfin: ☰ → Dashboard → API Keys → + → name it 'homepage' → copy the key" \
      "Paste it below. The dashboard uses it to show what's playing"
    ask_secret HOMEPAGE_VAR_JELLYFIN_KEY "Jellyfin API key (from port 8096)" '^[a-f0-9]{32}$'
  else
    say "  Open http://$LAN_IP:8096 and finish Jellyfin's setup wizard (libraries are under /data/media)."
  fi
  # Seerr writes its own key to settings.json on first start
  seerr_key() {
    local f="$APPDATA/seerr/settings.json" key
    if [[ -n "$RENDER_ONLY" ]]; then echo RENDERED_seerr; return; fi
    wait_file "$f" 120 || return 0
    key=$(timeout 10 python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["main"]["apiKey"])' "$f" 2>/dev/null) || return 0
    [[ $key =~ ^[A-Za-z0-9=+/]{20,}$ ]] && printf '%s\n' "$key"
    return 0
  }
  k=$(seerr_key)
  if [[ -n $k ]]; then V[SEERR_KEY]=$k; ok "seerr key found"; fi
  guide "Seerr setup (no key to copy unless asked below)" \
    "Open http://$LAN_IP:5055 → sign in with your Jellyfin username and password (server http://$LAN_IP:8096)" \
    "Finish the setup (connect Sonarr/Radarr if you installed them, using their keys)" \
    "Seerr's settings show two API keys. Settings → Jellyfin is Jellyfin's key, which Seerr fills in itself: leave it alone. Settings → General is Seerr's own key, the one the dashboard and weekly report use"
  if [[ -n $k ]]; then pause
  else ask_secret SEERR_KEY "Seerr's own API key (Seerr → Settings → General)" '^[A-Za-z0-9=+/]{20,}$'; fi
  V[HOMEPAGE_VAR_SEERR_KEY]=${V[SEERR_KEY]}
  own_url SEERR_URL 5055
fi

# ---------------------------------------------------------------- 8. dashboard, automation, host units
step "8/8  Dashboard, automation and host services"
if [[ $P_HOME ]]; then
  # not asked this time? keep the name the dashboard already uses
  [[ ${V[QBT_USER]:-} ]] || V[QBT_USER]=$(sed -n 's/^QBT_USER=//p' "$STACKS/automation/.env" 2>/dev/null | tr -cd 'A-Za-z0-9._@-' || true)
  # only the services you picked go on the dashboard
  hide=(); cockpit=
  [[ $P_MEDIA ]] || hide+=(Jellyfin Seerr)
  [[ $P_ARR ]]   || hide+=(Sonarr Radarr Lidarr Bazarr Prowlarr FlareSolverr)
  [[ $P_VPN ]]   || hide+=(qBittorrent Gluetun)
  [[ $P_QBTX ]]  || hide+=("Torrent Breakdown")
  [[ $P_PORT ]]  || hide+=(Portainer)
  [[ $P_SCRUT ]] || hide+=(Scrutiny)
  [[ $P_MON && -z $MDSTAT_SKIP ]] || hide+=("RAID Status")
  [[ ${V[TS_IP]:-} ]] || hide+=("Remote (Tailscale)")
  # Cockpit isn't installed by this script, but shown if you have it
  [[ -z "$RENDER_ONLY" ]] && systemctl cat cockpit.socket >/dev/null 2>&1 && cockpit=1
  [[ $cockpit ]] || hide+=(Cockpit)
  for f in "$REPO"/config/homepage/*; do
    n=$(basename "$f"); t="$STACKS/homepage/.$n.tmp"; render "$f" "$t"
    if [[ $n == services.yaml ]]; then
      sed -i "s#^\(          username:\) admin\$#\1 ${V[QBT_USER]:-admin}#" "$t"
      [[ $cockpit ]] || sed -i '\#^        href: .*:9090/storage$#d' "$t"   # RAID Status links to Cockpit
      python3 -I "$REPO/host/lib/dashboard_services.py" drop "$t" ${hide[@]+"${hide[@]}"} > "$t.2"; mv "$t.2" "$t"
      # a file you customised is kept, minus the installer's own entries for services you no longer pick
      mine="$APPDATA/homemanager/$n" last="$STACKS/homepage/.installed/$n"
      if [[ -f $mine && ! -L $mine && -f $last ]] && ! cmp -s "$mine" "$last"; then
        if python3 -I "$REPO/host/lib/dashboard_services.py" prune "$mine" "$last" "$t" > "$t.2" && ! cmp -s <(sed -e '$a\' "$mine") "$t.2"; then
          backup "$mine"; put_file "$t.2" "$mine"; say "  took services you didn't pick off your dashboard"
        fi
        rm -f "$t.2"
      fi
    fi
    put_config "$t" "$APPDATA/homemanager/$n" "$STACKS/homepage/.installed/$n"
  done
  own "$STACKS/homepage/.installed"
  own "$APPDATA/homemanager"
  write_env homepage HOMEPAGE_VAR_JELLYFIN_KEY HOMEPAGE_VAR_SEERR_KEY HOMEPAGE_VAR_SONARR_KEY HOMEPAGE_VAR_RADARR_KEY \
    HOMEPAGE_VAR_LIDARR_KEY HOMEPAGE_VAR_BAZARR_KEY HOMEPAGE_VAR_PROWLARR_KEY HOMEPAGE_VAR_QBITTORRENT_PASSWORD
  deploy homepage
fi

install_unit() { # install_unit <file> -> /etc/systemd/system, templated
  [[ -n "$RENDER_ONLY" ]] && { render "$REPO/host/systemd/$1" "$RENDER_ONLY/etc/systemd/system/$1"; return; }
  render "$REPO/host/systemd/$1" "/etc/systemd/system/$1"; chmod 644 "/etc/systemd/system/$1"
}
install_bin() { # install_bin <file> -> /usr/local/bin, root-owned 755
  local dst=/usr/local/bin/$1; [[ -n "$RENDER_ONLY" ]] && dst="$RENDER_ONLY/usr/local/bin/$1"
  render "$REPO/host/bin/$1" "$dst"; [[ -n "$RENDER_ONLY" ]] || { chown root:root "$dst"; chmod 755 "$dst"; }
}

if [[ $P_UPD ]]; then
  # Approved updates are applied by root on this machine (apt-apply.sh), not by the bot.
  # Its tokens go where no container can read them.
  UPDATER="$CONF_DIR/updater.env"
  V[WATCHTOWER_URL]=http://$DOCKER_GW:8012/v1/update V[WATCHTOWER_TOKEN]=${V[WATCHTOWER_HTTP_API_TOKEN]}
  V[PORTAINER_URL]='' V[PORTAINER_CERT]='' token=''
  if [[ -n ${PT_JWT:-} ]]; then
    # Earlier versions gave the bot an admin token, readable by other containers: revoke it.
    n=$(pt revoke update-bot) || die "couldn't remove the bot's old Portainer token. Delete it yourself (Portainer → My account → Access tokens), then re-run"
    [[ $n != 0 || -z $OLD_BOT_TOKEN ]] || warn "$OLD_TOKEN_HELP"
    [[ $n == 0 ]] || ok "revoked $n old Portainer token(s) of the update bot"
    pt revoke nas-updater >/dev/null || true
    token=$(PT_PASS=${V[PORTAINER_ADMIN_PASSWORD]} pt token nas-updater) || die "couldn't create Portainer's token for updates"
    V[PORTAINER_URL]=https://127.0.0.1:9443 V[PORTAINER_CERT]=$APPDATA/portainer/certs/cert.pem
  fi
  [[ ${PT_JWT:-} || -z $OLD_BOT_TOKEN ]] || warn "$OLD_TOKEN_HELP"
  V[PORTAINER_TOKEN]=$token
  rm -f "$UPDATER"; RETIRED=' ' write_env_file "$UPDATER" WATCHTOWER_URL WATCHTOWER_TOKEN PORTAINER_URL PORTAINER_TOKEN PORTAINER_CERT
  rm -f "$APPDATA/update-bot/botdata/portainer-cert.pem" "$APPDATA/update-bot/portainer_stacks.py"
  lib="$RENDER_ONLY/usr/local/lib/nas-stack"; mkdir -p "$lib"; cp "$REPO/host/lib/portainer_stacks.py" "$lib/"
  [[ -n "$RENDER_ONLY" ]] || { chown -R root:root "$lib"; chmod 755 "$lib"; chmod 644 "$lib/portainer_stacks.py"; }
  install_bin apt-check.sh; install_bin apt-apply.sh
  for u in apt-check.service apt-check.timer apt-apply.service apt-apply.path; do install_unit $u; done
  if [[ -z "$RENDER_ONLY" ]]; then
    systemctl daemon-reload
    systemctl enable --now apt-check.timer apt-apply.path >/dev/null 2>&1
    systemctl start apt-check.service || warn "the first apt check failed (journalctl -u apt-check.service); it runs again in 6 hours"
  fi
  ok "apt check (every 6h) + approval-triggered apt upgrade installed"
fi

if ((${#AUTO[@]})); then
  V[APPROVER_IDS]=${V[APPROVER_IDS]:-unused}
  write_env automation QBT_URL QBT_USER QBT_PASS SEED_WATCHER_DISCORD_WEBHOOK STORAGE_WATCHER_DISCORD_WEBHOOK \
    WEEKLY_REPORT_DISCORD_WEBHOOK SEERR_URL SEERR_KEY UPDATE_BOT_TOKEN APPROVER_IDS UPDATE_CHANNEL_ID
  for s in $keep; do   # also the ones from an earlier run: their compose definition is updated too
    for p in "$REPO"/services/"$s"/*.{py,txt}; do
      [[ -f $p ]] && put_script "$p" "$APPDATA/$s/$(basename "$p")" "$s"
    done
  done
  deploy automation; restart_changed $keep
fi

if [[ $P_PWR ]]; then
  # first install: this isn't a power loss
  [[ -n "$RENDER_ONLY" || -e /etc/systemd/system/power-status.service ]] || { mkdir -p /var/lib/power-status; date -Iseconds > /var/lib/power-status/clean_shutdown; }
  install_bin power-status-check.sh
  install_unit power-status.service
  mkdir -p "${RENDER_ONLY}/etc/systemd/system/power-status.service.d"
  cp "$REPO/host/systemd/power-status.service.d/webhook.conf" "${RENDER_ONLY}/etc/systemd/system/power-status.service.d/"
  if [[ -z "$RENDER_ONLY" ]]; then
    (umask 077; printf 'POWER_STATUS_WEBHOOK=%s\n' "${V[POWER_STATUS_WEBHOOK]}" > /etc/power-status.env)
    chown root:root /etc/power-status.env; chmod 600 /etc/power-status.env
    systemctl daemon-reload; systemctl enable --now power-status.service >/dev/null 2>&1
  fi
  ok "power-loss alert installed (webhook in /etc/power-status.env, root-only)"
fi

unset 'V[PORTAINER_ADMIN_PASSWORD]'
if [[ $P_PORT ]]; then
  guide "Portainer (manage your stacks)" \
    "Open https://$LAN_IP:9443 and accept the self-signed certificate warning" \
    "Log in as '${V[PT_USER]}' → local → Stacks" \
    "To change a stack, open it → Editor → Update the stack. Re-running the installer asks before replacing your edits" \
    "Only the 'portainer' stack itself shows as 'Limited': Portainer can't manage its own container"
fi

# ---------------------------------------------------------------- done
url() { printf '  %-14s %s://%s:%s\n' "$1" "${3:-http}" "$LAN_IP" "$2"; }
step "Done"
[[ $P_HOME ]]  && url Homepage 3000
[[ $P_MEDIA ]] && { url Jellyfin 8096; url Seerr 5055; }
[[ $P_ARR ]]   && { url Sonarr 8989; url Radarr 7878; url Lidarr 8686; url Bazarr 6767; url Prowlarr 9696; }
[[ $P_VPN ]]   && url qBittorrent 8080
[[ $P_SCRUT ]] && url Scrutiny 8081
[[ $P_PORT ]]  && url Portainer 9443 https
say ""; say "  Next steps:"
if [[ $P_ARR ]]; then
  say "  • In Prowlarr add your indexers, then Settings → Apps → add Sonarr/Radarr/Lidarr (each app's key: Settings → General)"
  say "  • In Sonarr/Radarr/Lidarr add qBittorrent as the download client (host $LAN_IP, port 8080) and root folders under /data/media"
fi
[[ $P_UPD ]] && say "  • The bot posts in #updates when packages or images have updates; press Approve to apply"
say "  • Re-run ${B}sudo ./install.sh${N} any time to add parts or change keys"
say "  • Secrets live in $STACKS/*/.env (mode 600). Don't commit them."
[[ -n "$RENDER_ONLY" ]] && say "  (render-only: files written under $RENDER_ONLY)"
exit 0
