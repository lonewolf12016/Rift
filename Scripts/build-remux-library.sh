#!/bin/bash
set -euo pipefail

# Build FFmpeg with the hybrid player's container and audio support.
sdk=${1:?Usage: build-remux-library.sh SDK [architecture] [output directory]}
arch=${2:-arm64}
output=${3:-"$PWD/.rift-remux/$sdk-$arch"}
script_dir=$(cd "$(dirname "$0")" && pwd)
case "$sdk" in
    iphoneos) platform=ios; minimum=${IPHONEOS_DEPLOYMENT_TARGET:-18.0} ;;
    iphonesimulator) platform=ios; minimum=${IPHONEOS_DEPLOYMENT_TARGET:-18.0}; suffix=-simulator ;;
    appletvos) platform=tvos; minimum=${TVOS_DEPLOYMENT_TARGET:-18.0} ;;
    appletvsimulator) platform=tvos; minimum=${TVOS_DEPLOYMENT_TARGET:-18.0}; suffix=-simulator ;;
    maccatalyst) sdk=macosx; platform=ios; minimum=${IPHONEOS_DEPLOYMENT_TARGET:-18.0}; suffix=-macabi ;;
    macosx) platform=macos; minimum=${MACOSX_DEPLOYMENT_TARGET:-14.0} ;;
    *) echo "Unsupported SDK $sdk" >&2; exit 2 ;;
esac
mkdir -p "$output"
output=$(cd "$output" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
version=8.1.4
archive="$script_dir/FFmpeg/ffmpeg-$version.tar.xz"
printf '%s  %s\n' '8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac' "$archive" | shasum -a 256 -c -
tar -xJf "$archive" -C "$work"
sdkroot=$(xcrun --sdk "$sdk" --show-sdk-path)
compiler=$(xcrun --sdk "$sdk" --find clang)
target="$arch-apple-${platform}${minimum}${suffix:-}"
ffarch=$arch
if [[ "$arch" == "arm64" ]]; then ffarch=aarch64; fi
cd "$work/ffmpeg-$version"
/usr/bin/patch -p1 < "$script_dir/FFmpeg/compiler-compatibility.patch"
if [[ ${suffix:-} == -macabi ]]; then
    /usr/bin/patch -p1 < "$script_dir/FFmpeg/maccatalyst-videotoolbox.patch"
fi
./configure --prefix="$work/install" --arch="$ffarch" --target-os=darwin --enable-cross-compile \
    --cc="$compiler" --sysroot="$sdkroot" --extra-cflags="-target $target" --extra-ldflags="-target $target" \
    --disable-autodetect --enable-videotoolbox --disable-programs --disable-doc --disable-debug --disable-network \
    --disable-everything --disable-avdevice --disable-avfilter --disable-swscale \
    --disable-asm --enable-protocol=file --enable-demuxer=matroska,mov,avi,mpegts \
    --enable-decoder=dca,truehd,pcm_bluray,opus,vorbis,aac,ac3,eac3,mpeg4,msmpeg4v3,mp3float,pgssub,dvdsub --enable-encoder=flac,h264_videotoolbox \
    --enable-muxer=hls,mov,mp4,mpegts --enable-parser=h264,hevc,av1,aac,ac3,dca,mlp,opus,vorbis,mpeg4video,mpegaudio --enable-bsf=aac_adtstoasc
make -j "${RIFT_FFMPEG_JOBS:-$(sysctl -n hw.logicalcpu)}" install
bluray_archive="$script_dir/BluRay/libbluray-1.3.4.tar.bz2"
printf '%s  %s\n' '94dbf3b68d1c23fe4648c153cc2f0c251886fac0a6b6bbe3a77caabaa5322682f712afe4a7b6b16ca3f06744fbc0e1ca872209a32898dcf0ae182055d335aec1' "$bluray_archive" | shasum -a 512 -c -
tar -xf "$bluray_archive" -C "$work"
cd "$work/libbluray-1.3.4"
/usr/bin/patch -p1 < "$script_dir/BluRay/disable-dynamic-plugins.patch"
/usr/bin/patch -p1 < "$script_dir/BluRay/disc-stream.patch"
/usr/bin/patch -p1 < "$script_dir/BluRay/detect-protected-discs.patch"
/usr/bin/patch -p1 < "$script_dir/BluRay/compiler-compatibility.patch"
host="$ffarch-apple-darwin"
# The static build does not use libtool’s legacy dynamic-library linker flag.
LT_MULTI_MODULE=yes CC="$compiler" CFLAGS="-target $target -isysroot $sdkroot -DRIFT_BLURAY_MAIN_TITLE_ONLY" LDFLAGS="-target $target -isysroot $sdkroot" \
    ./configure --build="$(./build-aux/config.guess)" --host="$host" --prefix="$work/install" \
    --enable-static --disable-shared --disable-examples --disable-bdjava-jar --without-libxml2 --without-freetype \
    --without-fontconfig --without-external-libudfread
make -j "${RIFT_FFMPEG_JOBS:-$(sysctl -n hw.logicalcpu)}" install
cd "$work/ffmpeg-$version"
cp -R "$work/install/." "$output/"
cp "$archive" COPYING.LGPLv2.1 "$output/"
printf '%s\n' "SWIFT_ACTIVE_COMPILATION_CONDITIONS = \$(inherited) RIFT_MKV_REMUX" \
    "GCC_PREPROCESSOR_DEFINITIONS = \$(inherited) RIFT_MKV_REMUX=1" \
    "HEADER_SEARCH_PATHS = \$(inherited) \"$output/include\"" \
    "LIBRARY_SEARCH_PATHS = \$(inherited) \"$output/lib\"" \
    "OTHER_LDFLAGS = \$(inherited) -lbluray -lavformat -lavcodec -lswresample -lavutil -framework VideoToolbox -framework CoreVideo -framework CoreMedia -framework CoreFoundation" > "$output/RiftRemux.xcconfig"
