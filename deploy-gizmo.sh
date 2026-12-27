#!/usr/bin/env bash
#
# deploy-gizmo.sh — install the built Gizmo bundles on the devices that host them
#
# Run with no arguments it installs to every device this repo supports, skips
# any device it cannot reach, carries on with the rest, lists the skips at the
# end and exits non-zero if anything was skipped or failed.
#
# This script never builds. Use ./build-gizmo.sh for that.
#
set -uo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR" || exit 1

BUNDLE_NAME="Gizmo"

# ------------------------------------------------------------ device table --
# Self-contained on purpose: this script sources nothing.
#
#   name | transport | ssh target | VST3 dir | CLAP dir | what it is
#
# Gizmo builds VST3 and CLAP only (nih-plug makes no LV2), so the LV2-only
# hosts are deliberately absent — see --help.
DEVICES=(
  "devpi5|local||$HOME/.vst3|$HOME/.clap|the dev Pi 5 itself (jalv/Carla/Ardour, X11 over SSH)"
  "zynthian|ssh|root@zynthian.local|/usr/local/lib/vst3|/usr/local/lib/clap|Zynthian (second Pi 5)"
)

# Devices this repo cannot serve, kept here so --help can say why.
UNSUPPORTED=(
  "pi-Stomp|MOD-UI loads LV2 only; Gizmo has no LV2 build"
  "PiPedal|LV2 only, and the device is a Pi 4"
)

# ---------------------------------------------------------------- defaults --
WANT_DEVICES=()
FORMATS="vst3,clap"
BOARD="pi5"
DRY_RUN=0
DO_RESTART=0
SSH_TIMEOUT=5

# ------------------------------------------------------------------ output --
if [ -t 1 ]; then
  C_RST=$'\033[0m'; C_B=$'\033[1m'; C_OK=$'\033[32m'; C_WARN=$'\033[33m'
  C_ERR=$'\033[31m'; C_DIM=$'\033[2m'
else
  C_RST=''; C_B=''; C_OK=''; C_WARN=''; C_ERR=''; C_DIM=''
fi

say()  { printf '%s\n' "$*"; }
info() { printf '%s==>%s %s\n' "$C_B" "$C_RST" "$*"; }
ok()   { printf '  %s[ ok ]%s %s\n' "$C_OK" "$C_RST" "$*"; }
warn() { printf '  %s[skip]%s %s\n' "$C_WARN" "$C_RST" "$*"; }
err()  { printf '  %s[fail]%s %s\n' "$C_ERR" "$C_RST" "$*" >&2; }
dim()  { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RST"; }

bar() {
  local done=$1 total=$2 label=${3:-} width=30 filled pct
  [ "${DRY_RUN:-0}" -eq 1 ] && return 0
  [ "$total" -lt 1 ] && total=1
  [ "$done" -gt "$total" ] && done=$total
  pct=$(( done * 100 / total ))
  filled=$(( done * width / total ))
  local hashes dots
  hashes=$(printf '%*s' "$filled" '' | tr ' ' '#')
  dots=$(printf '%*s' "$((width - filled))" '' | tr ' ' '.')
  printf '\r  [%s%s] %3d%%  %-30.30s' "$hashes" "$dots" "$pct" "$label"
}

# --------------------------------------------------------------------- help --
usage() {
  cat <<EOF
${C_B}deploy-gizmo.sh${C_RST} — install the built Gizmo bundles on the hosts that run them

  Usage: ./deploy-gizmo.sh [options]

  With no options it installs the VST3 and the CLAP from target/bundled/ to
  every device below, skipping the ones it cannot reach.

${C_B}Options${C_RST}
  -?, -h, --help       Show this text and exit.
  -l, --list           List the devices and their paths, install nothing.
  -d, --device NAME    Install to this device only. Repeat for several
                       (-d devpi5 -d zynthian). Default: all of them.
  -f, --formats LIST   Which formats to install, comma separated:
                       vst3, clap, or both (default: ${FORMATS}).
      --pi4            Take the bundles from target/bundled-pi4/ instead,
                       i.e. the ones ./build-gizmo.sh --pi4 produced.
  -n, --dry-run        Print every copy that would happen and do none of them.
      --restart        After a successful Zynthian install, restart the
                       zynthian service so it rescans the plugins. Off by
                       default: it interrupts whatever is playing.
  -t, --timeout SEC    How long to wait for a device to answer (default ${SSH_TIMEOUT}).

${C_B}Devices and where things are stored${C_RST}
EOF
  local name transport target vst3 clap note
  for entry in "${DEVICES[@]}"; do
    IFS='|' read -r name transport target vst3 clap note <<<"$entry"
    printf '  %s%-10s%s %s\n' "$C_B" "$name" "$C_RST" "$note"
    [ -n "$target" ] && printf '    %-14s %s\n' "reached by" "ssh $target"
    [ -z "$target" ] && printf '    %-14s %s\n' "reached by" "local filesystem"
    printf '    %-14s %s\n' "VST3" "$vst3"
    printf '    %-14s %s\n' "CLAP" "$clap"
  done
  cat <<EOF

${C_B}Not a target for this repo${C_RST}
EOF
  local uname_ ureason
  for entry in "${UNSUPPORTED[@]}"; do
    IFS='|' read -r uname_ ureason <<<"$entry"
    printf '  %-10s %s\n' "$uname_" "$ureason"
  done
  cat <<EOF

${C_B}What Gizmo stores where${C_RST}
  The plugin itself carries no Ensoniq code. At first run it asks for the
  Fizmo OS update and keeps a verified copy in its own data folder, which
  the plugin's SETUP page shows and can open:

      ~/.local/share/Gizmo/        (Linux, per user — XDG data dir)

  Presets and imported .SYX banks live in that same folder; the plugin's own
  factory presets are inside the bundle. Nothing here copies the OS update or
  any ROM to a device: those are yours to put in place per host, once, from
  the plugin's ROM and SETUP pages.

${C_B}Exit status${C_RST}
  0  everything asked for was installed
  1  at least one device was skipped or failed (the reason is listed at the end)
  2  the arguments were wrong, or there is nothing built to install

EOF
}

list_devices() {
  local name transport target vst3 clap note
  printf '%-10s %-24s %-24s %s\n' "DEVICE" "VST3" "CLAP" "HOST"
  for entry in "${DEVICES[@]}"; do
    IFS='|' read -r name transport target vst3 clap note <<<"$entry"
    printf '%-10s %-24s %-24s %s\n' "$name" "$vst3" "$clap" "${target:-local}"
  done
}

# ------------------------------------------------------------- arg parsing --
while [ $# -gt 0 ]; do
  case "$1" in
    -\?|-h|--help)  usage; exit 0 ;;
    -l|--list)      list_devices; exit 0 ;;
    -d|--device)    WANT_DEVICES+=("${2:-}"); shift ;;
    --device=*)     WANT_DEVICES+=("${1#*=}") ;;
    -f|--formats)   FORMATS="${2:-}"; shift ;;
    --formats=*)    FORMATS="${1#*=}" ;;
    --pi4)          BOARD="pi4" ;;
    -n|--dry-run)   DRY_RUN=1 ;;
    --restart)      DO_RESTART=1 ;;
    -t|--timeout)   SSH_TIMEOUT="${2:-}"; shift ;;
    *)              err "unknown option: $1"; say ""; usage; exit 2 ;;
  esac
  shift
done

case "$SSH_TIMEOUT" in ''|*[!0-9]*) err "--timeout needs a number"; exit 2 ;; esac

WANT_VST3=0; WANT_CLAP=0
IFS=',' read -r -a _fmts <<<"$FORMATS"
for f in "${_fmts[@]}"; do
  case "${f,,}" in
    vst3) WANT_VST3=1 ;;
    clap) WANT_CLAP=1 ;;
    '')   ;;
    *)    err "unknown format: $f (want vst3 and/or clap)"; exit 2 ;;
  esac
done
[ $((WANT_VST3 + WANT_CLAP)) -eq 0 ] && { err "no formats selected"; exit 2; }

if [ "$BOARD" = "pi4" ]; then
  SRC_DIR="$REPO_DIR/target/bundled-pi4"
else
  SRC_DIR="$REPO_DIR/target/bundled"
fi

# Validate the device names before touching anything.
if [ ${#WANT_DEVICES[@]} -gt 0 ]; then
  for want in "${WANT_DEVICES[@]}"; do
    found=0
    for entry in "${DEVICES[@]}"; do
      [ "${entry%%|*}" = "$want" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
      err "no such device: $want"
      say ""
      list_devices
      exit 2
    fi
  done
fi

# ------------------------------------------------------------ what we have --
say "${C_B}Gizmo deploy${C_RST}  —  from ${SRC_DIR#"$REPO_DIR"/}"
[ "$DRY_RUN" -eq 1 ] && dim "dry run: nothing will be copied"

SRC_VST3="$SRC_DIR/$BUNDLE_NAME.vst3"
SRC_CLAP="$SRC_DIR/$BUNDLE_NAME.clap"

PAYLOAD=()
if [ "$WANT_VST3" -eq 1 ]; then
  if [ -e "$SRC_VST3" ]; then PAYLOAD+=("vst3")
  else err "not built: $SRC_VST3"; fi
fi
if [ "$WANT_CLAP" -eq 1 ]; then
  if [ -e "$SRC_CLAP" ]; then PAYLOAD+=("clap")
  else err "not built: $SRC_CLAP"; fi
fi

if [ ${#PAYLOAD[@]} -eq 0 ]; then
  say ""
  say "  Nothing to install. Build it first:"
  say "      ./build-gizmo.sh$([ "$BOARD" = pi4 ] && printf ' --pi4')"
  exit 2
fi

for p in "${PAYLOAD[@]}"; do
  case "$p" in
    vst3) ok "$BUNDLE_NAME.vst3  ($(du -sh "$SRC_VST3" | awk '{print $1}'))" ;;
    clap) ok "$BUNDLE_NAME.clap  ($(du -sh "$SRC_CLAP" | awk '{print $1}'))" ;;
  esac
done

HAVE_RSYNC=0
command -v rsync >/dev/null 2>&1 && HAVE_RSYNC=1
[ "$HAVE_RSYNC" -eq 0 ] && dim "rsync not found; falling back to scp -r"

# ------------------------------------------------------------------ helpers --
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -o StrictHostKeyChecking=accept-new)

reachable() {           # reachable <ssh target>
  ssh "${SSH_OPTS[@]}" "$1" true >/dev/null 2>&1
}

push_local() {          # push_local <src> <dest dir>
  local src=$1 dest=$2 base; base="$(basename "$src")"
  if [ "$DRY_RUN" -eq 1 ]; then dim "would copy $base -> $dest/"; return 0; fi
  mkdir -p "$dest" || return 1
  rm -rf "${dest:?}/$base" || return 1
  cp -R "$src" "$dest/" || return 1
}

push_ssh() {            # push_ssh <ssh target> <src> <dest dir>
  local target=$1 src=$2 dest=$3 base; base="$(basename "$src")"
  if [ "$DRY_RUN" -eq 1 ]; then dim "would copy $base -> $target:$dest/"; return 0; fi
  # shellcheck disable=SC2029  # $dest must expand here, from the device table
  ssh "${SSH_OPTS[@]}" "$target" "mkdir -p '$dest'" >/dev/null 2>&1 || return 1
  if [ "$HAVE_RSYNC" -eq 1 ]; then
    rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$src" "$target:$dest/" >/dev/null 2>&1 || return 1
  else
    # shellcheck disable=SC2029  # likewise, expanded here on purpose
    ssh "${SSH_OPTS[@]}" "$target" "rm -rf '$dest/$base'" >/dev/null 2>&1 || return 1
    scp "${SSH_OPTS[@]}" -q -r "$src" "$target:$dest/" >/dev/null 2>&1 || return 1
  fi
}

# --------------------------------------------------------------- the work ---
SKIPPED=()
FAILED=()
INSTALLED=0

for entry in "${DEVICES[@]}"; do
  IFS='|' read -r name transport target vst3_dir clap_dir note <<<"$entry"

  if [ ${#WANT_DEVICES[@]} -gt 0 ]; then
    chosen=0
    for want in "${WANT_DEVICES[@]}"; do [ "$want" = "$name" ] && chosen=1; done
    [ "$chosen" -eq 0 ] && continue
  fi

  say ""
  info "$name — $note"

  if [ "$transport" = "ssh" ]; then
    bar 0 3 "reaching $target"
    if ! reachable "$target"; then
      printf '\r%-60s\r' ""
      warn "$name unreachable at $target — carrying on"
      SKIPPED+=("$name (no answer from $target)")
      continue
    fi
  fi

  total=${#PAYLOAD[@]}
  n=0
  device_failed=0
  for p in "${PAYLOAD[@]}"; do
    n=$((n + 1))
    case "$p" in
      vst3) src="$SRC_VST3"; dest="$vst3_dir" ;;
      clap) src="$SRC_CLAP"; dest="$clap_dir" ;;
    esac
    bar "$((n - 1))" "$total" "$(basename "$src") -> $dest"
    if [ "$transport" = "local" ]; then
      push_local "$src" "$dest" || device_failed=1
    else
      push_ssh "$target" "$src" "$dest" || device_failed=1
    fi
    [ "$device_failed" -eq 1 ] && break
  done
  bar "$total" "$total" "" ; printf '\r%-70s\r' ""

  if [ "$device_failed" -eq 1 ]; then
    err "$name: copying failed (permissions on $dest, or disk full?)"
    FAILED+=("$name (copy failed)")
    continue
  fi

  for p in "${PAYLOAD[@]}"; do
    case "$p" in
      vst3) ok "$name: $BUNDLE_NAME.vst3 -> $vst3_dir" ;;
      clap) ok "$name: $BUNDLE_NAME.clap -> $clap_dir" ;;
    esac
  done
  INSTALLED=$((INSTALLED + 1))

  if [ "$name" = "zynthian" ] && [ "$DO_RESTART" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    if ssh "${SSH_OPTS[@]}" "$target" "systemctl restart zynthian" >/dev/null 2>&1; then
      ok "zynthian service restarted"
    else
      warn "could not restart the zynthian service — restart it from the UI"
    fi
  fi
done

# ----------------------------------------------------------------- summary --
say ""
say "${C_B}Summary${C_RST}"
say "  installed on $INSTALLED device(s)"

if [ ${#SKIPPED[@]} -gt 0 ]; then
  say "  skipped:"
  for s in "${SKIPPED[@]}"; do printf '    %s- %s%s\n' "$C_WARN" "$s" "$C_RST"; done
fi
if [ ${#FAILED[@]} -gt 0 ]; then
  say "  failed:"
  for f in "${FAILED[@]}"; do printf '    %s- %s%s\n' "$C_ERR" "$f" "$C_RST"; done
fi

if [ $(( ${#SKIPPED[@]} + ${#FAILED[@]} )) -gt 0 ]; then
  say ""
  say "  Rerun for just the ones that missed, e.g."
  say "      ./deploy-gizmo.sh -d zynthian"
  exit 1
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$INSTALLED" -gt 0 ]; then
  say ""
  say "  Each host needs the Fizmo OS update once, through the plugin's own"
  say "  SETUP/ROM pages. ./deploy-gizmo.sh -? says where that is kept."
fi
say ""
exit 0
