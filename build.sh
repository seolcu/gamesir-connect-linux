#!/usr/bin/env bash
# GameSir Connect (Windows) -> Linux local repackager.
# Downloads the official installer and converts it on this machine only.
# No GameSir code is included in this repository.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PREFIX="${PREFIX:-$HOME/.local/share/gamesir-connect}"
CACHE="${CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/gamesir-connect-build}"
FEED="https://pc-connect-update.gamesir-cdn.com"

# The release patches/patches.js is written for. Newer releases rename the minified code and
# change the firmware update flow, so retarget the patches before changing these two values.
APP_VER=1.17.7
APP_SHA512="6laYQZNWdPsHZZgJdxly4DvbpXSmbvLU4MchAfJk/MrmZIY2onKDqELB2ElAVJzsn1u3pJSMlaxaZr5Kpeoh3A=="
ELECTRON_VER=13.6.9
NODE_HID_VER=2.2.0

# Fail a download that cannot connect or has stopped receiving, instead of waiting forever: a
# signal sent to build.sh is only handled once curl returns. No --max-time, so slow lines finish.
CURL_LIMITS=(--connect-timeout 30 --speed-limit 1 --speed-time 60)

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

for c in curl 7z unzip node npm openssl sha256sum base64 python3 realpath; do
  command -v "$c" >/dev/null || die "required command not found: $c"
done

# PREFIX is written into the launcher and desktop entry, so make it absolute without a trailing
# slash. target additionally resolves symlinks: replacing it keeps a symlinked PREFIX in place.
[[ "$PREFIX" == /* ]] || PREFIX="$PWD/$PREFIX"
while [[ "$PREFIX" == ?*/ ]]; do PREFIX="${PREFIX%/}"; done
target="$(realpath -m -- "$PREFIX")"
# Installing replaces the whole directory, so never do that to something we did not create.
default_prefix="$HOME/.local/share/gamesir-connect"
# The default path is exempt, unless it is itself a symlink to some other directory.
own_dir="$(realpath -m -- "$HOME/.local/share")/gamesir-connect"
if [[ -e "$target" && "$target" != "$own_dir" && ! -f "$target/resources/dfu/linux/jlemu.py" ]]; then
  # A directory that cannot be listed is not known to be empty.
  [[ -d "$target" ]] && entries="$(find "$target" -mindepth 1 -maxdepth 1 2>/dev/null)" && [[ -z "$entries" ]] \
    || die "PREFIX exists and is not a GameSir Connect install, refusing to replace it: $PREFIX"
fi

# A mount point cannot be moved aside. Say so now instead of after the whole build.
if mountpoint -q "$target" 2>/dev/null; then
  die "PREFIX is a mount point, use a directory inside it instead: $PREFIX"
fi

mkdir -p "$CACHE"
work=""
swap=""
cleanup() {
  trap '' INT TERM HUP  # a second signal must not stop the restore
  # swap/old is the user's previous install. Put it back first if nothing took its place.
  if [[ -n "$swap" && -e "$swap/old" && ! -e "$target" ]]; then
    mv "$swap/old" "$target" || true
  elif [[ -n "$swap" && -e "$swap/old" && ! -e "$swap/new" ]]; then
    rm -rf "$swap/old" || true  # interrupted right after the new install took its place
  fi
  rm -rf "$work"
  if [[ -n "$swap" ]]; then
    rm -rf "$swap/new"
    rmdir "$swap" 2>/dev/null || true
    if [[ -e "$swap/old" ]]; then
      echo "warning: the previous install is still in $swap/old, delete or restore it manually" >&2
    fi
  fi
}
# bash runs this once the current command has finished, so no command is still writing or moving
# files during cleanup. A signal sent to build.sh alone therefore waits for, say, a download.
on_signal() {
  cleanup
  trap - EXIT
  exit "$1"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP
work="$(mktemp -d)"

# 1. Official installer (the supported release, verified against the pinned sha512)
if [[ -n "${INSTALLER:-}" ]]; then
  setup="$INSTALLER"
  log "Using provided installer: $setup"
else
  setup="$CACHE/GameSir-Connect-Setup-$APP_VER.exe"
  if [[ ! -f "$setup" ]] || [[ "$(openssl dgst -sha512 -binary "$setup" | base64 -w0)" != "$APP_SHA512" ]]; then
    log "Downloading GameSir Connect $APP_VER"
    curl "${CURL_LIMITS[@]}" -fL --progress-bar -o "$setup.part" "$FEED/$APP_VER/GameSir%20Connect%20Setup%20$APP_VER.exe"
    mv "$setup.part" "$setup"
  fi
  got="$(openssl dgst -sha512 -binary "$setup" | base64 -w0)"
  [[ "$got" == "$APP_SHA512" ]] || die "installer sha512 mismatch"
  log "sha512 verified ($APP_VER)"
fi

# 2. Unpack the installer
log "Extracting installer"
7z x -y -o"$work/nsis" "$setup" >/dev/null
appz="$(find "$work/nsis" -name 'app-*.7z' | head -1)"
[[ -n "$appz" ]] || die "app-*.7z not found in installer"
7z x -y -o"$work/win" "$appz" >/dev/null
res="$work/win/resources"

# 3. Electron (linux-x64), sha256 verified
ez="$CACHE/electron-v$ELECTRON_VER-linux-x64.zip"
if [[ ! -f "$ez" ]]; then
  log "Downloading Electron $ELECTRON_VER"
  curl "${CURL_LIMITS[@]}" -fL --progress-bar -o "$ez.part" "https://github.com/electron/electron/releases/download/v$ELECTRON_VER/electron-v$ELECTRON_VER-linux-x64.zip"
  mv "$ez.part" "$ez"
fi
curl "${CURL_LIMITS[@]}" -fsSL -o "$CACHE/SHASUMS256-$ELECTRON_VER.txt" "https://github.com/electron/electron/releases/download/v$ELECTRON_VER/SHASUMS256.txt"
want="$(grep " \*electron-v$ELECTRON_VER-linux-x64.zip\$" "$CACHE/SHASUMS256-$ELECTRON_VER.txt" | cut -d' ' -f1)"
[[ "$(sha256sum "$ez" | cut -d' ' -f1)" == "$want" ]] || die "Electron sha256 mismatch"

stage="$work/stage"
mkdir -p "$stage"
unzip -q "$ez" -d "$stage"
rm -f "$stage/resources/default_app.asar"

# 4. app.asar -> resources/app (kept as a directory, not repacked)
log "Extracting app.asar"
asar="$CACHE/tools/node_modules/.bin/asar"
[[ -x "$asar" ]] || npm --prefix "$CACHE/tools" install --silent @electron/asar@3.2.17 >/dev/null
"$asar" extract "$res/app.asar" "$stage/resources/app"
cp -r "$res/dfu" "$stage/resources/dfu"
cp "$res/app-update.yml" "$stage/resources/" 2>/dev/null || true

# 5. Replace native modules with Linux builds
log "Replacing native modules"
nm="$stage/resources/app/node_modules"
fetch() {
  if [[ ! -f "$CACHE/$1" ]]; then
    curl "${CURL_LIMITS[@]}" -fsSL -o "$CACHE/$1.part" "$2"
    mv "$CACHE/$1.part" "$CACHE/$1"
  fi
}
fetch "node-hid-$NODE_HID_VER.tgz" "https://github.com/node-hid/node-hid/releases/download/v$NODE_HID_VER/node-hid-v$NODE_HID_VER-napi-v3-linux-x64.tar.gz"
# Remove Windows binaries: node-gyp-build prefers build/Release over prebuilds
find "$nm" \( -path '*/bin/win32-*' -o -path '*/build/Release' \) -prune -exec rm -rf {} +
tar xzf "$CACHE/node-hid-$NODE_HID_VER.tgz" -C "$nm/node-hid"
# Replace some native modules with JS implementations:
#  - usb-detection: prebuild has V8 symbol mismatches with Electron 13.6.9 -> sysfs polling
#  - iconv: ships Windows binaries only -> iconv-lite
#  - ffi-napi: only used for Windows DLLs, crashes against system libffi -> stub
for o in "$HERE"/patches/overrides/*/; do
  m="$(basename "$o")"
  rm -rf "$nm/$m"
  cp -r "$o" "$nm/$m"
done

# 6. JS patches
log "Applying JS patches"
node "$HERE/patches/apply.js" "$stage/resources"

# 7. Python environment for firmware updates (emulates the official JieLi DLL with Unicorn)
log "Preparing firmware update tooling (unicorn, pefile)"
pyenv="$stage/resources/pyenv"
PY_REQS=(unicorn==2.1.4 pefile==2024.8.26)
if command -v uv >/dev/null; then
  uv venv -q --python "$(command -v python3)" "$pyenv"
  VIRTUAL_ENV="$pyenv" uv pip install -q --only-binary :all: "${PY_REQS[@]}"
else
  python3 -m venv "$pyenv"
  "$pyenv/bin/pip" install -q --only-binary :all: "${PY_REQS[@]}"
fi
"$pyenv/bin/python" -I "$stage/resources/dfu/linux/jlemu.py" --dll "$stage/resources/dfu/jl_firmware_upgrade_x86.dll" \
  ufwinfo "$stage/resources/dfu/packages/GS_C2_DEVICE_V123_Key.ufw" 2>/dev/null | grep -q '"ret": 0' \
  || die "firmware tooling self-test failed (jlemu ufwinfo)"

# 8. Install
log "Installing to $PREFIX"
mkdir -p "$(dirname "$target")"
swap="$(mktemp -d "$target.swap.XXXXXX")"
mv "$stage" "$swap/new"
# Finish the new copy before the swap, so that it is complete whenever it is in place.
chmod 4755 "$swap/new/chrome-sandbox" 2>/dev/null || true
install -Dm644 "$swap/new/resources/app/dist/electron/static/icon.ico" "$swap/new/icon.ico"
# Move the previous install aside instead of deleting it first, so cleanup can restore it.
if [[ -e "$target" ]]; then
  mv "$target" "$swap/old"
fi
# From here a signal only counts if the new install did not get into place. Children still get the
# default action, so Ctrl-C can stop mv: go by whether the rename happened, not by mv's status.
interrupted=""
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
trap 'interrupted=129' HUP
if ! mv "$swap/new" "$target" && [[ -e "$swap/new" ]]; then
  [[ -z "$interrupted" ]] || exit "$interrupted"  # cleanup restores the previous install
  die "could not move the new install to $target"
fi
# Only quick steps are left. Finish them, or the launcher may not point at the new install.
trap '' INT TERM HUP
rm -rf "$swap" || true  # cleanup reports anything left behind

launcher="$HOME/.local/bin/gamesir-connect"
install -Dm755 "$HERE/gamesir-connect" "$launcher"
# Point the installed launcher at a non-default PREFIX (GAMESIR_CONNECT_PREFIX still overrides).
if [[ "$PREFIX" != "$default_prefix" ]]; then
  script="$(<"$launcher")"
  line='DEFAULT_PREFIX="$HOME/.local/share/gamesir-connect"'
  printf -v baked 'DEFAULT_PREFIX=%q' "$PREFIX"
  printf '%s\n' "${script/"$line"/"$baked"}" > "$launcher"
fi
mkdir -p "$HOME/.local/share/applications"
# Exec needs quotes around a path with special characters, and %% for a percent sign.
exec_path="${launcher//%/%%}"
if [[ "$launcher" == *[!A-Za-z0-9_@%+=:,./-]* ]]; then
  exec_path="\"$(printf '%s' "$exec_path" | sed 's/[\\"`$]/\\&/g')\""
fi
# A desktop entry writes a backslash as \\. Then escape what is special in a sed replacement.
desktop_escape() { printf '%s' "${1//\\/\\\\}" | sed 's/[\\&|]/\\&/g'; }
sed "s|@PREFIX@|$(desktop_escape "$PREFIX")|g; s|@BIN@|$(desktop_escape "$exec_path")|g" "$HERE/gamesir-connect.desktop.in" \
  > "$HOME/.local/share/applications/gamesir-connect.desktop"

log "Done. Run: gamesir-connect"
if [[ ! -f /etc/udev/rules.d/70-gamesir.rules ]]; then
  echo
  echo "Install the udev rule once so your user can access the controller:"
  echo "  sudo install -m644 '$HERE/70-gamesir.rules' /etc/udev/rules.d/ && sudo udevadm control --reload-rules && sudo udevadm trigger"
fi
