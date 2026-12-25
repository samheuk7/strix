import Foundation

/// GitHub에 올라온 최신 버전 정보
struct AppRelease: Equatable {
    // 베타(prerelease)로 올린 버전은 releases/latest에 나오지 않으므로 목록에서 가장 높은 버전을 고름
    static let api = URL(string: "https://api.github.com/repos/samheuk7/strix/releases?per_page=30")!
    static let page = URL(string: "https://github.com/samheuk7/strix/releases")!

    var version: String

    init?(json: Data) {
        struct Reply: Decodable { var tag_name: String; var draft: Bool }
        guard let replies = try? JSONDecoder().decode([Reply].self, from: json) else { return nil }
        // 앱 버전이 아닌 배포(engines-x86_64 등)는 뺌
        let versions = replies.filter { !$0.draft && $0.tag_name.hasPrefix("v") }
            .map { String($0.tag_name.dropFirst()) }.filter { Self.numbers($0) != nil }
        guard var best = versions.first else { return nil }
        for v in versions where Self.isNewer(v, than: best) { best = v }
        version = best
    }

    func isNewer(than current: String) -> Bool { Self.isNewer(version, than: current) }

    private static func isNewer(_ version: String, than current: String) -> Bool {
        guard var mine = numbers(current), var theirs = numbers(version) else { return false }
        while mine.count < theirs.count { mine.append(0) }
        while theirs.count < mine.count { theirs.append(0) }
        return mine.lexicographicallyPrecedes(theirs)
    }

    /// "1.10.2" → [1, 10, 2]. 숫자와 점이 아닌 것이 섞여 있으면 nil
    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return parts.contains(nil) ? nil : parts.compactMap { $0 }
    }
}
