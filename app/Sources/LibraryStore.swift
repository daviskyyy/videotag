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
    var asset: LibraryAsset { LibraryAsset(url: URL(fileURLWithPath: path), isVideo: isVideo, recordID: id) }
}

struct IndexArchive: Codable {
    let format: String
    let version: Int
    let exportedAt: Date
    let records: [MediaRecord]
    let tags: [String]
    let thumbnails: [String: Data]
    var ignoredPaths: [String]?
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

enum TagCombination: String, CaseIterable { case all = "包含全部", any = "包含任意", exclude = "排除" }
struct LibraryQuery: Equatable {
    var text = ""
    var kind = "全部"
    var maximumDuration: Double?
    var availability = "全部"
    var combination: TagCombination = .all
    var tags: [String] = []
    var isActive: Bool { kind != "全部" || maximumDuration != nil || availability != "全部" || !tags.isEmpty }
    func matches(_ record: MediaRecord, availability state: FileAvailability) -> Bool {
        if kind == "视频" && !record.isVideo || kind == "图片" && record.isVideo { return false }
        if let limit = maximumDuration, (!record.isVideo || record.duration == nil || record.duration! > limit) { return false }
        if availability != "全部", availability != state.rawValue { return false }
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty, !(URL(fileURLWithPath: record.path).lastPathComponent + " " + record.tags.joined(separator: " ")).localizedStandardContains(needle) { return false }
        let hits = tags.map { parent in record.tags.contains { TagPath.includes(parent, $0) } }
        switch combination {
        case .all: return hits.allSatisfy { $0 }
        case .any: return hits.isEmpty || hits.contains(true)
        case .exclude: return !hits.contains(true)
        }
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
        guard version <= 2 else { throw MediaFailure.message("此素材库由较新版本创建，请更新 Videotag 后打开") }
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
            try execute("PRAGMA user_version=2")
        }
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
        var records: [MediaRecord] = []
        try rows("SELECT id,path,is_video,collected_at,duration,width,height,source_modified,source_size,bookmark,volume_path FROM assets ORDER BY collected_at,id") { stmt in
            let id = string(stmt, 0)
            var bookmark: Data?
            if let pointer = sqlite3_column_blob(stmt, 9) { bookmark = Data(bytes: pointer, count: Int(sqlite3_column_bytes(stmt, 9))) }
            records.append(MediaRecord(id: id, path: string(stmt, 1), isVideo: sqlite3_column_int(stmt, 2) != 0,
                collectedAt: sqlite3_column_double(stmt, 3), duration: optionalNumber(stmt, 4), width: optionalNumber(stmt, 5), height: optionalNumber(stmt, 6), sourceModifiedAt: optionalNumber(stmt, 7),
                sourceSize: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 8), bookmark: bookmark,
                volumePath: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : string(stmt, 10), tags: assigned[id] ?? []))
        }
        return records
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
                for tag in additions { try execute("INSERT OR IGNORE INTO asset_tags(asset_id,tag_path) VALUES(?,?)", [.text(id), .text(tag)]) }
                for tag in removals { try execute("DELETE FROM asset_tags WHERE asset_id=? AND tag_path=?", [.text(id), .text(tag)]) }
            }
        }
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
        switch request.scope {
        case .assets(let ids):
            let affected = allRecords.filter { ids.contains($0.id) && $0.tags.contains(source) }
            guard !affected.isEmpty else { throw MediaFailure.message("所选素材已没有此标签，请刷新后重试") }
            return TagChangePlan(request: request, target: target, catalogMapping: [:],
                liveTags: Dictionary(uniqueKeysWithValues: affected.map { ($0.id, $0.tags.sorted()) }), removedTags: [:],
                collisions: catalog.contains(target) && target != source ? [target] : [])
        case .library:
            let oldPaths = catalog.filter { TagPath.includes(source, $0) }
            let mapping = Dictionary(uniqueKeysWithValues: try oldPaths.map { path -> (String, String) in
                let result = target + path.dropFirst(source.count)
                guard try TagPath.normalize(result) == result else { throw MediaFailure.message("新路径或子标签路径无效") }
                return (path, result)
            })
            let affected = allRecords.filter { $0.tags.contains { TagPath.includes(source, $0) } }
            let removed = try removedTagRecords().filter { $0.record.tags.contains { TagPath.includes(source, $0) } }
            var destinations = Set(mapping.values)
            for snapshot in removed {
                for path in snapshot.record.tags where TagPath.includes(source, path) {
                    let result = target + path.dropFirst(source.count)
                    guard try TagPath.normalize(result) == result else { throw MediaFailure.message("恢复记录的子标签路径超出限制") }
                    destinations.insert(result)
                }
            }
            let collisions = source == target ? [] : destinations.intersection(catalog.subtracting(oldPaths))
            return TagChangePlan(request: request, target: target, catalogMapping: mapping,
                liveTags: Dictionary(uniqueKeysWithValues: affected.map { ($0.id, $0.tags.sorted()) }),
                removedTags: Dictionary(uniqueKeysWithValues: removed.map { ($0.id, $0.record.tags.sorted()) }), collisions: collisions)
        }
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
            if current.isGlobal {
                for snapshot in try removedTagRecords() where current.removedTags[snapshot.id] != nil {
                    var record = snapshot.record
                    record.tags = current.remapped(record.tags).sorted()
                    try execute("UPDATE removed_records SET record=? WHERE id=?", [.data(try JSONEncoder().encode(record)), .text(snapshot.id)])
                }
                let retained = Set(current.catalogMapping.values.flatMap(TagPath.ancestors))
                for old in current.catalogMapping.keys where !retained.contains(old) {
                    try execute("DELETE FROM tags WHERE path=?", [.text(old)])
                }
            }
        }
    }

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
            for record in records {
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
                if !wasIgnored { try execute("DELETE FROM auto_import_ignored WHERE path=?", [.text(record.path)]) }
            }
            try execute("DELETE FROM removed_records WHERE operation_id=?", [.text(operation)])
        }
        return snapshots.count
    }
    private func insertRecord(_ record: MediaRecord) throws {
        try execute("INSERT INTO assets VALUES(?,?,?,?,?,?,?,?,?,?,?)", [.text(record.id), .text(record.path), .int(record.isVideo ? 1 : 0), .number(record.collectedAt), record.duration.map(SQLValue.number) ?? .null, record.width.map(SQLValue.number) ?? .null, record.height.map(SQLValue.number) ?? .null, record.sourceModifiedAt.map(SQLValue.number) ?? .null, record.sourceSize.map(SQLValue.int) ?? .null, record.bookmark.map(SQLValue.data) ?? .null, record.volumePath.map(SQLValue.text) ?? .null])
    }

    func archiveData() throws -> Data {
        let records = try records()
        var thumbnails: [String: Data] = [:]
        for record in records { thumbnails[record.id] = try? Data(contentsOf: thumbnailURL(id: record.id)) }
        let archive = IndexArchive(format: "VideotagIndex", version: 2, exportedAt: Date(), records: records, tags: try tags(), thumbnails: thumbnails, ignoredPaths: try ignoredImportPaths().sorted())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(archive)
    }
    static func readArchive(_ data: Data) throws -> IndexArchive {
        let archive = try JSONDecoder().decode(IndexArchive.self, from: data)
        guard archive.format == "VideotagIndex", [1, 2].contains(archive.version), archive.records.count <= 100_000 else { throw MediaFailure.message("此文件不是支持的 Videotag 索引备份") }
        var ids = Set<String>(), paths = Set<String>()
        for record in archive.records {
            guard UUID(uuidString: record.id) != nil, ids.insert(record.id).inserted, record.path.hasPrefix("/"), paths.insert(record.path).inserted,
                  record.collectedAt.isFinite, [record.duration, record.width, record.height, record.sourceModifiedAt].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw MediaFailure.message("备份包含重复或无效的素材记录") }
            for tag in record.tags { guard try TagPath.normalize(tag) == tag else { throw MediaFailure.message("备份标签格式不正确") } }
        }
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
            }
        }
        for record in archive.records {
            if let image = archive.thumbnails[record.id] { try image.write(to: thumbnailURL(id: record.id), options: .atomic) }
            else { try? FileManager.default.removeItem(at: thumbnailURL(id: record.id)) }
        }
    }
}
