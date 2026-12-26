#!/usr/bin/env bash
# Builds Aeroman from this source folder and installs it, by default as /Applications/Aeroman.app, then (re)starts it.
# The running Aeroman quits gracefully first, so its windows are put back. If anything fails before that, the installed
# app stays as it is. "Update Now" in Settings → General runs this script too, through script/aeroman-update.sh
#
# The first install copies the config (from ~/.config/aerospace/aerospace-fork.toml, ~/.config/aerospace/aerospace.toml
# or ~/.aerospace.toml) to ~/.config/aeroman/aeroman.toml, and what the fork remembers to ~/.local/state/aeroman.
# The originals aren't changed.
#
# Usage: ./script/install-aeroman.sh [--app <path>] [--branch <name>] [--status-file <path>] [--no-launch]
set -euo pipefail
trap '' HUP PIPE # Keeps going when the app that started it quits
cd "$(dirname "$0")/.."
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

app=/Applications/Aeroman.app
branch=$(git symbolic-ref --short -q HEAD || true)
status_file=""
launch=1
rebuild=1
while test $# -gt 0; do
    case $1 in
        --app) app="$2"; shift 2 ;;
        --branch) branch="$2"; shift 2 ;;
        --status-file) status_file="$2"; shift 2 ;;
        --no-launch) launch=0; shift ;;
        --dont-rebuild) rebuild=0; shift ;;
        *) echo "Unknown option $1" > /dev/stderr; exit 1 ;;
    esac
done

app_id=com.ved.aeroman
case "$app" in
    /*/Aeroman.app) ;;
    *) echo 'The destination must be an absolute path ending in /Aeroman.app' >&2; exit 1 ;;
esac
status() {
    echo "==> $1"
    if test -n "$status_file"; then echo "$1" > "$status_file"; fi
}

cache="$HOME/Library/Caches/$app_id"
mkdir -p "$cache"
exec 9>"$cache/install.lock"
/usr/bin/lockf -t 0 9 || { echo 'Another install is running' >&2; exit 1; }
# Keep both bundles on the same volume so that replacing and rolling back are atomic.
work=$(mktemp -d "$(dirname "$app")/.aeroman-install.XXXXXXXX")
trap 'if ! test -e "$work/keep-for-recovery"; then rm -rf "$work"; fi' EXIT

#############
### BUILD ###
#############

status "Building"
source ./versions.sh
export SWIFTPM_MACOS_MIN_DEPLOYMENT_TARGET=$MACOS_MIN_DEPLOYMENT_TARGET

repo_url=$(git remote get-url origin 2> /dev/null || true)
case $repo_url in
    git@github.com:*) repo_url="https://github.com/${repo_url#git@github.com:}" ;;
esac
revision=$(git rev-parse HEAD)
if test "$rebuild" = 0 && test -f .build-info.txt; then
    # build-release.sh linked this revision into the prebuilt binaries.
    revision=$(sed -n '2p' .build-info.txt)
fi
version=$(git log -1 --format=%cd --date=format:%Y.%m.%d "$revision")
build_number=$(git rev-list --count "$revision")

scratch=.build-aeroman
mkdir -p "$scratch"
build_info_file="$PWD/$scratch/build-info.txt"
printf '%s\n%s\n%s\n%s\n%s\n' "$version" "$revision" "$(git rev-parse --short "$revision")" "$repo_url" "$branch" > "$build_info_file"

build() {
    swift build -c release --scratch-path "$scratch" "$@" \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __aero_build -Xlinker "$build_info_file"
}
if test "$rebuild" = 1; then
    bin=$(build --show-bin-path)
    rm -f "$bin/AeroSpaceApp" "$bin/aerospace" # Relink the embedded revision even when only documentation changed
    build --product AeroSpaceApp -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
    build --product aerospace
    app_binary="$bin/AeroSpaceApp"
    cli_binary="$bin/aerospace"
else
    app_binary=.release/Aeroman.app/Contents/MacOS/Aeroman
    cli_binary=.release/aerospace
    version=$(plutil -extract CFBundleShortVersionString raw .release/Aeroman.app/Contents/Info.plist)
fi

###############
### PACKAGE ###
###############

status "Packaging"
staged="$work/Aeroman.app"
mkdir -p "$staged/Contents/MacOS" "$staged/Contents/Helpers" "$staged/Contents/Resources" "$staged/Contents/Frameworks"
cp "$app_binary" "$staged/Contents/MacOS/Aeroman"
cp "$cli_binary" "$staged/Contents/Helpers/aeroman"
cp docs/config-examples/default-config.toml script/aeroman-update.sh "$staged/Contents/Resources/"
# The installed commit may only exist locally. Include its ancestry so checks can recognize an older branch tip.
if test "$(git rev-parse --is-shallow-repository)" = false; then
    git rev-list "$revision" > "$staged/Contents/Resources/update-history.txt"
fi
cp LICENSE.txt "$staged/Contents/Resources/"

iconset="$work/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z $size $size resources/Assets.xcassets/AppIcon.appiconset/icon.png --out "$iconset/icon_${size}x${size}.png" > /dev/null
    sips -z $((size * 2)) $((size * 2)) resources/Assets.xcassets/AppIcon.appiconset/icon.png --out "$iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns -o "$staged/Contents/Resources/AppIcon.icns" "$iconset"

cat > "$staged/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$app_id</string>
  <key>CFBundleName</key><string>Aeroman</string>
  <key>CFBundleDisplayName</key><string>Aeroman</string>
  <key>CFBundleExecutable</key><string>Aeroman</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>$MACOS_MIN_DEPLOYMENT_TARGET.0</string>
  <key>NSHumanReadableCopyright</key><string>Based on AeroSpace by Nikita Bobko. MIT License</string>
</dict></plist>
EOF

status "Signing"
source ./script/aeroman-signing.sh
identity=$(aeroman_signing_identity)
if test -z "$identity"; then
    echo "Can't find the '$aeroman_identity_name' certificate in $aeroman_keychain" > /dev/stderr
    exit 1
fi
codesign --force --keychain "$aeroman_keychain" --sign "$identity" --identifier "$app_id.cli" "$staged/Contents/Helpers/aeroman"
xcrun swift-stdlib-tool --copy --platform macosx --scan-executable "$staged/Contents/MacOS/Aeroman" \
    --destination "$staged/Contents/Frameworks" --sign "$identity" --keychain "$aeroman_keychain"
find "$staged/Contents/Frameworks" -name '*.dylib.original' -delete
codesign --force --keychain "$aeroman_keychain" --sign "$identity" --identifier "$app_id" "$staged"
codesign --verify --deep --strict "$staged"
if test -e "$app"; then
    codesign --verify -R="identifier \"$app_id\" and certificate leaf = H\"$identity\"" "$app" || {
        echo "The existing $app isn't signed with this installation's Aeroman identity. Leaving it in place." >&2
        exit 1
    }
fi

###############
### INSTALL ###
###############

status "Installing"
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
new_config="$config_home/aeroman/aeroman.toml"
if ! test -e "$new_config" && ! test -e "$HOME/.aeroman.toml"; then
    for old in "$config_home/aerospace/aerospace-fork.toml" "$config_home/aerospace/aerospace.toml" "$HOME/.aerospace.toml"; do
        if test -f "$old"; then
            mkdir -p "$(dirname "$new_config")"
            cp -n "$old" "$new_config"
            echo "Copied the config $old to $new_config"
            break
        fi
    done
fi
if ! test -e "$HOME/.local/state/aeroman" && test -d "$HOME/.local/state/aerospace"; then
    cp -R "$HOME/.local/state/aerospace" "$HOME/.local/state/aeroman"
    echo "Copied ~/.local/state/aerospace to ~/.local/state/aeroman"
fi

swift ./script/replace-aeroman.swift "$staged" "$app" "$launch"
if test "$app" = /Applications/Aeroman.app; then
    mkdir -p "$HOME/.local/bin"
    target="$app/Contents/Helpers/aeroman"
    cli="$HOME/.local/bin/aeroman"
    if ! test -e "$cli" && ! test -L "$cli"; then
        ln -s "$target" "$cli"
    elif test "$(readlink "$cli" || true)" != "$target"; then
        echo "Keeping the existing $cli. The installed CLI is $target." >&2
    fi
fi

status "Installed"
echo "Installed Aeroman $version ($(git rev-parse --short "$revision")) to $app"
