import Foundation

enum SortKey: String, CaseIterable {
    case relevance = "相关度", collected = "收录时间", name = "文件名", modified = "修改时间", duration = "视频时长"
    var ascendingLabel: String {
        switch self {
        case .relevance: return "最不相关在前"
        case .collected, .modified: return "最早的在前"
        case .name: return "A → Z，1 → 10"
        case .duration: return "短的在前"
        }
    }
    var descendingLabel: String {
        switch self {
        case .relevance: return "最相关的在前"
        case .collected, .modified: return "最新的在前"
        case .name: return "Z → A，10 → 1"
        case .duration: return "长的在前"
        }
    }
    var showsDirection: Bool { self != .relevance }
}

/// Sorting always runs after filtering. Unknown values (and images, for duration)
/// stay at the end in both directions; ties fall back to name, then collection
/// time, then UUID, so equal values never shuffle between refreshes.
struct LibrarySort: Equatable {
    var key: SortKey = .collected
    var ascending = false
    private static let keyName = "videotag.sortKey"
    private static let directionName = "videotag.sortAscending"

    static func load(_ defaults: UserDefaults?) -> LibrarySort {
        loadWithOrigin(defaults).sort
    }
    static func loadWithOrigin(_ defaults: UserDefaults?) -> (sort: LibrarySort, explicit: Bool) {
        var sort = LibrarySort()
        var explicit = false
        if let raw = defaults?.string(forKey: keyName), let key = SortKey(rawValue: raw) {
            sort.key = key
            explicit = key != .relevance
        }
        if defaults?.object(forKey: directionName) != nil {
            sort.ascending = defaults!.bool(forKey: directionName)
            explicit = explicit || sort.key != .relevance
        }
        return (sort, explicit)
    }
    func save(_ defaults: UserDefaults?) {
        defaults?.set(key.rawValue, forKey: Self.keyName); defaults?.set(ascending, forKey: Self.directionName)
    }

    func value(_ record: MediaRecord) -> Double? {
        switch key {
        case .relevance, .collected: return record.collectedAt
        case .modified: return record.sourceModifiedAt
        case .duration: return record.isVideo ? record.duration : nil
        case .name: return nil
        }
    }
    func sorted(_ records: [MediaRecord]) -> [MediaRecord] {
        let names = Dictionary(records.map { ($0.id, URL(fileURLWithPath: $0.path).lastPathComponent) }, uniquingKeysWith: { first, _ in first })
        func nameOrder(_ a: MediaRecord, _ b: MediaRecord) -> ComparisonResult {
            (names[a.id] ?? "").localizedStandardCompare(names[b.id] ?? "")
        }
        func fallback(_ a: MediaRecord, _ b: MediaRecord) -> Bool {
            let byName = nameOrder(a, b)
            if byName != .orderedSame { return byName == .orderedAscending }
            if a.collectedAt != b.collectedAt { return a.collectedAt < b.collectedAt }
            return a.id < b.id
        }
        return records.sorted { a, b in
            if key == .name {
                let order = nameOrder(a, b)
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
                if a.collectedAt != b.collectedAt { return a.collectedAt < b.collectedAt }
                return a.id < b.id
            }
            switch (value(a), value(b)) {
            case let (x?, y?) where x != y: return ascending ? x < y : x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return fallback(a, b)
            }
        }
    }
}
