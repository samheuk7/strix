import Foundation

/// 영상 정보 영역에 놓는 항목
enum InspectorSection: String, CaseIterable {
    case overview, subtitles, tags, bookmarks, memo

    /// 칸을 합칠 때 쓰는 대략의 크기
    fileprivate var weight: Int { self == .overview || self == .subtitles ? 3 : 1 }
}

/// 영상 정보 항목의 순서와 표시 여부. UserDefaults에는 "overview,-tags,…"처럼 저장합니다 (앞의 -는 뺀 항목).
struct InspectorLayout: Equatable, RawRepresentable {
    static let key = "inspectorLayout"
    static let standard = InspectorLayout()

    private(set) var order = InspectorSection.allCases
    private(set) var hidden: Set<InspectorSection> = []

    init() {}

    init?(rawValue: String) {
        var order: [InspectorSection] = [], hidden: Set<InspectorSection> = []
        for item in rawValue.split(separator: ",") {
            let isHidden = item.hasPrefix("-")
            guard let section = InspectorSection(rawValue: String(isHidden ? item.dropFirst() : item)), !order.contains(section) else { continue }
            order.append(section)
            if isHidden { hidden.insert(section) }
        }
        // 저장된 값에 없는 항목은 끝에 보이게 둡니다
        order += InspectorSection.allCases.filter { !order.contains($0) }
        if hidden.count == order.count { hidden = [] }
        self.order = order
        self.hidden = hidden
    }

    var rawValue: String { order.map { (hidden.contains($0) ? "-" : "") + $0.rawValue }.joined(separator: ",") }

    var visible: [InspectorSection] { order.filter { !hidden.contains($0) } }

    /// 마지막으로 남은 항목은 뺄 수 없습니다
    func canHide(_ section: InspectorSection) -> Bool { visible != [section] }

    mutating func setShown(_ section: InspectorSection, _ shown: Bool) {
        if shown { hidden.remove(section) } else if canHide(section) { hidden.insert(section) }
    }

    func canMove(_ section: InspectorSection, by step: Int) -> Bool {
        order.firstIndex(of: section).map { order.indices.contains($0 + step) } ?? false
    }

    mutating func move(_ section: InspectorSection, by step: Int) {
        guard canMove(section, by: step), let i = order.firstIndex(of: section) else { return }
        order.swapAt(i, i + step)
    }

    /// 순서를 지키면서 최대 `limit`칸으로 나눕니다. 영상 정보와 자막은 한 칸씩, 이어진 작은 항목은 한 칸에 모읍니다.
    func columns(limit: Int, hasBookmarks: Bool) -> [[InspectorSection]] {
        let shown = visible.filter { $0 != .bookmarks || hasBookmarks }
        guard !shown.isEmpty else { return [visible] }
        var result: [[InspectorSection]] = []
        for section in shown {
            if section.weight == 1, let last = result.last, last.allSatisfy({ $0.weight == 1 }) {
                result[result.count - 1].append(section)
            } else {
                result.append([section])
            }
        }
        func weight(_ i: Int) -> Int { (result[i] + result[i + 1]).reduce(0) { $0 + $1.weight } }
        while result.count > max(1, limit) {
            // 합쳤을 때 가장 작은 이웃 두 칸 (같으면 뒤쪽)
            let i = (0..<result.count - 1).reversed().min { weight($0) < weight($1) } ?? 0
            result[i] += result.remove(at: i + 1)
        }
        return result
    }

    /// 칸 폭을 저장할 때 쓰는 대표 항목. 태그·북마크·메모만 있는 칸은 tags입니다.
    static func kind(of column: [InspectorSection]) -> InspectorSection { column.first { $0.weight > 1 } ?? .tags }

    static func widthKey(_ kind: InspectorSection) -> String { "inspectorWidth.\(kind.rawValue)" }

    /// 마지막 칸을 뺀 각 칸의 크기 규칙과 폭. 마지막 칸은 남는 폭을 씁니다.
    /// `saved`는 끌어서 정한 폭(없으면 기본 폭), `total`은 여백과 경계선을 뺀 전체 폭입니다.
    static func panes(of columns: [[InspectorSection]], saved: [InspectorSection: CGFloat], in total: CGFloat) -> [(size: PaneSize, width: CGFloat)] {
        let minimums = columns.map { $0.map { $0 == .overview ? 230 : ($0 == .subtitles ? 180 : 140) }.max() ?? 140 as CGFloat }
        var remaining = total
        return columns.indices.dropLast().map { i in
            let kind = kind(of: columns[i])
            let standard: CGFloat
            switch kind {
            case .overview: standard = columns.count > 2 ? 356 : min(356, total / 2)   // 356: 재생 버튼 세 개가 썸네일 옆에 들어가는 폭
            case .subtitles:                                                           // 260: 자막 목록이 딱 들어가는 폭
                let overviewFollows = columns[(i + 1)...].contains { $0.contains(.overview) }
                standard = min(400, max(260, remaining - 260 - (overviewFollows ? 356 : 0)))
            default: standard = 180
            }
            let room = remaining - minimums[(i + 1)...].reduce(0, +)
            let size = PaneSize(key: widthKey(kind), standard: standard, minimum: minimums[i], reserved: total - room)
            let width = size.fitted(saved[kind] ?? standard, in: total)
            remaining -= width
            return (size, width)
        }
    }
}
