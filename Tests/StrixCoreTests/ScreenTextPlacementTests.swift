import Foundation
import CoreGraphics
import Testing
@testable import StrixCore

@Suite struct ScreenTextPlacementTests {
    private let picture = CGRect(x: 100, y: 0, width: 800, height: 450)

    @Test func shortTranslationCoversTheOriginalOnTheSameCentre() {
        let box = CGRect(x: 300, y: 100, width: 400, height: 40)
        #expect(ScreenTextPlacement.frame(for: box, label: CGSize(width: 120, height: 36), in: picture) == box)
    }

    @Test func longTranslationGrowsEvenlyToBothSides() {
        let box = CGRect(x: 400, y: 100, width: 100, height: 40)
        let f = ScreenTextPlacement.frame(for: box, label: CGSize(width: 300, height: 40), in: picture)
        #expect(f == CGRect(x: 300, y: 100, width: 300, height: 40))
    }

    @Test func labelStaysInsideThePicture() {
        let left = CGRect(x: 110, y: 5, width: 50, height: 20)
        #expect(ScreenTextPlacement.frame(for: left, label: CGSize(width: 300, height: 60), in: picture).origin == CGPoint(x: 100, y: 0))
        let right = CGRect(x: 840, y: 425, width: 50, height: 20)
        let f = ScreenTextPlacement.frame(for: right, label: CGSize(width: 300, height: 60), in: picture)
        #expect(f.maxX == 900 && f.maxY == 450)
        #expect(ScreenTextPlacement.frame(for: left, label: CGSize(width: 2000, height: 60), in: picture).width == 800)
    }

    @Test func pictureSitsBetweenBlackBars() {
        // An upright picture in a wide window: bars left and right.
        let p = ScreenTextPlacement.pictureRect(in: CGSize(width: 1600, height: 900), video: CGSize(width: 1080, height: 1920))
        #expect(p == CGRect(x: 546.875, y: 0, width: 506.25, height: 900))
        #expect(ScreenTextPlacement.box(CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.1), in: p).minX == 800)
        #expect(ScreenTextPlacement.pictureRect(in: CGSize(width: 10, height: 10), video: .zero) == CGRect(x: 0, y: 0, width: 10, height: 10))
    }

    @Test func verticalWritingUsesTheColumnWidth() {
        #expect(ScreenTextPlacement.fontSize(for: CGRect(x: 0, y: 0, width: 40, height: 300)) == 30)
        #expect(ScreenTextPlacement.fontSize(for: CGRect(x: 0, y: 0, width: 300, height: 40)) == 30)
        #expect(ScreenTextPlacement.fontSize(for: CGRect(x: 0, y: 0, width: 300, height: 8)) == 11)
    }
}
