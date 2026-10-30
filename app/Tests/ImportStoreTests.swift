import Foundation
import SQLite3

@main
struct ImportStoreTests {
    static var passed = 0
    static func expect(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func sql(_ path: URL, _ command: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK else { throw MediaFailure.message("fixture database open failed") }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else { throw MediaFailure.message("fixture SQL failed") }
    }
    @MainActor static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Videotag-import-tests-\(UUID())").standardizedFileURL
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func media(_ name: String) throws -> LibraryAsset {
            let url = root.appendingPathComponent("Media/"+name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("owned synthetic fixture".utf8).write(to: url)
            return LibraryAsset(url: url, isVideo: true)
        }
        let original = try media("existing.mp4"), first = try media("first.mp4"), second = try media("second.mov")
        let directory = root.appendingPathComponent("Index")
        var store: LibraryStore? = try LibraryStore(directory: directory)
        try store!.collect([original], tags: ["原有/标签"])
        let baseline = try store!.records()[0]
        store = nil
        // Reproduce a genuine v1 layout by dropping only new v2 tables in this disposable fixture.
        try sql(directory.appendingPathComponent("library.sqlite"), "DROP TABLE import_batch_assets; DROP TABLE import_batches; DROP TABLE removed_records; DROP TABLE auto_import_ignored; PRAGMA user_version=1;")
        store = try LibraryStore(directory: directory)
        try expect(try store!.records()[0].id == baseline.id && store!.records()[0].tags == baseline.tags, "v1升级保留原素材身份及多级标签")
        let batch = try store!.createImportBatch()
        let result = try store!.importDiscovered([original, first, second], batch: batch, tags: ["本次/新标签"], respectIgnored: true)
        try expect(result.added == 2 && result.existing == 1, "分批直接收录新增素材，已有素材不重复")
        try expect(try store!.records().first { $0.id == baseline.id }!.tags == baseline.tags, "扫描不会改写已有素材的标签")
        let batchIDs = try store!.importBatchIDs(batch)
        try expect(batchIDs.count == 2 && !batchIDs.contains(baseline.id), "本次新增只包含真正新增身份")
        let selected = try store!.records().first { $0.path == first.url.path }!
        let operation = try store!.removeFromLibrary(ids: [selected.id])!
        try expect(!store!.records().contains { $0.id == selected.id }, "移出只删除素材库中的记录")
        try expect(fm.fileExists(atPath: first.url.path) && String(data: try Data(contentsOf: first.url), encoding: .utf8) == "owned synthetic fixture", "移出不删除或改写原文件")
        store = nil; store = try LibraryStore(directory: directory)
        try expect(try store!.latestRemovalOperation() == operation, "关闭重开后仍可撤销移出")
        let ignored = try store!.importDiscovered([first], batch: batch, tags: [], respectIgnored: true)
        try expect(ignored.ignored == 1 && ignored.added == 0, "移出后自动扫描不会重新加回")
        let archive = try store!.archiveData()
        try expect(try LibraryStore.readArchive(archive).ignoredPaths?.contains(first.url.path) == true, "备份包含自动扫描忽略规则")
        try fm.moveItem(at: first.url, to: first.url.appendingPathExtension("offline"))
        try expect(try store!.undoRemoval(operation) == 1, "原文件离线时仍可撤销索引移出")
        let restored = try store!.records().first { $0.id == selected.id }
        try expect(restored?.tags == selected.tags && restored?.collectedAt == selected.collectedAt, "撤销恢复原身份、标签和收录时间")
        try expect(try !store!.ignoredImportPaths().contains(first.url.path), "撤销移出也撤销自动扫描忽略")
        try fm.moveItem(at: first.url.appendingPathExtension("offline"), to: first.url)
        _ = try store!.removeFromLibrary(ids: [selected.id])
        try store!.collect([first], tags: ["手动重新收录"])
        try expect(try !store!.ignoredImportPaths().contains(first.url.path), "手动收录可恢复曾移出的文件")
        _ = try store!.removeFromLibrary(ids: try store!.importBatchIDs(batch), ignoreFutureScans: false)
        try expect(try store!.records().contains { $0.id == baseline.id && $0.tags == baseline.tags }, "撤销本次新增不影响此前素材及标签")
        try expect(fm.fileExists(atPath: original.url.path) && fm.fileExists(atPath: second.url.path), "撤销本次新增不删除任何原媒体")
        let repeatBatch = try store!.createImportBatch()
        let unavailable = LibraryAsset(url: root.appendingPathComponent("missing.mp4"), isVideo: true)
        let mixed = try store!.importDiscovered([unavailable, second], batch: repeatBatch, tags: [], respectIgnored: true)
        try expect(mixed.unavailable == 1 && mixed.added == 1, "失联项不会导致整批可用素材收录失败")
        do {
            _ = try store!.importDiscovered([try media("rollback.mp4")], batch: repeatBatch, tags: ["bad//tag"], respectIgnored: true)
            throw MediaFailure.message("无效标签应失败")
        } catch {
            try expect(try !store!.records().contains { $0.path.hasSuffix("rollback.mp4") }, "无效标签不会留下部分收录")
        }
        let backupStore = try LibraryStore(directory: root.appendingPathComponent("Restore"))
        try backupStore.restore(archive)
        try expect(try backupStore.ignoredImportPaths().contains(first.url.path), "恢复新备份保留忽略规则")
        var legacy = try JSONSerialization.jsonObject(with: archive) as! [String: Any]
        legacy["version"] = 1; legacy.removeValue(forKey: "ignoredPaths")
        try backupStore.restore(JSONSerialization.data(withJSONObject: legacy))
        try expect(try backupStore.records().count == 2 && backupStore.ignoredImportPaths().isEmpty, "兼容读取旧版v1索引备份")
        let future = root.appendingPathComponent("Future")
        try fm.createDirectory(at: future, withIntermediateDirectories: true)
        try sql(future.appendingPathComponent("library.sqlite"), "PRAGMA user_version=99;")
        do { _ = try LibraryStore(directory: future); throw MediaFailure.message("未来版本应拒绝") }
        catch { try expect(error.localizedDescription.contains("较新版本"), "遇到未来数据库版本明确拒绝，不重建空库") }
        let controllerStore = try LibraryStore(directory: root.appendingPathComponent("ControllerIndex"))
        let model = LibraryModel(store: controllerStore)
        model.startImport(roots: [root.appendingPathComponent("Media")], recursive: true, tags: ["直接收录"], respectIgnored: true)
        for _ in 0..<3000 { if !model.importRunning { break }; try await Task.sleep(for: .milliseconds(2)) }
        try expect(!model.importRunning && model.importAdded == 4 && model.records.count == 4, "无需候选确认，扫描分批进入全部素材")
        model.showLatestImport()
        try expect(model.assets.count == 4 && model.section.title == "本次新增", "查看本次新增准确过滤本轮素材")
        model.selection = [model.assets[0].id]; model.removeSelectionFromLibrary()
        try expect(model.records.count == 3 && model.canUndoRemoval, "主界面移出后可撤销")
        model.undoRemoval()
        try expect(model.records.count == 4, "主界面撤销恢复收录")
        model.undoLatestImport()
        try expect(model.records.isEmpty, "主界面撤销本次新增只撤回本轮索引")
        for i in 0..<170 { _ = try media("Stop/\(i).mp4") }
        model.startImport(roots: [root.appendingPathComponent("Media/Stop")], recursive: true, tags: [], respectIgnored: true)
        while model.importRunning && model.importAdded == 0 { await Task.yield() }
        model.stopImport()
        let stoppedCount = model.records.count
        try await Task.sleep(for: .milliseconds(30))
        try expect(stoppedCount > 0 && stoppedCount < 170 && model.records.count == stoppedCount && !model.importRunning, "停止直接收录后保留已完成批次，旧任务不会继续加入")
        print("\(passed) 项收录/移出/撤销/迁移检查通过，所有文件及数据库均在隔离临时目录。")
    }
}
