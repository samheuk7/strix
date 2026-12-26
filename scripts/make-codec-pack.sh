#!/bin/bash
# Builds the all-format codec pack users download in the app ("범용 코덱 다운로드"):
#   libmpv from the app, and FFmpeg (libraries, ffmpeg, ffprobe) built by scripts/make-ffmpeg.sh, which decodes
#   everything but has no encoder for a patented format (x264, x265, AAC…): macOS encodes H.264 and AAC itself.
# Then pins its SHA-256 in Sources/App/CodecPackManifest.swift so the app only installs this exact file.
#
#   ./build.sh release              (normal build: codecs inside the app)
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

if [ ! -f "$FW/libmpv.2.dylib" ]; then
  echo "코덱이 들어간 앱이 없습니다. 먼저 SLIM 없이 빌드하세요: ./build.sh release"
  exit 1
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

# Swap the FFmpeg that came with libmpv for ours. Same library names = same major version, which libmpv needs.
FF="$PWD/build/ffmpeg-$ARCH"
rm -rf "$FF"
scripts/make-ffmpeg.sh "$STAGE/lib" "$FF"
for f in "$STAGE"/lib/libav*.dylib "$STAGE"/lib/libsw*.dylib; do
  name="$(basename "$f")"
  [ -f "$FF/lib/$name" ] || { echo "✗ libmpv가 쓰는 $name 이 새 FFmpeg에 없습니다. scripts/make-ffmpeg.sh의 FFMPEG_VERSION을 맞추세요."; exit 1; }
  rm -f "$f"
  cp -L "$FF/lib/$name" "$f"
  install_name_tool -change "@rpath/libdav1d.7.dylib" "@loader_path/libdav1d.7.dylib" "$f"
  strip -x "$f"
  codesign --force --sign - "$f" >/dev/null 2>&1
done
for t in ffmpeg ffprobe; do
  cp "$FF/bin/$t" "$STAGE/bin/$t"
  otool -L "$STAGE/bin/$t" | tail -n +2 | awk '{print $1}' | { grep '^@' || true; } | while read -r dep; do
    install_name_tool -change "$dep" "@executable_path/../lib/$(basename "$dep")" "$STAGE/bin/$t"
  done
  strip -x "$STAGE/bin/$t"
  codesign --force --sign - "$STAGE/bin/$t" >/dev/null 2>&1
done

# Drop the libraries only the old FFmpeg used (encoders such as SvtAv1Enc, x264, x265).
python3 - "$STAGE" <<'PY'
import glob, os, subprocess, sys
stage = sys.argv[1]
todo = [f"{stage}/lib/libmpv.2.dylib"] + glob.glob(f"{stage}/bin/*")
used = {"libmpv.2.dylib", "libmpv.dylib"}
while todo:
    f = todo.pop()
    for line in subprocess.check_output(["otool", "-L", f], text=True).splitlines()[1:]:
        dep = line.split()[0]
        if dep.startswith(("/usr/lib/", "/System/")): continue
        name = os.path.basename(dep)
        lib = f"{stage}/lib/{name}"
        if not dep.startswith("@") or not os.path.exists(lib):
            sys.exit(f"✗ {os.path.basename(f)}: 묶음 밖의 라이브러리를 가리킵니다: {dep}")
        if name not in used:
            used.add(name); todo.append(lib)
gone = [n for n in sorted(os.listdir(f"{stage}/lib")) if n not in used]
for n in gone: os.remove(f"{stage}/lib/{n}")
print(f"▸ 안 쓰는 라이브러리 {len(gone)}개 제외: {' '.join(gone)}")
PY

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
  (scripts/make-ffmpeg.sh로 빌드. H.264·HEVC·AAC 같은 특허 형식의 인코더는 넣지 않았습니다)
- 그 밖의 lib/*.dylib (libmpv·FFmpeg가 쓰는 라이브러리) — 각 파일 이름의 프로젝트 공식 배포처

해당 버전 소스를 받기 어려우면 https://github.com/samheuk7/strix/issues 로 요청하세요.
라이선스 전문: GPL-2.0.txt, LGPL-2.1.txt
SRC

if ! "$STAGE/bin/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
  echo "✗ 묶음 안의 ffmpeg가 실행되지 않아요 (라이브러리 경로 확인 필요)"
  otool -L "$STAGE/bin/ffmpeg" | head -20
  exit 1
fi

# Only the encoders listed in make-ffmpeg.sh may be inside, and libmpv has to start with the new libraries.
ALLOWED="$(sed -n 's/^ENCODERS="\(.*\)"$/\1/p' scripts/make-ffmpeg.sh)"
python3 - "$STAGE" "$ALLOWED" <<'PY'
import ctypes, os, subprocess, sys
stage, allowed = os.path.abspath(sys.argv[1]), set(sys.argv[2].split())
out = subprocess.run([f"{stage}/bin/ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True, check=True).stdout
found = {l.split()[1] for l in out.split("------\n", 1)[1].splitlines() if l.strip()}
if not allowed or found != allowed:
    sys.exit(f"✗ 인코더 목록이 다릅니다. 더 있음: {sorted(found - allowed)}  빠짐: {sorted(allowed - found)}")
mpv = ctypes.CDLL(f"{stage}/lib/libmpv.2.dylib")
mpv.mpv_create.restype = ctypes.c_void_p
mpv.mpv_initialize.argtypes = mpv.mpv_terminate_destroy.argtypes = [ctypes.c_void_p]
h = mpv.mpv_create()
if not h or mpv.mpv_initialize(h) < 0:
    sys.exit("✗ libmpv가 새 FFmpeg와 함께 시작되지 않습니다")
mpv.mpv_terminate_destroy(h)
print(f"✓ 인코더 {len(found)}개만 포함, libmpv 시작 확인")
PY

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
