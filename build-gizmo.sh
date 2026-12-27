#!/usr/bin/env bash
#
# build-gizmo.sh — build Gizmo (Ensoniq Fizmo emulator) on the dev Raspberry Pi 5
#
# Builds the VST3 and CLAP bundles from this checkout. Pi 5 (trixie, aarch64)
# is the default and only needs no arguments; the Pi 4 build is opt-in.
# This script only builds. Installing goes through ./deploy-gizmo.sh.
#
# Output:  target/bundled/Gizmo.vst3  and  target/bundled/Gizmo.clap
#          target/bundled-pi4/...     when --pi4 is used
#
set -uo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR" || exit 1

# ---------------------------------------------------------------- settings --
PLUGIN_CRATE="gizmo-plugin"
LV2_CRATE="gizmo-lv2"
LV2_SO="libgizmo_lv2.so"      # what cargo names it
LV2_SO_IN_BUNDLE="gizmo_lv2.so"  # what manifest.ttl names
BUNDLE_NAME="Gizmo"
RUST_MIN="1.94"                       # Cargo.toml: rust-version
LOG_DIR="$REPO_DIR/.build-logs"
UNITS_CACHE="$LOG_DIR/units.count"    # crate count of the last build, for the bar

# apt packages the Linux build needs (README "Building" + the CI workflow)
APT_DEPS=(
  build-essential pkg-config
  libgl-dev libx11-xcb-dev libxcb-icccm4-dev libxcb-dri2-0-dev
  libxkbcommon-x11-dev libxcursor-dev libwayland-dev
)

# CPU tuning per board. Both boards are aarch64, only the core differs.
CPU_PI5="cortex-a76"
CPU_PI4="cortex-a72"

# ---------------------------------------------------------------- defaults --
BOARD="pi5"
PROFILE="release"
JOBS="${JOBS:-4}"                     # JOBS=4 is the house default on the Pi
DO_CLEAN=0
DO_DEPS=0
DO_CHECK=0
DO_TUNE=1
VERBOSE=0
WANT_NIH=1          # the VST3 and CLAP, through nih-plug
WANT_LV2=1          # the LV2, through crates/gizmo-lv2

# ------------------------------------------------------------------ output --
if [ -t 1 ]; then
  C_RST=$'\033[0m'; C_B=$'\033[1m'; C_OK=$'\033[32m'; C_WARN=$'\033[33m'
  C_ERR=$'\033[31m'; C_DIM=$'\033[2m'
else
  C_RST=''; C_B=''; C_OK=''; C_WARN=''; C_ERR=''; C_DIM=''
fi

STEP_NO=0
STEP_TOTAL=5

say()  { printf '%s\n' "$*"; }
info() { printf '%s==>%s %s\n' "$C_B" "$C_RST" "$*"; }
ok()   { printf '  %s[ ok ]%s %s\n' "$C_OK" "$C_RST" "$*"; }
warn() { printf '  %s[warn]%s %s\n' "$C_WARN" "$C_RST" "$*"; }
err()  { printf '  %s[fail]%s %s\n' "$C_ERR" "$C_RST" "$*" >&2; }
dim()  { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RST"; }

step() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n%s[%d/%d] %s%s\n' "$C_B" "$STEP_NO" "$STEP_TOTAL" "$*" "$C_RST"
}

# bar <done> <total> <label>
bar() {
  local done=$1 total=$2 label=${3:-} width=34 filled pct
  [ "$total" -lt 1 ] && total=1
  [ "$done" -gt "$total" ] && done=$total
  pct=$(( done * 100 / total ))
  filled=$(( done * width / total ))
  local hashes dots
  hashes=$(printf '%*s' "$filled" '' | tr ' ' '#')
  dots=$(printf '%*s' "$((width - filled))" '' | tr ' ' '.')
  printf '\r  [%s%s] %3d%%  %-28.28s' "$hashes" "$dots" "$pct" "$label"
}

bar_done() { bar "$1" "$1" "${2:-done}"; printf '\n'; }

elapsed() {
  local s=$1
  printf '%dm %02ds' $((s / 60)) $((s % 60))
}

# --------------------------------------------------------------------- help --
usage() {
  cat <<EOF
${C_B}build-gizmo.sh${C_RST} — build the Gizmo VST3 and CLAP bundles

  Usage: ./build-gizmo.sh [options]

  With no options it makes a release build for the Raspberry Pi 5 (trixie,
  aarch64) of all three formats -- VST3, CLAP and LV2 -- and leaves them in
  target/bundled/.

  The VST3 and CLAP come from nih-plug, which has no LV2 backend; the LV2 is
  a second shell in crates/gizmo-lv2 around the same engine, and it is what
  the pi-Stomp and PiPedal can load.

${C_B}Options${C_RST}
  -?, -h, --help     Show this text and exit.
      --lv2-only     Build only the LV2 bundle. Much quicker, and all the
                     pi-Stomp and PiPedal need.
      --no-lv2       Build only the VST3 and CLAP.
      --pi4          Also tune for the Pi 4 (${CPU_PI4}) instead of the
                     Pi 5 (${CPU_PI5}). Output goes to target/bundled-pi4/ so
                     it never mixes with the Pi 5 bundles. Off unless asked for.
      --debug        Build the dev profile instead of release. Much faster to
                     compile, far too slow to play; for compile checks only.
      --clean        Run cargo clean first. Costs a full rebuild (~30-60 min
                     on the Pi 5), so only when a stale target/ is suspected.
      --deps         Install the apt packages the build needs, then carry on.
                     Needs sudo. Without it the script only checks and reports.
      --check        Run clippy and the workspace tests after the build.
                     The silicon tests need SYNTH_FW_PATH set to the Fizmo OS
                     update; without it those tests skip themselves.
  -j, --jobs N       Parallel cargo jobs (default ${JOBS}). The release profile
                     uses fat LTO, and the final link is single-threaded and
                     memory hungry: on the 4 GB Pi 5 use 2 if the build is
                     killed by the OOM reaper.
  -v, --verbose      Stream the full cargo output instead of a progress bar.

${C_B}Requirements${C_RST}
  Rust ${RUST_MIN} or newer (edition 2024). Trixie's packaged rustc is older, so
  install the toolchain with rustup:

      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
      rustup default stable

${C_B}Notes${C_RST}
  * Gizmo ships none of Ensoniq's code. The plugin asks for the Fizmo OS
    update at first run; nothing about that is part of the build.
  * The vendored nih-plug / egui-baseview trees in vendor/ are used through
    the [patch] section in Cargo.toml. They are checked in, not submodules,
    so no submodule update is needed.
  * Build logs are kept in .build-logs/.

EOF
}

# ------------------------------------------------------------- arg parsing --
while [ $# -gt 0 ]; do
  case "$1" in
    -\?|-h|--help) usage; exit 0 ;;
    --pi4)         BOARD="pi4" ;;
    --lv2-only)    WANT_NIH=0; WANT_LV2=1 ;;
    --no-lv2)      WANT_LV2=0 ;;
    --debug)       PROFILE="debug" ;;
    --clean)       DO_CLEAN=1 ;;
    --deps)        DO_DEPS=1 ;;
    --check)       DO_CHECK=1 ;;
    --no-tune)     DO_TUNE=0 ;;
    -v|--verbose)  VERBOSE=1 ;;
    -j|--jobs)     JOBS="${2:-}"; shift ;;
    --jobs=*)      JOBS="${1#*=}" ;;
    *)             err "unknown option: $1"; say ""; usage; exit 2 ;;
  esac
  shift
done

case "$JOBS" in
  ''|*[!0-9]*) err "--jobs needs a number, got '$JOBS'"; exit 2 ;;
esac

[ $((WANT_NIH + WANT_LV2)) -eq 0 ] && { err "nothing to build: --lv2-only and --no-lv2 cancel out"; exit 2; }
STEP_TOTAL=$((4 + WANT_NIH + WANT_LV2))
[ "$DO_CHECK" -eq 1 ] && STEP_TOTAL=$((STEP_TOTAL + 1))

if [ "$BOARD" = "pi4" ]; then
  TUNE_CPU="$CPU_PI4"; OUT_DIR="$REPO_DIR/target/bundled-pi4"
else
  TUNE_CPU="$CPU_PI5"; OUT_DIR="$REPO_DIR/target/bundled"
fi

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/build-$(date +%Y%m%d-%H%M%S)-$BOARD-$PROFILE.log"
START_TS=$(date +%s)

FORMATS_SAY=""
[ "$WANT_NIH" -eq 1 ] && FORMATS_SAY="VST3 CLAP"
[ "$WANT_LV2" -eq 1 ] && FORMATS_SAY="${FORMATS_SAY:+$FORMATS_SAY }LV2"
say "${C_B}Gizmo build${C_RST}  —  board: $BOARD (${TUNE_CPU})  profile: $PROFILE  jobs: $JOBS"
dim "formats: $FORMATS_SAY"
dim "repo: $REPO_DIR"
dim "log:  $LOG_FILE"

# ------------------------------------------------------- 1. the machine ------
step "Checking the machine"

HOST_ARCH="$(uname -m)"
if [ "$HOST_ARCH" != "aarch64" ]; then
  warn "this machine is $HOST_ARCH, not aarch64 — build it on the dev Pi 5"
else
  ok "aarch64"
fi

if [ -r /proc/device-tree/model ]; then
  dim "$(tr -d '\0' < /proc/device-tree/model)"
fi
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  dim "$(. /etc/os-release && printf '%s' "$PRETTY_NAME")"
fi

MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null); MEM_MB=${MEM_MB:-0}
SWAP_MB=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null); SWAP_MB=${SWAP_MB:-0}
dim "memory: ${MEM_MB} MB + ${SWAP_MB} MB swap"
if [ "$PROFILE" = "release" ] && [ $((MEM_MB + SWAP_MB)) -lt 6000 ] && [ "$JOBS" -gt 2 ]; then
  warn "release uses fat LTO; with ${MEM_MB}+${SWAP_MB} MB, -j${JOBS} can be OOM-killed"
  warn "if the build dies without an error, rerun with: ./build-gizmo.sh --jobs 2"
fi

DISK_FREE=$(df -Pm "$REPO_DIR" 2>/dev/null | awk 'NR==2{print $4}'); DISK_FREE=${DISK_FREE:-0}
if [ "${DISK_FREE:-0}" -lt 6000 ]; then
  warn "only ${DISK_FREE} MB free here; a full target/ wants about 6 GB"
else
  ok "${DISK_FREE} MB free"
fi

# ----------------------------------------------------- 2. the toolchain ------
step "Checking the toolchain"

if ! command -v cargo >/dev/null 2>&1; then
  err "cargo not found. Install the Rust toolchain with rustup:"
  say "    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
  say "    rustup default stable"
  exit 1
fi

RUSTC_VER="$(rustc --version 2>/dev/null | awk '{print $2}')"
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }
if ver_ge "${RUSTC_VER%%-*}" "$RUST_MIN"; then
  ok "rustc $RUSTC_VER (needs >= $RUST_MIN)"
else
  err "rustc $RUSTC_VER is too old; this workspace needs $RUST_MIN or newer (edition 2024)"
  say "    rustup update stable && rustup default stable"
  exit 1
fi
dim "$(cargo --version)"

# ------------------------------------------------- 3. the apt packages -------
step "Checking the X11 and OpenGL packages"

MISSING=()
for pkg in "${APT_DEPS[@]}"; do
  grep -q "ok installed" <<<"$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" \
    || MISSING+=("$pkg")
done

if [ ${#MISSING[@]} -eq 0 ]; then
  ok "all ${#APT_DEPS[@]} packages present"
elif [ "$DO_DEPS" -eq 1 ]; then
  info "installing ${#MISSING[@]} missing packages"
  if ! { sudo apt-get update && sudo apt-get install -y "${MISSING[@]}"; }; then
    err "apt failed; install these by hand: ${MISSING[*]}"
    exit 1
  fi
  ok "installed"
else
  err "missing: ${MISSING[*]}"
  say "    Rerun with --deps, or install them yourself:"
  say "    sudo apt install ${MISSING[*]}"
  exit 1
fi

# ------------------------------------------------------------ 4. cleaning ---
if [ "$DO_CLEAN" -eq 1 ]; then
  step "Cleaning target/"
  cargo clean >>"$LOG_FILE" 2>&1
  ok "target/ removed — the next build starts from scratch"
  rm -f "$UNITS_CACHE"
else
  step "Skipping clean (use --clean to force a full rebuild)"
  ok "reusing whatever target/ already holds"
fi

# ------------------------------------------------------------ 5. the build --
if [ "$DO_TUNE" -eq 1 ]; then
  export RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=$TUNE_CPU"
fi

# Rough size of the build, so the bar means something. The count from the last
# successful build is the best guide; otherwise fall back to the dependency
# graph, which over-counts a little.
UNITS=0
[ -r "$UNITS_CACHE" ] && UNITS="$(cat "$UNITS_CACHE")"
if [ "${UNITS:-0}" -lt 10 ]; then
  UNITS="$(cargo tree --workspace --prefix none --no-dedupe 2>/dev/null \
            | awk 'NF{print $1}' | sort -u | wc -l)"
  [ "${UNITS:-0}" -lt 10 ] && UNITS=380
fi

# run_cargo <args...> — runs cargo, drawing a bar from the crates it compiles.
# Sets BUILD_RC.
run_cargo() {
  [ "$DO_TUNE" -eq 1 ] && dim "RUSTFLAGS:$RUSTFLAGS"
  dim "cargo $*"
  say ""
  local before
  before=$(grep -c '^ *Compiling ' "$LOG_FILE" 2>/dev/null); before=${before:-0}

  if [ "$VERBOSE" -eq 1 ]; then
    cargo "$@" 2>&1 | tee -a "$LOG_FILE"
    BUILD_RC=${PIPESTATUS[0]}
    return
  fi

  say "  compiling (watch .build-logs/ for the full output)"
  cargo "$@" >>"$LOG_FILE" 2>&1 &
  local pid made last
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    made=$(grep -c '^ *Compiling ' "$LOG_FILE" 2>/dev/null); made=${made:-0}
    made=$((made - before))
    last=$(grep '^ *Compiling ' "$LOG_FILE" 2>/dev/null | tail -1 | awk '{print $2}')
    # Hold the bar just short of full while the link is still running.
    [ "$made" -ge "$UNITS" ] && made=$((UNITS - 1))
    [ "$made" -lt 0 ] && made=0
    bar "$made" "$UNITS" "${last:-starting}"
    sleep 2
  done
  wait "$pid"; BUILD_RC=$?
  if [ "$BUILD_RC" -eq 0 ]; then
    bar_done "$UNITS" "linked"
  else
    printf '\n'
  fi
}

# die_on_cargo <what> — reports and exits when the last run_cargo failed.
die_on_cargo() {
  [ "$BUILD_RC" -eq 0 ] && return 0
  err "cargo exited $BUILD_RC while building $1"
  say ""
  say "  Last lines of $LOG_FILE:"
  tail -25 "$LOG_FILE" | sed 's/^/    /'
  say ""
  if grep -qiE 'killed|signal: 9|out of memory' "$LOG_FILE"; then
    warn "that looks like the OOM reaper. Try: ./build-gizmo.sh --jobs 2"
  fi
  exit "$BUILD_RC"
}

FOUND=0
mkdir -p "$OUT_DIR"

# ---- the VST3 and the CLAP, through nih-plug's own bundler ----
if [ "$WANT_NIH" -eq 1 ]; then
  step "Building the VST3 and CLAP bundles"
  CARGO_ARGS=(xtask bundle "$PLUGIN_CRATE" "--jobs=$JOBS")
  [ "$PROFILE" = "release" ] && CARGO_ARGS+=(--release)
  run_cargo "${CARGO_ARGS[@]}"
  die_on_cargo "the VST3 and CLAP"

  # nih-plug always bundles into target/bundled; park a Pi 4 build beside it.
  if [ "$BOARD" = "pi4" ]; then
    cp -R "$REPO_DIR"/target/bundled/"$BUNDLE_NAME".vst3 "$OUT_DIR"/ 2>/dev/null
    cp -R "$REPO_DIR"/target/bundled/"$BUNDLE_NAME".clap "$OUT_DIR"/ 2>/dev/null
  fi
  for b in "$OUT_DIR/$BUNDLE_NAME.vst3" "$OUT_DIR/$BUNDLE_NAME.clap"; do
    if [ -e "$b" ]; then
      ok "$(basename "$b")  ($(du -sh "$b" | awk '{print $1}'))"
      FOUND=$((FOUND + 1))
    else
      warn "missing: $b"
    fi
  done
fi

# ---- the LV2, through crates/gizmo-lv2 ----
if [ "$WANT_LV2" -eq 1 ]; then
  step "Building the LV2 bundle"
  CARGO_ARGS=(build -p "$LV2_CRATE" "--jobs=$JOBS")
  [ "$PROFILE" = "release" ] && CARGO_ARGS+=(--release)
  run_cargo "${CARGO_ARGS[@]}"
  die_on_cargo "the LV2"

  LV2_BUILT="$REPO_DIR/target/$PROFILE/$LV2_SO"
  LV2_BUNDLE="$OUT_DIR/$BUNDLE_NAME.lv2"
  LV2_TTL_DIR="$REPO_DIR/crates/$LV2_CRATE/bundle"
  if [ ! -e "$LV2_BUILT" ]; then
    err "cargo made no $LV2_SO"
    exit 1
  fi
  # The bundle is the .so under the name manifest.ttl gives it, plus the
  # turtle files that describe the ports.
  rm -rf "$LV2_BUNDLE"
  mkdir -p "$LV2_BUNDLE"
  cp "$LV2_BUILT" "$LV2_BUNDLE/$LV2_SO_IN_BUNDLE"
  cp "$LV2_TTL_DIR"/manifest.ttl "$LV2_TTL_DIR"/gizmo.ttl "$LV2_BUNDLE"/
  # The MOD-UI faceplate: gizmo.ttl points at these by name, so a missing one
  # leaves the pi-Stomp showing a broken plugin rather than a pedal.
  if [ -d "$LV2_TTL_DIR/modgui" ]; then
    cp -R "$LV2_TTL_DIR/modgui" "$LV2_BUNDLE"/
    for f in icon-gizmo.html stylesheet-gizmo.css screenshot-gizmo.png thumbnail-gizmo.png; do
      if [ ! -e "$LV2_BUNDLE/modgui/$f" ]; then
        err "the MOD GUI is missing $f, which gizmo.ttl names"
        exit 1
      fi
    done
  else
    warn "no modgui/ in $LV2_TTL_DIR — the pi-Stomp will show generic controls"
  fi
  [ "$PROFILE" = "release" ] && strip --strip-unneeded "$LV2_BUNDLE/$LV2_SO_IN_BUNDLE" 2>/dev/null

  # A host that cannot find the entry point will not load it at all.
  if command -v nm >/dev/null 2>&1 && ! grep -q ' lv2_descriptor$' \
       <<<"$(nm -D --defined-only "$LV2_BUNDLE/$LV2_SO_IN_BUNDLE" 2>/dev/null)"; then
    err "$LV2_SO_IN_BUNDLE does not export lv2_descriptor"
    exit 1
  fi
  ok "$BUNDLE_NAME.lv2  ($(du -sh "$LV2_BUNDLE" | awk '{print $1}'))"
  dim "$(cd "$LV2_BUNDLE" && printf '%s ' *)"
  FOUND=$((FOUND + 1))
fi

# Remember how many crates this build really compiled, for the next bar.
grep -c '^ *Compiling ' "$LOG_FILE" 2>/dev/null | head -1 > "$UNITS_CACHE"

[ "$FOUND" -eq 0 ] && { err "no bundles were produced"; exit 1; }
dim "all of it in ${OUT_DIR#"$REPO_DIR"/}"

# --------------------------------------------------------- 6. the checks ----
CHECK_RC=0
if [ "$DO_CHECK" -eq 1 ]; then
  step "Running clippy and the tests"
  say "  clippy..."
  if cargo clippy --workspace --all-targets --release --jobs "$JOBS" \
       -- -D warnings >>"$LOG_FILE" 2>&1; then
    ok "clippy clean"
  else
    err "clippy reported warnings — see $LOG_FILE"
    CHECK_RC=1
  fi
  say "  tests..."
  if [ -z "${SYNTH_FW_PATH:-}" ]; then
    warn "SYNTH_FW_PATH is not set, so the silicon tests will skip themselves"
  fi
  if cargo test --workspace --release --jobs "$JOBS" >>"$LOG_FILE" 2>&1; then
    ok "tests passed"
  else
    err "tests failed — see $LOG_FILE"
    CHECK_RC=1
  fi
fi

# ------------------------------------------------------------------ done ----
TOOK=$(( $(date +%s) - START_TS ))
say ""
if [ "$CHECK_RC" -eq 0 ]; then
  say "${C_OK}${C_B}Build finished${C_RST} in $(elapsed "$TOOK")  —  $FOUND bundle(s) in ${OUT_DIR#"$REPO_DIR"/}"
  say ""
  say "Next: install them with"
  say "    ./deploy-gizmo.sh$([ "$BOARD" = pi4 ] && printf ' --pi4')"
else
  say "${C_WARN}${C_B}Build finished, checks failed${C_RST} in $(elapsed "$TOOK")"
fi
say ""
exit "$CHECK_RC"
