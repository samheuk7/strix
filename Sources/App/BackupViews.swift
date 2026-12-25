import SwiftUI

/// 라이브러리를 백업으로 되돌리는 창
struct BackupRestoreSheet: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [LibraryBackup.Item] = []
    @State private var picked: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("백업에서 되돌리기…").trimmingCharacters(in: CharacterSet(charactersIn: "…. "))).font(.headline)
            Text(L("영상 목록, 태그, 별점, 북마크가 고른 시점으로 돌아갑니다. 영상과 자막 파일은 바뀌지 않으며, 지금 라이브러리도 백업으로 남깁니다. 대기 중인 작업은 취소됩니다."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if loaded && items.isEmpty {
                Text(L("백업이 없습니다")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items, selection: $picked) { item in
                    HStack {
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Text(L("영상 \(item.videos)개")).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button(L("취소")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("종료하고 되돌리기")) {
                    if let picked { app.restoreOnNextLaunch(picked) }
                }
                .disabled(picked == nil)
            }
            Text(L("Strix를 다시 열면 되돌아갑니다")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 440, height: 360)
        .task {
            let folder = AppPaths.backups.path
            items = await Task.detached { LibraryBackup.list(in: folder) }.value
            loaded = true
        }
    }
}
