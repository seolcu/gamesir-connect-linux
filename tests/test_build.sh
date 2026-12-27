#!/usr/bin/env bash
# Offline regression tests for build.sh reliability fixes.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

# Build an isolated PATH with standard utilities and stubbed external tools.
setup_env() {
  local dir="$1"
  local include_python="${2:-1}"
  local bin="$dir/bin"
  mkdir -p "$bin"

  cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -n "$out" ]] || exit 0
case "$out" in
  *SHASUMS256-*.txt)
    printf 'deadbeef *electron-v13.6.9-linux-x64.zip\n' > "$out"
    ;;
  *node-hid-*)
    if [[ "${FAIL_NODE_HID:-0}" == "1" ]]; then
      printf 'partial-corrupt-data' > "$out"
      exit 22
    fi
    tar czf "$out" -T /dev/null
    ;;
  *)
    printf 'dummy' > "$out"
    ;;
esac
EOF

  cat > "$bin/7z" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
outdir=""
archive=""
for arg in "$@"; do
  case "$arg" in
    -o*) outdir="${arg#-o}" ;;
    -y|x) ;;
    *) archive="$arg" ;;
  esac
done
mkdir -p "$outdir"
case "$archive" in
  *app-*.7z)
    mkdir -p "$outdir/resources/dfu/packages"
    touch "$outdir/resources/app.asar"
    touch "$outdir/resources/dfu/jl_firmware_upgrade_x86.dll"
    touch "$outdir/resources/dfu/packages/GS_C2_DEVICE_V123_Key.ufw"
    ;;
  *)
    touch "$outdir/app-32.7z"
    ;;
esac
EOF

  cat > "$bin/unzip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
outdir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d) outdir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$outdir/resources"
touch "$outdir/electron" "$outdir/chrome-sandbox" "$outdir/resources/default_app.asar"
chmod +x "$outdir/electron"
EOF

  cat > "$bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
printf 'deadbeef  %s\n' "$1"
EOF

  cat > "$bin/npm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
prefix=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$prefix/node_modules/.bin"
cat > "$prefix/node_modules/.bin/asar" <<'ASAR'
#!/usr/bin/env bash
set -euo pipefail
dest="$3"
mkdir -p "$dest/node_modules/node-hid" "$dest/dist/electron/static"
touch "$dest/dist/electron/static/icon.ico"
ASAR
chmod +x "$prefix/node_modules/.bin/asar"
EOF

  cat > "$bin/node" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
res="$2"
mkdir -p "$res/dfu/linux"
touch "$res/dfu/linux/jlemu.py"
EOF

  cat > "$bin/openssl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

  cat > "$bin/base64" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

  if [[ "$include_python" == "1" ]]; then
    cat > "$bin/python3" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-m" && "${2:-}" == "venv" ]]; then
  venv="$3"
  mkdir -p "$venv/bin"
  cat > "$venv/bin/pip" <<'PIP'
#!/usr/bin/env bash
exit 0
PIP
  cat > "$venv/bin/python" <<'PY'
#!/usr/bin/env bash
printf '{"event": "ufwinfo", "ret": 0}\n'
PY
  chmod +x "$venv/bin/pip" "$venv/bin/python"
fi
EOF
  fi

  chmod +x "$bin"/*

  for util in env bash dirname basename mkdir mktemp rm mv cp find head grep cut sed tr tar gzip chmod install touch cat; do
    local target
    target="$(command -v "$util")"
    ln -s "$target" "$bin/$util"
  done
}

# Test 1: build.sh fails fast if python3 is missing.
test_missing_python3() {
  local t="$TMP/t1"
  setup_env "$t" 0
  local err
  if err="$(PATH="$t/bin" HOME="$t/home" "$REPO_ROOT/build.sh" 2>&1)"; then
    fail "expected build.sh to fail when python3 is missing"
  fi
  grep -q "required command not found: python3" <<<"$err" \
    || fail "expected missing python3 error, got: $err"
  echo "PASS: test_missing_python3"
}

# Test 2: interrupted node-hid download does not leave a corrupt cache entry.
test_atomic_fetch() {
  local t="$TMP/t2"
  setup_env "$t" 1
  local installer="$t/setup.exe"
  touch "$installer"
  local cache="$t/cache"
  local prefix="$t/custom/nested/prefix"

  if PATH="$t/bin" HOME="$t/home" CACHE="$cache" PREFIX="$prefix" INSTALLER="$installer" \
      FAIL_NODE_HID=1 "$REPO_ROOT/build.sh" >/dev/null 2>&1; then
    fail "expected build.sh to fail when node-hid download fails"
  fi
  [[ ! -f "$cache/node-hid-2.2.0.tgz" ]] \
    || fail "corrupt node-hid tarball was left in cache after failed download"
  echo "PASS: test_atomic_fetch"
}

# Test 3: fresh HOME (no ~/.local/share/applications) and nested PREFIX succeed.
test_fresh_install_dirs() {
  local t="$TMP/t3"
  setup_env "$t" 1
  local installer="$t/setup.exe"
  touch "$installer"
  local cache="$t/cache"
  local prefix="$t/custom/nested/gamesir-connect"
  local home="$t/fresh-home"
  mkdir -p "$home"

  PATH="$t/bin" HOME="$home" CACHE="$cache" PREFIX="$prefix" INSTALLER="$installer" \
    "$REPO_ROOT/build.sh" >/dev/null

  [[ -x "$prefix/electron" ]] || fail "electron binary not installed under $prefix"
  [[ -f "$prefix/icon.ico" ]] || fail "icon.ico not installed under $prefix"
  [[ -x "$home/.local/bin/gamesir-connect" ]] || fail "launcher not installed"
  [[ -f "$home/.local/share/applications/gamesir-connect.desktop" ]] \
    || fail "desktop entry not created"
  grep -q "Exec=$home/.local/bin/gamesir-connect" "$home/.local/share/applications/gamesir-connect.desktop" \
    || fail "desktop entry Exec path mismatch"
  grep -q "Icon=$prefix/icon.ico" "$home/.local/share/applications/gamesir-connect.desktop" \
    || fail "desktop entry Icon path mismatch"
  echo "PASS: test_fresh_install_dirs"
}

test_missing_python3
test_atomic_fetch
test_fresh_install_dirs
