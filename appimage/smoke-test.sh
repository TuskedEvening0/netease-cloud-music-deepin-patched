#!/usr/bin/env bash
# Headless smoke test for a generated AppImage.  It is for maintainers: the
# AppImage itself needs none of these tools, only an X11/XWayland desktop.
#
# Usage: smoke-test.sh [APPIMAGE [AUDIO_FILE]]
#   APPIMAGE    defaults to the newest file in ../out/*.AppImage
#   AUDIO_FILE  optional local music file; passing it also checks VLC playback
#
# Environment: SMOKE_WAIT (seconds before checks, default 28),
#              SMOKE_LIMIT (app timeout, default 40), SMOKE_KEEP=1 to keep logs.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd -P)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." >/dev/null && pwd -P)

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
note() { printf '==> %s\n' "$*"; }

APP=${1:-}
AUDIO=${2:-}
if [ -z "$APP" ]; then
    APP=$(find "$REPO_DIR/out" -maxdepth 1 -type f -name '*.AppImage' -printf '%T@ %p\n' 2>/dev/null \
        | sort -nr | head -n 1 | cut -d' ' -f2- || true)
fi
[ -n "$APP" ] || die "no AppImage given and none found in $REPO_DIR/out"
APP=$(readlink -f -- "$APP")
[ -x "$APP" ] || die "not an executable AppImage: $APP"
if [ -n "$AUDIO" ]; then
    AUDIO=$(readlink -f -- "$AUDIO")
    [ -f "$AUDIO" ] || die "audio file not found: $AUDIO"
fi

for tool in xvfb-run timeout grep; do
    command -v "$tool" >/dev/null 2>&1 || die "required test tool not found: $tool"
done

WAIT=${SMOKE_WAIT:-28}
LIMIT=${SMOKE_LIMIT:-40}
[ "$WAIT" -lt "$LIMIT" ] || die "SMOKE_WAIT must be smaller than SMOKE_LIMIT"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ncm-smoke.XXXXXX")
cleanup() {
    status=$?
    if [ "${SMOKE_KEEP:-0}" = 1 ]; then
        printf 'smoke-test files kept: %s\n' "$TMP" >&2
    else
        rm -rf -- "$TMP"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

mkdir -p "$TMP/home" "$TMP/runtime"
chmod 700 "$TMP/runtime"

cat > "$TMP/run.sh" <<'EOS'
#!/bin/bash
set -u
TMP=$1; APP=$2; AUDIO=$3; WAIT=$4; LIMIT=$5
export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_RUNTIME_DIR="$TMP/runtime"
# Avoid FUSE so the test also works in containers; the AppDir content is the
# same.  A real desktop can use the normal FUSE mount.
export APPIMAGE_EXTRACT_AND_RUN=1
if [ -n "$AUDIO" ]; then
    timeout -k 5 "$LIMIT" "$APP" "$AUDIO" > "$TMP/app.log" 2>&1 &
else
    timeout -k 5 "$LIMIT" "$APP" > "$TMP/app.log" 2>&1 &
fi
tpid=$!
sleep "$WAIT"
if kill -0 "$tpid" 2>/dev/null; then echo alive > "$TMP/state"; else echo dead > "$TMP/state"; fi
wait "$tpid"
echo "$?" > "$TMP/app-exit"
EOS
chmod +x "$TMP/run.sh"

note "Launching $APP"
export XDG_RUNTIME_DIR="$TMP/runtime"
set +e
if command -v dbus-run-session >/dev/null 2>&1; then
    timeout 120 xvfb-run -a -s "-screen 0 1280x800x24 -extension GLX -nolisten tcp" \
        dbus-run-session -- bash "$TMP/run.sh" "$TMP" "$APP" "$AUDIO" "$WAIT" "$LIMIT" \
        > "$TMP/outer.log" 2>&1
else
    # openSUSE Tumbleweed does not ship dbus-run-session.  The client still
    # starts without a session bus; D-Bus-only features are simply absent in
    # this smoke test.
    timeout 120 xvfb-run -a -s "-screen 0 1280x800x24 -extension GLX -nolisten tcp" \
        bash "$TMP/run.sh" "$TMP" "$APP" "$AUDIO" "$WAIT" "$LIMIT" \
        > "$TMP/outer.log" 2>&1
fi
outer_rc=$?
set -e

W="$TMP/home/.cache/netease-cloud-music/Logs/webview.log"
state=$(cat "$TMP/state" 2>/dev/null || echo missing)
app_exit=$(cat "$TMP/app-exit" 2>/dev/null || echo missing)
fail=0
fail_reason() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }

[ "$outer_rc" -eq 0 ] || fail_reason "test driver exited with status $outer_rc (see $TMP/outer.log)"
[ "$state" = alive ] || fail_reason "client process was not alive after ${WAIT}s"
[ "$app_exit" = 124 ] || fail_reason "client did not stay alive until the test timeout (exit $app_exit)"
[ -s "$W" ] || fail_reason "webview.log was not created or is empty"

if [ -s "$W" ]; then
    forward=$(grep -c 'api/linux/forward' "$W" || true)
    forbidden=$(grep -c 'return status \[403\]' "$W" || true)
    [ "$forward" -eq 0 ] || fail_reason "webview.log still calls /api/linux/forward ($forward lines)"
    [ "$forbidden" -eq 0 ] || fail_reason "webview.log has HTTP 403 responses ($forbidden lines)"
    if [ -n "$AUDIO" ] && ! grep -qE '__onAudioPlayerLoad.*"code":0' "$W"; then
        fail_reason "local file was passed but __onAudioPlayerLoad code=0 never appeared"
    fi
fi

if [ -f "$TMP/app.log" ] && grep -qE 'FATAL|Received signal|Check failed|SIGSEGV|SIGABRT|symbol lookup error' "$TMP/app.log"; then
    fail_reason "crash/loader markers found in app.log"
fi

if [ "$fail" -ne 0 ]; then
    printf '\n--- app.log (tail) ---\n'; tail -n 40 "$TMP/app.log" 2>/dev/null || true
    if [ -s "$W" ]; then
        printf '\n--- webview.log (tail) ---\n'; tail -n 30 "$W"
    fi
    exit 1
fi

lines=$(wc -l < "$W")
note "PASS: client stayed alive for ${WAIT}s; webview.log has $lines lines, no 403/linux/forward, no crash markers"
if [ -n "$AUDIO" ]; then
    note "PASS: local playback loaded: $(grep -E '__onAudioPlayerLoad' "$W" | tail -n 1)"
fi
