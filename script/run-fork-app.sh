#!/usr/bin/env bash
# Builds the app, wraps it into .debug/Aeroman-Debug.app and (re)launches it in place of the installed Aeroman. For development.
# The app for every day is installed by script/install-aeroman.sh
# It's an optimized build unless --debug is passed. The debug build is several times slower. Both are compiled with DEBUG:
# it gives the debug build its own server socket, and keeps the installed Aeroman disabled while it runs. The installed
# Aeroman is enabled again when the debug build quits.
#
# Accessibility permission is granted to "Aeroman-Debug". It survives rebuilds because the app is signed with the
# "Aeroman Local Signing" certificate. See: script/aeroman-signing.sh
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

app=.debug/Aeroman-Debug.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .debug/AeroSpaceApp "$app/Contents/MacOS/Aeroman-Debug"
cp docs/config-examples/default-config.toml "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.ved.aeroman.debug</string>
  <key>CFBundleName</key><string>Aeroman-Debug</string>
  <key>CFBundleDisplayName</key><string>Aeroman Debug</string>
  <key>CFBundleExecutable</key><string>Aeroman-Debug</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.0.0-debug</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
</dict></plist>
EOF

source ./script/aeroman-signing.sh
identity=$(aeroman_signing_identity)
test -n "$identity" || { echo 'Missing Aeroman signing identity' >&2; exit 1; }
codesign --force --keychain "$aeroman_keychain" --sign "$identity" --identifier com.ved.aeroman.debug "$app"

# SIGINT lets the running debug build quit gracefully and enable the installed Aeroman back
if pkill -INT -f "$app/Contents/MacOS/Aeroman-Debug"; then
    while pgrep -f "$app/Contents/MacOS/Aeroman-Debug" > /dev/null; do sleep 0.2; done
fi

log_dir="${TMPDIR:-/tmp}/aeroman-debug"
mkdir -p "$log_dir"
args=()
if test -n "$config_path"; then args=(--config-path "$config_path"); fi
open -n "$app" --stdout "$log_dir/out.log" --stderr "$log_dir/err.log" --args "${args[@]}"
echo "Started $app. Logs: $log_dir. CLI: $PWD/.debug/aerospace"
