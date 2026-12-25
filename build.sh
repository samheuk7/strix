#!/bin/bash
# Builds Strix.app with swiftc directly (no Xcode project / SwiftPM needed).
# Usage: ./build.sh [debug|release]   →  build/Strix.app
#   debug  : 최적화 없이 빠르게 컴파일 (테스트용)
#   release: 최적화 컴파일 (배포·일상 사용용, 기본값)
#   FORCE_BUNDLE=1 ./build.sh  → 엔진·ffmpeg 등 번들 구성 요소를 강제로 다시 복사
set -euo pipefail
cd "$(dirname "$0")"
# 엔진 보관 폴더 (git에서 제외): 음성 인식(whisper·ggml)·재생(libmpv와 FFmpeg 라이브러리) dylib는 vendor/engines/lib,
# ffmpeg·whisper-cli는 vendor/engines/bin. Homebrew에서 받을 수 없는 Mac(예: Intel + macOS 26)에서도 빌드 폴더를
# 지워도 엔진이 다시 들어가게 함. 없으면 아래의 ~/lib, Homebrew 등에서 찾음.
ENGINES="$PWD/vendor/engines"
MODE="${1:-release}"
ARCH="${ARCH:-$(uname -m)}"
TARGET="$ARCH-apple-macos15.0"
OUT="build"
APP="$OUT/Strix.app"
TMP="${TMPDIR:-/tmp}"
export CLANG_MODULE_CACHE_PATH="$TMP/strix-modcache"

OPT="-O"; COPT="-O2"
if [ "$MODE" = "debug" ]; then OPT="-Onone -g"; COPT="-O0 -g"; fi

mkdir -p "$OUT/obj" "$OUT/stamps" "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

# ── 증분 번들링: 원본 파일(경로·수정 시각·크기)이 지난번과 같으면 복사·서명을 건너뜁니다 ──
sig() {  # 원본 파일들의 지문
  local f
  for f in "$@"; do
    if [ -e "$f" ]; then stat -L -f '%N:%m:%z' "$f" 2>/dev/null || true; fi
  done | { cat; echo "$ARCH"; } | shasum | cut -c1-16
}
up_to_date() {  # up_to_date <이름> <지문> <있어야 할 결과 파일…>
  local name="$1" want="$2"; shift 2
  [ "${FORCE_BUNDLE:-0}" = "1" ] && return 1
  [ -f "$OUT/stamps/$name" ] && [ "$(cat "$OUT/stamps/$name")" = "$want" ] || return 1
  local f; for f in "$@"; do [ -e "$f" ] || return 1; done
  return 0
}
mark_done() { echo "$2" > "$OUT/stamps/$1"; }

echo "▸ C shims"
SHIM_SIG="$(sig Sources/CShim/*.c Sources/CShim/*.h)-$MODE"
if up_to_date shims "$SHIM_SIG" "$OUT/obj/mpv_shim.o" "$OUT/obj/whisper_shim.o"; then
  echo "  ↷ 변경 없음 — 건너뜀"
else
  xcrun clang -c $COPT -target "$TARGET" -Wall -Wno-deprecated-declarations \
    Sources/CShim/mpv_shim.c -o "$OUT/obj/mpv_shim.o"
  xcrun clang -c $COPT -target "$TARGET" -Wall -Wno-deprecated-declarations \
    Sources/CShim/whisper_shim.c -o "$OUT/obj/whisper_shim.o"
  mark_done shims "$SHIM_SIG"
fi

echo "▸ Swift ($MODE, $ARCH)"
JOBS="$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)"
xcrun swiftc $OPT -num-threads "$JOBS" -swift-version 5 -parse-as-library -target "$TARGET" \
  -module-name Strix -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
  -import-objc-header Sources/CShim/strix_shims.h \
  Sources/App/*.swift Sources/App/Whisper/*.swift Sources/App/Settings/*.swift \
  "$OUT/obj/mpv_shim.o" "$OUT/obj/whisper_shim.o" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -lsqlite3 -framework OpenGL -framework NaturalLanguage -Xlinker -weak_framework -Xlinker Translation -framework AVFoundation -framework CoreMedia -framework LocalAuthentication -framework Accelerate -framework UserNotifications \
  -o "$APP/Contents/MacOS/Strix"

# 역설계 난이도 높이기: 배포 바이너리에서 로컬 기호를 제거한다(서명 전에 해야 함).
# 기호가 남은 원본은 크래시 해석용으로 build/symbols/<버전>에 보관한다(배포 안 함).
if [ "$MODE" != "debug" ]; then
  SYM="$OUT/symbols/$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
  mkdir -p "$SYM"
  cp "$APP/Contents/MacOS/Strix" "$SYM/Strix-$ARCH.unstripped"
  xcrun strip -x "$APP/Contents/MacOS/Strix"
  rm -rf "$APP/Contents/MacOS/Strix.dSYM"  # debug 빌드가 남긴 기호 파일
fi

cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# 화면 언어: Resources/<언어>.lproj를 그대로 넣으면 macOS가 Mac의 언어에 맞는 것을 고릅니다 (없으면 영어).
plutil -lint -s Resources/*.lproj/*.strings
if command -v python3 >/dev/null 2>&1; then
  python3 scripts/check-localization.py || echo "  ⚠︎ 번역이 빠진 문구는 영어(영어도 없으면 한국어)로 표시됩니다"
fi
rm -rf "$APP/Contents/Resources/"*.lproj
cp -R Resources/*.lproj "$APP/Contents/Resources/"

# Ship the app's own license and third-party notices inside the bundle (GPL/LGPL components are bundled below).
LIC_DST="$APP/Contents/Resources/Licenses"
mkdir -p "$LIC_DST"
cp LICENSE "$LIC_DST/LICENSE" 2>/dev/null || true
cp THIRD_PARTY_LICENSES.md "$LIC_DST/THIRD_PARTY_LICENSES.md" 2>/dev/null || true
[ -d licenses ] && cp licenses/*.txt "$LIC_DST/" 2>/dev/null || true

# Extract & bundle local Whisper + ggml (Metal/Accelerate/CPU) dylibs into Strix.app/Contents/Frameworks
WHISPER_LIB_DIR=""
for cand in "$ENGINES/lib" "$HOME/lib" "/opt/homebrew/lib" "/usr/local/lib"; do
  if [ -f "$cand/libwhisper.dylib" ] && [ -f "$cand/libggml.dylib" ]; then
    WHISPER_LIB_DIR="$cand"
    break
  fi
done
WHISPER_SIG="$(sig "$WHISPER_LIB_DIR"/libwhisper.dylib "$WHISPER_LIB_DIR"/libggml*.dylib)"
if [ -n "$WHISPER_LIB_DIR" ] && up_to_date whisper "$WHISPER_SIG" "$APP/Contents/Frameworks/libwhisper.1.dylib"; then
  echo "▸ Whisper + ggml 엔진: 변경 없음 — 건너뜀"
elif [ -n "$WHISPER_LIB_DIR" ]; then
  echo "▸ Bundling Whisper + ggml Metal/Accelerate engine from $WHISPER_LIB_DIR"
  rm -f "$APP/Contents/Frameworks/"libwhisper*.dylib "$APP/Contents/Frameworks/"libggml*.dylib
  for lib in libwhisper libggml libggml-base libggml-cpu libggml-blas libggml-metal; do
    if [ -f "$WHISPER_LIB_DIR/${lib}.dylib" ]; then
      cp -L "$WHISPER_LIB_DIR/${lib}.dylib" "$APP/Contents/Frameworks/${lib}.1.dylib"
      ln -sf "${lib}.1.dylib" "$APP/Contents/Frameworks/${lib}.dylib"
      # The libraries find each other by their versioned install names (e.g. libggml.0.dylib); keep those names too.
      soname="$(otool -D "$WHISPER_LIB_DIR/${lib}.dylib" 2>/dev/null | tail -n +2 | head -1)"
      soname="${soname##*/}"
      if [ -n "$soname" ] && [ "$soname" != "${lib}.1.dylib" ] && [ "$soname" != "${lib}.dylib" ]; then
        ln -sf "${lib}.1.dylib" "$APP/Contents/Frameworks/$soname"
      fi
      install_name_tool -id "@rpath/${lib}.1.dylib" "$APP/Contents/Frameworks/${lib}.1.dylib" 2>/dev/null || true
      install_name_tool -add_rpath "@loader_path" "$APP/Contents/Frameworks/${lib}.1.dylib" 2>/dev/null || true
      codesign --force --sign - "$APP/Contents/Frameworks/${lib}.1.dylib" >/dev/null 2>&1 || true
    fi
  done
  mark_done whisper "$WHISPER_SIG"
fi

# Extract & bundle local libmpv + transitive codec dylibs into Strix.app/Contents/Frameworks
MPV_LIB_SRC=""
# Prefer Homebrew's mpv when Homebrew's ffmpeg is there too: both then use the very same FFmpeg libraries,
# so the bundled ffmpeg/ffprobe can share them instead of an ~80 MB static ffmpeg.
for brew_prefix in /opt/homebrew /usr/local; do
  if [ -f "$brew_prefix/lib/libmpv.2.dylib" ] && [ -x "$brew_prefix/bin/ffmpeg" ] && [ "${MPV_FROM_HOME:-0}" != "1" ]; then
    MPV_LIB_SRC="$brew_prefix/lib/libmpv.2.dylib"
    break
  fi
done
[ -z "$MPV_LIB_SRC" ] && for cand in "$ENGINES/lib/libmpv.2.dylib" "$HOME/lib/mpv/libmpv.2.dylib" "$HOME/lib/libmpv.2.dylib" "/opt/homebrew/lib/libmpv.2.dylib" "/usr/local/lib/libmpv.2.dylib" "/Applications/IINA.app/Contents/Frameworks/libmpv.2.dylib"; do
  if [ -f "$cand" ]; then
    MPV_LIB_SRC="$cand"
    break
  fi
done
# SLIM=1: codecs (libmpv + FFmpeg libraries, ffmpeg/ffprobe) stay out of the app; users get them in the app
# with "범용 코덱 다운로드" (scripts/make-codec-pack.sh builds that download). Whisper libraries stay in.
if [ "${SLIM:-0}" = "1" ]; then
  echo "▸ SLIM: 코덱(libmpv·ffmpeg)은 앱에 넣지 않음 — 앱 안 '범용 코덱 다운로드'로 설치"
  find "$APP/Contents/Frameworks" -maxdepth 1 \( -name '*.dylib' \) ! -name 'libwhisper*' ! -name 'libggml*' -exec rm -f {} +
  rm -f "$APP/Contents/Resources/bin/ffmpeg" "$APP/Contents/Resources/bin/ffprobe"
  rm -f "$OUT/stamps/mpv" "$OUT/stamps/ffmpeg-shared" "$OUT/stamps/bin-ffmpeg" "$OUT/stamps/bin-ffprobe"
  MPV_LIB_SRC=""
fi
MPV_SIG=""
[ -n "$MPV_LIB_SRC" ] && MPV_SIG="$(sig "$MPV_LIB_SRC" "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$MPV_LIB_SRC")")"
if [ -n "$MPV_LIB_SRC" ] && up_to_date mpv "$MPV_SIG" "$APP/Contents/Frameworks/libmpv.2.dylib"; then
  echo "▸ libmpv 재생 엔진: 변경 없음 — 건너뜀"
elif [ -n "$MPV_LIB_SRC" ]; then
  echo "▸ Bundling libmpv all-format playback engine from $(dirname "$MPV_LIB_SRC")"
  # Start clean so libraries from an earlier libmpv source don't linger in the app.
  find "$APP/Contents/Frameworks" -maxdepth 1 -name '*.dylib' ! -name 'libwhisper*' ! -name 'libggml*' -exec rm -f {} +
  rm -f "$OUT/stamps/ffmpeg-shared"
  python3 - "$MPV_LIB_SRC" "$APP/Contents/Frameworks" "$ARCH" <<'PY'
import os, shutil, subprocess, sys

src_root, dst_dir, arch = sys.argv[1], sys.argv[2], sys.argv[3]
src_dir = os.path.dirname(src_root)
os.makedirs(dst_dir, exist_ok=True)

def resolve_dep(dep, current_file):
    if dep.startswith("/System/") or dep.startswith("/usr/lib/"):
        return None
    if dep.startswith("@loader_path/"):
        cand = os.path.join(os.path.dirname(current_file), dep[len("@loader_path/"):])
        if os.path.exists(cand): return cand
    if dep.startswith("@rpath/") or dep.startswith("@loader_path/") or dep.startswith("@executable_path/"):
        base = os.path.basename(dep)
        for d in [src_dir, "/opt/homebrew/lib", "/usr/local/lib"]:
            cand = os.path.join(d, base)
            if os.path.exists(cand): return cand
        return None
    if os.path.exists(dep):
        return dep
    return None

visited = {}
queue = [(os.path.basename(src_root), src_root)]

while queue:
    name, path = queue.pop(0)
    if name in visited:
        continue
    real = os.path.realpath(path)
    if not os.path.exists(real):
        continue
    out = os.path.join(dst_dir, name)
    if os.path.lexists(out):
        os.remove(out)
    # Thin fat binary to target arch when possible to halve bundle size
    lipo_info = subprocess.run(["lipo", "-info", real], capture_output=True, text=True).stdout
    if "Architectures in the fat file:" in lipo_info and arch in lipo_info.split():
        subprocess.run(["lipo", real, "-thin", arch, "-output", out], check=True)
    else:
        shutil.copy2(real, out)
    os.chmod(out, 0o755)
    visited[name] = out

    otool = subprocess.check_output(["otool", "-L", real], text=True)
    deps_to_rewrite = []
    for line in otool.splitlines()[1:]:
        dep = line.strip().split(" ")[0]
        if not dep or os.path.basename(dep) == name:
            continue
        resolved = resolve_dep(dep, real)
        if resolved:
            dep_base = os.path.basename(dep)
            if dep_base not in visited:
                queue.append((dep_base, resolved))
            if not dep.startswith("@loader_path/") and not dep.startswith("@rpath/"):
                deps_to_rewrite.append((dep, f"@loader_path/{dep_base}"))
            elif dep.startswith("@rpath/"):
                deps_to_rewrite.append((dep, f"@loader_path/{dep_base}"))

    subprocess.run(["install_name_tool", "-id", f"@rpath/{name}", out], stderr=subprocess.DEVNULL)
    subprocess.run(["install_name_tool", "-add_rpath", "@loader_path", out], stderr=subprocess.DEVNULL)
    for old, new in deps_to_rewrite:
        subprocess.run(["install_name_tool", "-change", old, new, out], stderr=subprocess.DEVNULL)

# Symlink libmpv.dylib -> libmpv.2.dylib
sym = os.path.join(dst_dir, "libmpv.dylib")
if os.path.lexists(sym):
    os.remove(sym)
os.symlink("libmpv.2.dylib", sym)

# Ad-hoc codesign all bundled mpv dylibs
for out in visited.values():
    subprocess.run(["codesign", "--force", "--sign", "-", out], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

print(f"  ✓ Bundled {len(visited)} libmpv runtime dylibs ({arch})")
PY
  mark_done mpv "$MPV_SIG"
fi

# Bundle self-contained CLI tools (ffmpeg / ffprobe / whisper-cli) into Contents/Resources/bin.
# Tools.find() searches Bundle.main.resourcePath/bin first, so the app no longer depends on ~/bin or Homebrew.
BIN_DST="$APP/Contents/Resources/bin"
mkdir -p "$BIN_DST"
bundle_tool() {
  local name="$1"; shift
  local src=""
  for d in "$ENGINES/bin" "$HOME/bin" "/opt/homebrew/bin" "/usr/local/bin" "$HOME/.local/bin"; do
    if [ -x "$d/$name" ]; then src="$d/$name"; break; fi
  done
  [ -z "$src" ] && return 0
  src="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$src")"
  local tsig; tsig="$(sig "$src")"
  if up_to_date "bin-$name" "$tsig" "$BIN_DST/$name"; then
    echo "  ↷ $name: 변경 없음 — 건너뜀"
    return 0
  fi
  # Only bundle binaries with no non-system dylib dependencies (Homebrew builds would break when moved).
  if otool -L "$src" 2>/dev/null | tail -n +2 | awk '{print $1}' | grep -v -E '^(/System/|/usr/lib/)' | grep -q .; then
    echo "  ↷ $name: 외부 라이브러리 의존 → 번들 생략 ($src)"
    return 0
  fi
  if lipo -info "$src" 2>/dev/null | grep -q "Architectures in the fat file" && lipo -info "$src" | grep -qw "$ARCH"; then
    lipo "$src" -thin "$ARCH" -output "$BIN_DST/$name"
  else
    cp -L "$src" "$BIN_DST/$name"
  fi
  chmod 755 "$BIN_DST/$name"
  codesign --force --sign - "$BIN_DST/$name" >/dev/null 2>&1 || true
  mark_done "bin-$name" "$tsig"
  echo "  ✓ $name ← $src"
}
# ffmpeg/ffprobe that share libmpv's FFmpeg libraries in Contents/Frameworks (a few hundred KB each)
# instead of an ~80 MB static ffmpeg. Uses Homebrew's ffmpeg (installed with mpv). STATIC_FFMPEG=1 keeps the old way.
SHARED_FFMPEG=0
FF_SRC=""
if [ "${STATIC_FFMPEG:-0}" != "1" ] && [ -f "$APP/Contents/Frameworks/libavcodec.dylib" -o -n "$(ls "$APP/Contents/Frameworks"/libavcodec.*.dylib 2>/dev/null)" ]; then
  for d in /opt/homebrew/bin /usr/local/bin; do
    if [ -x "$d/ffmpeg" ] && otool -L "$d/ffmpeg" 2>/dev/null | grep -q libavcodec; then FF_SRC="$d"; break; fi
  done
fi
if [ -z "$FF_SRC" ] && [ "${STATIC_FFMPEG:-0}" != "1" ] && [ "${SLIM:-0}" != "1" ]; then
  echo "  ↷ 공유 ffmpeg 안 씀: $( [ -n "$(ls "$APP/Contents/Frameworks"/libavcodec.*.dylib 2>/dev/null)" ] && echo "Homebrew ffmpeg(/usr/local/bin, /opt/homebrew/bin)를 못 찾음" || echo "Frameworks에 libavcodec 없음")"
fi
if [ -n "$FF_SRC" ]; then
  FF_SIG="$(sig "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$FF_SRC/ffmpeg")" "$MPV_SIG")"
  if up_to_date ffmpeg-shared "$FF_SIG" "$BIN_DST/ffmpeg" && "$BIN_DST/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
    echo "  ↷ ffmpeg (공유 라이브러리): 변경 없음 — 건너뜀"
    SHARED_FFMPEG=1
  else
    rm -f "$BIN_DST/ffmpeg" "$BIN_DST/ffprobe"
    python3 - "$FF_SRC" "$BIN_DST" "$APP/Contents/Frameworks" "$ARCH" <<'PY'
import os, shutil, subprocess, sys

src_dir, bin_dst, fw, arch = sys.argv[1:5]
brew_lib = [os.path.join(os.path.dirname(src_dir), "lib"), "/opt/homebrew/lib", "/usr/local/lib"]

def thin_copy(real, out):
    if os.path.lexists(out): os.remove(out)
    info = subprocess.run(["lipo", "-info", real], capture_output=True, text=True).stdout
    if "Architectures in the fat file:" in info and arch in info.split():
        subprocess.run(["lipo", real, "-thin", arch, "-output", out], check=True)
    else:
        shutil.copy2(real, out)
    os.chmod(out, 0o755)

def resolve(dep, current):
    if dep.startswith(("/System/", "/usr/lib/")): return None
    base = os.path.basename(dep)
    if dep.startswith("@loader_path/"):
        c = os.path.join(os.path.dirname(current), dep[len("@loader_path/"):])
        if os.path.exists(c): return c
    if dep.startswith("@"):
        for d in brew_lib:
            c = os.path.join(d, base)
            if os.path.exists(c): return c
        return None
    return dep if os.path.exists(dep) else None

def deps(path):
    out = subprocess.check_output(["otool", "-L", path], text=True).splitlines()[1:]
    return [l.strip().split(" ")[0] for l in out if l.strip()]

added = []
queue = []
def link(path, out, prefix):
    for dep in deps(path):
        base = os.path.basename(dep)
        if base == os.path.basename(out): continue
        r = resolve(dep, path)
        if not r: continue
        if not os.path.exists(os.path.join(fw, base)): queue.append((base, r))
        subprocess.run(["install_name_tool", "-change", dep, f"{prefix}/{base}", out], stderr=subprocess.DEVNULL)

for tool in ("ffmpeg", "ffprobe"):
    src = os.path.join(src_dir, tool)
    if not os.path.exists(src): continue
    real = os.path.realpath(src)
    out = os.path.join(bin_dst, tool)
    thin_copy(real, out)
    link(real, out, "@executable_path/../../Frameworks")

# Libraries libmpv didn't already bring (e.g. libavdevice), with their own dependencies.
seen = set()
while queue:
    base, real_src = queue.pop(0)
    if base in seen or os.path.exists(os.path.join(fw, base)): continue
    seen.add(base)
    real = os.path.realpath(real_src)
    out = os.path.join(fw, base)
    thin_copy(real, out)
    subprocess.run(["install_name_tool", "-id", f"@rpath/{base}", out], stderr=subprocess.DEVNULL)
    link(real, out, "@loader_path")
    added.append(out)

for f in added + [os.path.join(bin_dst, t) for t in ("ffmpeg", "ffprobe")]:
    if os.path.exists(f):
        subprocess.run(["codesign", "--force", "--sign", "-", f], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print(f"  ✓ ffmpeg/ffprobe ← {src_dir} (libmpv FFmpeg 공유, 추가 라이브러리 {len(added)}개)")
PY
    if "$BIN_DST/ffmpeg" -hide_banner -version >/dev/null 2>&1; then
      SHARED_FFMPEG=1
      mark_done ffmpeg-shared "$FF_SIG"
    else
      echo "  ⚠︎ 공유 ffmpeg 실행 실패 — 정적 ffmpeg로 되돌립니다"
      rm -f "$BIN_DST/ffmpeg" "$BIN_DST/ffprobe" "$OUT/stamps/bin-ffmpeg" "$OUT/stamps/bin-ffprobe"
    fi
  fi
fi

echo "▸ Bundling CLI tools"
if [ "${SLIM:-0}" = "1" ]; then
  bundle_tool whisper-cli
elif [ "$SHARED_FFMPEG" = "1" ]; then
  rm -f "$OUT/stamps/bin-ffmpeg" "$OUT/stamps/bin-ffprobe"
  bundle_tool whisper-cli
else
  rm -f "$OUT/stamps/ffmpeg-shared"
  for t in ffmpeg ffprobe whisper-cli; do bundle_tool "$t"; done
fi

# Bundle small essential models (Silero neural VAD, <1 MB) into Contents/Resources/models.
# Speech models are large (180 MB–1 GB): opt in with BUNDLE_MODELS="ggml-small-q5_1.bin ggml-large-v3-turbo-q5_0.bin".
MODEL_SRC="${STRIX_SUPPORT_DIR:-$HOME/Library/Application Support/Strix}/models"
MODEL_DST="$APP/Contents/Resources/models"
mkdir -p "$MODEL_DST"
for m in ggml-silero-v5.1.2.bin ${BUNDLE_MODELS:-}; do
  if [ -f "$MODEL_SRC/$m" ] && [ -f "$MODEL_DST/$m" ] && [ "${FORCE_BUNDLE:-0}" != "1" ] && cmp -s "$MODEL_SRC/$m" "$MODEL_DST/$m"; then
    echo "  ↷ model $m: 변경 없음 — 건너뜀"
  elif [ -f "$MODEL_SRC/$m" ]; then
    cp "$MODEL_SRC/$m" "$MODEL_DST/$m" && chmod 644 "$MODEL_DST/$m"
    echo "  ✓ model $m"
  elif [ ! -f "$MODEL_DST/$m" ]; then
    echo "  ↷ model $m 없음 ($MODEL_SRC) — 앱 내 다운로드 사용"
  fi
done

touch "$APP"

# 서명 인증서: 키체인의 Developer ID / Apple Development 인증서가 있으면 그걸로 서명한다.
# 임시 서명(ad-hoc)은 빌드마다 서명이 바뀌어 macOS가 폴더·알림 등 권한을 다시 묻는다.
# SIGN_IDENTITY=- 로 임시 서명을 강제할 수 있다. (CI에는 인증서가 없어 임시 서명)
# 인증서가 여러 개면 가장 최근에 발급된 것을 쓴다. 특정 인증서를 쓰려면 SIGN_IDENTITY에 SHA-1을 넣는다.
source scripts/signing.sh
SIGN_IDENTITY="${SIGN_IDENTITY:-$(signing_identity)}"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP" >/dev/null 2>&1 || echo "  (codesign skipped)"
echo "▸ 서명: $(signed_summary "$APP")"
echo "✓ $APP"
