import SwiftUI
import AppKit

/// Developer sponsorship & support sheet (GitHub Sponsors + Buy Me a Coffee).
struct SupportView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLabel: String?

    private var githubURL: URL? {
        let trimmed = settings.sponsorGitHubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(string: trimmed)
    }

    private var coffeeURL: URL? {
        let trimmed = settings.sponsorCoffeeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(string: trimmed)
    }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 60, height: 60)
                Image(systemName: "heart.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.white)
            }
            .padding(.top, 4)

            VStack(spacing: 6) {
                Text(L("Strix 개발 후원하기")).font(.title2.bold())
                Text(L("Strix는 온디바이스 우선 무료 macOS 앱입니다.\n유용하게 사용하셨다면 지속적인 업데이트와 유지보수를 응원해 주세요."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                if let url = githubURL {
                    sponsorButton(
                        title: L("GitHub Sponsors로 후원하기"),
                        subtitle: url.absoluteString,
                        icon: "star.circle.fill",
                        tint: .pink,
                        url: url
                    )
                }
                if let url = coffeeURL {
                    sponsorButton(
                        title: L("Buy Me a Coffee로 커피 한 잔 후원하기"),
                        subtitle: url.absoluteString,
                        icon: "cup.and.saucer.fill",
                        tint: .orange,
                        url: url
                    )
                }
                if githubURL == nil && coffeeURL == nil {
                    Text(L("후원 링크가 설정되지 않았습니다. 설정 > 일반 > 후원에서 주소를 입력하세요."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if let copiedLabel {
                Text(L("\(copiedLabel) 주소가 클립보드에 복사되었습니다."))
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Divider()

            HStack {
                Text(L("링크 변경: 설정 > 일반 > 후원"))
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button(L("닫기")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(minWidth: 400, idealWidth: 460, maxWidth: 560)
    }

    private func sponsorButton(title: String, subtitle: String, icon: String, tint: Color, url: URL) -> some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.title2)
                        .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.body.bold()).foregroundStyle(.primary)
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.30), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                copiedLabel = title
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .help(L("후원 주소 복사"))
            .buttonStyle(.borderless)
            .accessibilityLabel(L("\(title) 주소 복사"))
        }
    }
}
