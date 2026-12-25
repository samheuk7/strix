import Foundation

/// GitHub에 올라온 최신 버전 정보
struct AppRelease: Equatable {
    static let api = URL(string: "https://api.github.com/repos/samheuk7/strix/releases/latest")!
    static let page = URL(string: "https://github.com/samheuk7/strix/releases/latest")!

    var version: String

    init?(json: Data) {
        struct Reply: Decodable { var tag_name: String }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: json) else { return nil }
        let version = reply.tag_name.hasPrefix("v") ? String(reply.tag_name.dropFirst()) : reply.tag_name
        guard Self.numbers(version) != nil else { return nil }
        self.version = version
    }

    func isNewer(than current: String) -> Bool {
        guard var mine = Self.numbers(current), var theirs = Self.numbers(version) else { return false }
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
