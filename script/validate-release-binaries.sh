#!/usr/bin/env bash
cd "$(dirname "$0")/.."
source ./script/setup.sh
source ./versions.sh

expected_layout=$(cat <<EOF
.release/Aeroman.app
.release/Aeroman.app/Contents
.release/Aeroman.app/Contents/_CodeSignature
.release/Aeroman.app/Contents/_CodeSignature/CodeResources
.release/Aeroman.app/Contents/MacOS
.release/Aeroman.app/Contents/MacOS/Aeroman
.release/Aeroman.app/Contents/Resources
.release/Aeroman.app/Contents/Resources/default-config.toml
.release/Aeroman.app/Contents/Resources/AppIcon.icns
.release/Aeroman.app/Contents/Resources/Assets.car
.release/Aeroman.app/Contents/Frameworks
.release/Aeroman.app/Contents/Frameworks/libswiftCompatibilitySpan.dylib
.release/Aeroman.app/Contents/Info.plist
.release/Aeroman.app/Contents/PkgInfo
EOF
)

check-equals() {
    if test "$2" != "$3"; then
        echo "ERROR: $1 doesn't match the expected value"
        echo "Diff:"
        diff -u --color --label expected --label actual <(echo "$2") <(echo "$3") || true
        exit 1
    fi
}

check-equals ".release/Aeroman.app layout" "$expected_layout" "$(find .release/Aeroman.app)"

check-universal-binary() {
    if ! file "$1" | grep --fixed-string -q "Mach-O universal binary with 2 architectures: [x86_64:Mach-O 64-bit executable x86_64] [arm64"; then
        echo "$1 is not a universal binary"
        exit 1
    fi
}

check-contains-hash() {
    hash=$(git rev-parse HEAD)
    if ! strings "$1" | grep --fixed-string "$hash" > /dev/null; then
        echo "$1 doesn't contain $hash"
        exit 1
    fi
}

check-no-rpath-dylibs() {
    if otool -L "$1" | grep --fixed-string '@rpath/'; then
        echo "$1 links @rpath dylibs that aren't shipped next to it"
        exit 1
    fi
}

check-rpaths() {
    for arch in x86_64 arm64; do
        check-equals "$1 ($arch) rpaths" "$2" "$(xcrun objdump --macho --rpaths --no-leading-headers --arch "$arch" "$1")"
    done
}

check-dylibs() {
    for arch in x86_64 arm64; do
        check-equals "$1 ($arch) dylibs" "$2" "$(xcrun objdump --macho --dylibs-used --no-leading-headers --arch "$arch" "$1" |
            sed -E 's/ \(compatibility version [^)]*, weak\)$/ (weak)/; s/ \(compatibility version [^)]*\)$//' |
            # Allow anything from /usr/lib/swift. Different Xcode versions link slightly different dylibs
            sed -E '\|^./usr/lib/swift/|d' |
            # Xcode 26 links it weak, Xcode 27 links it strong #macos27
            sed -E 's|^(.@rpath/libswiftCompatibilitySpan\.dylib) \(weak\)$|\1|')"
    done
}

check-deployment-target() {
    for arch in x86_64 arm64; do
        check-equals "$1 ($arch) deployment target" "$MACOS_MIN_DEPLOYMENT_TARGET.0" \
            "$(xcrun vtool -arch "$arch" -show-build "$1" | awk '$1 == "minos" { print $2 }')"
    done
}

check-no-rpath-dylibs .release/aerospace

expected_app_rpaths=$(cat <<EOF
/usr/lib/swift
@executable_path/../Frameworks
EOF
)
app_bin=.release/Aeroman.app/Contents/MacOS/Aeroman
check-rpaths "$app_bin" "$expected_app_rpaths"

expected_cli_rpaths=$(cat <<EOF
/usr/lib/swift
@loader_path
EOF
)
check-rpaths .release/aerospace "$expected_cli_rpaths"

expected_app_dylibs=$(cat <<EOF
	/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation
	/usr/lib/libobjc.A.dylib
	/usr/lib/libSystem.B.dylib
	/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit
	/System/Library/Frameworks/ApplicationServices.framework/Versions/A/ApplicationServices
	/System/Library/Frameworks/Carbon.framework/Versions/A/Carbon
	/System/Library/Frameworks/Combine.framework/Versions/A/Combine
	/System/Library/Frameworks/CoreAudio.framework/Versions/A/CoreAudio
	/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation
	/System/Library/Frameworks/CoreGraphics.framework/Versions/A/CoreGraphics
	/System/Library/Frameworks/ServiceManagement.framework/Versions/A/ServiceManagement
	/System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftUI
	@rpath/libswiftCompatibilitySpan.dylib
EOF
)
check-dylibs "$app_bin" "$expected_app_dylibs"

expected_cli_dylibs=$(cat <<EOF
	/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation
	/usr/lib/libobjc.A.dylib
	/usr/lib/libSystem.B.dylib
	/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit
	/usr/lib/libc++.1.dylib
EOF
)
check-dylibs .release/aerospace "$expected_cli_dylibs"

check-universal-binary "$app_bin"
check-universal-binary .release/aerospace

check-deployment-target "$app_bin"
check-deployment-target .release/aerospace

codesign -v .release/Aeroman.app
codesign -v .release/aerospace

check-contains-hash "$app_bin"
check-contains-hash .release/aerospace
