#!/usr/bin/env bash
# Offline regression tests for build.sh reliability fixes.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'chmod -R u+rwX "$TMP"; rm -rf "$TMP"' EXIT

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

  for util in env bash dirname basename mkdir mktemp rm mv cp find head grep cut sed tr tar gzip chmod install touch cat realpath rmdir; do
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

# Stub the update server: it advertises a newer release than the patches support, and serves
# both. Each fake installer holds its own version; openssl|base64 maps it to that release's sha512.
setup_update_server() {
  local bin="$1/bin"
  mv "$bin/curl" "$bin/curl-files"
  cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"
printf '%s\n' "$url" >> "$CURL_LOG"
case "$url" in
  */latest.yml)
    printf 'version: 9.9.9\npath: 9.9.9/GameSir Connect Setup 9.9.9.exe\nsha512: sha512-of-9.9.9\n'
    ;;
  *Setup*.exe)
    while [[ "$1" != "-o" ]]; do shift; done
    ver="${url##*%20}"
    printf '%s' "${SERVED_VERSION:-${ver%.exe}}" > "$2"
    ;;
  *) exec "$(dirname "$0")/curl-files" "$@" ;;
esac
EOF
  cat > "$bin/openssl" <<'EOF'
#!/usr/bin/env bash
exec cat "${!#}"
EOF
  cat > "$bin/base64" <<'EOF'
#!/usr/bin/env bash
ver="$(cat)"
case "$ver" in
  1.17.7) printf '6laYQZNWdPsHZZgJdxly4DvbpXSmbvLU4MchAfJk/MrmZIY2onKDqELB2ElAVJzsn1u3pJSMlaxaZr5Kpeoh3A==' ;;
  *) printf 'sha512-of-%s' "$ver" ;;
esac
EOF
  chmod +x "$bin/curl" "$bin/openssl" "$bin/base64"
}

# Test 4: the release the patches target is installed even when the feed advertises a newer one.
test_downloads_supported_release() {
  local t="$TMP/t4"
  setup_env "$t" 1
  setup_update_server "$t"
  local target
  target="$(sed -n 's/^.*patch list for GameSir Connect \([0-9.]*[0-9]\)\..*/\1/p' "$REPO_ROOT/patches/patches.js")"
  [[ -n "$target" ]] || fail "could not read the target version from patches.js"

  PATH="$t/bin" HOME="$t/home" CACHE="$t/cache" PREFIX="$t/prefix" CURL_LOG="$t/curl.log" \
    "$REPO_ROOT/build.sh" >/dev/null || fail "build.sh failed"

  grep -q "/$target/GameSir%20Connect%20Setup%20$target.exe" "$t/curl.log" \
    || fail "expected release $target to be downloaded, got: $(grep 'Setup' "$t/curl.log")"
  if grep -q '9\.9\.9' "$t/curl.log"; then
    fail "an unsupported newer release was downloaded"
  fi
  [[ -x "$t/prefix/electron" ]] || fail "app was not installed"
  echo "PASS: test_downloads_supported_release"
}

# Test 5: an installer that does not match the expected sha512 is rejected before installing.
test_rejects_wrong_installer() {
  local t="$TMP/t5"
  setup_env "$t" 1
  setup_update_server "$t"
  local err
  if err="$(PATH="$t/bin" HOME="$t/home" CACHE="$t/cache" PREFIX="$t/prefix" CURL_LOG="$t/curl.log" \
      SERVED_VERSION=tampered "$REPO_ROOT/build.sh" 2>&1)"; then
    fail "expected build.sh to reject an installer with the wrong sha512"
  fi
  grep -q "installer sha512 mismatch" <<<"$err" || fail "expected sha512 mismatch, got: $err"
  [[ ! -e "$t/prefix" ]] || fail "app was installed from a mismatched installer"
  echo "PASS: test_rejects_wrong_installer"
}

# Run build.sh offline against the stubs in $1, installing to $2 (relative paths resolve in $1).
run_build() {
  local t="$1"
  touch "$t/setup.exe"
  (cd "$t" && PATH="$t/bin" HOME="$t/home" CACHE="$t/cache" PREFIX="$2" INSTALLER="$t/setup.exe" \
    "$REPO_ROOT/build.sh")
}

# Test 6: rebuilding with a trailing slash on PREFIX keeps a working install.
test_rebuild_trailing_slash() {
  local t="$TMP/t6"
  setup_env "$t"
  run_build "$t" "$t/app" >/dev/null
  run_build "$t" "$t/app/" >/dev/null 2>&1 || fail "rebuild with a trailing slash failed"
  [[ -x "$t/app/electron" ]] || fail "install was lost"
  echo "PASS: test_rebuild_trailing_slash"
}

# Test 7: the installed launcher and desktop entry find a custom, relative PREFIX with spaces.
test_launcher_custom_prefix() {
  local t="$TMP/t7"
  setup_env "$t"
  run_build "$t" "my apps/gs\\s & co's|x" >/dev/null
  local app="$t/my apps/gs\\s & co's|x"
  printf '#!/usr/bin/env bash\necho launched\n' > "$app/electron"
  local out
  out="$(env -u GAMESIR_CONNECT_PREFIX HOME="$t/home" "$t/home/.local/bin/gamesir-connect" 2>&1)" || true
  [[ "$out" == launched ]] || fail "launcher did not start the custom install: $out"
  if GAMESIR_CONNECT_PREFIX="$t/none" HOME="$t/home" "$t/home/.local/bin/gamesir-connect" >/dev/null 2>&1; then
    fail "GAMESIR_CONNECT_PREFIX no longer overrides the installed path"
  fi
  grep -qxF "Icon=${app//\\/\\\\}/icon.ico" "$t/home/.local/share/applications/gamesir-connect.desktop" \
    || fail "desktop entry Icon path is wrong"
  echo "PASS: test_launcher_custom_prefix"
}

# Test 8: a symlinked PREFIX stays a symlink and its target gets the install.
test_symlinked_prefix() {
  local t="$TMP/t8"
  setup_env "$t"
  mkdir -p "$t/disk/app"
  ln -s "$t/disk/app" "$t/link"
  run_build "$t" "$t/link" >/dev/null
  [[ -L "$t/link" ]] || fail "symlinked PREFIX was replaced by a directory"
  [[ -x "$t/disk/app/electron" ]] || fail "symlink target did not receive the install"
  echo "PASS: test_symlinked_prefix"
}

# Test 9: a directory that is not an install is never replaced.
test_refuses_unrelated_dir() {
  local t="$TMP/t9"
  setup_env "$t"
  mkdir -p "$t/docs"
  echo keep > "$t/docs/notes"
  if run_build "$t" "$t/docs" >/dev/null 2>&1; then
    fail "expected build.sh to refuse an unrelated directory"
  fi
  [[ -f "$t/docs/notes" ]] || fail "unrelated files were deleted"
  echo "PASS: test_refuses_unrelated_dir"
}

# Test 10: if moving the new install into place fails, the previous one is restored.
test_failed_swap_keeps_install() {
  local t="$TMP/t10"
  setup_env "$t"
  run_build "$t" "$t/app" >/dev/null
  touch "$t/app/previous"
  local real_mv
  real_mv="$(type -P mv)"
  rm "$t/bin/mv"
  # Fail the first move of a new copy onto PREFIX, once.
  cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == *new && "\$2" == "$t/app" && ! -e "$t/failed" ]]; then
  touch "$t/failed"
  exit 1
fi
exec "$real_mv" "\$@"
EOF
  chmod +x "$t/bin/mv"
  if run_build "$t" "$t/app" >/dev/null 2>&1; then
    fail "expected build.sh to fail when the final move fails"
  fi
  [[ -f "$t/failed" ]] || fail "the final move was never attempted"
  [[ -f "$t/app/previous" && -x "$t/app/electron" ]] || fail "previous install was lost"
  [[ -z "$(find "$t" -maxdepth 1 -name 'app?*')" ]] || fail "temporary directories were left behind"
  echo "PASS: test_failed_swap_keeps_install"
}

# Test 11: an old install that cannot be fully deleted does not break the new one.
test_undeletable_old_install() {
  if [[ "$(id -u)" == 0 ]]; then
    echo "SKIP: test_undeletable_old_install (root ignores directory permissions)"
    return
  fi
  local t="$TMP/t11"
  setup_env "$t"
  run_build "$t" "$t/app" >/dev/null
  mkdir "$t/app/locked"
  touch "$t/app/locked/file"
  chmod a-w "$t/app/locked"
  run_build "$t" "$t/app" >/dev/null 2>&1 || fail "rebuild failed"
  [[ -x "$t/app/electron" && -f "$t/app/icon.ico" ]] || fail "install was left broken"
  echo "PASS: test_undeletable_old_install"
}

# Test 12: a default path that links to unrelated files is refused; an empty or installed
# target, or a linked parent directory, still installs.
test_symlinked_default_prefix() {
  local t="$TMP/t12"
  setup_env "$t"
  local share="$t/home/.local/share"
  local link="$share/gamesir-connect"
  mkdir -p "$share" "$t/games" "$t/empty"
  echo keep > "$t/games/save"
  ln -s "$t/games" "$link"
  if run_build "$t" "" >/dev/null 2>&1; then
    fail "expected build.sh to refuse a default path linked to unrelated files"
  fi
  [[ -f "$t/games/save" ]] || fail "unrelated files were deleted"

  ln -sfn "$t/empty" "$link"
  run_build "$t" "" >/dev/null || fail "install into an empty link target failed"
  run_build "$t" "" >/dev/null || fail "reinstall into a linked install failed"
  [[ -L "$link" && -x "$t/empty/electron" ]] || fail "link target did not receive the install"

  rm -rf "$share"
  mkdir -p "$t/disk/gamesir-connect"
  touch "$t/disk/gamesir-connect/partial"
  ln -s "$t/disk" "$share"
  run_build "$t" "" >/dev/null || fail "default install under a linked parent was refused"
  [[ -x "$t/disk/gamesir-connect/electron" ]] || fail "app was not installed under the linked parent"
  echo "PASS: test_symlinked_default_prefix"
}

# Test 13: a directory whose contents cannot be listed is not treated as empty.
test_refuses_unreadable_dir() {
  if [[ "$(id -u)" == 0 ]]; then
    echo "SKIP: test_refuses_unreadable_dir (root ignores directory permissions)"
    return
  fi
  local t="$TMP/t13"
  setup_env "$t"
  mkdir -p "$t/private"
  echo keep > "$t/private/notes"
  chmod 0300 "$t/private"
  if run_build "$t" "$t/private" >/dev/null 2>&1; then
    fail "expected build.sh to refuse an unreadable directory"
  fi
  chmod 0700 "$t/private" 2>/dev/null || fail "directory was moved or removed"
  [[ -f "$t/private/notes" ]] || fail "unrelated files were deleted"
  echo "PASS: test_refuses_unreadable_dir"
}

# Test 14: a signal during the swap leaves the previous install in place.
test_interrupted_swap_restores() {
  local real_mv sig t status want
  real_mv="$(type -P mv)"
  for sig in INT:130 TERM:143 HUP:129; do
    want="${sig#*:}" sig="${sig%:*}"
    t="$TMP/t14-$sig"
    setup_env "$t"
    run_build "$t" "$t/app" >/dev/null
    touch "$t/app/previous"
    rm "$t/bin/mv"
    # Signal build.sh instead of moving the new copy onto PREFIX.
    cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == *new && "\$2" == "$t/app" && ! -e "$t/signalled" ]]; then
  touch "$t/signalled"
  kill -$sig "\$PPID"
  exit 1
fi
exec "$real_mv" "\$@"
EOF
    chmod +x "$t/bin/mv"
    status=0
    run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    [[ "$status" == "$want" ]] || fail "$sig: expected exit $want, got $status"
    [[ -f "$t/app/previous" && -x "$t/app/electron" ]] || fail "previous install was lost on $sig"
    [[ -z "$(find "$t" -maxdepth 1 -name 'app?*')" ]] || fail "temporary directories were left behind"
  done
  echo "PASS: test_interrupted_swap_restores"
}

# Check that $1/app is one complete install with nothing left beside it.
check_one_install() {
  local t="$1" what="$2"
  [[ -x "$t/app/electron" && -f "$t/app/icon.ico" ]] || fail "$what: no complete install in place"
  [[ ! -e "$t/app/new" && ! -e "$t/app/old" ]] || fail "$what: the two installs were mixed"
  [[ -z "$(find "$t" -maxdepth 1 -name 'app?*')" ]] || fail "$what: temporary directories were left behind"
}

# Check that the run that installed $1/app also wrote its launcher and menu entry.
check_finished() {
  local t="$1" what="$2"
  [[ -x "$t/home/.local/bin/gamesir-connect" ]] || fail "$what: launcher not installed"
  [[ -f "$t/home/.local/share/applications/gamesir-connect.desktop" ]] \
    || fail "$what: desktop entry not created"
}

# Test 15: a signal to build.sh around either move of the swap ends with one complete install.
# Before the new install is in place that is the previous one; after, the run is finished.
# The stubs fix the order. mv sends the signal before or after moving. If build.sh starts its
# cleanup while mv is still running, mv does its move in the middle of that cleanup.
test_signal_around_swap() {
  local sig move when what t status want
  for sig in INT:130 TERM:143 HUP:129; do
    want="${sig#*:}" sig="${sig%:*}"
    for move in old new; do
      for when in before after; do
        what="$sig $when moving the $move install"
        t="$TMP/t15-$sig-$move-$when"
        setup_env "$t"
        run_build "$t" "$t/app" >/dev/null
        touch "$t/app/previous"
        rm -r "$t/home/.local"  # so that only this run can have written the launcher and menu entry
        rm "$t/bin/mv" "$t/bin/rmdir"
        cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
case "$move \$1 \$2" in
  "old $t/app "*/old | "new "*"/new $t/app") ;;
  "new "*"/old $t/app") "$(type -P mv)" "\$@"; exec "$t/bin/wait-for-move" ;;
  *) exec "$(type -P mv)" "\$@" ;;
esac
[[ $when == before ]] || "$(type -P mv)" "\$@"
touch "$t/signalled"
kill -$sig "\$PPID"
if [[ $when == before ]]; then
  # A build.sh that waits for this command never starts cleaning up, so give up after a while.
  for ((i = 0; i < 25; i++)); do [[ ! -e "$t/cleaning" ]] || break; "$(type -P sleep)" 0.02; done
  "$(type -P mv)" "\$@"
  touch "$t/moved"
fi
EOF
        cat > "$t/bin/wait-for-move" <<EOF
#!/usr/bin/env bash
[[ $when == before ]] || exit 0
touch "$t/cleaning"
for ((i = 0; i < 250; i++)); do [[ ! -e "$t/moved" ]] || break; "$(type -P sleep)" 0.02; done
EOF
        cat > "$t/bin/rmdir" <<EOF
#!/usr/bin/env bash
"$t/bin/wait-for-move"
exec "$(type -P rmdir)" "\$@"
EOF
        chmod +x "$t/bin/mv" "$t/bin/rmdir" "$t/bin/wait-for-move"
        status=0
        run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
        [[ -f "$t/signalled" ]] || fail "$what: the signal was never sent"
        check_one_install "$t" "$what"
        if [[ $move == old ]]; then
          [[ -f "$t/app/previous" ]] || fail "$what: previous install was lost"
          [[ "$status" == "$want" ]] || fail "$what: expected exit $want, got $status"
        else
          [[ ! -e "$t/app/previous" ]] || fail "$what: the new install is not in place"
          check_finished "$t" "$what"
          [[ "$status" == 0 ]] || fail "$what: build.sh finished the install but exited $status"
        fi
      done
    done
  done
  echo "PASS: test_signal_around_swap"
}

# Test 16: a second signal while the previous install is being restored does not stop that.
test_second_signal_during_restore() {
  local sig t status
  for sig in INT TERM HUP; do
    t="$TMP/t16-$sig"
    setup_env "$t"
    run_build "$t" "$t/app" >/dev/null
    touch "$t/app/previous"
    rm "$t/bin/mv"
    # Like Ctrl-C in a terminal, the second signal reaches both build.sh and the running mv.
    cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  */new" $t/app") kill -TERM "\$PPID"; exit 1 ;;
  */old" $t/app") touch "$t/signalled"; kill -$sig "\$PPID" "\$\$" ;;
esac
exec "$(type -P mv)" "\$@"
EOF
    chmod +x "$t/bin/mv"
    status=0
    run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    check_one_install "$t" "second signal $sig"
    [[ -f "$t/app/previous" ]] || fail "second signal $sig: previous install was lost"
    # The first signal is the TERM, so it decides the exit status.
    [[ "$status" == 143 ]] || fail "second signal $sig: expected exit 143, got $status"
  done
  echo "PASS: test_second_signal_during_restore"
}

# Test 17: a signal after the swap does not leave a launcher that points at the wrong path.
test_signal_after_swap() {
  local sig t out
  for sig in INT TERM HUP; do
    t="$TMP/t17-$sig"
    setup_env "$t"
    rm "$t/bin/install"
    cat > "$t/bin/install" <<EOF
#!/usr/bin/env bash
"$(type -P install)" "\$@"
if [[ "\${!#}" == "$t/home/.local/bin/gamesir-connect" ]]; then
  touch "$t/signalled"
  kill -$sig "\$PPID"
fi
EOF
    chmod +x "$t/bin/install"
    run_build "$t" "$t/app" >/dev/null 2>&1 || true
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    check_one_install "$t" "$sig after the swap"
    printf '#!/usr/bin/env bash\necho launched\n' > "$t/app/electron"
    out="$(env -u GAMESIR_CONNECT_PREFIX HOME="$t/home" "$t/home/.local/bin/gamesir-connect" 2>&1)" || true
    [[ "$out" == launched ]] || fail "$sig after the swap: launcher did not start the install: $out"
  done
  echo "PASS: test_signal_after_swap"
}

# Test 18: the menu entry runs the launcher when HOME has characters that are special in Exec.
test_desktop_exec_quoting() {
  local t="$TMP/t18"
  setup_env "$t"
  touch "$t/setup.exe"
  # Each HOME is followed by how Exec writes it. In order: quote for Exec, double % (a field
  # code), double backslashes (string escape).
  local pairs=(
    'my home' 'my home'
    'a & b'\''s|"q" $x `y` 100% b\s' 'a & b'\''s|\\"q\\" \\$x \\`y\\` 100%% b\\\\s'
  )
  local i entry
  for ((i = 0; i < ${#pairs[@]}; i += 2)); do
    PATH="$t/bin" HOME="$t/${pairs[i]}" CACHE="$t/cache" PREFIX="$t/app" INSTALLER="$t/setup.exe" \
      "$REPO_ROOT/build.sh" >/dev/null || fail "build failed with HOME: ${pairs[i]}"
    entry="$t/${pairs[i]}/.local/share/applications/gamesir-connect.desktop"
    grep -qxF "Exec=\"$t/${pairs[i + 1]}/.local/bin/gamesir-connect\"" "$entry" \
      || fail "Exec is not quoted correctly: $(grep '^Exec=' "$entry")"
  done
  echo "PASS: test_desktop_exec_quoting"
}

# Test 19: a PREFIX that leads to a mount point is refused before anything is downloaded.
test_refuses_mount_point() {
  local t="$TMP/t19"
  setup_env "$t"
  mkdir -p "$t/disk"
  ln -s "$t/disk" "$t/link"
  # Real mounts need root, so stub what mountpoint and mv do for one.
  cat > "$t/bin/mountpoint" <<EOF
#!/usr/bin/env bash
[[ "\${!#}" == "$t/disk" ]]
EOF
  rm "$t/bin/mv"
  cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
[[ "\$1" != "$t/disk" ]] || { echo "mv: cannot move: Device or resource busy" >&2; exit 1; }
exec "$(type -P mv)" "\$@"
EOF
  chmod +x "$t/bin/mountpoint" "$t/bin/mv"
  local out
  if out="$(run_build "$t" "$t/link" 2>&1)"; then
    fail "expected build.sh to refuse a mount point"
  fi
  [[ "$out" == *"PREFIX is a mount point"* ]] || fail "expected a mount point error, got: $out"
  [[ ! -e "$t/cache" ]] || fail "the build started before the mount point was refused"
  echo "PASS: test_refuses_mount_point"
}

# Test 20: a signal to build.sh alone before the swap leaves no temporary directory and no
# running child behind. The 7z stub keeps working for a while after it sends the signal.
test_signal_to_build_only() {
  local sig t status want
  for sig in INT:130 TERM:143 HUP:129; do
    want="${sig#*:}" sig="${sig%:*}"
    t="$TMP/t20-$sig"
    setup_env "$t"
    mkdir -p "$t/tmp"
    mv "$t/bin/7z" "$t/bin/7z-real"
    cat > "$t/bin/7z" <<EOF
#!/usr/bin/env bash
touch "$t/signalled"
kill -$sig "\$PPID"
# A build.sh that cleans up now removes its temporary directory under this command.
for ((i = 0; i < 25; i++)); do
  compgen -G "$t/tmp/*" >/dev/null || break
  "$(type -P sleep)" 0.02
done
"$t/bin/7z-real" "\$@"
touch "$t/child-done"
EOF
    chmod +x "$t/bin/7z"
    status=0
    TMPDIR="$t/tmp" run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    [[ -f "$t/child-done" ]] || fail "$sig: build.sh exited while its child was still running"
    [[ -z "$(find "$t/tmp" -mindepth 1)" ]] || fail "$sig: temporary directory was left behind"
    [[ ! -e "$t/app" ]] || fail "$sig: installed after the signal"
    [[ "$status" == "$want" ]] || fail "$sig: expected exit $want, got $status"
  done
  echo "PASS: test_signal_to_build_only"
}

# Test 21: a signal while the temporary directory is being created does not leave it behind.
test_signal_during_mktemp() {
  local sig t status
  for sig in INT TERM HUP; do
    t="$TMP/t21-$sig"
    setup_env "$t"
    mkdir -p "$t/tmp"
    rm "$t/bin/mktemp"
    cat > "$t/bin/mktemp" <<EOF
#!/usr/bin/env bash
"$(type -P mktemp)" "\$@"
touch "$t/signalled"
kill -$sig "\$PPID"
EOF
    chmod +x "$t/bin/mktemp"
    status=0
    TMPDIR="$t/tmp" run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    [[ -z "$(find "$t/tmp" -mindepth 1)" ]] || fail "$sig: temporary directory was left behind"
    [[ "$status" != 0 ]] || fail "$sig: build.sh reported success"
  done
  echo "PASS: test_signal_during_mktemp"
}

# Test 22: like Ctrl-C, a signal that also kills the final mv right after it moved the new
# install still finishes the launcher and menu entry.
test_signal_kills_final_mv() {
  local sig t status
  for sig in INT TERM HUP; do
    t="$TMP/t22-$sig"
    setup_env "$t"
    run_build "$t" "$t/app" >/dev/null
    rm -r "$t/home/.local"
    rm "$t/bin/mv"
    cat > "$t/bin/mv" <<EOF
#!/usr/bin/env bash
"$(type -P mv)" "\$@"
if [[ "\$1" == */new && "\$2" == "$t/app" ]]; then
  touch "$t/signalled"
  kill -$sig "\$PPID" "\$\$"
fi
EOF
    chmod +x "$t/bin/mv"
    status=0
    run_build "$t" "$t/app" >/dev/null 2>&1 || status=$?
    [[ -f "$t/signalled" ]] || fail "$sig was never sent"
    check_one_install "$t" "$sig killing the final mv"
    check_finished "$t" "$sig killing the final mv"
    [[ "$status" == 0 ]] || fail "$sig killing the final mv: build.sh exited $status"
  done
  echo "PASS: test_signal_kills_final_mv"
}

# Test 23: every download gives up on a server that cannot be reached or stops sending, and
# none has a total time limit that would cut off a slow one.
test_downloads_have_limits() {
  local t="$TMP/t23"
  setup_env "$t"
  setup_update_server "$t"
  mv "$t/bin/curl" "$t/bin/curl-server"
  cat > "$t/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' " \$* " >> "$t/curl.args"
exec "$t/bin/curl-server" "\$@"
EOF
  chmod +x "$t/bin/curl"

  PATH="$t/bin" HOME="$t/home" CACHE="$t/cache" PREFIX="$t/prefix" CURL_LOG="$t/curl.log" \
    "$REPO_ROOT/build.sh" >/dev/null || fail "build.sh failed"

  local calls=0 args limit
  while IFS= read -r args; do
    calls=$((calls + 1))
    for limit in '--connect-timeout 30' '--speed-limit 1' '--speed-time 60'; do
      [[ "$args" == *" $limit "* ]] || fail "curl call without $limit:$args"
    done
    [[ "$args" != *" --max-time "* && "$args" != *" -m "* ]] || fail "curl call has a total limit:$args"
  done < "$t/curl.args"
  # Installer, Electron, its checksums and node-hid.
  [[ "$calls" == 4 ]] || fail "expected 4 downloads, saw $calls"
  echo "PASS: test_downloads_have_limits"
}

# Run every test, or only the ones named on the command line.
if [[ $# -eq 0 ]]; then
  set -- test_missing_python3 test_atomic_fetch test_fresh_install_dirs \
    test_downloads_supported_release test_rejects_wrong_installer \
    test_rebuild_trailing_slash test_launcher_custom_prefix test_symlinked_prefix \
    test_refuses_unrelated_dir test_failed_swap_keeps_install test_undeletable_old_install \
    test_symlinked_default_prefix test_refuses_unreadable_dir test_interrupted_swap_restores \
    test_signal_around_swap test_second_signal_during_restore test_signal_after_swap \
    test_desktop_exec_quoting test_refuses_mount_point test_signal_to_build_only \
    test_signal_during_mktemp test_signal_kills_final_mv test_downloads_have_limits
fi
for t in "$@"; do "$t"; done
