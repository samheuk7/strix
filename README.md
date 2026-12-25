# Strix — macOS 온디바이스 동영상 라이브러리 · AI 자막 · 다국어 번역

[![GitHub Sponsors](https://img.shields.io/badge/GitHub%20Sponsors-후원하기-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/samheuk7)
[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-커피%20한%20잔%20후원-ffdd00?logo=buymeacoffee&logoColor=000)](https://buymeacoffee.com/sanbeom)

macOS용 네이티브 동영상 라이브러리 관리 · 온디바이스 고속 자막 생성 · 다국어 번역 앱입니다.
설치 및 첫 실행 시 Mac의 CPU 코어·RAM 사양에 맞춰 `저사양(4코어·8GB)` / `기본형(6코어·16GB)` / `고사양(8코어+·32GB+)` 프로파일을 자동 추천합니다.

## 개발 배경

저는 청각장애가 있어서 자료 영상을 볼 때 소리를 듣지 못하는 게 늘 아쉬웠습니다. 처음에는 MacWhisper 앱으로 자막을 만들어 봤는데 사용하면서 불편한 점이 있어서, 영상 내용을 자막으로 따라가는 제 용도에 맞게 최적화한 앱을 직접 만든 것이 Strix입니다.

음성 인식에는 오픈소스 [whisper.cpp](https://github.com/ggml-org/whisper.cpp)를 사용했고, 번역은 Mac에 설치된 언어팩으로 동작하는 Apple 온디바이스 번역(Translation 프레임워크)을 사용했습니다.

저처럼 청각장애가 있거나 소리 없이 영상을 봐야 하는 분들께도 도움이 되면 좋겠습니다. 불편한 점이나 개선 아이디어가 있으면 [Issues](https://github.com/samheuk7/strix/issues)로 알려 주세요.

## 주요 특징

- **듀얼 레인 병렬 파이프라인**: 음성 인식(Lane 1)과 번역·후처리(Lane 2)를 동시에 중첩 실행하고, 다음 대기 영상의 오디오 추출 및 VAD 구간 분석을 미리 프리페치합니다.
- **내장 고속 음성 인식 엔진**: Metal GPU / Accelerate CPU 가속, 고사양 멀티 모델 상주 캐시, 2단계 스마트 VAD(신경망 VAD + `vDSP` 국소 적응형 VAD), 사전 언어 감지 및 자동 모델 라우팅을 지원합니다.
- **초고속 온디바이스 + 외부 AI 번역**: macOS 내장 다국어 온디바이스 번역 세션 재사용·대용량 배치 처리와 외부 AI(API) 병렬 번역을 지원합니다.
- **실시간 자막 · 실시간 번역**: 재생 화면의 자막 메뉴에서 켜면 재생에 맞춰 자막이 나오고, Apple 온디바이스 번역으로 한국어 등 원하는 언어로 바로 옮겨 보여 줍니다(번역은 macOS 26 이상). 보기 전용이라 자막 파일은 만들지 않으며, 켜 둔 동안 자막 파일이 완성되면 그 자막으로 바뀝니다. 영상 언어와 자막 언어(원어 / 번역 / 번역+원어)를 각각 고를 수 있습니다.
- **화면 글자 번역**: 간판·제목·메시지처럼 영상 속에 나오는 글자를 읽어 그 자리에 번역을 겹쳐 보여 줍니다(온디바이스).
- **소리 태그 자막(SDH)**: `[음악]` `[웃음]` 같은 소리 설명이 들어간 자막(`영상.ko.sdh.srt`)을 따로 만들 수 있습니다.
- **필요할 때만 다운로드하는 범용 코덱**: MP4·MOV 등 기본 형식은 바로 재생하고, MKV·AVI·WMV·FLV·HEVC·AV1 등은 앱 안 `범용 코덱 다운로드` 한 번으로 libmpv 재생 엔진을 설치해 재생합니다(앱 크기를 작게 유지).
- **쾌적한 라이브러리 & 플레이어 UX**: 병렬 키프레임 호버 미리보기, FTS5 `MATCH` 초고속 대사 검색, 드래그 앤 드롭, 작업 완료 시 열려 있는 플레이어 자막 자동 적용, 작업 큐 원클릭 컨트롤 및 키보드 단축키를 제공합니다.

## 다운로드 및 설치

macOS 15 이상, Apple Silicon과 Intel Mac을 지원합니다.

빌드된 앱은 [GitHub Releases](https://github.com/samheuk7/strix/releases)에서 받을 수 있습니다. 지금은 **베타**입니다.

1. 내 Mac에 맞는 파일을 받습니다: Apple Silicon(M1 이후)은 `Strix-…-macos-arm64.zip`, Intel Mac은 `Strix-…-macos-x86_64.zip`. (`strix-codecs-…zip`은 앱이 필요할 때 스스로 받는 파일이라 직접 받지 않아도 됩니다.)
2. 압축을 풀고 `Strix.app`을 `응용 프로그램` 폴더로 옮깁니다.
3. 처음 열 때 "확인되지 않은 개발자" 경고가 뜰 수 있습니다. Apple 공증을 받지 않은 앱이라서 그렇습니다. **시스템 설정 > 개인정보 보호 및 보안**으로 가서 아래쪽의 **그래도 열기**를 누르면 다음부터는 바로 열립니다.
   "손상되었기 때문에 열 수 없습니다"라고 나오면 터미널에서 `xattr -dr com.apple.quarantine /Applications/Strix.app`을 한 번 실행한 뒤 다시 여세요.
4. MKV·AVI 같은 파일을 처음 열면 **범용 코덱 다운로드** 버튼이 나옵니다. 한 번 다운로드하면 다음부터는 바로 재생됩니다.

문제가 있으면 [Issues > 버그 신고](https://github.com/samheuk7/strix/issues/new/choose)로 알려 주세요. Mac 기종과 macOS 버전을 함께 적어 주시면 고치는 데 큰 도움이 됩니다.

소스에서 직접 빌드하려면 아래 [소스에서 빌드](#소스에서-빌드)를 참고하세요.

## 기능 자세히

### 자막 생성 (온디바이스 듀얼 레인 파이프라인)
- **듀얼 레인 병렬 파이프라인 & 프리페치**: 음성 인식(Lane 1)과 번역·후처리(Lane 2)를 병렬 중첩 실행하며, 다음 대기 영상의 오디오 추출·VAD 분석을 백그라운드에서 미리 준비합니다.
- **내장 고속 상주 엔진 & 멀티 모델 캐시**: 공유 라이브러리를 런타임 로드해 청크·배치 간 재로딩을 없애며, 고사양 Mac에서는 최대 2개 모델을 상주 캐싱해 언어 전환 시 스왑 지연을 제거합니다.
- **2단계 스마트 VAD & 타임스탬프 무결성**: 신경망 VAD를 1순위로, 없을 때는 Accelerate(`vDSP`) 국소 적응형 에너지 VAD(60초 슬라이딩 노이즈 바닥 + 무음 경계 분할)를 사용합니다. 모든 인식 창은 원본 타임라인의 연속 구간을 그대로 보존합니다.
- **사전 다중 지점 언어 감지**: 원본 언어가 ‘자동 감지’여도 발화 검증 구간 3곳을 먼저 판별한 뒤 최적 모델을 자동 선택합니다(일본어 영상이면 `Kotoba` 모델 자동 라우팅).
- **콘텐츠 해시 기반 이어하기**: 파일 지문(`qhash`) + 오디오 트랙 + 설정 해시로 원자적 체크포인트를 저장해 앱 종료·잠자기·취소·파일 이동 후에도 이어서 처리합니다.
- **실행 우선순위 · 부가 기능 분리**: `설정 > 부가 기능`에서 부가 기능(광고 장면 자동 자르기, 그래픽카드 Metal GPU 가속, 고속 상주 음성 엔진, 신경망 VAD, 외부 AI API 키, 자막 번역, 확장 영상 재생 `libmpv`)을 원할 때만 켜서 사용할 수 있습니다.
- **작업 목록 원클릭 컨트롤**: `자막 작업` 상단에서 프리셋·GPU·번역 모드를 바로 전환하고, 진행 중 작업 상단 고정·실패 일괄 재시도·완료 항목 바로 재생을 지원합니다.
- **깨진 인식 결과 자동 복구**: GPU 인식 결과가 깨지면 처음부터 CPU로 다시 인식하고, CPU 인식 결과가 깨지면 해당 구간만 한 번 더 인식합니다.
- **불완전한 자막 알림**: 다시 인식해도 음성의 30% 넘게 깨지거나 대사가 없으면 자막을 저장하지 않고 실패로 표시합니다. 일부만 깨졌거나 자막이 거의 비어 있으면 저장하고, 작업 목록에 경고를 표시합니다.
- **GPU 가속 주의 사항**: Intel Mac의 외장 GPU에서는 인식 결과가 깨질 수 있으므로 CPU 사용을 권장합니다. 이전 버전에서 이미 깨진 채로 저장된 자막은 다시 생성해야 합니다.

### 번역
- **문맥 유지 번역**: 앞 6줄(원문+번역)과 뒤 2줄을 함께 보내 말투·호칭이 영상 전체에서 일관됩니다.
- **JSON 스키마 구조화 출력** + 줄 수 검증. 빠진 줄은 한 줄씩 다시 요청합니다.
- **용어집**(`田中 = 다나카`)으로 이름과 고유 용어를 고정합니다.
- **이중 자막**: 번역 + 원문 ASS를 만들고, 플레이어에서 주/보조 자막을 동시에 표시합니다.
- **멀티 자막**: `번역 > 멀티 자막 · 추가 번역 언어`에서 언어를 여러 개 고르면 한 번의 작업으로 `영상.ko.srt`, `영상.en.srt`, `영상.ja.srt`…를 만듭니다. Apple 온디바이스 번역은 사양 프로파일에 따라 여러 언어를 동시에 번역하며(저사양 1 · 기본형 2 · 고사양 최대 3), 언어팩이 없는 언어만 건너뛰고 나머지는 저장합니다.
- 번역 진행분을 저장하므로 중단해도 이어서 합니다.

### 라이브러리 · 플레이어
- **대사 검색**: 모든 자막(AI 생성 + 기존 SRT/SMI)의 대사를 검색하고, 결과를 누르면 그 장면부터 재생합니다. ⇧⌘F
- **파일 이동 추적**: 내용 지문(크기 + 3구간 해시)으로 옮기거나 이름을 바꾼 파일을 다시 연결하고 태그·별점·자막을 유지합니다.
- **폴더 편집**: 사이드바의 폴더를 오른쪽 클릭해 새 폴더 만들기, 이름 바꾸기, 이동, 휴지통으로 이동을 합니다. 디스크의 실제 폴더가 바뀌며 태그·별점·자막·이어보기는 유지됩니다. 영상은 오른쪽 클릭 > `폴더로 이동…`으로 자막 파일과 함께 옮깁니다(같은 디스크 안에서만).
- **사이드바 메인 항목**: 전체 영상, 최근 추가, 이어 보기, 안 본 영상, 자막 없음을 `메인` 제목 옆 버튼에서 하나씩 숨기거나 다시 표시합니다.
- **중복 탐지**: 같은 파일을 찾아 화질이 가장 좋은 것만 남기고, 태그와 별점은 남기는 파일로 합칩니다.
- **호버 미리보기**: 썸네일에 마우스를 올리면 10장면을 훑어보고, 탐색 막대에서도 미리보기가 나옵니다.
- **이어보기, 재생 횟수, 북마크**(장면 썸네일 포함), 별점, 분류가 있는 태그, 메모.
- **자막 편집기**: 대사를 클릭해 이동하고 바로 수정합니다. 싱크 보정(Z/X)을 확정해 저장하고, SRT/VTT/SMI/ASS로 내보냅니다.
- **프라이버시**: Touch ID 잠금, 썸네일 흐리게(⇧⌘B), 다른 앱으로 전환하면 일시정지.
- **CP949 SMI** 등 한국어 자막 인코딩을 자동으로 인식합니다.

## 라이브러리 단축키

| 키 | 동작 | 키 | 동작 |
|---|---|---|---|
| ⌘A | 보이는 영상 전체 선택 | ⌥⌘A / Esc | 선택 해제 |
| ⌘C | 선택 영상 복사 (Finder에 붙여넣기 가능) | ⌥⌘C | 선택 영상 경로 복사 |
| ⌘V | Finder에서 복사한 영상·폴더 가져오기 | ⌘⌫ | 휴지통으로 이동 |
| ← → (⇧) | 격자에서 이전/다음 영상 선택 (추가 선택) | Space / Return | 재생 |

왼쪽 사이드바와 아래쪽 영상 정보는 경계선을 끌어 크기를 바꿀 수 있습니다. 크기는 다음 실행 때도 유지되며, 경계선을 두 번 클릭하면 기본 크기로 돌아갑니다.

검색창 등 글자 입력 중에는 ⌘A/⌘C/⌘V가 일반 텍스트 편집으로 동작합니다.

## 플레이어 단축키

| 키 | 동작 | 키 | 동작 |
|---|---|---|---|
| Space | 재생/일시정지 | ← → | 5초 (⇧ 30초) |
| ↑ ↓ | 볼륨 | 0–9 | 10% 단위 이동 |
| F | 전체화면 | B | 북마크 |
| S / C | 자막 켜기/끄기 | Z / X | 자막 싱크 −/+0.1초 |
| J / K | 이전/다음 대사 | L | A-B 구간 반복 |
| [ ] = | 속도 −/+/초기화 | , . | 프레임 이동 |
| E | 자막 편집·북마크 패널 | M | 음소거 |
| Esc / ⌘[ | 라이브러리로 돌아가기 (전체화면이면 먼저 해제) | | |

영상은 별도 창이 아니라 메인 창 안에서 재생되며, 상단 ‘라이브러리’ 버튼으로 돌아가면 보던 목록·선택 상태가 그대로 유지됩니다.

## 소스에서 빌드

```bash
./install.sh                         # 대화형 설치 (사양 자동 감지 + 프로파일·부가 기능 초기 세팅)
./install.sh --profile low           # 2019 MBP 13"/14" 기본형급 (4코어 · 8GB)
./install.sh --profile standard      # 2019 MBP 16" 기본형급 (6코어 · 16GB)
./install.sh --profile high          # 고사양 (8코어+ · 32GB+)
```

직접 빌드만 실행할 경우:
```bash
./build.sh            # → build/Strix.app (release)
open build/Strix.app  # 첫 실행 시 초기 사양·기능 설정 화면 자동 표시
```

Xcode 프로젝트나 SwiftPM 없이 `swiftc`로 직접 빌드합니다 (Xcode 설치 필요).

음성 인식 엔진(whisper·ggml)과 재생 엔진(libmpv와 FFmpeg 라이브러리)은 `vendor/engines/lib`, `ffmpeg`·`whisper-cli`는 `vendor/engines/bin`에 두면 그곳에서 가져와 앱에 넣습니다(`vendor/`는 git에서 제외). 없으면 `~/lib`·Homebrew에서 찾습니다. Homebrew에 미리 빌드된 파일이 없는 Mac(예: Intel + macOS 26)에서 쓰세요.

빌드 시 앱 실행에 필요한 구성 요소를 `Strix.app` 안에 함께 포장합니다:
`Contents/Frameworks`(음성 인식 엔진·libmpv), `Contents/Resources/bin`(ffmpeg·ffprobe·whisper-cli, 시스템 외 의존이 없는 경우만),
`Contents/Resources/models`(신경망 VAD). 큰 음성 인식 모델까지 넣으려면:

```bash
BUNDLE_MODELS="ggml-large-v3-turbo-q5_0.bin" ./build.sh
```

### 테스트

자막 파싱·저장, 번역용 문장 병합, 음성 인식 후처리, 라이브러리 DB(구조·다시 열기·삭제 연쇄), 대사 검색, 작업 목록 저장 형식처럼 UI와 무관한 로직은 단위 테스트로 검사합니다.

```bash
swift test
```

`Package.swift`는 테스트 전용입니다. 앱 빌드는 계속 `build.sh`가 담당하고, 테스트는 `Sources/App`의 해당 파일만 묶어 실행합니다.
새 파일을 테스트하려면 `Package.swift`의 `coreSources`에 추가하세요. 그 파일은 목록에 있는 파일과 Apple 프레임워크에만 의존해야 합니다.

### 화면 언어

화면은 Mac의 언어를 따라가고, 지원하지 않는 언어에서는 영어로 나옵니다. macOS가 시스템 언어로 제공하는 언어를 지원합니다(한국어 포함 35개 번역, 캐나다 프랑스어 같은 지역 변형은 기본 언어로 표시). Strix만 다른 언어로 쓰려면 `시스템 설정 > 일반 > 언어 및 지역 > 응용 프로그램`에서 Strix의 언어를 고르세요.

- 새 문구는 코드에 `L("한국어 원문")`으로 쓰고, `Resources/<언어>.lproj/Localizable.strings`에 번역을 추가합니다. 끼워 넣는 값은 `{1}`, `{2}`로 적습니다(`L("영상 \(count)개")` → `"영상 {1}개" = "Videos: {1}";`).
- `scripts/check-localization.py`가 빠진 번역과 쓰지 않는 번역을 찾습니다. 빠진 문구는 영어로 표시됩니다.
- 설정의 저장값(`rawValue`)은 한국어 그대로 두고 화면에는 `label`을 씁니다.

push와 pull request마다 GitHub Actions가 앱 빌드와 테스트를 실행합니다.

### 성능 측정

명령 한 줄로 실제 사용 상황의 CPU·메모리를 자동으로 잽니다(약 6분).

```bash
scripts/perf-test.sh                   # 설치된 /Applications/Strix.app
scripts/perf-test.sh build/Strix.app   # 방금 빌드한 앱
```

Strix가 측정 모드(`--perf-test`)로 실행되어 실행 직후 → 라이브러리 대기 → 자막 있는 영상 재생 → 실시간 자막 만들며 재생 → 자막 생성 작업 → 작업 후 대기를 스스로 재현하고, 보고서(`~/Library/Logs/Strix/perf-*.txt`)를 남긴 뒤 종료합니다.
자막 생성 속도만 보려면 `scripts/perf-test.sh --speed build/Strix.app`을 실행합니다. 영상 3분을 잘라 지금 설정·스레드 수·같은 모델의 다른 형식(설치돼 있을 때)·빠름 프리셋으로 각각 처리해 단계별 시간(추출·구간 분석·언어 감지·인식·정밀 보정·정리)과 배속을 비교합니다(10~20분).
라이브러리에서 2분 이상인 영상을 골라 쓰지만 재생 기록·자막 파일·실시간 자막 캐시는 남기지 않고, 소리는 끄며, 측정하는 동안 대기 중인 작업은 잠시 멈춥니다.

### 필요한 구성 요소

| 구성 요소 | 용도 | 설치 |
|---|---|---|
| ffmpeg | 썸네일, 메타데이터, 오디오 추출 | 범용 코덱에 포함. 없으면 macOS 기본 기능(AVFoundation)으로 MP4·MOV 등을 처리 |
| 내장 음성 인식 엔진 | 온디바이스 AI 자막 생성 | `Strix.app` 내 기본 번들 포함 |
| 음성 인식 데이터 | 온디바이스 자막 생성 | 앱 내 1클릭 필수팩 설치 (`~/Library/Application Support/Strix/models`) |
| libmpv | MKV/AVI/WMV/HEVC/AV1 등 모든 형식 바로 재생 | 앱 안 `범용 코덱 다운로드` (`~/Library/Application Support/Strix/Codecs`). 개발용 빌드(`./build.sh`)는 앱 안에 포함, 배포용 빌드(`SLIM=1 ./build.sh release`)는 빼고 만듦 |
| 번역 엔진 (선택) | 자막 번역 | macOS 온디바이스 기본 지원 · `설정 > 부가 기능`에서 외부 AI API 활성화 |

### 구조

```
Sources/App/
  StrixApp.swift      앱 진입점, 메뉴, 잠금
  Localization.swift  화면 언어 선택, 번역 표
  Database.swift      SQLite (WAL, FTS5 trigram 대사 인덱스)
  Library.swift       라이브러리 상태, 스캐너(이동 추적), 북마크, 자막 등록
  Tools.swift         외부 도구 탐색, 프로세스 실행, 프로브, 병렬 호버 프리뷰, 해시
  Whisper/            온디바이스 음성 인식 파이프라인 (Catalog, AudioExtractor, SpeechSegmenter, LanguageDetector, Backend/Session, CheckpointStore, TranscriptPostProcessor, TranscriptQuality, Pipeline)
  Translator.swift    Apple 온디바이스 다국어 번역 / OpenAI 호환 병렬 번역
  Jobs.swift          듀얼 레인 파이프라인 작업 큐 (재생 연동 일시정지, 재시작 후 복구)
  JobQueue+*.swift    작업 실행(자막 생성·광고 자르기·번역)과 동시 작업 수 조절
  JobModels.swift     작업 종류·상태 자료형
  Subtitles.swift     SRT/VTT/SMI/ASS 읽기·쓰기, 환각 필터
  PlayerEngine.swift  libmpv(OpenGL, dlopen) / AVFoundation 엔진
  PlayerModel.swift   재생 상태, 자막 동기화, 호환 모드 변환
  *View.swift         SwiftUI 화면
  Settings/           설정 탭별 화면 (일반·성능·음성 인식·번역·부가 기능·도구)
Resources/*.lproj     화면 언어별 번역
Sources/CShim/        런타임 동적 로드 C 브리지 (없어도 빌드·실행 가능)
```

데이터 위치: `~/Library/Application Support/Strix/` (`STRIX_SUPPORT_DIR` 환경변수로 변경 가능)

## 라이선스 (License)

Strix는 [GNU General Public License v3.0](LICENSE)으로 배포됩니다. 앱에 GPL 라이선스인 libmpv가 함께 포장되기 때문입니다. Copyright (C) 2026 samheuk7

Strix가 사용하거나 연동하는 오픈소스 컴포넌트 및 모델의 라이선스 고지는 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)에 기재되어 있습니다.

## 후원하기 (Support)

Strix가 도움이 되셨다면 아래 링크를 통해 개발을 응원해 주세요. 앱 내 메뉴(`Strix > 개발자 후원하기…`)와 툴바의 하트 버튼에서도 바로 열 수 있습니다.

- [GitHub Sponsors](https://github.com/sponsors/samheuk7)
- [Buy Me a Coffee](https://buymeacoffee.com/sanbeom)
