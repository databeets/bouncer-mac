#!/bin/sh
# Builds Bouncer.app (Release) into build/Bouncer.app from the SwiftPM package.
set -eu

cd "$(dirname "$0")/.."
repo_root="$(pwd -P)"
repo_logical="$(pwd -L)"

set -- -c release -Xswiftc -warnings-as-errors
if [ ! -w "${HOME:-/nonexistent}/Library" ]; then
    export TMPDIR="${TMPDIR:-/tmp}"
    export CLANG_MODULE_CACHE_PATH="/tmp/bouncer-clang-module-cache"
    export SWIFT_MODULE_CACHE_PATH="/tmp/bouncer-swift-module-cache"
    set -- "$@" --disable-sandbox -Xswiftc -module-cache-path -Xswiftc /tmp/bouncer-swift-module-cache
fi

# Remap workspace and home paths in debug/file metadata so release builds never leak local paths.
# Swift uses first-match-wins for prefix maps; Clang uses last-match-wins.
swift_maps="$repo_root=/src"
clang_maps=""
if [ "$repo_logical" != "$repo_root" ]; then
    swift_maps="$swift_maps
$repo_logical=/src"
fi
if [ -n "${HOME:-}" ] && [ "$HOME" != "$repo_root" ]; then
    home_real="$(cd "$HOME" 2>/dev/null && pwd -P || printf '%s' "$HOME")"
    swift_maps="$swift_maps
$home_real=/home"
    clang_maps="$home_real=/home"
    if [ "$home_real" != "$HOME" ]; then
        swift_maps="$swift_maps
$HOME=/home"
        clang_maps="$HOME=/home
$clang_maps"
    fi
fi
if [ "$repo_logical" != "$repo_root" ]; then
    clang_maps="${clang_maps:+$clang_maps
}$repo_logical=/src"
fi
clang_maps="${clang_maps:+$clang_maps
}$repo_root=/src"

old_ifs="$IFS"
IFS='
'
set -f
for map in $swift_maps; do
    set -- "$@" \
        -Xswiftc -file-prefix-map -Xswiftc "$map" \
        -Xswiftc -debug-prefix-map -Xswiftc "$map" \
        -Xswiftc -coverage-prefix-map -Xswiftc "$map"
done
for map in $clang_maps; do
    set -- "$@" \
        -Xcc "-ffile-prefix-map=$map" \
        -Xcc "-fdebug-prefix-map=$map"
done
set +f
IFS="$old_ifs"

echo "== Building Bouncer (Release)"
swift build "$@"
bin_dir="$(swift build "$@" --show-bin-path)"

binary="$bin_dir/Bouncer"
if [ ! -x "$binary" ]; then
    echo "Error: compiled binary not found at $binary" >&2
    exit 1
fi

app_dir="build/Bouncer.app"
contents_dir="$app_dir/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"

rm -rf "$app_dir"
mkdir -p "$macos_dir" "$resources_dir"

cp "$binary" "$macos_dir/Bouncer"
chmod +x "$macos_dir/Bouncer"
if command -v strip >/dev/null 2>&1; then
    strip -x "$macos_dir/Bouncer"
fi
printf 'APPL????' > "$contents_dir/PkgInfo"

cp "Resources/Info.plist" "$contents_dir/Info.plist"
cp "Resources/Bouncer-light.icns" "$resources_dir/AppIcon.icns"
cp "Resources/Bouncer-light.icns" "$resources_dir/Bouncer-light.icns"
cp "Resources/Bouncer-dark.icns" "$resources_dir/Bouncer-dark.icns"
cp "Resources/menubar.svg" "$resources_dir/menubar.svg"
cp "Resources/menubar-18.png" "$resources_dir/menubar-18.png"
cp "Resources/menubar-36@2x.png" "$resources_dir/menubar-36@2x.png"

if command -v codesign >/dev/null 2>&1; then
    echo "== Ad-hoc signing $app_dir (hardened runtime)"
    if codesign --force --deep --options runtime --sign - "$app_dir"; then
        codesign --verify --strict "$app_dir"
        if ! codesign -dv --verbose=4 "$app_dir" 2>&1 | grep -qi "runtime"; then
            echo "Error: codesign did not record hardened runtime flag on $app_dir" >&2
            exit 1
        fi
        echo "Signed $app_dir (ad-hoc, hardened runtime)"
    else
        echo "Error: hardened runtime codesign failed for $app_dir" >&2
        exit 1
    fi
fi

echo "Built $app_dir"
