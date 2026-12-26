# Third-Party Open Source Licenses

Strix 자체는 [GNU General Public License v3.0](LICENSE)으로 배포됩니다.

Strix는 아래와 같은 오픈소스 소프트웨어와 모델을 활용하거나 선택적으로 연동합니다. 본 문서는 GitHub 저장소와 빌드된 앱(`Strix.app/Contents/Resources/Licenses`)에서의 오픈소스 라이선스 고지용으로 제공됩니다.

| 프로젝트 / 모델 | 용도 | 라이선스 | 출처 |
|---|---|---|---|
| **whisper.cpp / ggml** (`libwhisper`, `libggml*`, `whisper-cli`) | 온디바이스 음성 인식 런타임 엔진 (`Strix.app` 내장 번들) | MIT License | https://github.com/ggml-org/whisper.cpp |
| **OpenAI Whisper Models** (`large-v3-turbo`, `large-v3`, `small`) | 다국어 음성 인식 모델 가중치 (사용자 선택 다운로드) | MIT License | https://github.com/openai/whisper |
| **Kotoba-Whisper v2.0** (`kotoba-tech/kotoba-whisper-v2.0-ggml`) | 일본어 특화 음성 인식 모델 가중치 (사용자 선택 다운로드) | MIT License | https://huggingface.co/kotoba-tech/kotoba-whisper-v2.0-ggml |
| **Silero VAD** (`ggml-silero-v5.1.2.bin`) | 신경망 음성 구간 감지 모델 (사용자 선택 다운로드) | MIT License | https://github.com/snakers4/silero-vad |
| **SQLite** | 로컬 라이브러리 및 FTS5 대사 검색 데이터베이스 (macOS 시스템 라이브러리) | Public Domain | https://www.sqlite.org |
| **FFmpeg** (`ffmpeg`, `ffprobe`, libav* 라이브러리) | 썸네일·메타데이터·오디오 추출, libmpv 코덱 (빌드 환경에 따라 `Strix.app` 내장 번들) | LGPL v2.1+ / GPL v2+ | https://ffmpeg.org |
| **mpv / libmpv** 및 의존 라이브러리 | 모든 형식 영상 재생 엔진 (`Strix.app` 내장 번들) | GPL v2+ / LGPL v2.1+ | https://mpv.io |

---

## MIT License (whisper.cpp / ggml / Whisper / Kotoba / Silero VAD)

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

- `whisper.cpp` & `ggml`: Copyright (c) The ggml authors
- `Whisper`: Copyright (c) 2022 OpenAI
- `Kotoba-Whisper v2.0`: Copyright (c) Kotoba Technologies
- `Silero VAD`: Copyright (c) 2020-present Silero Team

## Bundled GPL / LGPL Components

배포용 `Strix.app`(`SLIM=1 ./build.sh release`)에는 libmpv·FFmpeg가 들어 있지 않습니다. 이 구성 요소는 사용자가 앱 안 `범용 코덱 다운로드`로 다운로드하는 **범용 코덱 묶음**(`strix-codecs-<arch>.zip`, GitHub Releases의 `codecs-<버전>` 태그)에 들어 있고, `~/Library/Application Support/Strix/Codecs`에 설치됩니다. 묶음 안의 `licenses/`에 GPL·LGPL 전문과 이 문서, `SOURCES.txt`(포함된 mpv·FFmpeg 버전과 소스 받는 곳)가 함께 들어 있습니다.

범용 코덱 묶음의 FFmpeg는 공식 소스를 `scripts/make-ffmpeg.sh`로 빌드한 것입니다. 재생에 필요한 디코더는 모두 들어 있지만, H.264·HEVC·AAC 같은 특허 형식의 인코더(x264, x265 등)는 들어 있지 않습니다. 영상을 저장할 때 H.264와 AAC 인코딩은 macOS에 내장된 VideoToolbox와 AudioToolbox가 합니다.

개발용 빌드(`./build.sh`, `SLIM` 없이)는 빌드하는 Mac에 설치된 아래 구성 요소를 `Strix.app` 안에 함께 포장합니다.

- **libmpv**와 그 의존 동적 라이브러리(FFmpeg `libav*` 코덱 라이브러리 등): `Strix.app/Contents/Frameworks`. Homebrew 또는 IINA에 포함된 libmpv를 가져오며, 이 빌드들은 보통 GPL 구성으로 빌드되므로 GPL v2+ 조건을 따르는 것으로 보고 고지합니다.
- **ffmpeg / ffprobe**: Homebrew ffmpeg가 있으면 libmpv와 같은 FFmpeg 라이브러리를 쓰는 실행 파일로, 없으면 시스템 외 의존이 없는 정적 실행 파일(예: evermeet.cx의 GPL 구성 빌드)로 `Strix.app/Contents/Resources/bin`에 포장합니다. 정적 빌드는 x264·x265 등 GPL 라이브러리를 포함하므로 GPL 조건을 따릅니다.
- **whisper-cli** (MIT): 시스템 외 라이브러리 의존이 없을 때 같은 위치에 포장합니다.

GPL·LGPL 전문은 [licenses/GPL-2.0.txt](licenses/GPL-2.0.txt), [licenses/LGPL-2.1.txt](licenses/LGPL-2.1.txt)에 있으며, 빌드 시 `Strix.app/Contents/Resources/Licenses`에 함께 복사됩니다.

빌드된 `Strix.app`이나 범용 코덱 묶음을 다른 사람에게 배포할 때는 GPL 조건에 따라 포함된 mpv·FFmpeg의 해당 버전 소스 코드도 함께 제공하거나 받을 수 있는 방법을 안내해야 합니다. 범용 코덱 묶음은 `SOURCES.txt`에 포함된 버전과 소스 주소를 적어 두며, 소스는 각 프로젝트 공식 사이트(https://mpv.io, https://ffmpeg.org, https://github.com/mpv-player/mpv/releases, https://ffmpeg.org/releases/)에서 받을 수 있습니다. 소스를 받기 어려운 경우 [Issues](https://github.com/samheuk7/strix/issues)로 요청하면 해당 버전 소스를 제공합니다.
