import Foundation

// Written by scripts/make-codec-pack.sh — the codec pack published for each Mac type.
// An empty sha256 means no pack is published for that type yet (the download button stays off).
enum CodecPackManifest {
    static let releases: [String: CodecPackRelease] = [
        "x86_64": CodecPackRelease(
            version: "",
            url: URL(string: "https://github.com/samheuk7/strix/releases/download/codecs/strix-codecs-x86_64.zip")!,
            sha256: "",
            bytes: 0
        ),
        "arm64": CodecPackRelease(
            version: "",
            url: URL(string: "https://github.com/samheuk7/strix/releases/download/codecs/strix-codecs-arm64.zip")!,
            sha256: "",
            bytes: 0
        ),
    ]
}
