#!/bin/bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
platform=$PLATFORM_NAME
if [[ ${IS_MACCATALYST:-NO} == YES ]]; then
    platform=maccatalyst
fi
read -r -a architectures <<< "$ARCHS"
libraries=(bluray avformat avcodec swresample avutil)
output=$RIFT_REMUX_DIR

signature=$(
    printf '%s\n' "$platform" "$ARCHS" "$SDK_NAME" "${XCODE_PRODUCT_BUILD_VERSION:-}" \
        "${IPHONEOS_DEPLOYMENT_TARGET:-}" "${TVOS_DEPLOYMENT_TARGET:-}"
    shasum -a 256 "$script_dir"/build-{xcode-remux,remux-library}.sh "$script_dir"/FFmpeg/*.tar.xz \
        "$script_dir"/FFmpeg/compiler-compatibility.patch \
        "$script_dir"/BluRay/*.tar.bz2 "$script_dir"/BluRay/*.patch
    if [[ "$platform" == maccatalyst ]]; then
        shasum -a 256 "$script_dir/FFmpeg/maccatalyst-videotoolbox.patch"
    fi
)
if [[ -f "$output/build-signature" && "$(cat "$output/build-signature")" == "$signature" ]]; then
    complete=true
    for library in "${libraries[@]}"; do
        [[ -f "$output/lib$library.a" ]] || complete=false
    done
    if [[ "$complete" == true && -f "$output/include/libavutil/avconfig.h" && -f "$output/include/libbluray/bluray.h" ]]; then
        exit 0
    fi
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for arch in "${architectures[@]}"; do
    RIFT_FFMPEG_JOBS=${RIFT_FFMPEG_JOBS:-8} "/bin/bash" "$script_dir/build-remux-library.sh" "$platform" "$arch" "$work/$arch"
done

mkdir -p "$output"
headers="$work/${architectures[0]}/include"
for arch in "${architectures[@]}"; do
    diff -qr "$headers" "$work/$arch/include"
done
cp -R "$headers" "$output/"
for library in "${libraries[@]}"; do
    slices=()
    for arch in "${architectures[@]}"; do
        slices+=("$work/$arch/lib/lib$library.a")
    done
    xcrun lipo -create "${slices[@]}" -output "$output/lib$library.a"
done
printf '%s\n' "$signature" > "$output/build-signature"
