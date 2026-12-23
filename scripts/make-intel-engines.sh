#!/bin/bash
# Packs the Intel playback engine (libmpv + its FFmpeg libraries, static ffmpeg) from vendor/engines for CI.
# Homebrew no longer has ready-made Intel files, so CI can't install libmpv on its Intel runner; it downloads this
# archive from the GitHub release "engines-x86_64" instead and checks it against scripts/intel-engines.sha256.
#
#   scripts/make-intel-engines.sh   → build/strix-engines-x86_64.tar.gz + scripts/intel-engines.sha256
#
# Run it again only when the files in vendor/engines change, then upload the archive and commit the checksum.
set -euo pipefail
cd "$(dirname "$0")/.."

SRC=vendor/engines
OUT=build/strix-engines-x86_64.tar.gz
SUM=scripts/intel-engines.sha256

for f in "$SRC/lib/libmpv.2.dylib" "$SRC/bin/ffmpeg"; do
  [ -f "$f" ] || { echo "파일이 없습니다: $f"; exit 1; }
done

# The archive already made still matches the checksum: keep it (a new one would get a different checksum).
if [ -f "$OUT" ] && [ -f "$SUM" ] && [ "$(shasum -a 256 "$OUT" | awk '{print $1}')" = "$(cat "$SUM")" ]; then
  echo "✓ $OUT (이미 있음)"
  exit 0
fi

# The speech engine (whisper, ggml) stays out: CI builds its own, for macOS 15 and later.
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/lib" "$STAGE/bin"
for f in "$SRC"/lib/*.dylib; do
  case "$(basename "$f")" in libwhisper*|libggml*) continue ;; esac
  cp -P "$f" "$STAGE/lib/"
done
cp "$SRC/bin/ffmpeg" "$STAGE/bin/"

# Nothing in it may name this Mac's user.
if grep -rlaF "/Users/$(id -un)" "$STAGE"; then
  echo "✗ 위 파일에 이 Mac의 사용자 경로가 들어 있어 중단합니다."
  exit 1
fi

mkdir -p build
# Owner names and extended attributes are left out of the archive.
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel --no-xattrs --no-mac-metadata \
  -czf "$OUT" -C "$STAGE" lib bin
shasum -a 256 "$OUT" | awk '{print $1}' > "$SUM"
echo "✓ $OUT ($(du -h "$OUT" | awk '{print $1}')), 체크섬 → $SUM"
