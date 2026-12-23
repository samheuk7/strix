#!/bin/bash
# Strix 자동 성능 측정: Strix를 측정 모드(--perf-test)로 실행하면 앱이 스스로
# 대기 → 자막 있는 영상 재생 → 실시간 자막 재생 → 자막 생성 → 작업 후 대기를 재현하며 CPU·메모리를 잽니다(약 6분).
# 라이브러리의 영상을 쓰지만 재생 기록·자막 파일·실시간 자막 캐시는 남기지 않고, 소리는 끕니다.
#   scripts/perf-test.sh                   /Applications/Strix.app 측정
#   scripts/perf-test.sh build/Strix.app   방금 빌드한 앱 측정
#   scripts/perf-test.sh --speed [앱]      자막 생성 속도만: 영상 3분을 설정 몇 가지로 처리해 단계별 시간 비교 (약 10~20분)
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="--perf-test"
if [ "${1:-}" = "--speed" ]; then MODE="--perf-speed"; shift; fi
APP="${1:-/Applications/Strix.app}"
[ -d "$APP" ] || { echo "앱이 없습니다: $APP"; exit 1; }
LOGDIR="$HOME/Library/Logs/Strix"
mkdir -p "$LOGDIR"

if pgrep -x Strix >/dev/null; then
  echo "실행 중인 Strix를 종료합니다."
  osascript -e 'quit app "Strix"' >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do pgrep -x Strix >/dev/null || break; sleep 0.5; done
  if pgrep -x Strix >/dev/null; then echo "Strix가 종료되지 않았습니다. 직접 종료한 뒤 다시 실행하세요."; exit 1; fi
fi

MARK="$(mktemp)"
if [ "$MODE" = "--perf-speed" ]; then
  echo "자막 생성 속도를 잽니다. 영상 3분을 설정 몇 가지로 처리하므로 10~20분쯤 걸립니다. 끝나면 Strix가 저절로 종료됩니다."
else
  echo "측정을 시작합니다. 약 6분 동안 Strix가 스스로 영상을 열고 닫습니다. 끝나면 Strix가 저절로 종료됩니다."
fi
echo "측정하는 동안 마우스와 키보드를 건드리지 마세요."
open -n "$APP" --args "$MODE"
sleep 3
LIMIT=600; [ "$MODE" = "--perf-speed" ] && LIMIT=2700
for _ in $(seq 1 "$LIMIT"); do pgrep -x Strix >/dev/null || break; sleep 1; done
if pgrep -x Strix >/dev/null; then
  echo "$((LIMIT / 60))분이 지나도 Strix가 끝나지 않았습니다. 측정 모드가 없는 예전 버전일 수 있습니다 (새로 빌드한 build/Strix.app으로 실행해 보세요)."
  rm -f "$MARK"; exit 1
fi
REPORT="$(find "$LOGDIR" -name 'perf-*.txt' -newer "$MARK" 2>/dev/null | sort | tail -1)"
rm -f "$MARK"
if [ -z "$REPORT" ]; then echo "보고서가 만들어지지 않았습니다. 측정 중에 Strix가 종료됐을 수 있습니다."; exit 1; fi
echo
cat "$REPORT"
echo
echo "보고서 파일: $REPORT"
cp "$REPORT" perf-last.txt 2>/dev/null || true   # 저장소 폴더에도 한 부 (git에서 제외된 로컬 파일)
