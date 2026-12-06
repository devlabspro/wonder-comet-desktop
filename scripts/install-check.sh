#!/usr/bin/env bash
# Mounts the real .dmg, copies Wonder Comet out of it, starts it and removes it, on a macOS runner.
# One phase per workflow step, so each has its own time limit.
#
#   install-check.sh install <path to .dmg>
#   install-check.sh launch      # start with a throwaway profile, wait for health, quit, ports released
#   install-check.sh uninstall
#
# The build is ad-hoc signed and the file never passes through a browser, so this does not exercise
# Gatekeeper's first-open warning; it proves the disk image holds an app that starts on this macOS.
set -Eeuo pipefail
phase="${1:?phase}"
work="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
apps="$work/wc-install-apps"
profile="$work/wc-install-profile"
mount="$work/wc-install-mount"
pidfile="$work/wc-install.pid"

port_free() { ! nc -z 127.0.0.1 "$1" >/dev/null 2>&1; }
wait_until() { # seconds, description, command...
  local seconds="$1" what="$2"; shift 2
  local deadline=$((SECONDS + seconds))
  until "$@"; do
    if ((SECONDS >= deadline)); then echo "Timed out after ${seconds}s waiting for $what." >&2; return 1; fi
    sleep 2
  done
}
ready() { # health URL
  curl -fsS --max-time 5 "$1" 2>/dev/null | python3 -c '
import json, sys
h = json.load(sys.stdin)
sys.exit(0 if h.get("edition") == "desktop" and h.get("renderer") is True and h.get("worker_ready") is True else 1)' 2>/dev/null
}
app_path() { find "$apps" -maxdepth 1 -name '*.app' -print -quit; }

case "$phase" in
install)
  dmg="${2:?path to the .dmg}"
  test -f "$dmg"
  rm -rf "$apps" "$mount"; mkdir -p "$apps" "$mount"
  hdiutil verify -quiet "$dmg"
  hdiutil attach "$dmg" -nobrowse -readonly -noautoopen -mountpoint "$mount" >/dev/null
  trap 'hdiutil detach "$mount" -force >/dev/null 2>&1 || true' EXIT
  source_app="$(find "$mount" -maxdepth 1 -name '*.app' -print -quit)"
  test -n "$source_app" || { echo 'The disk image holds no .app.' >&2; exit 1; }
  test -L "$mount/Applications" || echo '::warning::The disk image has no Applications shortcut to drag onto.'
  ditto "$source_app" "$apps/$(basename "$source_app")"
  hdiutil detach "$mount" >/dev/null; trap - EXIT
  app="$(app_path)"
  test -f "$app/Contents/Resources/stack/stack.json" || { echo 'Copied, but the local editor (Resources/stack) is missing.' >&2; exit 1; }
  codesign --verify --deep --strict "$app" || { echo 'The copied app fails its signature check; Apple silicon will not start it.' >&2; exit 1; }
  echo "Copied $(basename "$app") $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist") ($(uname -m)) out of the disk image."
  ;;
launch)
  app="$(app_path)"; test -n "$app"
  binary="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$app/Contents/Info.plist")"
  port_free 47820 && port_free 47821 || { echo 'A port is already in use before starting.' >&2; exit 1; }
  mkdir -p "$profile"
  "$binary" "--user-data-dir=$profile" >"$work/wc-install-app.log" 2>&1 &
  pid=$!; echo "$pid" >"$pidfile"
  echo "Started $binary (process $pid) with profile $profile"
  cleanup() { kill -KILL "$pid" 2>/dev/null || true; pkill -KILL -f "$apps/" 2>/dev/null || true; }
  trap 'status=$?; if ((status)); then tail -n 40 "$work/wc-install-app.log" || true; cleanup; fi; exit $status' EXIT
  both_ready() {
    kill -0 "$pid" 2>/dev/null || { echo 'Wonder Comet exited before it was ready.' >&2; exit 1; }
    ready http://127.0.0.1:47821/api/health && ready http://127.0.0.1:47820/api/health
  }
  wait_until 420 'the API and studio health endpoints' both_ready
  echo "API health:    $(curl -fsS http://127.0.0.1:47821/api/health)"
  echo "Studio health: $(curl -fsS http://127.0.0.1:47820/api/health)"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 http://127.0.0.1:47820/studio)"
  [[ "$code" =~ ^[23] ]] || { echo "The studio page did not answer (status $code)." >&2; exit 1; }
  echo "Studio page answered $code."
  test -d "$profile/data" && echo 'The throwaway profile holds the library.' || echo '::warning::The library was not created in the throwaway profile folder.'
  # An ordinary quit request (what Quit in the menu does); never a forced stop, which would hide a shutdown fault.
  kill -TERM "$pid"
  gone() { ! kill -0 "$pid" 2>/dev/null; }
  wait_until 90 'Wonder Comet to quit' gone
  status=0; wait "$pid" || status=$?
  echo "Wonder Comet quit with code $status."
  ports_free() { port_free 47820 && port_free 47821; }
  wait_until 30 'ports 47820 and 47821 to be released' ports_free
  echo 'Both ports are released.'
  if pgrep -f "$apps/" >/dev/null; then echo 'Processes from the app are still running:' >&2; pgrep -fl "$apps/" >&2; exit 1; fi
  ((status == 0)) || { echo "Wonder Comet quit with code $status." >&2; exit 1; }
  ;;
uninstall)
  app="$(app_path)"; test -n "$app"
  rm -rf "$app" "$profile"
  port_free 47820 && port_free 47821 || { echo 'A port is still in use after removing the app.' >&2; exit 1; }
  echo 'Removed the app and its throwaway profile.'
  ;;
*) echo "Unknown phase: $phase" >&2; exit 2 ;;
esac
