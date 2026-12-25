import Foundation
import Testing
@testable import StrixCore

struct InspectorLayoutTests {
    @Test func standardMatchesTheThreeColumns() {
        let layout = InspectorLayout.standard
        #expect(layout.columns(limit: 3, hasBookmarks: true) == [[.overview], [.subtitles], [.tags, .bookmarks, .memo]])
        #expect(layout.columns(limit: 3, hasBookmarks: false) == [[.overview], [.subtitles], [.tags, .memo]])
        #expect(layout.columns(limit: 2, hasBookmarks: false) == [[.overview], [.subtitles, .tags, .memo]])
        #expect(layout.columns(limit: 1, hasBookmarks: true) == [InspectorSection.allCases])
    }

    @Test func savesOrderAndHiddenItems() {
        var layout = InspectorLayout.standard
        layout.move(.bookmarks, by: -1)
        layout.setShown(.memo, false)
        #expect(layout.rawValue == "overview,subtitles,bookmarks,tags,-memo")
        #expect(InspectorLayout(rawValue: layout.rawValue) == layout)
        layout.setShown(.memo, true)
        #expect(layout.visible == [.overview, .subtitles, .bookmarks, .tags, .memo])
    }

    @Test func brokenSavedValueIsRepaired() {
        #expect(InspectorLayout(rawValue: "") == .standard)
        #expect(InspectorLayout(rawValue: "memo,unknown,memo")?.order == [.memo, .overview, .subtitles, .tags, .bookmarks])
        #expect(InspectorLayout(rawValue: "-overview,-subtitles,-tags,-bookmarks,-memo")?.hidden.isEmpty == true)
    }

    @Test func movingStopsAtTheEnds() {
        var layout = InspectorLayout.standard
        layout.move(.overview, by: -1)
        layout.move(.memo, by: 1)
        #expect(layout == .standard)
    }

    @Test func lastItemCannotBeHidden() {
        var layout = InspectorLayout.standard
        for section in InspectorSection.allCases { layout.setShown(section, false) }
        #expect(layout.visible == [.memo])
    }

    @Test func onlyBookmarksStillShowsItsColumn() {
        var layout = InspectorLayout.standard
        for section in InspectorSection.allCases where section != .bookmarks { layout.setShown(section, false) }
        #expect(layout.columns(limit: 3, hasBookmarks: false) == [[.bookmarks]])
    }

    @Test func scatteredItemsFitInThreeColumnsInOrder() {
        let layout = InspectorLayout(rawValue: "tags,overview,bookmarks,subtitles,memo")!
        let columns = layout.columns(limit: 3, hasBookmarks: true)
        #expect(columns.count == 3)
        #expect(columns.flatMap { $0 } == layout.order)
    }

    private let three: [[InspectorSection]] = [[.overview], [.subtitles], [.tags, .memo]]

    @Test func standardWidthsGiveTheRestToTags() {
        #expect(InspectorLayout.panes(of: three, saved: [:], in: 803).map(\.width) == [356, 260])
        #expect(InspectorLayout.panes(of: three, saved: [:], in: 1134).map(\.width) == [356, 400])
        #expect(InspectorLayout.panes(of: [[.overview], [.subtitles, .tags]], saved: [:], in: 555).map(\.width) == [277.5])
        #expect(InspectorLayout.panes(of: [[.subtitles], [.overview], [.memo]], saved: [:], in: 815).map(\.width) == [260, 356])
        #expect(InspectorLayout.panes(of: [InspectorSection.allCases], saved: [:], in: 376).isEmpty)
    }

    @Test func draggedWidthsAreKeptInsideTheWindow() {
        #expect(InspectorLayout.panes(of: three, saved: [.overview: 300, .subtitles: 320], in: 803).map(\.width) == [300, 320])
        #expect(InspectorLayout.panes(of: three, saved: [.overview: 5000, .subtitles: 5000], in: 803).map(\.width) == [483, 180])
        #expect(InspectorLayout.panes(of: three, saved: [.overview: 1, .subtitles: 1], in: 803).map(\.width) == [230, 180])
    }

    @Test func everyArrangementFits() {
        for total in [734, 803, 1134] as [CGFloat] {
            for raw in ["", "tags,overview,subtitles,bookmarks,memo", "subtitles,overview,-tags,-bookmarks,memo", "tags,overview,bookmarks,-subtitles,memo"] {
                let columns = InspectorLayout(rawValue: raw)!.columns(limit: 3, hasBookmarks: true)
                let widths = InspectorLayout.panes(of: columns, saved: [.overview: 900, .tags: 900], in: total).map(\.width)
                #expect(widths.count == columns.count - 1)
                #expect(total - widths.reduce(0, +) >= 140)
            }
        }
    }
}
