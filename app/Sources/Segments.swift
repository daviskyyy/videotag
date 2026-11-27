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
    func relevanceScore(for segment: Segment, parent: MediaRecord, availability state: FileAvailability, sectionTag: String?) -> Double? {
        if kind == "视频" || kind == "图片" { return nil }
        if let wantOrientation = orientation, parent.orientation != wantOrientation { return nil }
        if let limit = maximumDuration, segment.duration > limit { return nil }
        if availability != "全部", availability != state.rawValue { return nil }
        let combined = Array(Set(segment.tags + parent.tags))
        var ownHit = false
        if let sectionTag {
            guard combined.contains(where: { TagPath.includes(sectionTag, $0) }) else { return nil }
            if segment.tags.contains(where: { TagPath.includes(sectionTag, $0) }) { ownHit = true }
        }
        let hits = tags.map { want in combined.contains { TagPath.includes(want, $0) } }
        switch combination {
        case .all: guard hits.allSatisfy({ $0 }) else { return nil }
        case .any: guard hits.isEmpty || hits.contains(true) else { return nil }
        case .exclude: guard !hits.contains(true) else { return nil }
        }
        if combination != .exclude, tags.contains(where: { want in segment.tags.contains { TagPath.includes(want, $0) } }) { ownHit = true }

        var score = 0.0
        let words = tokens
        if words.isEmpty {
            score = 1.0
        } else {
            let label = (segment.label ?? "").lowercased()
            let ownTags = segment.tags.map { $0.lowercased() }
            let allTags = combined.map { $0.lowercased() }
            let name = URL(fileURLWithPath: parent.path).lastPathComponent.lowercased()
            for word in words {
                let needle = word.lowercased()
                var best = 0.0
                for low in allTags {
                    let leaf = low.split(separator: "/").last.map(String.init) ?? low
                    if leaf == needle { best = max(best, 4.0) }
                    else if low.contains(needle) { best = max(best, 3.0) }
                }
                if !label.isEmpty && label.contains(needle) { best = max(best, 3.0); ownHit = true }
                if ownTags.contains(where: { $0.contains(needle) }) { ownHit = true }
                if best < 2.0 && name.contains(needle) { best = 2.0 }
                guard best > 0 else { return nil }
                score += best
            }
        }
        guard ownHit || kind == "片段" else { return nil }
        if combination != .exclude {
            for want in tags {
                if segment.tags.contains(want) { score += 3.0 }
                else if segment.tags.contains(where: { TagPath.includes(want, $0) }) { score += 2.0 }
                else if parent.tags.contains(where: { TagPath.includes(want, $0) }) { score += 1.0 }
            }
        }
        return score
    }

    func matchesSegment(_ segment: Segment, parent: MediaRecord, availability state: FileAvailability, sectionTag: String?) -> Bool {
        relevanceScore(for: segment, parent: parent, availability: state, sectionTag: sectionTag) != nil
    }
}
