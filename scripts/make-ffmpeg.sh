#!/bin/bash
# Builds the FFmpeg that goes into the codec pack, from the official source:
# every built-in decoder (plus dav1d for AV1), but only the encoders Strix itself uses.
# H.264 and AAC are encoded by macOS (VideoToolbox / AudioToolbox), so no encoder for a patented format is shipped.
#
#   scripts/make-ffmpeg.sh <folder with libdav1d.7.dylib> <output folder>   → <output>/lib, <output>/bin
#
# Called by scripts/make-codec-pack.sh. Sources are checked against the SHA-256 below; builds for this Mac's processor.
set -euo pipefail
cd "$(dirname "$0")/.."

FFMPEG_VERSION=9.0.2
FFMPEG_SHA=8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e
DAV1D_VERSION=1.5.1   # headers only: the library itself is the one libmpv came with (same libdav1d.7)
DAV1D_SHA=401813f1f89fa8fd4295805aa5284d9aed9bc7fc1fdbe554af4292f64cbabe21
NASM_VERSION=2.16.03  # assembler, needed only while building for Intel
NASM_SHA=1412a1c760bbd05db026b6c0d1657affd6631cd0a63cddb6f73cc6d4aa616148

ENCODERS="mjpeg png flac pcm_s16le rawvideo wrapped_avframe ass ssa srt subrip webvtt h264_videotoolbox aac_at"

[ $# = 2 ] || { echo "사용법: scripts/make-ffmpeg.sh <libdav1d.7.dylib이 있는 폴더> <결과 폴더>"; exit 1; }
DAV1D_LIB="$(cd "$1" && pwd)"
mkdir -p "$2"
PREFIX="$(cd "$2" && pwd)"
ARCH="$(uname -m)"
JOBS="$(sysctl -n hw.ncpu)"
[ -f "$DAV1D_LIB/libdav1d.7.dylib" ] || { echo "✗ libdav1d.7.dylib이 없습니다: $DAV1D_LIB"; exit 1; }

# Use Xcode's compiler directly: configure starts it hundreds of times, and going through xcrun each time is slow.
CLANG="$(xcrun -f clang)"
SDKROOT="$(xcrun --show-sdk-path)"
WORK="$PWD/build/ffmpeg-src"
export SDKROOT PATH="$WORK/tools:$(dirname "$CLANG"):$PATH"
DL="$WORK/downloads"
rm -rf "$WORK/src" "$WORK/install"
mkdir -p "$DL" "$WORK/src" "$WORK/tools"

fetch() {  # fetch <url> <sha256>: downloads once, checks, unpacks into $WORK/src
  local file; file="$DL/$(basename "$1")"
  [ -f "$file" ] || curl -fsSL --retry 3 -o "$file" "$1"
  echo "$2  $file" | shasum -a 256 -c - >/dev/null || { echo "✗ 체크섬이 다릅니다: $file"; exit 1; }
  tar -xJf "$file" -C "$WORK/src"
}

echo "▸ FFmpeg $FFMPEG_VERSION 소스"
fetch "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA"
fetch "https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.xz" "$DAV1D_SHA"

if [ "$ARCH" = x86_64 ] && ! command -v nasm >/dev/null 2>&1; then
  if [ ! -x "$WORK/tools/nasm" ]; then
    echo "▸ nasm $NASM_VERSION (빌드용)"
    fetch "https://www.nasm.us/pub/nasm/releasebuilds/$NASM_VERSION/nasm-$NASM_VERSION.tar.xz" "$NASM_SHA"
    ( cd "$WORK/src/nasm-$NASM_VERSION" && CC="$CLANG" ./configure >/dev/null 2>&1 && make -j"$JOBS" nasm >/dev/null 2>&1 && cp nasm "$WORK/tools/" )
  fi
fi

# FFmpeg looks for dav1d through pkg-config; answer for that one library without needing pkg-config installed.
cat > "$WORK/tools/pkg-config" <<PC
#!/bin/bash
[ "\$*" = "--version" ] && { echo 2.0; exit 0; }
case "\$*" in *dav1d*) ;; *) exit 1 ;; esac
case "\$*" in
  *--cflags*) echo "-I$WORK/src/dav1d-$DAV1D_VERSION/include" ;;
  *--libs*) echo "$DAV1D_LIB/libdav1d.7.dylib" ;;
  *--modversion*) echo "$DAV1D_VERSION" ;;
  *--variable*) echo "$WORK/src/dav1d-$DAV1D_VERSION/include" ;;
esac
PC
chmod +x "$WORK/tools/pkg-config"

ENABLE=()
for e in $ENCODERS; do ENABLE+=("--enable-encoder=$e"); done

echo "▸ 빌드 ($ARCH)"
cd "$WORK/src/ffmpeg-$FFMPEG_VERSION"
# The options are readable in the finished files, so they carry no path of this Mac.
./configure --prefix=/ffmpeg --install-name-dir=@loader_path --pkg-config=pkg-config --cc=clang \
  --extra-cflags="-mmacosx-version-min=15.0" --extra-ldflags="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names" \
  --enable-gpl --enable-shared --disable-static --disable-doc --disable-debug --disable-ffplay \
  --disable-autodetect --enable-videotoolbox --enable-audiotoolbox --enable-securetransport \
  --enable-zlib --enable-bzlib --enable-iconv --extra-libs=-liconv --enable-libdav1d \
  --disable-encoders "${ENABLE[@]}" > "$WORK/configure.log" 2>&1 || { tail -20 "$WORK/configure.log"; exit 1; }
# Some libmpv builds look up libavutil functions through these libraries (their linker recorded it that way).
for l in avcodec avformat avfilter avdevice; do echo "EXTRALIBS-$l += -Wl,-reexport-lavutil"; done >> ffbuild/config.mak
make -j"$JOBS" > "$WORK/make.log" 2>&1 || { grep -E "error|Error" "$WORK/make.log" | head -20; exit 1; }
make install DESTDIR="$WORK/install" > "$WORK/install.log" 2>&1 || { tail -20 "$WORK/install.log"; exit 1; }
cp -R "$WORK/install/ffmpeg/lib" "$WORK/install/ffmpeg/bin" "$PREFIX/"
echo "✓ $PREFIX"
