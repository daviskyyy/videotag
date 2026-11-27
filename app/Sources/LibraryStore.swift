import Foundation
import SQLite3
import ImageIO
import UniformTypeIdentifiers

struct MediaRecord: Codable, Identifiable {
    let id: String
    var path: String
    var isVideo: Bool
    var collectedAt: Double
    var duration: Double?
    var width: Double?
    var height: Double?
    var sourceModifiedAt: Double?
    var sourceSize: Int64?
    var bookmark: Data?
    var volumePath: String?
    var tags: [String]
    // schema=3. Loaded with the record; also travel inside removal snapshots and backups.
    var segments: [Segment]? = nil
    var suggestions: [StoredSuggestion]? = nil
    var asset: LibraryAsset { LibraryAsset(url: URL(fileURLWithPath: path), isVideo: isVideo, recordID: id) }
    var allSegments: [Segment] { segments ?? [] }
    var orientation: MediaOrientation? { MediaOrientation.of(width: width, height: height) }
}

struct IndexArchive: Codable {
    let format: String
    let version: Int
    let exportedAt: Date
    let records: [MediaRecord]
    let tags: [String]
    let thumbnails: [String: Data]
    var ignoredPaths: [String]?
    var texts: [StoredText]? = nil
}

enum TagPath {
    static func normalize(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "／", with: "/")
        let parts = value.split(separator: "/", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty, parts.count <= 32, parts.allSatisfy({ !$0.isEmpty && !$0.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue! < 32 }) }), value.count <= 256 else {
            throw MediaFailure.message("标签不能为空；多级标签用 / 分隔，各级都需要名称")
        }
        return parts.joined(separator: "/")
    }
    static func includes(_ parent: String, _ actual: String) -> Bool { actual == parent || actual.hasPrefix(parent + "/") }
    static func ancestors(_ tag: String) -> [String] {
        let parts = tag.split(separator: "/")
        return (1...parts.count).map { parts.prefix($0).joined(separator: "/") }
    }
}

enum FileAvailability: String, CaseIterable {
    case available = "可用", offline = "离线", missing = "失联"
    static func of(_ record: MediaRecord) -> FileAvailability {
        if let volume = record.volumePath, volume.hasPrefix("/Volumes/"), !FileManager.default.fileExists(atPath: volume) { return .offline }
        return (try? FileDelivery.prepare([record.asset])) != nil ? .available : .missing
    }
}

enum MediaOrientation: String, CaseIterable, Codable {
    case vertical = "竖屏", horizontal = "横屏", square = "方形"
    var symbol: String {
        switch self { case .vertical: return "rectangle.portrait"; case .horizontal: return "rectangle"; case .square: return "square" }
    }
    static func of(width: Double?, height: Double?) -> MediaOrientation? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        if abs(w - h) < 1 { return .square }
        return h > w ? .vertical : .horizontal
    }
}

enum TagCombination: String, CaseIterable, Codable { case all = "包含全部", any = "包含任意", exclude = "排除" }
struct LibraryQuery: Equatable, Codable {
    var text = ""
    var kind = "全部"
    var orientation: MediaOrientation? = nil
    var maximumDuration: Double?
    var availability = "全部"
    var combination: TagCombination = .all
    var tags: [String] = []

    /// Space-separated search words (matches agent/videotag_core.py).
    var tokens: [String] {
        text.replacingOccurrences(of: "　", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0) }
    }
    var isActive: Bool { kind != "全部" || orientation != nil || maximumDuration != nil || availability != "全部" || !tags.isEmpty }
    var hasConditions: Bool { isActive || !tokens.isEmpty }

    /// Multi-word AND matching with relevance scoring (same weights as agent/videotag_core.py:
    /// exact leaf tag = 4, tag contains = 3, filename contains = 2). Returns nil when not matched.
    func relevanceScore(for record: MediaRecord, availability state: FileAvailability, sectionTag: String? = nil) -> Double? {
        if kind == "片段" || kind == "视频" && !record.isVideo || kind == "图片" && record.isVideo { return nil }
        if let wantOrientation = orientation, record.orientation != wantOrientation { return nil }
        if let limit = maximumDuration, (!record.isVideo || record.duration == nil || record.duration! > limit) { return nil }
        if availability != "全部", availability != state.rawValue { return nil }
        if let sectionTag, !record.tags.contains(where: { TagPath.includes(sectionTag, $0) }) { return nil }
        let hits = tags.map { parent in record.tags.contains { TagPath.includes(parent, $0) } }
        switch combination {
        case .all: guard hits.allSatisfy({ $0 }) else { return nil }
        case .any: guard hits.isEmpty || hits.contains(true) else { return nil }
        case .exclude: guard !hits.contains(true) else { return nil }
        }
        var score = 0.0
        let words = tokens
        if words.isEmpty {
            score = 1.0
        } else {
            let name = URL(fileURLWithPath: record.path).lastPathComponent.lowercased()
            let lowerTags = record.tags.map { $0.lowercased() }
            for word in words {
                let needle = word.lowercased()
                var best = 0.0
                for low in lowerTags {
                    let leaf = low.split(separator: "/").last.map(String.init) ?? low
                    if leaf == needle { best = max(best, 4.0) }
                    else if low.contains(needle) { best = max(best, 3.0) }
                }
                if best < 2.0 && name.contains(needle) { best = 2.0 }
                guard best > 0 else { return nil }
                score += best
            }
        }
        if combination != .exclude {
            for want in tags {
                if record.tags.contains(want) { score += 3.0 }
                else if record.tags.contains(where: { TagPath.includes(want, $0) }) { score += 2.0 }
            }
        }
        return score
    }

    func matches(_ record: MediaRecord, availability state: FileAvailability) -> Bool {
        relevanceScore(for: record, availability: state) != nil
    }
}

private enum SQLValue { case text(String), number(Double), int(Int64), data(Data), null }
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class LibraryStore {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Videotag", isDirectory: true)
    }
    let directory: URL
    let databaseURL: URL
    var cacheDirectory: URL { directory.appendingPathComponent("Thumbnails", isDirectory: true) }
    private var db: OpaquePointer?

    init(directory: URL = LibraryStore.defaultDirectory) throws {
        self.directory = directory
        databaseURL = directory.appendingPathComponent("library.sqlite")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw MediaFailure.message("无法打开素材库数据库")
        }
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys=ON")
        var version = 0
        try rows("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
        guard version <= 3 else { throw MediaFailure.message("此素材库由较新版本创建，请更新 Videotag 后打开") }
        // Never migrate without a verified copy of the previous database first.
        if (1...2).contains(version) { try backupBeforeMigration(from: version) }
        try execute("PRAGMA journal_mode=WAL")
        try transaction {
            try execute("CREATE TABLE IF NOT EXISTS assets(id TEXT PRIMARY KEY,path TEXT NOT NULL UNIQUE,is_video INTEGER NOT NULL,collected_at REAL NOT NULL,duration REAL,width REAL,height REAL,source_modified REAL,source_size INTEGER,bookmark BLOB,volume_path TEXT)")
            try execute("CREATE TABLE IF NOT EXISTS tags(path TEXT PRIMARY KEY)")
            try execute("CREATE TABLE IF NOT EXISTS asset_tags(asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,tag_path TEXT NOT NULL REFERENCES tags(path) ON DELETE CASCADE,PRIMARY KEY(asset_id,tag_path))")
            try execute("CREATE INDEX IF NOT EXISTS asset_tags_tag ON asset_tags(tag_path,asset_id)")
            try execute("CREATE TABLE IF NOT EXISTS auto_import_ignored(path TEXT PRIMARY KEY,ignored_at REAL NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS removed_records(id TEXT PRIMARY KEY,operation_id TEXT NOT NULL,record BLOB NOT NULL,removed_at REAL NOT NULL,was_ignored INTEGER NOT NULL)")
            try execute("CREATE INDEX IF NOT EXISTS removed_operation ON removed_records(operation_id,removed_at)")
            try execute("CREATE TABLE IF NOT EXISTS import_batches(id TEXT PRIMARY KEY,created_at REAL NOT NULL)")
            // Keep membership while a record is temporarily removed, so undo retains its batch.
            try execute("CREATE TABLE IF NOT EXISTS import_batch_assets(batch_id TEXT NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,asset_id TEXT NOT NULL,PRIMARY KEY(batch_id,asset_id))")
            if version < 3 {
                // Canonical text stays identical to the plan; IF NOT EXISTS only makes a
                // hand-downgraded test database (v3 tables present, user_version < 3) safe.
                for sql in Self.schemaV3 {
                    try execute(sql.replacingOccurrences(of: "CREATE TABLE ", with: "CREATE TABLE IF NOT EXISTS ")
                                   .replacingOccurrences(of: "CREATE INDEX ", with: "CREATE INDEX IF NOT EXISTS "))
                }
                try Self.migrationFailureForTesting?()
            }
            // user_version lives in the database header, so ROLLBACK restores 2 as well.
            try execute("PRAGMA user_version=3")
        }
    }
    /// Identical to 接手实现计划 3.1 and agent/test_agent.py SCHEMA_V3_EXTRA.
    static let schemaV3 = [
        "CREATE TABLE segments(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, start REAL NOT NULL, end REAL NOT NULL, label TEXT, source TEXT NOT NULL DEFAULT 'manual', created_at REAL NOT NULL, CHECK(end > start))",
        "CREATE INDEX segments_asset ON segments(asset_id, start)",
        "CREATE TABLE segment_tags(segment_id TEXT NOT NULL REFERENCES segments(id) ON DELETE CASCADE, tag_path TEXT NOT NULL REFERENCES tags(path) ON DELETE CASCADE, PRIMARY KEY(segment_id, tag_path))",
        "CREATE INDEX segment_tags_tag ON segment_tags(tag_path, segment_id)",
        "CREATE TABLE media_text(id INTEGER PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, segment_id TEXT REFERENCES segments(id) ON DELETE CASCADE, start REAL, end REAL, kind TEXT NOT NULL, text TEXT NOT NULL, source TEXT, created_at REAL NOT NULL)",
        "CREATE INDEX media_text_asset ON media_text(asset_id)",
        "CREATE TABLE suggestions(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, start REAL, end REAL, tags TEXT NOT NULL, description TEXT, status TEXT NOT NULL DEFAULT 'pending', created_at REAL NOT NULL)",
        "CREATE TABLE visual_prints(owner_id TEXT PRIMARY KEY, asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE, at REAL NOT NULL, print BLOB NOT NULL, revision INTEGER NOT NULL)",
        "CREATE TABLE analysis_state(asset_id TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE, source_size INTEGER, source_modified REAL, scenes_done INTEGER NOT NULL DEFAULT 0, speech_done INTEGER NOT NULL DEFAULT 0, vision_done INTEGER NOT NULL DEFAULT 0, error TEXT, updated_at REAL NOT NULL)",
        "CREATE TABLE segment_exports(segment_id TEXT NOT NULL REFERENCES segments(id) ON DELETE CASCADE, start REAL NOT NULL, end REAL NOT NULL, path TEXT NOT NULL UNIQUE, created_at REAL NOT NULL)",
        "CREATE INDEX segment_exports_segment ON segment_exports(segment_id)",
    ]
    /// Isolated checks inject a failure after the v3 tables exist to prove rollback.
    nonisolated(unsafe) static var migrationFailureForTesting: (() throws -> Void)?
    private(set) var migrationBackupURL: URL?
    private func backupBeforeMigration(from version: Int) throws {
        let folder = directory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyyMMdd-HHmmss"
        var target = folder.appendingPathComponent("pre-schema3-\(formatter.string(from: Date())).sqlite")
        if FileManager.default.fileExists(atPath: target.path) { target = folder.appendingPathComponent("pre-schema3-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).sqlite") }
        do { try execute("VACUUM INTO ?", [.text(target.path)]) }
        catch { throw MediaFailure.message("升级素材库前备份失败，未做任何修改：\(error.localizedDescription)") }
        // Verify the copy opens and still has the same assets before touching the original.
        var copy: OpaquePointer?
        defer { sqlite3_close(copy) }
        var copied = -1, original = -2
        guard sqlite3_open_v2(target.path, &copy, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw MediaFailure.message("升级前备份无法打开，未做任何修改") }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(copy, "SELECT count(*) FROM assets", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW { copied = Int(sqlite3_column_int(stmt, 0)) }
        sqlite3_finalize(stmt)
        try rows("SELECT count(*) FROM assets") { original = Int(sqlite3_column_int($0, 0)) }
        guard copied == original else { throw MediaFailure.message("升级前备份校验未通过，未做任何修改") }
        migrationBackupURL = target
    }
    deinit { sqlite3_close(db) }

    private func statement(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result else { throw databaseError() }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .text(let string): rc = sqlite3_bind_text(result, index, string, -1, transient)
            case .number(let number): rc = sqlite3_bind_double(result, index, number)
            case .int(let number): rc = sqlite3_bind_int64(result, index, number)
            case .data(let data): rc = data.withUnsafeBytes { sqlite3_bind_blob(result, index, $0.baseAddress, Int32(data.count), transient) }
            case .null: rc = sqlite3_bind_null(result, index)
            }
            if rc != SQLITE_OK { sqlite3_finalize(result); throw databaseError() }
        }
        return result
    }
    private func databaseError() -> Error { MediaFailure.message("素材库保存失败：" + String(cString: sqlite3_errmsg(db))) }
    private func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw databaseError() }
    }
    private func rows(_ sql: String, _ values: [SQLValue] = [], read: (OpaquePointer) throws -> Void) throws {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { try read(stmt); rc = sqlite3_step(stmt) }
        guard rc == SQLITE_DONE else { throw databaseError() }
    }
    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let result = try body(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); throw error }
    }
    private func string(_ stmt: OpaquePointer, _ column: Int32) -> String { sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? "" }
    private func optionalNumber(_ stmt: OpaquePointer, _ column: Int32) -> Double? { sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, column) }

    func records() throws -> [MediaRecord] {
        var assigned: [String: [String]] = [:]
        try rows("SELECT asset_id,tag_path FROM asset_tags ORDER BY tag_path") { assigned[string($0, 0), default: []].append(string($0, 1)) }
        let segments = try segmentsByAsset()
        var records: [MediaRecord] = []
        try rows("SELECT id,path,is_video,collected_at,duration,width,height,source_modified,source_size,bookmark,volume_path FROM assets ORDER BY collected_at,id") { stmt in
            let id = string(stmt, 0)
            var bookmark: Data?
            if let pointer = sqlite3_column_blob(stmt, 9) { bookmark = Data(bytes: pointer, count: Int(sqlite3_column_bytes(stmt, 9))) }
            records.append(MediaRecord(id: id, path: string(stmt, 1), isVideo: sqlite3_column_int(stmt, 2) != 0,
                collectedAt: sqlite3_column_double(stmt, 3), duration: optionalNumber(stmt, 4), width: optionalNumber(stmt, 5), height: optionalNumber(stmt, 6), sourceModifiedAt: optionalNumber(stmt, 7),
                sourceSize: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 8), bookmark: bookmark,
                volumePath: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : string(stmt, 10), tags: assigned[id] ?? [], segments: segments[id] ?? []))
        }
        return records
    }
    private func segmentsByAsset() throws -> [String: [Segment]] {
        var tags: [String: [String]] = [:]
        try rows("SELECT segment_id,tag_path FROM segment_tags ORDER BY tag_path") { tags[string($0, 0), default: []].append(string($0, 1)) }
        var result: [String: [Segment]] = [:]
        try rows("SELECT id,asset_id,start,\"end\",label,source,created_at FROM segments ORDER BY asset_id,start,id") { stmt in
            let id = string(stmt, 0)
            let segment = Segment(id: id, assetID: string(stmt, 1), start: sqlite3_column_double(stmt, 2), end: sqlite3_column_double(stmt, 3),
                                  label: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : string(stmt, 4), source: string(stmt, 5),
                                  createdAt: sqlite3_column_double(stmt, 6), tags: tags[id] ?? [])
            result[segment.assetID, default: []].append(segment)
        }
        return result
    }
    func segment(_ id: String) throws -> Segment? {
        var assetID: String?
        try rows("SELECT asset_id FROM segments WHERE id=?", [.text(id)]) { assetID = string($0, 0) }
        guard let assetID else { return nil }
        return try segmentsByAsset()[assetID]?.first { $0.id == id }
    }
    private func isSegment(_ id: String) throws -> Bool {
        var found = false
        try rows("SELECT 1 FROM segments WHERE id=?", [.text(id)]) { _ in found = true }
        return found
    }

    // MARK: Segments (片段). Start/end are seconds on the parent video's timeline.
    static func normalizedLabel(_ input: String?) -> String? {
        let value = (input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(100))
    }
    private func validateRange(assetID: String, start: Double, end: Double) throws {
        guard start.isFinite, end.isFinite, start >= 0, end - start >= 0.1 else { throw MediaFailure.message("片段至少保留 0.1 秒") }
        var duration: Double?, isVideo = false, exists = false
        try rows("SELECT duration,is_video FROM assets WHERE id=?", [.text(assetID)]) { exists = true; duration = optionalNumber($0, 0); isVideo = sqlite3_column_int($0, 1) != 0 }
        guard exists else { throw MediaFailure.message("原素材已不在素材库中") }
        guard isVideo else { throw MediaFailure.message("只有视频可以标记片段") }
        if let duration, end > duration + 0.05 { throw MediaFailure.message("片段超出了视频时长") }
    }
    @discardableResult
    func createSegment(assetID: String, start: Double, end: Double, label: String? = nil, tags inputs: [String] = [], source: String = "manual") throws -> Segment {
        let tags = try inputs.map(TagPath.normalize)
        let segment = Segment(id: UUID().uuidString, assetID: assetID, start: start, end: end, label: Self.normalizedLabel(label),
                              source: source == "auto" ? "auto" : "manual", createdAt: Date().timeIntervalSince1970, tags: tags.sorted())
        try transaction {
            try validateRange(assetID: assetID, start: start, end: end)
            try execute("INSERT INTO segments(id,asset_id,start,\"end\",label,source,created_at) VALUES(?,?,?,?,?,?,?)",
                        [.text(segment.id), .text(assetID), .number(start), .number(end), segment.label.map(SQLValue.text) ?? .null, .text(segment.source), .number(segment.createdAt)])
            for tag in tags { try ensureTag(tag); try execute("INSERT OR IGNORE INTO segment_tags VALUES(?,?)", [.text(segment.id), .text(tag)]) }
        }
        return segment
    }
    func updateSegment(id: String, start: Double, end: Double, label: String?) throws {
        try transaction {
            var assetID: String?
            try rows("SELECT asset_id FROM segments WHERE id=?", [.text(id)]) { assetID = string($0, 0) }
            guard let assetID else { throw MediaFailure.message("片段已不存在，请刷新") }
            try validateRange(assetID: assetID, start: start, end: end)
            try execute("UPDATE segments SET start=?,\"end\"=?,label=? WHERE id=?", [.number(start), .number(end), Self.normalizedLabel(label).map(SQLValue.text) ?? .null, .text(id)])
        }
    }
    func renameSegment(id: String, label: String?) throws {
        try execute("UPDATE segments SET label=? WHERE id=?", [Self.normalizedLabel(label).map(SQLValue.text) ?? .null, .text(id)])
    }
    /// Deletes only index rows and the segment thumbnail; exported files stay on disk
    /// because 剪映 projects may still reference them.
    func deleteSegments(ids: Set<String>) throws {
        try transaction { for id in ids { try execute("DELETE FROM segments WHERE id=?", [.text(id)]) } }
        for id in ids { try? FileManager.default.removeItem(at: thumbnailURL(id: id)) }
    }
    /// 修改当前视频 trims the parent in place: segments are moved onto the new timeline,
    /// clipped at the edges, and removed when nothing of them remains.
    func trimImpact(assetID: String, start: Double, end: Double) throws -> (shifted: Int, removed: Int) {
        let segments = try segmentsByAsset()[assetID] ?? []
        let removed = segments.filter { min($0.end, end) - max($0.start, start) < 0.1 }.count
        return (segments.count - removed, removed)
    }
    @discardableResult
    func applyTrim(assetID: String, start: Double, end: Double) throws -> (shifted: Int, removed: Int) {
        let segments = try segmentsByAsset()[assetID] ?? []
        var shifted = 0, removed: [String] = []
        try transaction {
            for segment in segments {
                let newStart = max(segment.start, start) - start, newEnd = min(segment.end, end) - start
                if newEnd - newStart < 0.1 { removed.append(segment.id); try execute("DELETE FROM segments WHERE id=?", [.text(segment.id)]); continue }
                try execute("UPDATE segments SET start=?,\"end\"=? WHERE id=?", [.number(newStart), .number(newEnd), .text(segment.id)])
                shifted += 1
            }
            // Old exports describe the old timeline; keep the files but never reuse them.
            try execute("DELETE FROM segment_exports WHERE segment_id IN (SELECT id FROM segments WHERE asset_id=?)", [.text(assetID)])
            // Time-coded analysis no longer lines up; stage B regenerates it.
            try execute("DELETE FROM suggestions WHERE asset_id=?", [.text(assetID)])
            try execute("DELETE FROM media_text WHERE asset_id=?", [.text(assetID)])
            try execute("DELETE FROM visual_prints WHERE asset_id=?", [.text(assetID)])
            try execute("DELETE FROM analysis_state WHERE asset_id=?", [.text(assetID)])
        }
        for id in removed { try? FileManager.default.removeItem(at: thumbnailURL(id: id)) }
        for segment in segments where !removed.contains(segment.id) { try? FileManager.default.removeItem(at: thumbnailURL(id: segment.id)) }
        return (shifted, removed.count)
    }
    func segmentExport(segmentID: String, start: Double, end: Double) throws -> URL? {
        var paths: [String] = []
        try rows("SELECT path FROM segment_exports WHERE segment_id=? AND abs(start-?)<0.0005 AND abs(\"end\"-?)<0.0005 ORDER BY created_at DESC", [.text(segmentID), .number(start), .number(end)]) { paths.append(string($0, 0)) }
        return paths.map { URL(fileURLWithPath: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    func recordSegmentExport(segmentID: String, start: Double, end: Double, url: URL) throws {
        try execute("INSERT OR REPLACE INTO segment_exports VALUES(?,?,?,?,?)", [.text(segmentID), .number(start), .number(end), .text(url.standardizedFileURL.path), .number(Date().timeIntervalSince1970)])
    }
    func exportedPaths() throws -> Set<String> {
        var result = Set<String>()
        try rows("SELECT path FROM segment_exports") { result.insert(string($0, 0)) }
        return result
    }
    private func suggestions(assetID: String) throws -> [StoredSuggestion] {
        var result: [StoredSuggestion] = []
        try rows("SELECT id,start,\"end\",tags,description,status,created_at FROM suggestions WHERE asset_id=? ORDER BY created_at,id", [.text(assetID)]) { stmt in
            result.append(StoredSuggestion(id: string(stmt, 0), start: optionalNumber(stmt, 1), end: optionalNumber(stmt, 2), tags: string(stmt, 3),
                                           description: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : string(stmt, 4), status: string(stmt, 5), createdAt: sqlite3_column_double(stmt, 6)))
        }
        return result
    }
    private func insertSegments(_ segments: [Segment], assetID: String) throws {
        for segment in segments {
            try execute("INSERT OR IGNORE INTO segments(id,asset_id,start,\"end\",label,source,created_at) VALUES(?,?,?,?,?,?,?)",
                        [.text(segment.id), .text(assetID), .number(segment.start), .number(segment.end), segment.label.map(SQLValue.text) ?? .null, .text(segment.source), .number(segment.createdAt)])
            for tag in segment.tags { try ensureTag(tag); try execute("INSERT OR IGNORE INTO segment_tags VALUES(?,?)", [.text(segment.id), .text(tag)]) }
        }
    }
    private func insertSuggestions(_ suggestions: [StoredSuggestion], assetID: String) throws {
        for item in suggestions {
            try execute("INSERT OR IGNORE INTO suggestions VALUES(?,?,?,?,?,?,?,?)", [.text(item.id), .text(assetID), item.start.map(SQLValue.number) ?? .null, item.end.map(SQLValue.number) ?? .null,
                                                                                     .text(item.tags), item.description.map(SQLValue.text) ?? .null, .text(item.status), .number(item.createdAt)])
        }
    }
    private func texts() throws -> [StoredText] {
        var result: [StoredText] = []
        try rows("SELECT asset_id,segment_id,start,\"end\",kind,text,source,created_at FROM media_text ORDER BY id") { stmt in
            result.append(StoredText(assetID: string(stmt, 0), segmentID: sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : string(stmt, 1), start: optionalNumber(stmt, 2), end: optionalNumber(stmt, 3),
                                     kind: string(stmt, 4), text: string(stmt, 5), source: sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : string(stmt, 6), createdAt: sqlite3_column_double(stmt, 7)))
        }
        return result
    }
    func tags() throws -> [String] {
        var tags: [String] = []
        try rows("SELECT path FROM tags ORDER BY path") { tags.append(string($0, 0)) }
        return tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    private func ensureTag(_ tag: String) throws {
        for ancestor in TagPath.ancestors(tag) { try execute("INSERT OR IGNORE INTO tags(path) VALUES(?)", [.text(ancestor)]) }
    }
    func createTag(_ input: String) throws { let tag = try TagPath.normalize(input); try transaction { try ensureTag(tag) } }

    @discardableResult
    func collect(_ assets: [LibraryAsset], tags inputs: [String]) throws -> Int {
        let tags = try inputs.map(TagPath.normalize)
        try resolveMovedBookmarks()
        var inserted = 0
        try transaction {
            for asset in assets {
                _ = try FileDelivery.prepare([asset])
                let path = asset.url.standardizedFileURL.path
                var id: String?
                try rows("SELECT id FROM assets WHERE path=?", [.text(path)]) { id = string($0, 0) }
                if id == nil {
                    let newID = UUID().uuidString
                    let bookmark = try? asset.url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                    let volume = try? asset.url.resourceValues(forKeys: [.volumeURLKey]).volume?.path
                    try execute("INSERT INTO assets(id,path,is_video,collected_at,bookmark,volume_path) VALUES(?,?,?,?,?,?)", [.text(newID), .text(path), .int(asset.isVideo ? 1 : 0), .number(Date().timeIntervalSince1970), bookmark.map(SQLValue.data) ?? .null, volume.map(SQLValue.text) ?? .null])
                    id = newID; inserted += 1
                }
                try execute("DELETE FROM auto_import_ignored WHERE path=?", [.text(path)])
                for tag in tags {
                    try ensureTag(tag)
                    try execute("INSERT OR IGNORE INTO asset_tags(asset_id,tag_path) VALUES(?,?)", [.text(id!), .text(tag)])
                }
            }
        }
        return inserted
    }
    func editTags(ids: Set<String>, add: [String] = [], remove: [String] = []) throws {
        let additions = try add.map(TagPath.normalize)
        let removals = try remove.map(TagPath.normalize)
        try transaction {
            for tag in additions { try ensureTag(tag) }
            for id in ids {
                // Segment ids edit the segment's own tags, never the parent's.
                let table = try isSegment(id) ? ("segment_tags", "segment_id") : ("asset_tags", "asset_id")
                for tag in additions { try execute("INSERT OR IGNORE INTO \(table.0)(\(table.1),tag_path) VALUES(?,?)", [.text(id), .text(tag)]) }
                for tag in removals { try execute("DELETE FROM \(table.0) WHERE \(table.1)=? AND tag_path=?", [.text(id), .text(tag)]) }
            }
        }
    }
    /// Everything a tag deletion removes, so the deletion can be undone exactly.
    struct TagSnapshot: Equatable {
        let paths: [String]
        let assetLinks: [[String]]
        let segmentLinks: [[String]]
        var assetCount: Int { Set(assetLinks.map { $0[0] }).count }
        var segmentCount: Int { Set(segmentLinks.map { $0[0] }).count }
    }
    func tagSnapshot(_ input: String) throws -> TagSnapshot {
        let tag = try TagPath.normalize(input)
        let paths = try tags().filter { TagPath.includes(tag, $0) }
        var assets: [[String]] = [], segments: [[String]] = []
        for path in paths {
            try rows("SELECT asset_id FROM asset_tags WHERE tag_path=?", [.text(path)]) { assets.append([string($0, 0), path]) }
            try rows("SELECT segment_id FROM segment_tags WHERE tag_path=?", [.text(path)]) { segments.append([string($0, 0), path]) }
        }
        return TagSnapshot(paths: paths, assetLinks: assets, segmentLinks: segments)
    }
    /// Re-creates deleted tags and their links; items removed meanwhile are skipped.
    func restoreTagSnapshot(_ snapshot: TagSnapshot) throws {
        try transaction {
            for path in snapshot.paths { try ensureTag(path) }
            for link in snapshot.assetLinks {
                try execute("INSERT OR IGNORE INTO asset_tags SELECT ?,? WHERE EXISTS(SELECT 1 FROM assets WHERE id=?)", [.text(link[0]), .text(link[1]), .text(link[0])])
            }
            for link in snapshot.segmentLinks {
                try execute("INSERT OR IGNORE INTO segment_tags SELECT ?,? WHERE EXISTS(SELECT 1 FROM segments WHERE id=?)", [.text(link[0]), .text(link[1]), .text(link[0])])
            }
        }
    }
    /// Undo for deleteSegments: same ids, ranges, names and tags. Parents that are
    /// gone by now are skipped.
    @discardableResult
    func restoreSegments(_ segments: [Segment]) throws -> Int {
        var restored = 0
        try transaction {
            for segment in segments {
                var parent = false
                try rows("SELECT 1 FROM assets WHERE id=?", [.text(segment.assetID)]) { _ in parent = true }
                guard parent else { continue }
                try insertSegments([segment], assetID: segment.assetID); restored += 1
            }
        }
        return restored
    }

    struct ImportBatchSummary: Identifiable, Equatable { let id: String; let createdAt: Date; let count: Int }
    /// Batches that still have assets in the library, newest first.
    func recentImportBatches(limit: Int = 5) throws -> [ImportBatchSummary] {
        var result: [ImportBatchSummary] = []
        try rows("SELECT b.id,b.created_at,count(a.id) FROM import_batches b JOIN import_batch_assets m ON m.batch_id=b.id JOIN assets a ON a.id=m.asset_id GROUP BY b.id ORDER BY b.created_at DESC LIMIT ?", [.int(Int64(limit))]) { stmt in
            result.append(ImportBatchSummary(id: string(stmt, 0), createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)), count: Int(sqlite3_column_int(stmt, 2))))
        }
        return result
    }
    struct RemovalSummary: Identifiable, Equatable { let id: String; let removedAt: Date; let names: [String] }
    func recentRemovals(limit: Int = 20) throws -> [RemovalSummary] {
        var result: [RemovalSummary] = []
        var operations: [(String, Double)] = []
        try rows("SELECT operation_id,max(removed_at) m FROM removed_records GROUP BY operation_id ORDER BY m DESC LIMIT ?", [.int(Int64(limit))]) { operations.append((string($0, 0), sqlite3_column_double($0, 1))) }
        for (operation, date) in operations {
            var names: [String] = []
            try rows("SELECT record FROM removed_records WHERE operation_id=?", [.text(operation)]) { stmt in
                if let bytes = sqlite3_column_blob(stmt, 0),
                   let record = try? JSONDecoder().decode(MediaRecord.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))) {
                    names.append(URL(fileURLWithPath: record.path).lastPathComponent)
                }
            }
            result.append(RemovalSummary(id: operation, removedAt: Date(timeIntervalSince1970: date), names: names))
        }
        return result
    }
    /// One index backup per day without thumbnails (they regenerate), newest 7 kept.
    @discardableResult
    func autoBackupIfNeeded(now: Date = Date(), keep: Int = 7) throws -> URL? {
        let folder = directory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyyMMdd"
        let target = folder.appendingPathComponent("auto-\(formatter.string(from: now)).videotag")
        var written: URL?
        if !FileManager.default.fileExists(atPath: target.path), try !records().isEmpty {
            try archiveData(includeThumbnails: false).write(to: target, options: .atomic); written = target
        }
        let autos = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("auto-") && $0.hasSuffix(".videotag") }.sorted()
        for old in autos.dropLast(keep) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
        return written
    }
    func deleteTag(_ input: String) throws {
        let tag = try TagPath.normalize(input)
        let targets = try tags().filter { TagPath.includes(tag, $0) }
        try transaction { for path in targets { try execute("DELETE FROM tags WHERE path=?", [.text(path)]) } }
    }

    // Preview is read-only. Execution rebuilds this plan inside BEGIN IMMEDIATE
    // so a stale confirmation cannot apply to a different set of associations.
    func planTagChange(_ request: TagEditRequest, target input: String) throws -> TagChangePlan {
        let source = try TagPath.normalize(request.source), target = try TagPath.normalize(input)
        guard source == request.source, !target.contains("#") else { throw MediaFailure.message("标签路径不包含 #；请通过标签输入框选择名称") }
        let catalog = Set(try tags())
        guard catalog.contains(source) else { throw MediaFailure.message("原标签已不存在，请刷新后重新编辑") }
        if request.scope == .library, source != target, TagPath.includes(source, target) {
            throw MediaFailure.message("不能把标签移动到自己的子层级中")
        }
        let allRecords = try records()
        let allSegments = allRecords.flatMap(\.allSegments)
        switch request.scope {
        case .assets(let ids):
            let affected = allRecords.filter { ids.contains($0.id) && $0.tags.contains(source) }
            let affectedSegments = allSegments.filter { ids.contains($0.id) && $0.tags.contains(source) }
            guard !affected.isEmpty || !affectedSegments.isEmpty else { throw MediaFailure.message("所选素材已没有此标签，请刷新后重试") }
            return TagChangePlan(request: request, target: target, catalogMapping: [:],
                liveTags: Dictionary(uniqueKeysWithValues: affected.map { ($0.id, $0.tags.sorted()) }), removedTags: [:],
                collisions: catalog.contains(target) && target != source ? [target] : [],
                liveSegmentTags: Dictionary(uniqueKeysWithValues: affectedSegments.map { ($0.id, $0.tags.sorted()) }))
        case .library:
            let oldPaths = catalog.filter { TagPath.includes(source, $0) }
            let mapping = Dictionary(uniqueKeysWithValues: try oldPaths.map { path -> (String, String) in
                let result = target + path.dropFirst(source.count)
                guard try TagPath.normalize(result) == result else { throw MediaFailure.message("新路径或子标签路径无效") }
                return (path, result)
            })
            let affected = allRecords.filter { $0.tags.contains { TagPath.includes(source, $0) } }
            let affectedSegments = allSegments.filter { $0.tags.contains { TagPath.includes(source, $0) } }
            let removed = try removedTagRecords().filter { Self.snapshotTags($0.record).contains { TagPath.includes(source, $0) } }
            var destinations = Set(mapping.values)
            for snapshot in removed {
                for path in Self.snapshotTags(snapshot.record) where TagPath.includes(source, path) {
                    let result = target + path.dropFirst(source.count)
                    guard try TagPath.normalize(result) == result else { throw MediaFailure.message("恢复记录的子标签路径超出限制") }
                    destinations.insert(result)
                }
            }
            let collisions = source == target ? [] : destinations.intersection(catalog.subtracting(oldPaths))
            return TagChangePlan(request: request, target: target, catalogMapping: mapping,
                liveTags: Dictionary(uniqueKeysWithValues: affected.map { ($0.id, $0.tags.sorted()) }),
                removedTags: Dictionary(uniqueKeysWithValues: removed.map { ($0.id, Self.snapshotSignature($0.record)) }), collisions: collisions,
                liveSegmentTags: Dictionary(uniqueKeysWithValues: affectedSegments.map { ($0.id, $0.tags.sorted()) }))
        }
    }
    private static func snapshotTags(_ record: MediaRecord) -> [String] { record.tags + record.allSegments.flatMap(\.tags) }
    // Plan fingerprint for a removed snapshot: its own tags plus each segment's tags.
    private static func snapshotSignature(_ record: MediaRecord) -> [String] {
        (record.tags + record.allSegments.flatMap { segment in segment.tags.map { segment.id + "#" + $0 } }).sorted()
    }

    func applyTagChange(_ expected: TagChangePlan, allowMerge: Bool = false) throws {
        try transaction {
            let current = try planTagChange(expected.request, target: expected.target)
            guard current == expected else { throw MediaFailure.message("标签或关联已变化，请重新选择目标并预览后保存") }
            guard !current.isNoOp else { throw MediaFailure.message("新旧标签相同，无需修改") }
            guard !current.requiresMerge || allowMerge else { throw MediaFailure.message("目标标签已存在，请先确认合并") }
            if current.isGlobal {
                for path in current.catalogMapping.values { try ensureTag(path) }
            } else { try ensureTag(current.target) }

            // Work from the original association snapshots, rather than updating
            // paths in place: moving to an ancestor can make old/new paths overlap.
            for (id, tags) in current.liveTags {
                let transformed = current.isGlobal ? current.remapped(tags) : Array(Set(tags.map { $0 == current.request.source ? current.target : $0 }))
                try execute("DELETE FROM asset_tags WHERE asset_id=?", [.text(id)])
                for path in transformed {
                    try execute("INSERT OR IGNORE INTO asset_tags VALUES(?,?)", [.text(id), .text(path)])
                }
            }
            // Segment tags move in the same transaction as asset tags.
            for (id, tags) in current.liveSegmentTags {
                let transformed = current.isGlobal ? current.remapped(tags) : Array(Set(tags.map { $0 == current.request.source ? current.target : $0 }))
                try execute("DELETE FROM segment_tags WHERE segment_id=?", [.text(id)])
                for path in transformed { try execute("INSERT OR IGNORE INTO segment_tags VALUES(?,?)", [.text(id), .text(path)]) }
            }
            try Self.tagChangeFailureForTesting?()
            if current.isGlobal {
                for snapshot in try removedTagRecords() where current.removedTags[snapshot.id] != nil {
                    var record = snapshot.record
                    record.tags = current.remapped(record.tags).sorted()
                    record.segments = record.segments?.map { segment in var copy = segment; copy.tags = current.remapped(segment.tags).sorted(); return copy }
                    try execute("UPDATE removed_records SET record=? WHERE id=?", [.data(try JSONEncoder().encode(record)), .text(snapshot.id)])
                }
                let retained = Set(current.catalogMapping.values.flatMap(TagPath.ancestors))
                for old in current.catalogMapping.keys where !retained.contains(old) {
                    try execute("DELETE FROM tags WHERE path=?", [.text(old)])
                }
            }
        }
    }

    nonisolated(unsafe) static var tagChangeFailureForTesting: (() throws -> Void)?
    private func removedTagRecords() throws -> [(id: String, record: MediaRecord)] {
        var result: [(String, MediaRecord)] = []
        try rows("SELECT id,record FROM removed_records") { stmt in
            guard let bytes = sqlite3_column_blob(stmt, 1) else { throw MediaFailure.message("移出恢复记录不可读，未修改标签") }
            let record = try JSONDecoder().decode(MediaRecord.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1))))
            result.append((string(stmt, 0), record))
        }
        return result
    }
    func updateMetadata(id: String, duration: Double?, width: Double, height: Double, url: URL) throws {
        let attrs = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        try execute("UPDATE assets SET duration=?,width=?,height=?,source_modified=?,source_size=? WHERE id=?", [duration.map(SQLValue.number) ?? .null, .number(width), .number(height), attrs.contentModificationDate.map { .number($0.timeIntervalSince1970) } ?? .null, attrs.fileSize.map { .int(Int64($0)) } ?? .null, .text(id)])
    }
    func relink(id: String, to url: URL, isVideo: Bool) throws {
        _ = try FileDelivery.prepare([LibraryAsset(url: url, isVideo: isVideo)])
        guard let record = try records().first(where: { $0.id == id }), record.isVideo == isVideo else { throw MediaFailure.message("请选择同类型文件进行关联") }
        let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume?.path
        try execute("UPDATE assets SET path=?,bookmark=?,volume_path=?,source_modified=NULL,source_size=NULL WHERE id=?", [.text(url.standardizedFileURL.path), bookmark.map(SQLValue.data) ?? .null, volume.map(SQLValue.text) ?? .null, .text(id)])
    }
    func resolveMovedBookmarks() throws {
        for record in try records() where !FileManager.default.fileExists(atPath: record.path) {
            guard let data = record.bookmark else { continue }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale), url.path != record.path,
                  (try? FileDelivery.prepare([LibraryAsset(url: url, isVideo: record.isVideo)])) != nil else { continue }
            try? relink(id: record.id, to: url, isVideo: record.isVideo)
        }
    }
    func thumbnailURL(id: String) -> URL { cacheDirectory.appendingPathComponent(id + ".jpg") }
    func cacheThumbnail(_ image: CGImage, id: String) throws {
        guard UUID(uuidString: id) != nil else { throw MediaFailure.message("素材标识无效") }
        let temporary = cacheDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw MediaFailure.message("无法保存缩略图") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw MediaFailure.message("缩略图保存失败") }
        try Data(contentsOf: temporary).write(to: thumbnailURL(id: id), options: .atomic)
    }

    struct ImportResult {
        var added = 0
        var existing = 0
        var ignored = 0
        var unavailable = 0
    }
    func createImportBatch() throws -> String {
        let id = UUID().uuidString
        try execute("INSERT INTO import_batches VALUES(?,?)", [.text(id), .number(Date().timeIntervalSince1970)])
        return id
    }
    func latestImportBatch() throws -> String? {
        var result: String?
        try rows("SELECT id FROM import_batches ORDER BY created_at DESC LIMIT 1") { result = string($0, 0) }
        return result
    }
    func importBatchIDs(_ batch: String) throws -> Set<String> {
        var result = Set<String>()
        try rows("SELECT asset_id FROM import_batch_assets WHERE batch_id=?", [.text(batch)]) { result.insert(string($0, 0)) }
        return result
    }
    func ignoredImportPaths() throws -> Set<String> {
        var result = Set<String>()
        try rows("SELECT path FROM auto_import_ignored") { result.insert(string($0, 0)) }
        return result
    }
    func importDiscovered(_ assets: [LibraryAsset], batch: String, tags inputs: [String], respectIgnored: Bool) throws -> ImportResult {
        let tags = try inputs.map(TagPath.normalize)
        var result = ImportResult()
        try transaction {
            for asset in assets {
                let path = asset.url.standardizedFileURL.path
                var exists = false, ignored = false
                try rows("SELECT id FROM assets WHERE path=?", [.text(path)]) { _ in exists = true }
                if exists { result.existing += 1; continue }
                if respectIgnored {
                    try rows("SELECT path FROM auto_import_ignored WHERE path=?", [.text(path)]) { _ in ignored = true }
                    if ignored { result.ignored += 1; continue }
                }
                guard (try? FileDelivery.prepare([asset])) != nil else { result.unavailable += 1; continue }
                let id = UUID().uuidString
                let bookmark = try? asset.url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                let volume = try? asset.url.resourceValues(forKeys: [.volumeURLKey]).volume?.path
                try execute("INSERT INTO assets(id,path,is_video,collected_at,bookmark,volume_path) VALUES(?,?,?,?,?,?)", [.text(id), .text(path), .int(asset.isVideo ? 1 : 0), .number(Date().timeIntervalSince1970), bookmark.map(SQLValue.data) ?? .null, volume.map(SQLValue.text) ?? .null])
                try execute("INSERT INTO import_batch_assets VALUES(?,?)", [.text(batch), .text(id)])
                for tag in tags { try ensureTag(tag); try execute("INSERT INTO asset_tags VALUES(?,?)", [.text(id), .text(tag)]) }
                if !respectIgnored { try execute("DELETE FROM auto_import_ignored WHERE path=?", [.text(path)]) }
                result.added += 1
            }
        }
        return result
    }
    func latestRemovalOperation() throws -> String? {
        var result: String?
        try rows("SELECT operation_id FROM removed_records ORDER BY removed_at DESC LIMIT 1") { result = string($0, 0) }
        return result
    }
    @discardableResult
    func removeFromLibrary(ids: Set<String>, ignoreFutureScans: Bool = true) throws -> String? {
        let records = try records().filter { ids.contains($0.id) }
        guard !records.isEmpty else { return nil }
        let operation = UUID().uuidString
        try transaction {
            for var record in records {
                record.suggestions = try suggestions(assetID: record.id)
                let snapshot = try JSONEncoder().encode(record)
                var wasIgnored = false
                try rows("SELECT path FROM auto_import_ignored WHERE path=?", [.text(record.path)]) { _ in wasIgnored = true }
                try execute("INSERT OR REPLACE INTO removed_records VALUES(?,?,?,?,?)", [.text(record.id), .text(operation), .data(snapshot), .number(Date().timeIntervalSince1970), .int(wasIgnored ? 1 : 0)])
                if ignoreFutureScans {
                    try execute("INSERT OR REPLACE INTO auto_import_ignored VALUES(?,?)", [.text(record.path), .number(Date().timeIntervalSince1970)])
                }
                try execute("DELETE FROM assets WHERE id=?", [.text(record.id)])
            }
        }
        // Retain the existing thumbnail by UUID for undo, never copy or remove source media.
        return operation
    }
    @discardableResult
    func undoRemoval(_ operation: String) throws -> Int {
        var snapshots: [(MediaRecord, Bool)] = []
        try rows("SELECT record,was_ignored FROM removed_records WHERE operation_id=?", [.text(operation)]) { stmt in
            guard let bytes = sqlite3_column_blob(stmt, 0) else { throw MediaFailure.message("撤销记录不可读") }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            snapshots.append((try JSONDecoder().decode(MediaRecord.self, from: data), sqlite3_column_int(stmt, 1) != 0))
        }
        try transaction {
            for (record, wasIgnored) in snapshots {
                var existingID: String?
                try rows("SELECT id FROM assets WHERE path=?", [.text(record.path)]) { existingID = string($0, 0) }
                let id = existingID ?? record.id
                if existingID == nil { try insertRecord(record) }
                for tag in record.tags { try ensureTag(tag); try execute("INSERT OR IGNORE INTO asset_tags VALUES(?,?)", [.text(id), .text(tag)]) }
                // Segments come back with their original ids, tags and suggestions.
                try insertSegments(record.allSegments, assetID: id)
                try insertSuggestions(record.suggestions ?? [], assetID: id)
                if !wasIgnored { try execute("DELETE FROM auto_import_ignored WHERE path=?", [.text(record.path)]) }
            }
            try execute("DELETE FROM removed_records WHERE operation_id=?", [.text(operation)])
        }
        return snapshots.count
    }
    private func insertRecord(_ record: MediaRecord) throws {
        try execute("INSERT INTO assets VALUES(?,?,?,?,?,?,?,?,?,?,?)", [.text(record.id), .text(record.path), .int(record.isVideo ? 1 : 0), .number(record.collectedAt), record.duration.map(SQLValue.number) ?? .null, record.width.map(SQLValue.number) ?? .null, record.height.map(SQLValue.number) ?? .null, record.sourceModifiedAt.map(SQLValue.number) ?? .null, record.sourceSize.map(SQLValue.int) ?? .null, record.bookmark.map(SQLValue.data) ?? .null, record.volumePath.map(SQLValue.text) ?? .null])
    }

    func archiveData(includeThumbnails: Bool = true) throws -> Data {
        var records = try records()
        for index in records.indices { records[index].suggestions = try suggestions(assetID: records[index].id) }
        var thumbnails: [String: Data] = [:]
        for record in records where includeThumbnails {
            thumbnails[record.id] = try? Data(contentsOf: thumbnailURL(id: record.id))
            for segment in record.allSegments { thumbnails[segment.id] = try? Data(contentsOf: thumbnailURL(id: segment.id)) }
        }
        // visual_prints and analysis_state are regenerated, so they stay out of backups.
        let archive = IndexArchive(format: "VideotagIndex", version: 3, exportedAt: Date(), records: records, tags: try tags(), thumbnails: thumbnails,
                                   ignoredPaths: try ignoredImportPaths().sorted(), texts: try texts())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(archive)
    }
    static func readArchive(_ data: Data) throws -> IndexArchive {
        let archive = try JSONDecoder().decode(IndexArchive.self, from: data)
        guard archive.format == "VideotagIndex", [1, 2, 3].contains(archive.version), archive.records.count <= 100_000 else { throw MediaFailure.message("此文件不是支持的 Videotag 索引备份") }
        var ids = Set<String>(), paths = Set<String>()
        for record in archive.records {
            guard UUID(uuidString: record.id) != nil, ids.insert(record.id).inserted, record.path.hasPrefix("/"), paths.insert(record.path).inserted,
                  record.collectedAt.isFinite, [record.duration, record.width, record.height, record.sourceModifiedAt].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw MediaFailure.message("备份包含重复或无效的素材记录") }
            for tag in record.tags { guard try TagPath.normalize(tag) == tag else { throw MediaFailure.message("备份标签格式不正确") } }
            for segment in record.allSegments {
                guard UUID(uuidString: segment.id) != nil, ids.insert(segment.id).inserted, segment.assetID == record.id, record.isVideo,
                      segment.start.isFinite, segment.end.isFinite, segment.start >= 0, segment.end > segment.start else { throw MediaFailure.message("备份包含无效的片段") }
                for tag in segment.tags { guard try TagPath.normalize(tag) == tag else { throw MediaFailure.message("备份片段标签格式不正确") } }
            }
        }
        let recordIDs = Set(archive.records.map(\.id))
        guard (archive.texts ?? []).allSatisfy({ recordIDs.contains($0.assetID) && ($0.segmentID.map { ids.contains($0) } ?? true) }) else { throw MediaFailure.message("备份文字记录无效") }
        for tag in archive.tags { guard try TagPath.normalize(tag) == tag else { throw MediaFailure.message("备份标签格式不正确") } }
        guard (archive.ignoredPaths ?? []).allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { throw MediaFailure.message("备份忽略路径无效") }
        guard archive.thumbnails.keys.allSatisfy({ ids.contains($0) }) else { throw MediaFailure.message("备份缩略图标识不正确") }
        return archive
    }
    func restore(_ data: Data) throws {
        let archive = try Self.readArchive(data)
        // Preserve the current index before replacing it; never backs up source media.
        let backupDir = directory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        try archiveData().write(to: backupDir.appendingPathComponent("before-restore-\(UUID().uuidString).videotag"), options: .atomic)
        try transaction {
            try execute("DELETE FROM asset_tags"); try execute("DELETE FROM assets"); try execute("DELETE FROM tags")
            try execute("DELETE FROM removed_records"); try execute("DELETE FROM auto_import_ignored"); try execute("DELETE FROM import_batches")
            for path in archive.ignoredPaths ?? [] {
                try execute("INSERT OR IGNORE INTO auto_import_ignored VALUES(?,?)", [.text(path), .number(Date().timeIntervalSince1970)])
            }
            for tag in archive.tags { try ensureTag(tag) }
            for record in archive.records {
                try execute("INSERT INTO assets VALUES(?,?,?,?,?,?,?,?,?,?,?)", [.text(record.id), .text(record.path), .int(record.isVideo ? 1 : 0), .number(record.collectedAt), record.duration.map(SQLValue.number) ?? .null, record.width.map(SQLValue.number) ?? .null, record.height.map(SQLValue.number) ?? .null, record.sourceModifiedAt.map(SQLValue.number) ?? .null, record.sourceSize.map(SQLValue.int) ?? .null, record.bookmark.map(SQLValue.data) ?? .null, record.volumePath.map(SQLValue.text) ?? .null])
                for tag in record.tags { try ensureTag(tag); try execute("INSERT INTO asset_tags VALUES(?,?)", [.text(record.id), .text(tag)]) }
                try insertSegments(record.allSegments, assetID: record.id)
                try insertSuggestions(record.suggestions ?? [], assetID: record.id)
            }
            for text in archive.texts ?? [] {
                try execute("INSERT INTO media_text(asset_id,segment_id,start,\"end\",kind,text,source,created_at) VALUES(?,?,?,?,?,?,?,?)",
                            [.text(text.assetID), text.segmentID.map(SQLValue.text) ?? .null, text.start.map(SQLValue.number) ?? .null, text.end.map(SQLValue.number) ?? .null,
                             .text(text.kind), .text(text.text), text.source.map(SQLValue.text) ?? .null, .number(text.createdAt)])
            }
        }
        for id in archive.records.flatMap({ [$0.id] + $0.allSegments.map(\.id) }) {
            if let image = archive.thumbnails[id] { try image.write(to: thumbnailURL(id: id), options: .atomic) }
            // Automatic backups carry no thumbnails: keep the cached ones, they regenerate anyway.
            else if !archive.thumbnails.isEmpty { try? FileManager.default.removeItem(at: thumbnailURL(id: id)) }
        }
    }
}
