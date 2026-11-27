import Foundation

/// A marked range of a parent video (schema=3 `segments`). It never owns a media
/// file of its own; 剪映 gets a long-lived exported copy via `segment_exports`.
struct Segment: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let assetID: String
    var start: Double
    var end: Double
    var label: String?
    var source: String
    var createdAt: Double
    var tags: [String]
    var duration: Double { end - start }
    var rangeText: String { Self.clock(start) + "–" + Self.clock(end) }
    var title: String { label ?? "片段 " + rangeText }
    static func clock(_ seconds: Double) -> String {
        let value = max(0, seconds)
        let minutes = Int(value) / 60
        let rest = value - Double(minutes * 60)
        return String(format: "%d:%04.1f", minutes, rest)
    }
    static func shortDuration(_ seconds: Double) -> String {
        if seconds < 60 { return String(format: seconds < 10 ? "%.1f秒" : "%.0f秒", seconds) }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
    var ref: SegmentRef { SegmentRef(id: id, assetID: assetID, start: start, end: end, label: label) }
}

struct SegmentRef: Hashable, Sendable {
    let id: String
    let assetID: String
    let start: Double
    let end: Double
    let label: String?
}

struct StoredSuggestion: Codable, Equatable, Sendable {
    let id: String
    var start: Double?
    var end: Double?
    var tags: String
    var description: String?
    var status: String
    var createdAt: Double
}

struct StoredText: Codable, Equatable, Sendable {
    let assetID: String
    var segmentID: String?
    var start: Double?
    var end: Double?
    var kind: String
    var text: String
    var source: String?
    var createdAt: Double
}

extension LibraryQuery {
    /// Same rule as agent/videotag_core.py: a segment shows up on its own only when
    /// its own tags or name hit at least one condition; the parent's tags only fill
    /// the remaining conditions. Type「片段」lists every segment that passes.
    func matchesSegment(_ segment: Segment, parent: MediaRecord, availability state: FileAvailability, sectionTag: String?) -> Bool {
        if kind == "视频" || kind == "图片" { return false }
        if let limit = maximumDuration, segment.duration > limit { return false }
        if availability != "全部", availability != state.rawValue { return false }
        let combined = Array(Set(segment.tags + parent.tags))
        var ownHit = false
        if let sectionTag {
            guard combined.contains(where: { TagPath.includes(sectionTag, $0) }) else { return false }
            if segment.tags.contains(where: { TagPath.includes(sectionTag, $0) }) { ownHit = true }
        }
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            let own = ((segment.label ?? "") + " " + segment.tags.joined(separator: " "))
            let all = own + " " + URL(fileURLWithPath: parent.path).lastPathComponent + " " + parent.tags.joined(separator: " ")
            guard all.localizedStandardContains(needle) else { return false }
            if own.localizedStandardContains(needle) { ownHit = true }
        }
        let hits = tags.map { want in combined.contains { TagPath.includes(want, $0) } }
        switch combination {
        case .all: guard hits.allSatisfy({ $0 }) else { return false }
        case .any: guard hits.isEmpty || hits.contains(true) else { return false }
        case .exclude: guard !hits.contains(true) else { return false }
        }
        if combination != .exclude, tags.contains(where: { want in segment.tags.contains { TagPath.includes(want, $0) } }) { ownHit = true }
        return ownHit || kind == "片段"
    }
}
