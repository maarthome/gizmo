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
#   name | transport | ssh target | board | VST3 dir | CLAP dir | LV2 dir | data dir | what it is
#
# A dash means the device does not load that format. The board column matters:
# a Pi 5 build is tuned for cortex-a76 and will not run on the Pi 4, so a Pi 4
# device is only served by what ./build-gizmo.sh --pi4 produced.
DEVICES=(
  "devpi5|local||pi5|$HOME/.vst3|$HOME/.clap|$HOME/.lv2|$HOME/.local/share/gizmo|the dev Pi 5 itself (jalv/Carla/Ardour, X11 over SSH)"
  "zynthian|ssh|root@zynthian.local|pi5|/usr/local/lib/vst3|/usr/local/lib/clap|/usr/local/lib/lv2|/root/.local/share/gizmo|Zynthian (second Pi 5)"
  "pistomp|ssh|pistomp@pistomp.local|pi5|-|-|/home/pistomp/.lv2|/home/pistomp/.local/share/gizmo|pi-Stomp, MOD-UI (LV2 only)"
  "pipedal|ssh|pipedal@pipedal.local|pi4|-|-|/usr/lib/lv2|/home/pipedal/.local/share/gizmo|PiPedal (LV2 only, and a Pi 4)"
)

# ---------------------------------------------------------------- defaults --
WANT_DEVICES=()
FORMATS="vst3,clap,lv2"
BOARD="pi5"
DRY_RUN=0
DO_RESTART=0
SSH_TIMEOUT=5
OS_FILE=""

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
  local made=$1 total=$2 label=${3:-} width=30 filled pct hashes dots
  [ "${DRY_RUN:-0}" -eq 1 ] && return 0
  [ "$total" -lt 1 ] && total=1
  [ "$made" -gt "$total" ] && made=$total
  pct=$(( made * 100 / total ))
  filled=$(( made * width / total ))
  hashes=$(printf '%*s' "$filled" '' | tr ' ' '#')
  dots=$(printf '%*s' "$((width - filled))" '' | tr ' ' '.')
  printf '\r  [%s%s] %3d%%  %-30.30s' "$hashes" "$dots" "$pct" "$label"
}

clear_bar() { [ "${DRY_RUN:-0}" -eq 1 ] || printf '\r%-72s\r' ""; }

# --------------------------------------------------------------------- help --
usage() {
  cat <<EOF
${C_B}deploy-gizmo.sh${C_RST} — install the built Gizmo bundles on the hosts that run them

  Usage: ./deploy-gizmo.sh [options]

  With no options it installs every format it finds in target/bundled/ to
  every Pi 5 device below, skipping the ones it cannot reach.

${C_B}Options${C_RST}
  -?, -h, --help       Show this text and exit.
  -l, --list           List the devices and their paths, install nothing.
  -d, --device NAME    Install to this device only. Repeat for several
                       (-d pistomp -d zynthian). Default: all that match the
                       board being deployed.
  -f, --formats LIST   Which formats to install, comma separated:
                       vst3, clap, lv2, or any mix (default: ${FORMATS}).
                       A device only ever gets the formats it loads.
      --pi4            Take the bundles from target/bundled-pi4/ and install
                       to the Pi 4 devices instead of the Pi 5 ones. A Pi 5
                       build is tuned for cortex-a76 and will not run on a
                       Pi 4, so the two never cross.
      --os FILE        Also install the Fizmo OS update in each device's data
                       folder as fizmo-os.bin. Takes the zip, the MIDI file
                       inside it, or an unpacked 1 MB image -- the plugin
                       reads all three. The LV2 has no SETUP page to load it
                       from, so for the pi-Stomp and PiPedal this is the only
                       way to get the instrument making sound.
  -n, --dry-run        Print every copy that would happen and do none of them.
      --restart        After a successful Zynthian install, restart the
                       zynthian service so it rescans the plugins. Off by
                       default: it interrupts whatever is playing.
  -t, --timeout SEC    How long to wait for a device to answer (default ${SSH_TIMEOUT}).

${C_B}Devices and where things are stored${C_RST}
EOF
  local name transport target board vst3 clap lv2 data note
  for entry in "${DEVICES[@]}"; do
    IFS='|' read -r name transport target board vst3 clap lv2 data note <<<"$entry"
    printf '  %s%-10s%s %s\n' "$C_B" "$name" "$C_RST" "$note"
    if [ -n "$target" ]; then
      printf '    %-14s %s\n' "reached by" "ssh $target"
    else
      printf '    %-14s %s\n' "reached by" "local filesystem"
    fi
    printf '    %-14s %s\n' "board" "$board"
    [ "$vst3" != "-" ] && printf '    %-14s %s\n' "VST3" "$vst3"
    [ "$clap" != "-" ] && printf '    %-14s %s\n' "CLAP" "$clap"
    [ "$lv2"  != "-" ] && printf '    %-14s %s\n' "LV2" "$lv2"
    printf '    %-14s %s\n' "data (OS)" "$data"
  done
  cat <<EOF

${C_B}What Gizmo stores where${C_RST}
  The plugin itself carries no Ensoniq code. It reads the Fizmo OS update
  from its own data folder, per user on each host:

      ~/.local/share/gizmo/fizmo-os.bin     (or \$GIZMO_DATA_DIR)

  Presets, imported .SYX banks and any wave ROM you load live in that same
  folder. Nothing here copies the OS update or a ROM to a device -- those are
  yours to put in place per host, once. Until that file is there the plugin
  loads and stays silent, and costs no CPU while it waits.

  The VST3 and CLAP have the full interface. The LV2 has none of its own:
  MOD-UI, PiPedal and zynthian build their controls from its ports -- the
  five FIZMO dials, the mod wheel, pressure, MIDI volume and an output
  level -- and presets change over MIDI program change.

${C_B}Seeing the interface${C_RST}
  The VST3 and CLAP editors draw their background with OpenGL and need a
  3.2 core context. Where to run them, per display:

    SSH with -X          works: the context comes from the X server at the
                         other end (your PC), which has real OpenGL.
    zynthian :1 (VNC)    Xtigervnc offers no usable GLX, so the editor dies
                         with GLXBadFBConfig and takes the host down with
                         it. Prefix the command and it works, in software:

                             LIBGL_ALWAYS_SOFTWARE=1 DISPLAY=:1 \\
                               carla-single vst3 /usr/local/lib/vst3/Gizmo.vst3

                         That is noVNC port 6081. llvmpipe draws the 3D
                         background slowly, but it is fine for setting up.
    zynthian :0          the real screen, with a GPU, behind x11vnc on noVNC
                         port 6080 -- but it is the 800x480 panel with
                         zynthian-ui fullscreen on it, and the editor window
                         is 800x600.

  The LV2 has no editor at all, on any display. In Carla it shows its nine
  controls and no GUI button; that is not a fault.

${C_B}Exit status${C_RST}
  0  everything asked for was installed
  1  at least one device was skipped or failed (the reason is listed at the end)
  2  the arguments were wrong, or there is nothing built to install

EOF
}

list_devices() {
  local name transport target board vst3 clap lv2 data note
  printf '%-10s %-6s %-22s %-22s %-32s %s\n' \
    "DEVICE" "BOARD" "VST3" "CLAP" "LV2" "HOST"
  for entry in "${DEVICES[@]}"; do
    IFS='|' read -r name transport target board vst3 clap lv2 data note <<<"$entry"
    printf '%-10s %-6s %-22s %-22s %-32s %s\n' \
      "$name" "$board" "$vst3" "$clap" "$lv2" "${target:-local}"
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
    --os)           OS_FILE="${2:-}"; shift ;;
    --os=*)         OS_FILE="${1#*=}" ;;
    -t|--timeout)   SSH_TIMEOUT="${2:-}"; shift ;;
    *)              err "unknown option: $1"; say ""; usage; exit 2 ;;
  esac
  shift
done

case "$SSH_TIMEOUT" in ''|*[!0-9]*) err "--timeout needs a number"; exit 2 ;; esac

WANT_FMT=()
IFS=',' read -r -a _fmts <<<"$FORMATS"
for f in "${_fmts[@]}"; do
  case "${f,,}" in
    vst3|clap|lv2) WANT_FMT+=("${f,,}") ;;
    '')            ;;
    *)             err "unknown format: $f (want vst3, clap and/or lv2)"; exit 2 ;;
  esac
done
[ ${#WANT_FMT[@]} -eq 0 ] && { err "no formats selected"; exit 2; }

if [ "$BOARD" = "pi4" ]; then
  SRC_DIR="$REPO_DIR/target/bundled-pi4"
else
  SRC_DIR="$REPO_DIR/target/bundled"
fi

# Validate the device names, and that they match the board, before copying.
if [ ${#WANT_DEVICES[@]} -gt 0 ]; then
  for want in "${WANT_DEVICES[@]}"; do
    found=""
    for entry in "${DEVICES[@]}"; do
      IFS='|' read -r n _ _ b _ _ _ _ _ <<<"$entry"
      [ "$n" = "$want" ] && found="$b"
    done
    if [ -z "$found" ]; then
      err "no such device: $want"
      say ""
      list_devices
      exit 2
    fi
    if [ "$found" != "$BOARD" ]; then
      err "$want is a $found device, and these bundles are for the $BOARD"
      say ""
      say "  A $BOARD build will not run there. Build and deploy for it with:"
      if [ "$found" = "pi4" ]; then
        say "      ./build-gizmo.sh --pi4 && ./deploy-gizmo.sh --pi4 -d $want"
      else
        say "      ./build-gizmo.sh && ./deploy-gizmo.sh -d $want"
      fi
      exit 2
    fi
  done
fi

# ------------------------------------------------------------ what we have --
say "${C_B}Gizmo deploy${C_RST}  —  from ${SRC_DIR#"$REPO_DIR"/}  (board: $BOARD)"
[ "$DRY_RUN" -eq 1 ] && dim "dry run: nothing will be copied"

# src_of <format> — where that format's bundle is.
src_of() {
  case "$1" in
    vst3) printf '%s' "$SRC_DIR/$BUNDLE_NAME.vst3" ;;
    clap) printf '%s' "$SRC_DIR/$BUNDLE_NAME.clap" ;;
    lv2)  printf '%s' "$SRC_DIR/$BUNDLE_NAME.lv2" ;;
  esac
}

PAYLOAD=()
for f in "${WANT_FMT[@]}"; do
  src="$(src_of "$f")"
  if [ -e "$src" ]; then
    PAYLOAD+=("$f")
    ok "$(basename "$src")  ($(du -sh "$src" | awk '{print $1}'))"
  else
    warn "not built: $(basename "$src")"
  fi
done

if [ ${#PAYLOAD[@]} -eq 0 ]; then
  say ""
  say "  Nothing to install. Build it first:"
  say "      ./build-gizmo.sh$([ "$BOARD" = pi4 ] && printf ' --pi4')"
  exit 2
fi

# The plugin recognises the update by its first bytes, or by being a whole
# 1 MB image. Check here rather than leave a useless file on four devices.
if [ -n "$OS_FILE" ]; then
  if [ ! -f "$OS_FILE" ]; then
    err "no such file: $OS_FILE"
    exit 2
  fi
  magic=$(head -c 4 "$OS_FILE" | od -An -tx1 | tr -d ' \n')
  size=$(stat -c %s "$OS_FILE" 2>/dev/null || echo 0)
  case "$magic" in
    504b0304) dim "OS update: $(basename "$OS_FILE") (zip)" ;;
    4d546864) dim "OS update: $(basename "$OS_FILE") (MIDI file)" ;;
    *)
      if [ "$size" -eq 1048576 ]; then
        dim "OS update: $(basename "$OS_FILE") (unpacked 1 MB image)"
      else
        err "$(basename "$OS_FILE") is not a Fizmo OS update"
        say ""
        say "  Expected the zip Ensoniq published, the MIDI file inside it, or an"
        say "  unpacked 1 MB image. This file is $size bytes and starts with $magic."
        exit 2
      fi
      ;;
  esac
fi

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

# push_os <transport> <ssh target> <data dir> — installs the OS update.
# shellcheck disable=SC2029  # $dest must expand here, from the device table
push_os() {
  local transport=$1 target=$2 dest=$3
  if [ "$DRY_RUN" -eq 1 ]; then
    dim "would copy $(basename "$OS_FILE") -> ${target:+$target:}$dest/fizmo-os.bin"
    return 0
  fi
  if [ "$transport" = "local" ]; then
    mkdir -p "$dest" || return 1
    # Through a second file, so an interrupted copy cannot look like an OS.
    cp "$OS_FILE" "$dest/fizmo-os.bin.part" || return 1
    mv "$dest/fizmo-os.bin.part" "$dest/fizmo-os.bin" || return 1
  else
    ssh "${SSH_OPTS[@]}" "$target" "mkdir -p '$dest'" >/dev/null 2>&1 || return 1
    scp "${SSH_OPTS[@]}" -q "$OS_FILE" "$target:$dest/fizmo-os.bin.part" || return 1
    ssh "${SSH_OPTS[@]}" "$target" \
      "mv '$dest/fizmo-os.bin.part' '$dest/fizmo-os.bin'" >/dev/null 2>&1 || return 1
  fi
}

# --------------------------------------------------------------- the work ---
SKIPPED=()
FAILED=()
INSTALLED=0
OTHER_BOARD=0

for entry in "${DEVICES[@]}"; do
  IFS='|' read -r name transport target board vst3_dir clap_dir lv2_dir data_dir note <<<"$entry"

  if [ ${#WANT_DEVICES[@]} -gt 0 ]; then
    chosen=0
    for want in "${WANT_DEVICES[@]}"; do [ "$want" = "$name" ] && chosen=1; done
    [ "$chosen" -eq 0 ] && continue
  elif [ "$board" != "$BOARD" ]; then
    # Not asked for by name, and built for the other board: leave it alone.
    OTHER_BOARD=$((OTHER_BOARD + 1))
    continue
  fi

  # What this device takes, of what was asked for and actually built.
  HERE=()
  for p in "${PAYLOAD[@]}"; do
    case "$p" in
      vst3) [ "$vst3_dir" != "-" ] && HERE+=("$p") ;;
      clap) [ "$clap_dir" != "-" ] && HERE+=("$p") ;;
      lv2)  [ "$lv2_dir"  != "-" ] && HERE+=("$p") ;;
    esac
  done

  say ""
  info "$name — $note"

  if [ ${#HERE[@]} -eq 0 ] && [ -z "$OS_FILE" ]; then
    warn "$name loads none of: ${PAYLOAD[*]}"
    SKIPPED+=("$name (loads none of the formats built)")
    continue
  fi

  if [ "$transport" = "ssh" ]; then
    bar 0 3 "reaching $target"
    if ! reachable "$target"; then
      clear_bar
      warn "$name unreachable at $target — carrying on"
      SKIPPED+=("$name (no answer from $target)")
      continue
    fi
  fi

  total=${#HERE[@]}
  n=0
  device_failed=0
  for p in "${HERE[@]}"; do
    n=$((n + 1))
    src="$(src_of "$p")"
    case "$p" in
      vst3) dest="$vst3_dir" ;;
      clap) dest="$clap_dir" ;;
      lv2)  dest="$lv2_dir" ;;
    esac
    bar "$((n - 1))" "$total" "$(basename "$src") -> $dest"
    if [ "$transport" = "local" ]; then
      push_local "$src" "$dest" || device_failed=1
    else
      push_ssh "$target" "$src" "$dest" || device_failed=1
    fi
    if [ "$device_failed" -eq 1 ]; then
      clear_bar
      err "$name: copying $(basename "$src") to $dest failed (permissions, or disk full?)"
      FAILED+=("$name (copy failed)")
      break
    fi
  done
  [ "$device_failed" -eq 1 ] && continue
  bar "$total" "$total" ""
  clear_bar

  for p in "${HERE[@]}"; do
    case "$p" in
      vst3) ok "$name: $BUNDLE_NAME.vst3 -> $vst3_dir" ;;
      clap) ok "$name: $BUNDLE_NAME.clap -> $clap_dir" ;;
      lv2)  ok "$name: $BUNDLE_NAME.lv2 -> $lv2_dir" ;;
    esac
  done
  # The OS update, if one was given. It goes beside the plugin, never inside
  # the bundle: it is Ensoniq's, and each host keeps its own copy.
  if [ -n "$OS_FILE" ]; then
    if push_os "$transport" "$target" "$data_dir"; then
      [ "$DRY_RUN" -eq 1 ] || ok "$name: fizmo-os.bin -> $data_dir"
    else
      err "$name: could not write $data_dir/fizmo-os.bin"
      FAILED+=("$name (OS file)")
    fi
  fi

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

if [ "$OTHER_BOARD" -gt 0 ]; then
  other=pi4; [ "$BOARD" = "pi4" ] && other=pi5
  dim "$OTHER_BOARD device(s) left alone: they are $other, and this is a $BOARD build"
fi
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
  say "      ./deploy-gizmo.sh -d pistomp"
  exit 1
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$INSTALLED" -gt 0 ]; then
  say ""
  if [ -n "$OS_FILE" ]; then
    say "  The OS update went in too, so the instrument should make sound."
  else
    say "  Each host needs the Fizmo OS update once, in its own data folder."
    say "  Install it with --os FILE, or see ./deploy-gizmo.sh -? for the paths."
  fi
fi
say ""
exit 0
