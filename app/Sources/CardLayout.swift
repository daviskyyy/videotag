import AppKit
import SwiftUI

// Shared tag pill style for AppKit cards and SwiftUI chips: one size, padding,
// corner and hover color so the two never drift apart.
enum TagStyle {
    static let fontSize: CGFloat = 12
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 4
    static let cornerRadius: CGFloat = 6
    static let spacing: CGFloat = 4
    static let hoverDuration: TimeInterval = 0.12
    static var font: NSFont { .systemFont(ofSize: fontSize) }
    static let hoverFill = NSColor(srgbRed: 72.0/255, green: 98.0/255, blue: 83.0/255, alpha: 1)
    static let hoverText = NSColor.white
    static var restingFill: NSColor { NSColor.labelColor.withAlphaComponent(0.06) }
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static func attributes(color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }
}

// Pure card geometry: the grid sizes rows and the card places subviews from the
// same numbers, so hit testing, marquee and drag frames always agree.
@MainActor
enum CardLayout {
    static let inset: CGFloat = 7
    static let mediaTop: CGFloat = 9
    static let tagTopOffset: CGFloat = 36   // below the media box and file name
    static let bottomPadding: CGFloat = 5
    static let singleLine: CGFloat = ceil(TagStyle.font.ascender - TagStyle.font.descender + TagStyle.font.leading)
    static var pillHeight: CGFloat { singleLine + TagStyle.verticalPadding*2 }
    private static var naturalWidths: [String: CGFloat] = [:]
    private static var wrappedHeights: [String: CGFloat] = [:]

    static func label(_ tag: String) -> String { "# " + tag }
    static func mediaBox(width: CGFloat) -> NSRect {
        NSRect(x: mediaTop, y: mediaTop, width: max(1, width-mediaTop*2), height: max(1, width-4))
    }
    static func filenameFrame(width: CGFloat) -> NSRect { NSRect(x: inset, y: width+13, width: width-inset*2, height: 18) }

    static func naturalWidth(_ text: String) -> CGFloat {
        if let cached = naturalWidths[text] { return cached }
        let width = ceil((text as NSString).size(withAttributes: [.font: TagStyle.font]).width) + TagStyle.horizontalPadding*2
        if naturalWidths.count > 20_000 { naturalWidths.removeAll() }
        naturalWidths[text] = width; return width
    }
    static func wrappedHeight(_ text: String, width: CGFloat) -> CGFloat {
        let key = "\(Int(width))|" + text
        if let cached = wrappedHeights[key] { return cached }
        let textWidth = max(1, width - TagStyle.horizontalPadding*2)
        let bounds = NSAttributedString(string: text, attributes: TagStyle.attributes(color: .labelColor))
            .boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = max(pillHeight, ceil(bounds.height) + TagStyle.verticalPadding*2)
        if wrappedHeights.count > 20_000 { wrappedHeights.removeAll() }
        wrappedHeights[key] = height; return height
    }

    /// Every tag gets a frame; long tags wrap inside a full-width pill. Frames are
    /// relative to the tag area origin (x = inset, y = 0).
    static func tagFrames(_ tags: [String], width: CGFloat) -> (frames: [NSRect], height: CGFloat) {
        let available = max(20, width - inset*2)
        var frames: [NSRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for tag in tags {
            let text = label(tag)
            let natural = naturalWidth(text)
            let pillWidth = min(natural, available)
            let pillHeight = natural > available ? wrappedHeight(text, width: available) : self.pillHeight
            if x > 0 && x + pillWidth > available {
                y += lineHeight + TagStyle.spacing; x = 0; lineHeight = 0
            }
            frames.append(NSRect(x: inset + x, y: y, width: pillWidth, height: pillHeight))
            x += pillWidth + TagStyle.spacing; lineHeight = max(lineHeight, pillHeight)
        }
        return (frames, frames.isEmpty ? 0 : y + lineHeight)
    }
    static func cardHeight(width: CGFloat, tags: [String]) -> CGFloat {
        width + tagTopOffset + max(pillHeight, tagFrames(tags, width: width).height) + bottomPadding
    }
    static func columns(collectionWidth: CGFloat, cellWidth: CGFloat, spacing: CGFloat, horizontalInsets: CGFloat) -> Int {
        max(1, Int(floor((collectionWidth - horizontalInsets + spacing + 0.001) / (cellWidth + spacing))))
    }
    /// Each item is as tall as the tallest card in its row, so rows stay aligned.
    static func itemHeights(_ tagLists: [[String]], cellWidth: CGFloat, columns: Int) -> [CGFloat] {
        let own = tagLists.map { cardHeight(width: cellWidth, tags: $0) }
        var result = own
        var start = 0
        while start < own.count {
            let end = min(own.count, start + max(1, columns))
            let tallest = own[start..<end].max() ?? 0
            for index in start..<end { result[index] = tallest }
            start = end
        }
        return result
    }
}

extension VideotagPalette {
    static let tagHoverFill = Color(nsColor: TagStyle.hoverFill)
}
