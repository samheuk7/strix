import Foundation

/// 메인 창 안에서 경계선을 끌어 크기를 바꾸는 영역(왼쪽 사이드바 · 아래쪽 영상 정보)의 크기 규칙입니다.
/// 끌어서 정한 크기는 UserDefaults에 저장해 다음 실행 때 그대로 씁니다.
struct PaneSize: Equatable {
    let key: String
    let standard: CGFloat
    let minimum: CGFloat
    /// 맞은편 영상 목록에 항상 남겨 둘 크기
    let reserved: CGFloat

    static let sidebar = PaneSize(key: "sidebarWidth", standard: 210, minimum: 140, reserved: 440)   // 목록 위 검색·정렬·썸네일 크기 줄이 들어가는 폭
    static let videoInfo = PaneSize(key: "videoInfoHeight", standard: 230, minimum: 90, reserved: 160)

    /// 허용 범위 안으로 맞춥니다. 창 크기를 아직 모르면(0) 최소값만 적용합니다.
    func fitted(_ length: CGFloat, in total: CGFloat) -> CGFloat {
        let lower = max(length, minimum)
        guard total > 0 else { return lower }
        return min(lower, max(minimum, total - reserved))
    }

    func load(from defaults: UserDefaults = .standard) -> CGFloat {
        let saved = defaults.double(forKey: key)
        return saved.isFinite && saved > 0 ? max(minimum, CGFloat(saved)) : standard
    }

    func save(_ length: CGFloat, to defaults: UserDefaults = .standard) {
        defaults.set(Double(length), forKey: key)
    }
}
