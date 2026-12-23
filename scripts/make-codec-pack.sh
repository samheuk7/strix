#!/bin/bash
# Builds the all-format codec pack users download in the app ("범용 코덱 다운로드"):
#   libmpv + its FFmpeg libraries, and ffmpeg/ffprobe linked to them.
# Then pins its SHA-256 in Sources/App/CodecPackManifest.swift so the app only installs this exact file.
#
#   ./build.sh release              (normal build: codecs inside the app, shared ffmpeg)
#   scripts/make-codec-pack.sh 1    (version name; makes build/strix-codecs-<arch>.zip)
#   → upload the zip to the GitHub release tag it prints, then build the app to ship:
#   SLIM=1 ./build.sh release
#
# Run once on an Intel Mac (x86_64) and once on an Apple Silicon Mac (arm64): each makes its own pack.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(date +%Y%m%d)}"
ARCH="${ARCH:-$(uname -m)}"
APP=build/Strix.app
FW="$APP/Contents/Frameworks"
BIN="$APP/Contents/Resources/bin"
REPO="${CODEC_REPO:-samheuk7/strix}"
TAG="${CODEC_TAG:-codecs-$VERSION}"   # CI uses the app's release tag (v1.2.0), so the pack sits next to the app

if [ ! -f "$FW/libmpv.2.dylib" ] || [ ! -x "$BIN/ffmpeg" ]; then
  echo "코덱이 들어간 앱이 없습니다. 먼저 SLIM 없이 빌드하세요: ./build.sh release"
  exit 1
fi
if ! otool -L "$BIN/ffmpeg" | grep -q libavcodec; then
  echo "⚠︎ 앱의 ffmpeg가 공유 라이브러리판이 아닙니다 (정적 ffmpeg, 약 80MB). Homebrew ffmpeg를 설치하면 묶음이 훨씬 작아집니다."
fi

STAGE_ROOT=build/codec-pack
STAGE="$STAGE_ROOT/$ARCH"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE/lib" "$STAGE/bin"

# Every library in the app except the speech engine (libwhisper / libggml stay inside Strix.app).
for f in "$FW"/*.dylib; do
  name="$(basename "$f")"
  case "$name" in libwhisper*|libggml*) continue ;; esac
  cp -P "$f" "$STAGE/lib/"
done

for t in ffmpeg ffprobe; do
  [ -x "$BIN/$t" ] || continue
  cp "$BIN/$t" "$STAGE/bin/$t"
  # In the app they find the libraries at ../../Frameworks; in the pack they sit at ../lib.
  otool -L "$STAGE/bin/$t" | tail -n +2 | awk '{print $1}' | { grep '^@executable_path/../../Frameworks/' || true; } | while read -r dep; do
    install_name_tool -change "$dep" "@executable_path/../lib/$(basename "$dep")" "$STAGE/bin/$t"
  done
  codesign --force --sign - "$STAGE/bin/$t" >/dev/null 2>&1
done

# GPL/LGPL: the licenses and where to get the matching sources travel with the pack.
mkdir -p "$STAGE/licenses"
cp licenses/*.txt "$STAGE/licenses/" 2>/dev/null || true
cp THIRD_PARTY_LICENSES.md "$STAGE/licenses/" 2>/dev/null || true
FFMPEG_VERSION="$("$STAGE/bin/ffmpeg" -hide_banner -version 2>/dev/null | head -1)"
MPV_VERSION="$(strings "$STAGE/lib/libmpv.2.dylib" 2>/dev/null | grep -m1 -E '^mpv v?[0-9]' || echo "libmpv.2.dylib")"
cat > "$STAGE/licenses/SOURCES.txt" <<SRC
Strix 범용 코덱 묶음 $VERSION ($ARCH)

이 묶음에는 GPL v2+ / LGPL v2.1+ 조건으로 배포되는 아래 프로그램이 들어 있습니다.
- $MPV_VERSION — 소스: https://github.com/mpv-player/mpv/releases
- $FFMPEG_VERSION — 소스: https://ffmpeg.org/releases/
- 그 밖의 lib/*.dylib (libmpv·FFmpeg가 쓰는 코덱 라이브러리) — 각 파일 이름의 프로젝트 공식 배포처

해당 버전 소스를 받기 어려우면 https://github.com/samheuk7/strix/issues 로 요청하세요.
라이선스 전문: GPL-2.0.txt, LGPL-2.1.txt
SRC

if ! "$STAGE/bin/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
  echo "✗ 묶음 안의 ffmpeg가 실행되지 않아요 (라이브러리 경로 확인 필요)"
  otool -L "$STAGE/bin/ffmpeg" | head -20
  exit 1
fi

ZIP="build/strix-codecs-$ARCH.zip"
rm -f "$ZIP"
( cd "$STAGE_ROOT" && ditto -c -k --keepParent "$ARCH" "../strix-codecs-$ARCH.zip" )
SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
BYTES="$(stat -f %z "$ZIP")"
URL="https://github.com/$REPO/releases/download/$TAG/strix-codecs-$ARCH.zip"

python3 - "$ARCH" "$VERSION" "$URL" "$SHA" "$BYTES" <<'PY'
import re, sys
arch, version, url, sha, size = sys.argv[1:6]
p = "Sources/App/CodecPackManifest.swift"
s = open(p).read()
entry = f'''"{arch}": CodecPackRelease(
            version: "{version}",
            url: URL(string: "{url}")!,
            sha256: "{sha}",
            bytes: {size}
        ),'''
pattern = re.compile(r'"' + re.escape(arch) + r'": CodecPackRelease\(.*?\n        \),', re.S)
if not pattern.search(s):
    sys.exit("CodecPackManifest.swift 형식이 달라서 고치지 못했습니다")
s = pattern.sub(lambda m: entry, s, count=1)
open(p, "w").write(s)
PY

echo "✓ $ZIP  ($(du -h "$ZIP" | awk '{print $1}'), sha256 $SHA)"
echo "✓ Sources/App/CodecPackManifest.swift 에 $ARCH 묶음 정보를 넣었습니다"
echo
echo "다음 순서:"
echo "  1) GitHub 릴리스 $TAG 에 $ZIP 올리기"
echo "     gh release create $TAG $ZIP --repo $REPO --title \"Strix 범용 코덱 $VERSION\" --notes \"앱 안 '범용 코덱 다운로드'로 설치되는 파일\""
echo "     (이미 있으면: gh release upload $TAG $ZIP --repo $REPO --clobber)"
echo "  2) 배포용 앱 빌드: SLIM=1 ./build.sh release"
