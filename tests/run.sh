#!/bin/bash
# Tests the app's real code in a sandbox: its own folders and settings, a stand-in for Apple's
# server, and no restarting of the wallpaper. Takes well under a minute. usage: tests/run.sh [group ...]
set -uo pipefail
cd "$(dirname "$0")/.."
W=$(mktemp -d "${TMPDIR:-/tmp}/aerialtests.XXXXXX")
trap 'pkill -f "tests/server.py $W" 2>/dev/null; rm -rf "$W"' EXIT

# The app without its last lines (which start it), pointed at the sandbox.
mkdir "$W/build"
{ echo 'import Foundation'
  echo 'let testHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AERIAL_TEST_HOME"]!)'
  awk '/^let app = NSApplication.shared/{exit} {print}' main.swift \
   | sed -e 's/fm\.homeDirectoryForCurrentUser/testHome/g' -e 's#"/usr/bin/killall"#"/usr/bin/true"#' \
         -e 's/^let defaults = UserDefaults.standard/let defaults = UserDefaults(suiteName: testHome.path + "\/settings")!/'
  cat tests/tests.swift; } > "$W/build/main.swift"
if grep -qE 'homeDirectoryForCurrentUser|usr/bin/killall|UserDefaults\.standard' "$W/build/main.swift"; then echo "sandbox incomplete, not running"; exit 1; fi
swiftc "$W/build/main.swift" -I WallpaperShim -F WallpaperShim -Xlinker -weak_framework -Xlinker Wallpaper -o "$W/test" 2>&1 | grep error:
[ -x "$W/test" ] || exit 1
# The same program on a macOS that dropped the call the app relies on.
LC_ALL=C sed 's/takeIdleD0/takeIdleX0/g' "$W/test" > "$W/test.gone"; chmod +x "$W/test.gone"; codesign -f -s - "$W/test.gone" 2>/dev/null

run() { # group, or restart-<case>
  local home="$W/$1" bin="$W/test" name=${1%%-*} how=${1#*-}; [ "$1" = gone ] && bin="$W/test.gone"
  mkdir -p "$home"; export AERIAL_TEST_HOME="$home" AERIAL_TEST_REAL="$HOME/Library/Application Support/com.apple.wallpaper/aerials"
  { if [ "$name" = restart ]; then           # quitting and crashing need separate runs
      "$bin" restart "$how" stop 2>/dev/null; "$bin" restart "$how" again
    else "$bin" "$1"; fi || echo "FAIL $1 stopped early"
  } > "$W/$1.txt" 2>&1
}
all="logic gone tags clicks outage space app reallist"
for c in quit crash kill cancel shortened longer complete changed moved updated; do all="$all restart-$c"; done
groups=${*:-$all}
for g in $groups; do run "$g" & done; wait
for g in $groups; do echo "== $g"; cat "$W/$g.txt"; done
echo; echo "$(cat "$W"/*.txt | grep -c ^PASS) passed, $(cat "$W"/*.txt | grep -c ^FAIL) failed"
! grep -q ^FAIL "$W"/*.txt
