import Foundation
import Testing
@testable import StrixCore

@Suite struct AppReleaseTests {
    private func release(_ tag: String) -> AppRelease? { AppRelease(json: Data(#"[{"tag_name":"\#(tag)","draft":false}]"#.utf8)) }

    @Test func comparesNumbersNotText() {
        #expect(release("v1.10.0")?.isNewer(than: "1.9.3") == true)
        #expect(release("v1.3.0")?.isNewer(than: "1.3") == false)
        #expect(release("v1.3.0")?.isNewer(than: "1.4.0") == false)
        #expect(release("v1.3.1")?.isNewer(than: "1.3") == true)
    }

    @Test func picksTheHighestPublishedBeta() {
        let json = #"[{"tag_name":"engines-x86_64","draft":false,"prerelease":true},{"tag_name":"v1.5.0","draft":true,"prerelease":true},{"tag_name":"v1.3.1","draft":false,"prerelease":true},{"tag_name":"v1.4.0","draft":false,"prerelease":true}]"#
        #expect(AppRelease(json: Data(json.utf8))?.version == "1.4.0")
        #expect(AppRelease(json: Data("[]".utf8)) == nil)
    }

    @Test func ignoresUnreadableReplies() {
        #expect(release("codecs-3") == nil)
        #expect(AppRelease(json: Data(#"{"message":"Not Found"}"#.utf8)) == nil)
    }
}
