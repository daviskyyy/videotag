import Foundation

struct TagTreeNode: Identifiable, Equatable {
    let path: String
    let title: String
    let depth: Int
    let children: [String]
    let count: Int
    var id: String { path }
    var hasChildren: Bool { !children.isEmpty }
}

struct TagTree {
    let nodes: [String: TagTreeNode]
    let roots: [String]
    let branches: Set<String>

    init(paths: [String] = [], records: [MediaRecord] = []) {
        var allPaths = Set<String>()
        var ancestors: [String: [String]] = [:]
        for path in Set(paths + records.flatMap(\.tags) + records.flatMap { $0.allSegments.flatMap(\.tags) }) {
            guard (try? TagPath.normalize(path)) == path else { continue }
            let chain = TagPath.ancestors(path)
            ancestors[path] = chain; allPaths.formUnion(chain)
        }
        var counts: [String: Int] = [:]
        var assignments: [String: Set<String>] = [:]
        // count = assets + segments that carry the tag themselves (same as the agent).
        for record in records {
            assignments[record.id, default: []].formUnion(record.tags)
            for segment in record.allSegments { assignments[segment.id, default: []].formUnion(segment.tags) }
        }
        for tags in assignments.values {
            // One asset can match several children and the parent directly.
            // Count its UUID once at every included level.
            let included = Set(tags.flatMap { ancestors[$0] ?? [] })
            for path in included { counts[path, default: 0] += 1 }
        }
        var children: [String: [String]] = [:]
        for path in allPaths {
            let parts = path.split(separator: "/")
            let parent = parts.dropLast().joined(separator: "/")
            children[parent, default: []].append(path)
        }
        for parent in Array(children.keys) {
            children[parent]?.sort { left, right in
                let order = left.localizedStandardCompare(right)
                return order == .orderedSame ? left < right : order == .orderedAscending
            }
        }
        roots = children[""] ?? []
        let built = Dictionary(uniqueKeysWithValues: allPaths.map { path in
            let parts = path.split(separator: "/")
            return (path, TagTreeNode(path: path, title: String(parts.last!), depth: parts.count - 1,
                                      children: children[path] ?? [], count: counts[path] ?? 0))
        })
        nodes = built
        branches = Set(built.values.filter(\.hasChildren).map(\.path))
    }

    func visibleRows(expanded: Set<String>) -> [TagTreeNode] {
        var result: [TagTreeNode] = []
        func append(_ paths: [String]) {
            for path in paths {
                guard let node = nodes[path] else { continue }
                result.append(node)
                if expanded.contains(path) { append(node.children) }
            }
        }
        append(roots)
        return result
    }
}

struct TagRevealRequest: Equatable {
    let path: String
    let id = UUID()
}

// Expansion is a local view preference, not a change to stored tags or index
// backup format. Injected libraries default to an in-memory preference.
final class TagTreeExpansion {
    private static let key = "videotag.expandedTagPaths"
    private let defaults: UserDefaults?
    private var initialized: Bool
    private(set) var paths: Set<String>

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let saved = defaults?.stringArray(forKey: Self.key)
        initialized = saved != nil; paths = Set(saved ?? [])
    }
    func reconcile(_ tree: TagTree) {
        guard initialized || !tree.nodes.isEmpty else { return }
        let previous = paths
        if !initialized {
            // First use shows one level of children for discoverability.
            paths = Set(tree.roots).intersection(tree.branches)
            initialized = true
            save()
        } else {
            paths.formIntersection(tree.branches)
            if paths != previous { save() }
        }
    }
    func toggle(_ path: String, in tree: TagTree) {
        guard tree.branches.contains(path) else { return }
        if paths.contains(path) { paths.remove(path) } else { paths.insert(path) }
        initialized = true; save()
    }
    func reveal(_ path: String, in tree: TagTree) {
        guard tree.nodes[path] != nil else { return }
        let previous = paths
        paths.formUnion(TagPath.ancestors(path).dropLast().filter { tree.nodes[$0]?.hasChildren == true })
        initialized = true
        if paths != previous { save() }
    }
    func remap(_ plan: TagChangePlan) {
        guard initialized else { return }
        paths = Set(paths.map(plan.remap)); save()
    }
    private func save() { defaults?.set(paths.sorted(), forKey: Self.key) }
}
