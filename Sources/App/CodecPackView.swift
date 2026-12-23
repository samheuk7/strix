import SwiftUI

/// Download button / progress / result for the all-format codec pack (used in Settings and in the player).
struct CodecPackInline: View {
    @ObservedObject private var pack = CodecPack.shared
    /// Shown as a button once installed (e.g. reopen the video that couldn't play).
    var onInstalled: (() -> Void)? = nil
    var reopenLabel: String = L("다시 열기")

    var body: some View {
        HStack(spacing: 10) {
            switch pack.state {
            case .notInstalled, .failed:
                if CodecPack.release != nil {
                    Button { pack.install() } label: {
                        Label(L("범용 코덱 다운로드") + (CodecPack.release!.bytes > 0 ? " (\(Fmt.bytes(CodecPack.release!.bytes)))" : ""),
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Text(L("이 Mac용 범용 코덱 묶음이 아직 준비되지 않았습니다.")).font(.caption).foregroundStyle(.secondary)
                }
                if case .failed(let msg) = pack.state {
                    Text(msg).font(.caption).foregroundStyle(.red)
                }
            case .downloading(let p):
                ProgressView(value: p).frame(width: 160)
                Text("\(Int(p * 100))%").monospacedDigit().font(.caption)
                Button(L("취소")) { pack.cancel() }
            case .installing:
                ProgressView().controlSize(.small)
                Text(L("설치 중…")).font(.caption)
            case .installed(let v):
                Label(L("범용 코덱 설치됨") + (v.isEmpty ? "" : " (\(v))"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if let onInstalled {
                    Button(reopenLabel, action: onInstalled).buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// Settings row for the codec pack.
struct CodecPackSettingsRow: View {
    @ObservedObject private var pack = CodecPack.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("범용 코덱 (MKV·AVI·WMV·FLV·HEVC 등)")).font(.headline)
            Text(CodecPack.bundledInApp
                 ? L("이 빌드에는 코덱이 앱 안에 들어 있습니다.")
                 : L("MP4·MOV 같은 기본 형식은 다운로드하지 않아도 재생됩니다. 다른 형식이 필요할 때 한 번만 다운로드하면 됩니다."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                CodecPackInline()
                Spacer()
                if case .installed = pack.state {
                    if pack.updateAvailable { Button(L("업데이트")) { pack.install() } }
                    Button(L("삭제"), role: .destructive) { pack.remove() }
                        .help(L("삭제해도 이미 열린 재생 창은 Strix를 다시 시작할 때까지 계속 재생됩니다"))
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear { pack.refresh() }
    }
}
