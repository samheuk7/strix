import Foundation
import Testing
@testable import StrixCore

@Suite struct AppReleaseTests {
    private func release(_ tag: String) -> AppRelease? { AppRelease(json: Data(#"{"tag_name":"\#(tag)","draft":false}"#.utf8)) }

    @Test func comparesNumbersNotText() {
        #expect(release("v1.10.0")?.isNewer(than: "1.9.3") == true)
        #expect(release("v1.3.0")?.isNewer(than: "1.3") == false)
        #expect(release("v1.3.0")?.isNewer(than: "1.4.0") == false)
        #expect(release("v1.3.1")?.isNewer(than: "1.3") == true)
    }

    @Test func ignoresUnreadableReplies() {
        #expect(release("codecs-3") == nil)
        #expect(AppRelease(json: Data(#"{"message":"Not Found"}"#.utf8)) == nil)
    }
}
