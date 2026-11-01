import AppKit
import SQLite3

@main
struct ClipSaveTests {
    static var passed = 0
    static func check(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try condition() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func sql(_ url: URL, _ command: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw MediaFailure.message("fixture open") }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else { throw MediaFailure.message("fixture SQL") }
    }
    @MainActor static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-clip-tests-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.mp4")
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=144x256:rate=30", "-t", "3", "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path]
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MediaFailure.message("fixture video") }
        let original = try Data(contentsOf: source)
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect([LibraryAsset(url: source, isVideo: true)], tags: ["家庭/喂奶", "夜班"])
        let model = LibraryModel(store: store); try model.reloadRecords()
        let record = model.records[0]
        let otherWindow = LibraryModel(store: store); try otherWindow.reloadRecords()
        otherWindow.selection = [record.id]; otherWindow.previewID = record.id
        model.selection = [record.id]; model.previewID = record.id
        model.clipDrafts[record.id] = ClipDraft(start: 0.4, end: 1.4)
        let revision = model.previewRevision
        let output = root.appendingPathComponent("first.mov")
        await model.performClipSave(record, start: 0.4, end: 1.4, replace: false, destination: output)
        guard let first = model.clipSaveResult, let firstID = first.recordID else { throw MediaFailure.message("missing result") }
        try check(!first.needsRetry && first.indexed && !model.mediaBusy, "成功保存返回已收录结果并结束忙碌状态")
        try check(model.records.count == 2 && firstID != record.id, "新旧记录使用独立 UUID")
        try check(Set(model.tags(for: firstID)) == Set(record.tags), "继承全部多级标签")
        try check(model.selection == [firstID] && model.preview?.id == firstID && model.previewOpen, "新记录被唯一选中并打开正确预览")
        try check(model.gridReveal?.assetID == firstID, "发出新记录的网格定位请求")
        try check(model.previewRevision != revision && model.clipDrafts[record.id] == nil, "预览重新读取且已保存截取草稿清除")
        try check(try Data(contentsOf: source) == original, "另存不会改动原视频")
        try check(abs((model.record(firstID)?.duration ?? 0) - 1) < 0.2, "新记录具有截取后的真实时长")
        try check(otherWindow.records.count == 2 && otherWindow.selection == [record.id], "同库其他窗口刷新但保持原选择")
        _ = model.changeTags(ids: [firstID], add: ["新片独有"], remove: ["夜班"])
        try check(model.tags(for: record.id) == record.tags, "编辑新片标签不影响原记录")
        let firstBytes = try Data(contentsOf: output)
        await model.retryClipIndex()
        try check(model.records.count == 2 && (try Data(contentsOf: output)) == firstBytes, "成功结果不会重复收录或导出")

        // Hide the new file with search; the current source preview stays intact until explicit viewing.
        model.query.text = "original"; model.selection = [record.id]; model.previewID = record.id
        let hiddenURL = root.appendingPathComponent("hidden.mov")
        await model.performClipSave(record, start: 0.2, end: 1.2, replace: false, destination: hiddenURL)
        let hiddenID = model.clipSaveResult!.recordID!
        try check(model.query.text == "original" && !model.assets.contains { $0.id == hiddenID }, "筛选隐藏新片时保留原搜索")
        try check(model.previewID == record.id, "隐藏新片时不把原记录误标为新片")
        model.showClipSaveResult()
        try check(model.section == .all && model.query == LibraryQuery() && model.selection == [hiddenID] && model.preview?.id == hiddenID, "查看入口清空阻挡筛选并选中预览新片")
        model.section = .untagged
        model.showClipSaveResult()
        try check(model.section == .all && model.previewID == hiddenID, "查看入口也能离开不匹配分类")

        // Inject an index write failure after successful export, then retry the actual file.
        try sql(store.databaseURL, "CREATE TRIGGER fail_clip BEFORE INSERT ON assets BEGIN SELECT RAISE(ABORT,'test index failure'); END;")
        let retryURL = root.appendingPathComponent("retry.mov")
        await model.performClipSave(record, start: 0.5, end: 1.5, replace: false, destination: retryURL)
        try check(FileManager.default.fileExists(atPath: retryURL.path) && model.clipSaveResult?.needsRetry == true && model.clipSaveResult?.indexed == false, "导出成功但索引失败时保留文件和重试状态")
        try check(model.error == nil && model.clipSaveResult?.problem?.contains("test index failure") == true, "收录失败呈现独立结果而不误报导出失败")
        let retryBytes = try Data(contentsOf: retryURL)
        let retryDate = try retryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        await model.performClipSave(record, start: 0, end: 1, replace: false, destination: root.appendingPathComponent("blocked.mov"))
        try check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("blocked.mov").path), "待重试结果不会被下一次保存静默覆盖")
        try sql(store.databaseURL, "DROP TRIGGER fail_clip;")
        // Renaming while a failed result is retained must update its inherited snapshot.
        let plan = try model.previewTagChange(TagEditRequest(source: "家庭", scope: .library), target: "生活")
        try model.saveTagChange(plan)
        await model.retryClipIndex()
        let retryID = model.clipSaveResult!.recordID!
        try check(model.clipSaveResult?.needsRetry == false && model.records.count == 4, "重试成功收录现有文件")
        try check(Set(model.tags(for: retryID)) == ["生活/喂奶", "夜班"], "待重试标签快照跟随全局改名")
        try check((try Data(contentsOf: retryURL)) == retryBytes && (try retryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) == retryDate, "重试不重复导出且不改文件内容或修改时间")
        await model.retryClipIndex()
        try check(model.records.count == 4, "再次重试不会重复创建记录")

        // Fail metadata after collect has committed; retry must reuse the same record.
        try sql(store.databaseURL, "CREATE TRIGGER fail_metadata BEFORE UPDATE OF duration ON assets BEGIN SELECT RAISE(ABORT,'test metadata failure'); END;")
        let partialURL = root.appendingPathComponent("partial.mov")
        await model.performClipSave(record, start: 0.1, end: 1.1, replace: false, destination: partialURL)
        let partialID = model.clipSaveResult!.recordID!
        let count = try store.records().count
        try check(model.clipSaveResult?.indexed == true && model.clipSaveResult?.needsRetry == true, "收录已提交而元数据失败时区分更新重试")
        try sql(store.databaseURL, "DROP TRIGGER fail_metadata;")
        await model.retryClipIndex()
        try check(model.clipSaveResult?.recordID == partialID && model.clipSaveResult?.needsRetry == false && model.records.count == count, "更新重试复用已提交 UUID")

        let cacheBackup = root.appendingPathComponent("CacheBackup")
        try FileManager.default.moveItem(at: store.cacheDirectory, to: cacheBackup)
        try Data("blocked cache".utf8).write(to: store.cacheDirectory)
        let thumbnailURL = root.appendingPathComponent("thumbnail-failure.mov")
        await model.performClipSave(record, start: 0.3, end: 1.3, replace: false, destination: thumbnailURL)
        let thumbnailID = model.clipSaveResult!.recordID!
        try check(model.clipSaveResult?.indexed == true && model.clipSaveResult?.needsRetry == true && model.previewID == thumbnailID, "缩略图失败保留成功收录和正确预览")
        try check(model.record(thumbnailID)?.duration != nil && model.error == nil, "缩略图失败不误报导出或收录失败")
        let thumbnailBytes = try Data(contentsOf: thumbnailURL)
        try FileManager.default.removeItem(at: store.cacheDirectory)
        try FileManager.default.moveItem(at: cacheBackup, to: store.cacheDirectory)
        await model.retryClipIndex()
        try check(model.clipSaveResult?.needsRetry == false && model.clipSaveResult?.recordID == thumbnailID && model.thumbnails[thumbnailID] != nil, "缩略图恢复后可直接重试更新")
        try check((try Data(contentsOf: thumbnailURL)) == thumbnailBytes, "补缩略图不再次导出视频")
        let countAfterThumbnail = model.records.count

        // Existing destination and invalid ranges must preserve source/destination and draft.
        model.clipSaveResult = nil
        model.clipDrafts[record.id] = ClipDraft(start: 0, end: 10)
        await model.performClipSave(record, start: 0, end: 10, replace: false, destination: output)
        try check(model.clipSaveResult == nil && model.error != nil && model.clipDrafts[record.id] != nil, "导出失败不产生成功结果且保留截取草稿")
        try check((try Data(contentsOf: source)) == original && (try Data(contentsOf: output)) == firstBytes, "失败保护原片及已有目标")
        model.error = nil; model.clipSaveResult = nil
        let sourceID = record.id
        await model.performClipSave(model.record(sourceID)!, start: 0.5, end: 1.5, replace: true, destination: source)
        try check(model.clipSaveResult?.replacing == true && model.clipSaveResult?.recordID == sourceID && model.clipSaveResult?.needsRetry == false, "修改当前视频保留原 UUID 并返回当前记录")
        try check(model.records.count == countAfterThumbnail && model.previewID == sourceID && Set(model.tags(for: sourceID)) == ["生活/喂奶", "夜班"], "修改当前视频不新增记录且保留标签与预览")
        try check(abs((model.record(sourceID)?.duration ?? 0)-1) < 0.2 && (try Data(contentsOf: source)) != original, "修改当前视频更新文件与真实时长")
        print("共通过 \(passed) 项新视频保存闭环隔离检查；未操作正式 App 或正式库。")
    }
}
