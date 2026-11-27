import AppKit

// R1 反馈与撤销：提示条、⌘Z 撤销栈、最近导入/最近移出、导入不打断筛选、每日自动备份。
// 只用临时目录、临时库和自有小文件。
@main
struct FeedbackTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    @MainActor static func main() async {
        do { try await run(); print("共 \(passed) 项反馈与撤销检查通过；只用临时库和自有文件，未打开正式 App 或正式库。") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func fixture() throws -> (URL, LibraryStore, LibraryModel, [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-feedback-\(UUID().uuidString)", isDirectory: true)
        let media = root.appendingPathComponent("素材", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        var assets: [LibraryAsset] = []
        for name in ["a.mov", "b.mov", "c.jpg"] {
            let url = media.appendingPathComponent(name); try Data("own fixture".utf8).write(to: url)
            assets.append(LibraryAsset(url: url, isVideo: name.hasSuffix(".mov")))
        }
        let store = try LibraryStore(directory: root.appendingPathComponent("库", isDirectory: true))
        try store.collect(assets, tags: ["场景/卧室"])
        let model = LibraryModel(store: store)
        try model.reloadRecords()
        let ids = assets.map { asset in model.records.first { $0.path == asset.url.standardizedFileURL.path }!.id }
        for id in ids.prefix(2) { try store.updateMetadata(id: id, duration: 20, width: 100, height: 100, url: URL(fileURLWithPath: model.record(id)!.path)) }
        try model.reloadRecords()
        return (root, store, model, ids)
    }
    @MainActor static func run() async throws {
        let (root, store, model, ids) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let (a, b, c) = (ids[0], ids[1], ids[2])

        // 移出 → 提示条带撤销 → ⌘Z 恢复
        model.selection = [a, b]
        model.removeSelectionFromLibrary()
        try check(model.records.count == 1 && model.toast?.actions.map(\.title) == ["撤销"], "移出后出现带「撤销」的提示条")
        try check(model.toast?.message.contains("原文件保留") == true && model.undoTitle == "移出 2 项", "提示说明原文件保留，⌘Z 菜单显示「撤销移出 2 项」")
        try check(model.recentRemovals.first?.names.sorted() == ["a.mov", "b.mov"], "「最近移出」列出这次移出的文件名")
        model.undoLast()
        try check(model.records.count == 3 && model.undoStack.isEmpty && model.toast?.message.hasPrefix("已撤销") == true, "⌘Z 撤销移出，素材回来")
        try check(model.recentRemovals.isEmpty, "撤销后不再出现在最近移出")
        try check(FileManager.default.fileExists(atPath: model.record(a)!.path), "原文件始终在原处")
        // 从最近移出里恢复（不靠撤销栈）
        model.selection = [c]; model.removeSelectionFromLibrary()
        let removal = try (model.recentRemovals.first?.id).requireValue()
        model.restoreRemoval(removal)
        try check(model.record(c) != nil && model.recentRemovals.isEmpty, "在「最近移出」里点恢复，素材回来")

        // 删除标签：无弹窗，撤销后素材和片段关联都回来
        let segment = try store.createSegment(assetID: a, start: 1, end: 4, tags: ["场景/卧室/床边"])
        try model.reloadRecords()
        model.deleteTag("场景/卧室")
        try check(model.tags(for: a).isEmpty && model.tags(for: segment.id).isEmpty && !model.tagPaths.contains("场景/卧室"), "删除父标签同时删掉子标签及关联")
        try check(model.toast?.message.contains("3 项素材") == true && model.toast?.message.contains("1 个片段") == true, "提示写明影响了多少素材和片段")
        model.undoLast()
        try check(Set(model.tags(for: a)) == ["场景/卧室"] && model.tags(for: segment.id) == ["场景/卧室/床边"] && model.tags(for: c) == ["场景/卧室"], "撤销删除标签：素材和片段的关联原样回来")

        // 批量改标签：撤销只回退真正变化的部分
        _ = model.changeTags(ids: [a], add: ["人物/宝宝"])
        try check(model.toast == nil || model.toast?.message.contains("人物/宝宝") != true, "给单个素材加一个标签不弹提示（但可以 ⌘Z）")
        _ = model.changeTags(ids: [a, b, c], add: ["人物/宝宝"])
        try check(model.toast?.message == "已给 3 项添加 #人物/宝宝", "批量加标签弹出提示")
        model.undoLast()
        try check(model.tags(for: a).contains("人物/宝宝") && !model.tags(for: b).contains("人物/宝宝") && !model.tags(for: c).contains("人物/宝宝"), "撤销批量添加：原来就有的保留，新加的去掉")
        model.undoLast()
        try check(!model.tags(for: a).contains("人物/宝宝"), "再按 ⌘Z 撤销更早的单个添加")
        _ = model.changeTags(ids: [c], remove: ["场景/卧室"])
        try check(model.toast?.message == "已移除标签 #场景/卧室", "移除标签弹出带撤销的提示")
        model.undoLast()
        try check(model.tags(for: c) == ["场景/卧室"], "撤销移除标签")

        // 片段：标记可撤销，删除可撤销且 ID 不变
        let marked = try model.markSegment(model.record(b)!, start: 2, end: 6).requireValue()
        try check(model.toast?.message.contains("已标记片段") == true && model.undoTitle == "标记片段", "标记片段后可撤销")
        model.undoLast()
        try check(model.segment(marked.id) == nil, "撤销标记片段")
        model.deleteSegments([segment.id])
        try check(model.segment(segment.id) == nil && model.toast?.actions.first?.title == "撤销", "删除片段不弹确认框，直接给撤销")
        model.undoLast()
        try check(model.segment(segment.id)?.tags == ["场景/卧室/床边"] && model.segment(segment.id)?.start == 1, "撤销删除片段：同一个 ID、范围和标签")

        // 最近导入与撤销一批
        let batch = try store.createImportBatch()
        let extra = root.appendingPathComponent("素材/d.mov"); try Data("own".utf8).write(to: extra)
        _ = try store.importDiscovered([LibraryAsset(url: extra, isVideo: true)], batch: batch, tags: [], respectIgnored: false)
        try model.reloadRecords()
        try check(model.recentBatches.first?.id == batch && model.recentBatches.first?.count == 1, "「最近导入」按批次列出，带数量")
        model.query.text = "d.mov"; model.section = .batch(batch)
        try check(model.sectionTitle.hasPrefix("导入 · 今天"), "查看一批时标题写明是哪一次导入")
        model.undoImport(batch, confirm: false)
        try check(model.records.count == 3 && model.section == .all && model.recentBatches.first?.id != batch, "撤销这批导入：只移出这批新增")
        try check(model.toast?.actions.first?.title == "撤销", "撤销导入本身也能再撤销")
        model.undoLast()
        try check(model.records.count == 4, "撤销「撤销导入」，这批回来")

        // 导入不打断当前筛选
        let folder = root.appendingPathComponent("新素材", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("own".utf8).write(to: folder.appendingPathComponent("e.mov"))
        model.section = .tag("场景/卧室"); var query = LibraryQuery(); query.text = "a"; model.query = query
        model.startImport(roots: [folder], recursive: true, tags: [], respectIgnored: false)
        try check(model.query.text == "a" && model.section == .tag("场景/卧室"), "开始导入不清空搜索词和当前标签")
        for _ in 0..<100 where model.importRunning { try await Task.sleep(nanoseconds: 100_000_000) }
        try check(!model.importRunning && model.records.count == 5, "后台导入完成")
        try check(model.toast?.message.contains("新增 1 项") == true && model.toast?.actions.map(\.title) == ["查看", "撤销…"], "导入完成提示带「查看」「撤销…」")

        // 每日自动备份：每天一份、不含缩略图、最多 7 份，恢复时不删已有缩略图
        let backups = store.directory.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: backups)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        try check(try store.autoBackupIfNeeded(now: day) != nil && (try store.autoBackupIfNeeded(now: day)) == nil, "同一天只自动备份一次")
        for offset in 1...9 { try store.autoBackupIfNeeded(now: day.addingTimeInterval(Double(offset) * 86_400)) }
        let autos = try FileManager.default.contentsOfDirectory(atPath: backups.path).filter { $0.hasPrefix("auto-") }
        try check(autos.count == 7, "自动备份只保留最近 7 份")
        let latest = backups.appendingPathComponent(autos.sorted().last!)
        let archive = try LibraryStore.readArchive(Data(contentsOf: latest))
        try check(archive.thumbnails.isEmpty && archive.records.count == 5, "自动备份含全部索引、不含缩略图")
        try Data("thumb".utf8).write(to: store.thumbnailURL(id: a))
        try store.restore(Data(contentsOf: latest))
        try check(FileManager.default.fileExists(atPath: store.thumbnailURL(id: a).path), "从自动备份恢复不会删掉已有缩略图")

        // 状态文字都以提示条出现
        model.status = "测试提示"
        try check(model.toast?.message == "测试提示" && model.toast?.actions.isEmpty == true, "普通状态信息以短提示出现，不再占底部状态栏")
    }
}

extension Optional {
    func requireValue() throws -> Wrapped { guard let self else { throw MediaFailure.message("检查失败：缺少预期的值") }; return self }
}
