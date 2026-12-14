#!/usr/bin/env bash
# Builds CrownLinkKit/Frameworks/LLTS.xcframework: the llts runtime of CrownOS
# (crate llts-android, C surface) for iPhone and the iOS simulator.
#
# Run it on a Mac with Xcode, rustup and cmake (brew install cmake). It takes
# llts-protocol at the commit that the CrownOS workspace pins, applies the
# llts-protocol patches of Crown-OS/crownos-mac-patches, and builds with the
# "opus" feature for the microphone. If Opus does not build, it builds again
# without it: then CrownLink has no microphone, and all else works.
set -euo pipefail

llts_repo=https://github.com/Crown-OS/lls-protocol.git
llts_pin=${LLTS_PIN:-d1eda18ecf86078d9a053f804ce1fdae784c701d}
patches_repo=https://github.com/Crown-OS/crownos-mac-patches.git
targets=(aarch64-apple-ios aarch64-apple-ios-sim)

root=$(cd "$(dirname "$0")/.." && pwd)
work=$root/.build/llts
out=$root/CrownLinkKit/Frameworks/LLTS.xcframework

fetch() {
    rm -rf "$work"
    mkdir -p "$work"
    git clone -q "$llts_repo" "$work/llts"
    git -C "$work/llts" checkout -q "$llts_pin"
    git clone -q --depth 1 "$patches_repo" "$work/patches"
    git -C "$work/llts" -c user.name=crownlink-ios -c user.email=crownlink-ios@localhost \
        am -q --3way "$work"/patches/crownos-mac-fixes/llts-protocol/*.patch
}

build() {
    local features=$1 target
    for target in "${targets[@]}"; do
        (cd "$work/llts" && rustup target add "$target" >/dev/null &&
            IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release -p llts-android \
                --target "$target" --no-default-features --features "$features") || return 1
    done
}

package() {
    local headers=$work/headers target args=()
    rm -rf "$headers" "$out"
    mkdir -p "$headers" "$(dirname "$out")"
    cp "$work/llts/crates/llts-android/include/llts.h" "$headers/"
    printf 'module CLLTS {\n    header "llts.h"\n    export *\n}\n' >"$headers/module.modulemap"
    for target in "${targets[@]}"; do
        args+=(-library "$work/llts/target/$target/release/libllts_android.a" -headers "$headers")
    done
    xcodebuild -create-xcframework "${args[@]}" -output "$out" >/dev/null
}

fetch
if build capi,opus; then
    echo "built with Opus: the microphone works"
else
    echo "Opus did not build; building without the microphone" >&2
    build capi
fi
package
echo "wrote $out"
