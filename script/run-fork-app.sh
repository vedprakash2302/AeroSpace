#!/usr/bin/env bash
# Builds the app, wraps it into .debug/AeroSpace-Fork.app and (re)launches it in place of the installed AeroSpace.
# It's an optimized build unless --debug is passed. The debug build is several times slower. Both are compiled with DEBUG:
# it gives the fork its own server socket and keeps the installed AeroSpace disabled while the fork runs.
# The installed AeroSpace disables itself while the fork runs, and enables itself back when the fork quits.
#
# Accessibility permission is granted to "AeroSpace Fork". It survives rebuilds if the app is signed with the
# "AeroSpace Fork Local Signing" certificate from ~/Library/Keychains/aerospace-fork-signing.keychain-db.
# Otherwise, the app is signed ad-hoc and the permission has to be granted again after every rebuild.
#
# Usage: ./script/run-fork-app.sh [--no-build] [--debug] [--config-path <path>]
set -euo pipefail
cd "$(dirname "$0")/.."

build=1
configuration=release
config_path=""
while test $# -gt 0; do
    case $1 in
        --no-build) build=0; shift ;;
        --debug) configuration=debug; shift ;;
        --config-path) config_path="$2"; shift 2 ;;
        *) echo "Unknown option $1" > /dev/stderr; exit 1 ;;
    esac
done

if test $build == 1 && test $configuration == debug; then
    ./build-debug.sh > /dev/null
elif test $build == 1; then
    (
        source ./script/setup.sh
        ./generate.sh --ignore-xcodeproj
        swift build -c release -Xswiftc -DDEBUG --product AeroSpaceApp
        swift build -c release -Xswiftc -DDEBUG --product aerospace
        bin_path="$(swift build -c release -Xswiftc -DDEBUG --show-bin-path)"
        rm -rf .debug && mkdir .debug
        cp "$bin_path/aerospace" "$bin_path/AeroSpaceApp" .debug
    ) > /dev/null
fi

app=.debug/AeroSpace-Fork.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .debug/AeroSpaceApp "$app/Contents/MacOS/AeroSpace-Fork"
cp docs/config-examples/default-config.toml "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>bobko.aerospace.debug</string>
  <key>CFBundleName</key><string>AeroSpace-Fork</string>
  <key>CFBundleDisplayName</key><string>AeroSpace Fork</string>
  <key>CFBundleExecutable</key><string>AeroSpace-Fork</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.0.0-fork</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
EOF

keychain="$HOME/Library/Keychains/aerospace-fork-signing.keychain-db"
identity=""
if test -f "$keychain"; then
    identity=$(security find-identity -p codesigning "$keychain" | awk '/AeroSpace Fork Local Signing/ { print $2; exit }')
fi
if test -n "$identity"; then
    codesign --force --keychain "$keychain" --sign "$identity" --identifier bobko.aerospace.debug "$app" 2> /dev/null
else
    echo "Signing ad-hoc. Accessibility has to be granted again" > /dev/stderr
    codesign --force --sign - --identifier bobko.aerospace.debug "$app" 2> /dev/null
fi

# SIGINT lets the running fork quit gracefully and enable the installed AeroSpace back
if pkill -INT -f "$app/Contents/MacOS/AeroSpace-Fork"; then
    while pgrep -f "$app/Contents/MacOS/AeroSpace-Fork" > /dev/null; do sleep 0.2; done
fi

log_dir="${TMPDIR:-/tmp}/aerospace-fork"
mkdir -p "$log_dir"
args=()
if test -n "$config_path"; then args=(--config-path "$config_path"); fi
open -n "$app" --stdout "$log_dir/out.log" --stderr "$log_dir/err.log" --args "${args[@]}"
echo "Started $app. Logs: $log_dir. CLI: $PWD/.debug/aerospace"
