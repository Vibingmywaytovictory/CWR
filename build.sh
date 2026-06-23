#!/usr/bin/env bash
#
# build.sh — set up toolchain and build Arma: Cold War Assault Remastered (Poseidon)
#            on Windows 11, from Git Bash (the bash that ships with Git for Windows).
#
# It is idempotent: re-running skips anything already installed and does an
# incremental rebuild. Run it again any time to rebuild.
#
# Usage:
#   ./build.sh                     # configure + build (RelWithDebInfo)
#   ./build.sh --preset win-x64-clang-rel    # pick a different CMake preset
#   ./build.sh --clean             # wipe the build dir first, then full build
#   ./build.sh --skip-install      # don't touch winget/vcpkg, just configure + build
#
# Prerequisites that this script does NOT install for you:
#   * Visual Studio 2022 (or 18) with the "Desktop development with C++" workload.
#     It provides the MSVC linker + Windows SDK that clang-cl links against.
#     The script checks for it and aborts with instructions if missing.
#
set -euo pipefail

# ---- configuration ---------------------------------------------------------
PRESET="win-x64-clang-rwdi"
VCPKG_DIR="C:/dev/vcpkg"          # forward slashes: understood by both bash and CMake
LLVM_BIN="/c/Program Files/LLVM/bin"
DO_INSTALL=1
DO_CLEAN=0

# Resolve the repo root to this script's directory so it works from anywhere.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- arg parsing -----------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)       PRESET="$2"; shift 2 ;;
    --clean)        DO_CLEAN=1; shift ;;
    --skip-install) DO_INSTALL=0; shift ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Pull the *current* persistent PATH (Machine + User) from the registry and make
# it live in this shell, converting each Windows entry to a bash path. winget and
# the installers edit the persistent PATH but not the already-running shell.
refresh_path() {
  local winpath converted="" p
  winpath="$(powershell -NoProfile -Command \
    '[Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [Environment]::GetEnvironmentVariable("Path","User")' \
    2>/dev/null | tr -d '\r')"
  local IFS=';'
  for p in $winpath; do
    [[ -z "$p" ]] && continue
    converted="$converted:$(cygpath -u "$p" 2>/dev/null || true)"
  done
  # LLVM bin first (CMake hard-requires clang-format from there), then registry PATH.
  export PATH="/c/Program Files/LLVM/bin${converted}:$PATH"
}

# ---- 0. sanity: are we on Windows with the tools bash needs? ----------------
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) : ;;
  *) die "This script targets Windows (Git Bash / MSYS). Detected: $(uname -s)." ;;
esac
have winget || die "winget not found. Install 'App Installer' from the Microsoft Store, then re-run."
have git    || die "git not found (it should ship with Git Bash)."

# ---- 1. Visual Studio C++ toolset (required, not auto-installed) ------------
VSWHERE="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
if [[ -x "$VSWHERE" ]]; then
  VS_PATH="$("$VSWHERE" -latest -products '*' \
              -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 \
              -property installationPath 2>/dev/null || true)"
else
  VS_PATH=""
fi
if [[ -z "$VS_PATH" ]]; then
  die "Visual Studio with the C++ toolset was not found.
       Install Visual Studio 2022 Community and add the
       'Desktop development with C++' workload, then re-run.
       (clang-cl needs the MSVC linker + Windows SDK it provides.)"
fi
log "Found Visual Studio C++ toolset: $VS_PATH"

# ---- 2. install build tools via winget -------------------------------------
winget_install() {  # $1 = winget id, $2 = friendly name, $3 = command to probe
  local id="$1" name="$2" probe="$3" out rc
  if have "$probe" || { [[ "$probe" == "clang-cl" ]] && [[ -x "/c/Program Files/LLVM/bin/clang-cl.exe" ]]; }; then
    log "$name already present — skipping."
    return
  fi
  log "Installing $name ($id) ..."
  # winget exits non-zero when the package is already installed / up to date;
  # treat those as success and only fail on a genuine install error.
  out="$(winget install -e --id "$id" \
          --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1)" \
    && rc=0 || rc=$?
  printf '%s\n' "$out"
  if [[ $rc -ne 0 ]] \
     && ! grep -qiE 'already installed|No available upgrade|No newer package|Successfully installed' <<<"$out"; then
    die "winget failed to install $name (exit $rc)."
  fi
}

if [[ "$DO_INSTALL" -eq 1 ]]; then
  winget_install "LLVM.LLVM"          "LLVM/Clang" "clang-cl"
  winget_install "Ninja-build.Ninja"  "Ninja"      "ninja"
  winget_install "Ccache.Ccache"      "ccache"     "ccache"
  winget_install "Rustlang.Rustup"    "Rust"       "cargo"
fi

# Make the freshly-installed tools (ninja, ccache, cargo, LLVM) visible to this
# shell by reloading PATH from the registry. Also covers --skip-install runs.
refresh_path
[[ -d "$LLVM_BIN" ]] || die "LLVM not found at '$LLVM_BIN'. Re-run without --skip-install."

# ---- 3. vcpkg --------------------------------------------------------------
if [[ "$DO_INSTALL" -eq 1 ]]; then
  if [[ ! -d "$VCPKG_DIR/.git" ]]; then
    log "Cloning vcpkg into $VCPKG_DIR ..."
    git clone https://github.com/microsoft/vcpkg "$VCPKG_DIR"
  else
    log "vcpkg already cloned."
  fi
  # The manifest pins a baseline commit; a shallow clone would not contain it.
  if [[ -f "$VCPKG_DIR/.git/shallow" ]]; then
    log "Unshallowing vcpkg to expose the pinned baseline commit ..."
    git -C "$VCPKG_DIR" fetch --unshallow
  fi
  if [[ ! -x "$VCPKG_DIR/vcpkg.exe" ]]; then
    log "Bootstrapping vcpkg ..."
    "$VCPKG_DIR/bootstrap-vcpkg.bat" -disableMetrics
  fi
  # Persist VCPKG_ROOT for future shells (machine-wide for this user).
  setx VCPKG_ROOT "$(cygpath -w "$VCPKG_DIR")" >/dev/null || warn "Could not persist VCPKG_ROOT."
fi
# CMake's preset reads $env{VCPKG_ROOT}; give it a native Windows path.
export VCPKG_ROOT="$VCPKG_DIR"
[[ -x "$VCPKG_ROOT/vcpkg.exe" ]] || die "vcpkg not bootstrapped at '$VCPKG_ROOT'. Re-run without --skip-install."

# ---- 4. verify the toolchain resolves --------------------------------------
log "Toolchain check:"
for t in cmake ninja ccache cargo; do
  if have "$t"; then printf '    %-8s %s\n' "$t" "$(command -v "$t")"
  else die "'$t' is not on PATH after setup. Open a fresh terminal and retry, or check the install."
  fi
done
printf '    %-8s %s\n' "clang-cl" "/c/Program Files/LLVM/bin/clang-cl.exe"

# ---- 5. configure + build --------------------------------------------------
cd "$REPO_ROOT"
BUILD_DIR="build/$PRESET"

if [[ "$DO_CLEAN" -eq 1 && -d "$BUILD_DIR" ]]; then
  log "Cleaning $BUILD_DIR ..."
  rm -rf "$BUILD_DIR"
fi

log "Configuring (preset: $PRESET) — first run builds all vcpkg deps and is slow ..."
cmake --preset "$PRESET"

log "Building ..."
cmake --build "$BUILD_DIR"

log "Build complete."
echo
echo "Executables are staged in: dist/  (and under $BUILD_DIR/apps/...)"
ls -1 dist/*/ 2>/dev/null | grep -Ei '\.(exe|dll)$' || true
echo
echo "Note: the binaries need game data to run. Free Demo data:"
echo "  https://store.steampowered.com/app/4819000"
