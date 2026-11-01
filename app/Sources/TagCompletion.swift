import Foundation

struct TagCandidate: Equatable {
    let path: String
    var isNew = false
}

enum TagCompletion {
    // # is an input delimiter; it is never stored as part of the path.
    static func query(_ text: String) -> String? {
        guard text.first == "#" else { return nil }
        let query = String(text.dropFirst()).replacingOccurrences(of: "／", with: "/")
        guard !query.contains("#"), !query.contains(where: { $0.isNewline }) else { return nil }
        return query
    }

    static func newPath(_ query: String) -> String? {
        guard !query.isEmpty, !query.contains(where: { $0.isWhitespace || $0 == "#" }) else { return nil }
        return try? TagPath.normalize(query)
    }

    static func candidates(text: String, available: [String], recent: [String], excluded: Set<String> = [], allowsCreation: Bool = true) -> [TagCandidate] {
        guard let query = query(text) else { return [] }
        var seen = Set<String>()
        let paths = available.filter { seen.insert($0).inserted }
        let selectable = paths.filter { !excluded.contains($0) }
        if query.isEmpty {
            // Recent first, followed by the rest so an existing library is
            // discoverable even before this installation has usage history.
            let available = Set(selectable)
            var seen = Set<String>()
            return (recent.filter { available.contains($0) } + selectable)
                .filter { seen.insert($0).inserted }.map { TagCandidate(path: $0) }
        }
        let needle = query.lowercased()
        func prefix(_ path: String) -> Bool {
            let value = path.lowercased()
            return value.hasPrefix(needle) || (value.split(separator: "/").last.map(String.init) ?? value).hasPrefix(needle)
        }
        let matches = selectable.filter { $0.lowercased().contains(needle) }
        var result = (matches.filter(prefix) + matches.filter { !prefix($0) }).map { TagCandidate(path: $0) }
        if allowsCreation, let path = newPath(query), !paths.contains(where: { $0.lowercased() == path.lowercased() }), !excluded.contains(path) {
            result.append(TagCandidate(path: path, isNew: true))
        }
        return result
    }
}

struct TagCompletionState {
    private(set) var text = ""
    private(set) var items: [TagCandidate] = []
    private(set) var selectedIndex = 0
    private var dismissedText: String?
    var isOpen: Bool { TagCompletion.query(text) != nil && !items.isEmpty && dismissedText != text }
    var selection: TagCandidate? { isOpen && items.indices.contains(selectedIndex) ? items[selectedIndex] : nil }

    mutating func update(text: String, available: [String], recent: [String], excluded: Set<String>, allowsCreation: Bool, reopen: Bool = false) {
        let next = TagCompletion.candidates(text: text, available: available, recent: recent, excluded: excluded, allowsCreation: allowsCreation)
        if self.text != text || items != next { selectedIndex = 0 }
        if self.text != text || reopen { dismissedText = nil }
        self.text = text; items = next
        selectedIndex = max(0, min(selectedIndex, items.count - 1))
    }
    mutating func move(_ delta: Int) {
        guard isOpen else { return }
        selectedIndex = max(0, min(selectedIndex + delta, items.count - 1))
    }
    mutating func select(_ index: Int) {
        guard items.indices.contains(index) else { return }; selectedIndex = index
    }
    mutating func dismiss() { dismissedText = text }
}

// Input history is a local preference, not part of an index backup. Tests and
// injected libraries use an in-memory history unless explicitly given a suite.
final class TagUsageHistory {
    private static let key = "videotag.recentTagPaths"
    private let defaults: UserDefaults?
    private(set) var paths: [String]
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        var seen = Set<String>()
        paths = (defaults?.stringArray(forKey: Self.key) ?? []).filter { seen.insert($0).inserted }.prefix(100).map { $0 }
    }
    func record(_ used: [String]) {
        var seen = Set<String>()
        let normalized = used.compactMap { try? TagPath.normalize($0) }
        paths = (normalized + paths).filter { seen.insert($0).inserted }.prefix(100).map { $0 }
        defaults?.set(paths, forKey: Self.key)
    }
    func remap(_ plan: TagChangePlan) {
        paths = plan.remapped(paths)
        defaults?.set(paths, forKey: Self.key)
    }
}
