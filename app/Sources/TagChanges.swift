import Foundation

enum TagEditScope: Equatable {
    case library
    case assets(Set<String>)
}

struct TagEditRequest: Identifiable, Equatable {
    let id = UUID()
    let source: String
    let scope: TagEditScope
}

struct TagChangePlan: Equatable {
    let request: TagEditRequest
    let target: String
    let catalogMapping: [String: String]
    let liveTags: [String: [String]]
    let removedTags: [String: [String]]
    let collisions: Set<String>
    var liveSegmentTags: [String: [String]] = [:]
    var isNoOp: Bool { request.source == target }
    var isGlobal: Bool { request.scope == .library }
    var requiresMerge: Bool { isGlobal && !collisions.isEmpty }
    var affectedCount: Int { liveTags.count + liveSegmentTags.count }
    var affectedSegmentCount: Int { liveSegmentTags.count }
    var duplicateCount: Int { (Array(liveTags.values) + Array(liveSegmentTags.values)).filter { $0.contains(target) }.count }

    func remap(_ path: String) -> String {
        guard TagPath.includes(request.source, path) else { return path }
        return target + path.dropFirst(request.source.count)
    }
    func remapped(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.map(remap).filter { seen.insert($0).inserted }
    }
}

struct TagRenameEvent: Equatable {
    let id = UUID()
    let plan: TagChangePlan
}
