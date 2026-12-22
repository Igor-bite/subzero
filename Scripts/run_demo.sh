#!/usr/bin/env bash
# Builds and opens SubzeroDemo.app: Subzero over a made-up Mac (Sources/Subzero/Demo), for trying features out.
# It freezes no programs, has no network or Safari extension and keeps nothing: the real Subzero,
# its settings and its extension stay as they are and may run next to it.
#
#   Scripts/run_demo.sh                build and open
#   Scripts/run_demo.sh --build-only   build, don't open
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME=SubzeroDemo
PROCESS_PATTERN="${ROOT}/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
OPEN=1

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --build-only) OPEN=0 ;;
    --help|-h) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) fail "unknown argument: $arg" ;;
  esac
done

# The bundle is replaced below: the demo that runs from it quits first. Never the real Subzero.
if pkill -f "$PROCESS_PATTERN" 2>/dev/null; then
  for _ in {1..20}; do
    pgrep -f "$PROCESS_PATTERN" >/dev/null || break
    sleep 0.2
  done
fi

# Ad-hoc unless APP_IDENTITY is set: with a certificate macOS remembers the notification permission between builds.
env -u APP_PROFILE -u FILTER_PROFILE \
  APP_NAME="$APP_NAME" BUNDLE_ID=com.klyuzhevigor.subzero.demo DEMO=1 SAFARI_EXTENSION=0 \
  "$ROOT/Scripts/package_app.sh" debug

if [[ "$OPEN" == "1" ]]; then
  open "$ROOT/$APP_NAME.app"
fi
