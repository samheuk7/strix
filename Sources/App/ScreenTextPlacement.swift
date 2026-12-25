import Foundation
import CoreGraphics

/// Where a translation goes so that it covers the text it translates. All rectangles have their origin top-left.
enum ScreenTextPlacement {
    /// Where an aspect-fit picture of `video` shape sits inside `container` (the rest is black bars).
    static func pictureRect(in container: CGSize, video: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / video.width, container.height / video.height)
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// A box found in the picture (0…1), in the coordinates of the view that shows the picture.
    static func box(_ rect: CGRect, in picture: CGRect) -> CGRect {
        CGRect(x: picture.minX + rect.minX * picture.width, y: picture.minY + rect.minY * picture.height,
               width: rect.width * picture.width, height: rect.height * picture.height)
    }

    /// About the size of the original letters. A box much taller than wide is vertical writing: its width is the letter size.
    static func fontSize(for box: CGRect) -> CGFloat {
        let letter = box.height > box.width * 1.5 ? box.width : box.height
        return max(11, min(64, letter * 0.75))
    }

    /// The label's frame: at least as big as the original text, on the same centre, and never outside the picture.
    static func frame(for box: CGRect, label: CGSize, in picture: CGRect) -> CGRect {
        let width = min(picture.width, max(box.width, label.width))
        let height = min(picture.height, max(box.height, label.height))
        return CGRect(x: max(picture.minX, min(picture.maxX - width, box.midX - width / 2)),
                      y: max(picture.minY, min(picture.maxY - height, box.midY - height / 2)),
                      width: width, height: height)
    }
}
