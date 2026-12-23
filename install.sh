#!/bin/bash
# Strix 설치 + 하드웨어 사양/부가 기능 초기 세팅 스크립트
# 사용법:
#   ./install.sh                           # 대화형 설치 (사양 자동 감지 + 선택)
#   ./install.sh --profile low             # 2019 MBP 13"/14" 기본형급 (4코어 · 8GB)
#   ./install.sh --profile standard        # 2019 MBP 16" 기본형급 (6코어 · 16GB)
#   ./install.sh --profile high            # 고사양 (8코어+ · 32GB+)
#   선택 플래그: --essential-pack  --gpu  --translate  --neural-vad  --no-build  --no-launch
set -euo pipefail

cd "$(dirname "$0")"
DOMAIN="io.github.samheuk7.strix"

CORES="$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)"
RAM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 8589934592)"
RAM_GB=$(( (RAM_BYTES + 536870912) / 1073741824 ))

if [ "$RAM_GB" -le 10 ] || [ "$CORES" -le 4 ]; then
  RECOMMENDED="low"
elif [ "$RAM_GB" -le 20 ] || [ "$CORES" -le 6 ]; then
  RECOMMENDED="standard"
else
  RECOMMENDED="high"
fi

PROFILE=""
USE_GPU="false"
USE_AD_CUT="false"
USE_CLOUD_AI="false"
USE_TRANSLATE="true"
USE_NEURAL_VAD="true"
INSTALL_ESSENTIAL_PACK="true"
DO_BUILD="true"
DO_LAUNCH="true"
NON_INTERACTIVE="false"

while [ $# -gt 0 ]; do
  case "$1" in
    --profile)
      PROFILE="${2:-}"
      NON_INTERACTIVE="true"
      shift 2
      ;;
    --essential-pack) INSTALL_ESSENTIAL_PACK="true"; shift ;;
    --no-essential-pack) INSTALL_ESSENTIAL_PACK="false"; shift ;;
    --gpu) USE_GPU="true"; shift ;;
    --ad-cut) USE_AD_CUT="true"; shift ;;
    --cloud-ai) USE_CLOUD_AI="true"; shift ;;
    --translate) USE_TRANSLATE="true"; shift ;;
    --neural-vad) USE_NEURAL_VAD="true"; shift ;;
    --no-build) DO_BUILD="false"; shift ;;
    --no-launch) DO_LAUNCH="false"; shift ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *)
      echo "알 수 없는 옵션: $1" >&2
      exit 1
      ;;
  esac
done

echo "▸ Strix 설치 · 초기 사양 설정"
echo "  감지된 Mac 사양: 물리 ${CORES}코어 · ${RAM_GB}GB RAM (추천: ${RECOMMENDED})"

if [ "$NON_INTERACTIVE" = "false" ] && [ -t 0 ]; then
  echo ""
  echo "하드웨어 사양 프로파일을 선택하세요:"
  echo "  1) 저사양   — 2019 MBP 13\"/14\" 기본형급 (4코어 · 8GB RAM)"
  echo "  2) 기본형   — 2019 MBP 16\" 기본형급 (6코어 · 16GB RAM)"
  echo "  3) 고사양   — 고성능 Mac (8코어+ · 32GB+ RAM)"
  printf "선택 [기본값: %s]: " "$RECOMMENDED"
  read -r choice
  case "$choice" in
    1|low|저사양) PROFILE="low" ;;
    2|standard|기본형) PROFILE="standard" ;;
    3|high|고사양) PROFILE="high" ;;
    "") PROFILE="$RECOMMENDED" ;;
    *) PROFILE="$RECOMMENDED" ;;
  esac

  echo ""
  echo "부가 기능을 켜시겠습니까? (기본값 N, 나중에 앱의 설정 > 부가 기능에서 변경 가능)"
  printf "  - 필수팩(추천 음성 모델 + Silero 신경망 VAD) 한 번에 설치·적용? [Y/n]: "
  read -r yn
  [[ "${yn:-}" =~ ^[Nn]$ ]] && INSTALL_ESSENTIAL_PACK="false"
  printf "  - 광고 장면 자동 자르기(macOS 기본 기능) 켜기? [y/N]: "
  read -r yn
  [[ "${yn:-}" =~ ^[Yy]$ ]] && USE_AD_CUT="true"
  if [ "$PROFILE" != "low" ]; then
    printf "  - 그래픽카드(Metal GPU) 가속 사용? [y/N]: "
    read -r yn
    [[ "${yn:-}" =~ ^[Yy]$ ]] && USE_GPU="true"
  fi
  printf "  - 외부 AI API 키 사용 켜기? [y/N]: "
  read -r yn
  [[ "${yn:-}" =~ ^[Yy]$ ]] && USE_CLOUD_AI="true"
  printf "  - 자막 번역 · 이중 자막 기능 켜기? [y/N]: "
  read -r yn
  [[ "${yn:-}" =~ ^[Yy]$ ]] && USE_TRANSLATE="true"
  printf "  - 신경망 VAD 사용 (별도 VAD 파일 보유 시)? [y/N]: "
  read -r yn
  [[ "${yn:-}" =~ ^[Yy]$ ]] && USE_NEURAL_VAD="true"
else
  PROFILE="${PROFILE:-$RECOMMENDED}"
fi

case "$PROFILE" in
  low|저사양)
    PROFILE_KR="저사양"
    THREADS=$(( CORES - 1 )); [ "$THREADS" -gt 3 ] && THREADS=3; [ "$THREADS" -lt 2 ] && THREADS=2
    PRESET="빠름"
    USE_GPU="false"
    ;;
  standard|기본형)
    PROFILE_KR="기본형"
    THREADS=$(( CORES - 1 )); [ "$THREADS" -gt 5 ] && THREADS=5; [ "$THREADS" -lt 2 ] && THREADS=2
    PRESET="균형"
    ;;
  high|고사양)
    PROFILE_KR="고사양"
    THREADS=$(( CORES - 1 )); [ "$THREADS" -gt 12 ] && THREADS=12; [ "$THREADS" -lt 2 ] && THREADS=2
    PRESET="균형"
    ;;
  *)
    echo "잘못된 프로파일: $PROFILE (low | standard | high)" >&2
    exit 1
    ;;
esac

if [ "$DO_BUILD" = "true" ]; then
  echo ""
  echo "▸ 릴리스 빌드 중…"
  ./build.sh release
fi

echo "▸ /Applications/Strix.app 설치 중…"
killall Strix 2>/dev/null || true
rm -rf /Applications/Strix.app
cp -R build/Strix.app /Applications/Strix.app

if [ "$INSTALL_ESSENTIAL_PACK" = "true" ]; then
  MODEL_DIR="$HOME/Library/Application Support/Strix/models"
  mkdir -p "$MODEL_DIR"
  if [ "$PROFILE" = "low" ] || [ "$PROFILE" = "저사양" ]; then
    PRIMARY_MODEL="ggml-small-q5_1.bin"
    PRIMARY_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin"
  else
    PRIMARY_MODEL="ggml-large-v3-turbo-q5_0.bin"
    PRIMARY_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
  fi
  VAD_MODEL="ggml-silero-v5.1.2.bin"
  VAD_URL="https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin"

  echo "▸ 필수팩 설치 확인 ($PRIMARY_MODEL + $VAD_MODEL)…"
  if [ ! -f "$MODEL_DIR/$PRIMARY_MODEL" ]; then
    echo "  ↓ $PRIMARY_MODEL 다운로드 중…"
    curl -fL --retry 3 --progress-bar "$PRIMARY_URL" -o "$MODEL_DIR/$PRIMARY_MODEL.tmp" && mv "$MODEL_DIR/$PRIMARY_MODEL.tmp" "$MODEL_DIR/$PRIMARY_MODEL"
  else
    echo "  ✓ $PRIMARY_MODEL 이미 설치됨"
  fi
  if [ ! -f "$MODEL_DIR/$VAD_MODEL" ]; then
    echo "  ↓ $VAD_MODEL 다운로드 중…"
    curl -fL --retry 3 --progress-bar "$VAD_URL" -o "$MODEL_DIR/$VAD_MODEL.tmp" && mv "$MODEL_DIR/$VAD_MODEL.tmp" "$MODEL_DIR/$VAD_MODEL"
  else
    echo "  ✓ $VAD_MODEL 이미 설치됨"
  fi
  USE_NEURAL_VAD="true"
fi

echo "▸ 초기 설정 반영 (${PROFILE_KR}, 스레드 ${THREADS}, 프리셋 ${PRESET})"
defaults write "$DOMAIN" hasCompletedSetup -bool true
defaults write "$DOMAIN" hardwareProfile -string "$PROFILE_KR"
defaults write "$DOMAIN" threads -int "$THREADS"
defaults write "$DOMAIN" preset -string "$PRESET"
defaults write "$DOMAIN" whisperUseGPU -bool "$USE_GPU"
if [ "$USE_GPU" = "true" ]; then
  defaults write "$DOMAIN" whisperGPUMode -string "보조 GPU 가속"
else
  defaults write "$DOMAIN" whisperGPUMode -string "CPU 전용"
fi
defaults write "$DOMAIN" whisperGPUDeviceIndex -int -1
defaults write "$DOMAIN" addonResidentEngine -bool true
defaults write "$DOMAIN" useSmartVAD -bool true
defaults write "$DOMAIN" filterHallucinations -bool true
defaults write "$DOMAIN" addonAdCut -bool "$USE_AD_CUT"
defaults write "$DOMAIN" addonCloudAI -bool "$USE_CLOUD_AI"
defaults write "$DOMAIN" addonTranslation -bool "$USE_TRANSLATE"
defaults write "$DOMAIN" addonNeuralVAD -bool "$USE_NEURAL_VAD"

echo "✓ 설치 완료: /Applications/Strix.app"
if [ "$DO_LAUNCH" = "true" ]; then
  open /Applications/Strix.app
fi
