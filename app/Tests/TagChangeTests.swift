import Foundation
import SQLite3

@main
struct TagChangeTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func rejected(_ label: String, _ body: () throws -> Void) throws {
        var failed = false
        do { try body() } catch { failed = true }
        try check(failed, label)
    }
    static func sql(_ url: URL, _ command: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw MediaFailure.message("fixture open failed") }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else { throw MediaFailure.message("fixture SQL failed") }
    }
    struct Snapshot: Codable {
        let id: String
        let operation: String
        let record: MediaRecord
        let time: Double
        let ignored: Int
    }
    static func snapshots(_ store: LibraryStore) throws -> [Snapshot] {
        var db: OpaquePointer?, stmt: OpaquePointer?
        guard sqlite3_open_v2(store.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw MediaFailure.message("fixture read failed") }
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_prepare_v2(db, "SELECT id,operation_id,record,removed_at,was_ignored FROM removed_records ORDER BY id", -1, &stmt, nil) == SQLITE_OK else { throw MediaFailure.message("fixture query failed") }
        var result: [Snapshot] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bytes = sqlite3_column_blob(stmt, 2)!
            let record = try JSONDecoder().decode(MediaRecord.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2))))
            result.append(Snapshot(id: String(cString: sqlite3_column_text(stmt, 0)), operation: String(cString: sqlite3_column_text(stmt, 1)),
                                   record: record, time: sqlite3_column_double(stmt, 3), ignored: Int(sqlite3_column_int(stmt, 4))))
        }
        return result
    }
    struct State: Codable {
        let tags: [String]
        let records: [MediaRecord]
        let removed: [Snapshot]
        let ignored: [String]
    }
    static func fingerprint(_ store: LibraryStore) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(State(tags: store.tags(), records: store.records(), removed: snapshots(store), ignored: store.ignoredImportPaths().sorted()))
    }
    @MainActor static func main() {
        do { try run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-tag-change-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String, _ items: [(String, [String])]) throws -> LibraryStore {
            let directory = root.appendingPathComponent(name)
            let store = try LibraryStore(directory: directory.appendingPathComponent("Index"))
            for (name, tags) in items {
                let url = directory.appendingPathComponent(name + ".mp4")
                try Data(("owned fixture " + name).utf8).write(to: url)
                try store.collect([LibraryAsset(url: url, isVideo: true)], tags: tags)
            }
            return store
        }
        func asset(_ store: LibraryStore, _ name: String) throws -> MediaRecord {
            try store.records().first { URL(fileURLWithPath: $0.path).lastPathComponent == name + ".mp4" }!
        }

        let local = try fixture("local", [("a", ["旧/标签", "新/已有", "旧/标签/子"]), ("b", ["其他"]), ("c", ["旧/标签"])])
        let a = try asset(local, "a"), b = try asset(local, "b"), c = try asset(local, "c")
        let localRequest = TagEditRequest(source: "旧/标签", scope: .assets([a.id, b.id]))
        let localBefore = try fingerprint(local)
        let localPlan = try local.planTagChange(localRequest, target: "新/已有")
        try check(localPlan.affectedCount == 1 && localPlan.duplicateCount == 1 && !localPlan.requiresMerge, "局部编辑仅预览真正带原标签的所选素材")
        try check(try fingerprint(local) == localBefore, "预览目标与取消流程不改索引")
        try local.applyTagChange(localPlan)
        try check(try Set(asset(local, "a").tags) == ["新/已有", "旧/标签/子"], "局部编辑替换精确关联，目标去重且子标签不变")
        try check(try asset(local, "b").tags == b.tags && asset(local, "c").tags == c.tags, "所选但无原标签的素材及未选素材均不被补打")
        try check(try local.tags().contains("旧/标签"), "局部编辑不重命名全局标签")
        let noOp = try local.planTagChange(TagEditRequest(source: "旧/标签/子", scope: .assets([a.id])), target: "旧/标签/子")
        try check(noOp.isNoOp, "相同路径识别为无需修改")
        try rejected("相同路径不执行写入") { try local.applyTagChange(noOp) }
        try rejected("无有效原关联时拒绝局部编辑") { _ = try local.planTagChange(localRequest, target: "新名") }

        let global = try fixture("global", [("a", ["素材/家庭", "素材/家庭/夜班"]), ("b", ["素材/家庭/白班"]),
                                            ("c", ["素材/其他"]), ("d", ["素材/家庭/夜班", "独立"])])
        let originalA = try asset(global, "a"), d = try asset(global, "d")
        try Data("owned thumbnail fixture".utf8).write(to: global.thumbnailURL(id: d.id))
        let removal = try global.removeFromLibrary(ids: [d.id])!
        let removedBefore = try snapshots(global)[0]
        let before = try fingerprint(global)
        let request = TagEditRequest(source: "素材/家庭", scope: .library)
        let plan = try global.planTagChange(request, target: "生活/宝宝")
        try check(plan.affectedCount == 2 && plan.removedTags.count == 1 && plan.catalogMapping.count == 3, "全局预览包含子树、素材与移出恢复记录数量")
        try check(try fingerprint(global) == before, "全局预览是只读操作")
        try global.applyTagChange(plan)
        try check(try Set(asset(global, "a").tags) == ["生活/宝宝", "生活/宝宝/夜班"], "全局改名同步直接标签和子路径")
        try check(try asset(global, "a").id == originalA.id && asset(global, "a").collectedAt == originalA.collectedAt,
                  "全局改名保持素材身份与收录时间")
        try check(try asset(global, "c").tags == ["素材/其他"], "路径前缀的其他分支保持不变")
        try check(try !global.tags().contains { TagPath.includes("素材/家庭", $0) } && global.tags().contains("生活"), "移除旧子树并补齐新祖先")
        let removedAfter = try snapshots(global)[0]
        try check(Set(removedAfter.record.tags) == ["生活/宝宝/夜班", "独立"], "移出快照同步改写标签，保留不相关关联")
        try check(removedAfter.id == removedBefore.id && removedAfter.operation == removedBefore.operation
                  && removedAfter.time == removedBefore.time && removedAfter.ignored == removedBefore.ignored
                  && removedAfter.record.path == removedBefore.record.path, "改名保留恢复操作身份、时间、原路径与忽略状态")
        try global.undoRemoval(removal)
        try check(try Set(asset(global, "d").tags) == ["生活/宝宝/夜班", "独立"] && !global.tags().contains("素材/家庭/夜班"),
                  "撤销移出恢复新标签，不复活旧路径")
        try check(try Data(contentsOf: global.thumbnailURL(id: d.id)) == Data("owned thumbnail fixture".utf8), "恢复缩略图缓存保持原内容")
        try check(try Data(contentsOf: originalA.asset.url) == Data("owned fixture a".utf8), "改名不修改或移动原媒体")
        let archive = try global.archiveData(), restored = try LibraryStore(directory: root.appendingPathComponent("Restore"))
        try restored.restore(archive)
        try check(try LibraryStore.readArchive(archive).version == 2 && Set(asset(restored, "a").tags) == Set(asset(global, "a").tags),
                  "重命名后备份恢复沿用 v2 并保留结果")
        let reopened = try LibraryStore(directory: global.directory)
        try check(try reopened.tags() == global.tags(), "新连接读回完整新路径")

        let merge = try fixture("merge", [("a", ["源/子", "目标/子"]), ("b", ["源/子"]), ("c", ["目标/其他"]), ("d", ["源/子", "目标/子"])])
        let md = try asset(merge, "d"), mergeRemoval = try merge.removeFromLibrary(ids: [md.id])!
        let mergePlan = try merge.planTagChange(TagEditRequest(source: "源", scope: .library), target: "目标")
        try check(mergePlan.requiresMerge && mergePlan.collisions == ["目标", "目标/子"], "已有同名父子路径列为需确认的合并")
        let mergeBefore = try fingerprint(merge)
        try rejected("未确认合并不执行全局改名") { try merge.applyTagChange(mergePlan) }
        try check(try fingerprint(merge) == mergeBefore, "拒绝合并不留下新路径或半份关联")
        try merge.applyTagChange(mergePlan, allowMerge: true)
        try check(try asset(merge, "a").tags == ["目标/子"] && asset(merge, "c").tags == ["目标/其他"], "合并去重并保留目标原有分支")
        try merge.undoRemoval(mergeRemoval)
        try check(try asset(merge, "d").tags == ["目标/子"], "合并后的恢复快照也去重")
        try check(try TagTree(paths: merge.tags(), records: merge.records()).nodes["目标"]?.count == 4, "合并后计数按素材去重")
        let mergeState = try fingerprint(merge)
        try rejected("禁止移入自身后代") { _ = try merge.planTagChange(TagEditRequest(source: "目标", scope: .library), target: "目标/子/再下一层") }
        try rejected("拒绝带触发井号的存储路径") { _ = try merge.planTagChange(TagEditRequest(source: "目标", scope: .library), target: "#新") }
        try rejected("父路径有效但映射子路径超过层级限制时整体拒绝") {
            _ = try merge.planTagChange(TagEditRequest(source: "目标", scope: .library), target: (1...32).map { "层\($0)" }.joined(separator: "/"))
        }
        try check(try fingerprint(merge) == mergeState, "无效目标不改库")

        let overlap = try fixture("overlap", [("a", ["A/B", "A/B/B", "A/B/B/C"]), ("b", ["A/B/B"]), ("c", ["A"])])
        let overlapPlan = try overlap.planTagChange(TagEditRequest(source: "A/B", scope: .library), target: "A")
        try overlap.applyTagChange(overlapPlan, allowMerge: true)
        try check(try Set(asset(overlap, "a").tags) == ["A", "A/B", "A/B/C"] && asset(overlap, "b").tags == ["A/B"],
                  "移动到祖先时用原关联一次映射，重叠路径不被二次改写或误删")
        let caseOnly = try fixture("case", [("a", ["Case/Child"])])
        try caseOnly.applyTagChange(caseOnly.planTagChange(TagEditRequest(source: "Case", scope: .library), target: "case"))
        try check(try asset(caseOnly, "a").tags == ["case/Child"], "支持仅修改大小写")

        let stale = try fixture("stale", [("a", ["源/子"])])
        let staleRequest = TagEditRequest(source: "源", scope: .library)
        let stalePlan = try stale.planTagChange(staleRequest, target: "新")
        try stale.createTag("源/新增")
        let staleBefore = try fingerprint(stale)
        try rejected("预览后子树变化时拒绝过期计划") { try stale.applyTagChange(stalePlan) }
        try check(try fingerprint(stale) == staleBefore, "过期计划不覆盖期间新增的标签")
        let associationPlan = try stale.planTagChange(staleRequest, target: "新")
        let sa = try asset(stale, "a")
        try stale.editTags(ids: [sa.id], add: ["别的关联"])
        try rejected("同一素材的关联变化也会使预览失效") { try stale.applyTagChange(associationPlan) }

        let rollback = try fixture("rollback", [("a", ["源/子"]), ("d", ["源/子"])])
        let rd = try asset(rollback, "d"), rollbackRemoval = try rollback.removeFromLibrary(ids: [rd.id])!
        let rollbackPlan = try rollback.planTagChange(TagEditRequest(source: "源", scope: .library), target: "新")
        let rollbackBefore = try fingerprint(rollback)
        try sql(rollback.databaseURL, "CREATE TRIGGER reject_rename BEFORE DELETE ON tags WHEN OLD.path='源' BEGIN SELECT RAISE(ABORT,'injected fixture failure'); END;")
        try rejected("后段 SQL 写入失败会使全局修改失败") { try rollback.applyTagChange(rollbackPlan) }
        try check(try fingerprint(rollback) == rollbackBefore, "后段失败完整回滚目录、素材关联与已改写的恢复快照")
        try sql(rollback.databaseURL, "DROP TRIGGER reject_rename;")
        try rollback.applyTagChange(rollbackPlan)
        try rollback.undoRemoval(rollbackRemoval)
        try check(try asset(rollback, "d").tags == ["新/子"], "失败清除后同一计划可安全重试并恢复新标签")

        let snapshotOnly = try fixture("snapshot-only", [("d", ["源/旧子"])])
        let sd = try asset(snapshotOnly, "d"), snapshotRemoval = try snapshotOnly.removeFromLibrary(ids: [sd.id])!
        try snapshotOnly.deleteTag("源/旧子")
        let snapshotPlan = try snapshotOnly.planTagChange(TagEditRequest(source: "源", scope: .library), target: "新")
        try snapshotOnly.applyTagChange(snapshotPlan)
        try check(try !snapshotOnly.tags().contains("新/旧子"), "仅存在于恢复快照中的子路径不提前生成空标签")
        try snapshotOnly.undoRemoval(snapshotRemoval)
        try check(try asset(snapshotOnly, "d").tags == ["新/旧子"] && !snapshotOnly.tags().contains("源/旧子"),
                  "恢复历史中已从目录删掉的子标签时也映射到新路径")

        let models = try fixture("models", [("a", ["旧/子", "旧/子/叶"]), ("b", ["其他"])])
        let suite = "Videotag-tag-change-tests-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstModel = LibraryModel(store: models, sidebarDefaults: defaults)
        let secondModel = LibraryModel(store: try LibraryStore(directory: models.directory), sidebarDefaults: defaults)
        try firstModel.reloadRecords(); try secondModel.reloadRecords()
        let ma = try asset(models, "a"), mb = try asset(models, "b")
        for model in [firstModel, secondModel] {
            model.showTag("旧/子/叶"); model.query.tags = ["旧/子"]
            model.selection = [ma.id]; model.previewID = ma.id
            model.rememberTagUse(["旧/子/叶", "其他"])
        }
        let modelRequest = TagEditRequest(source: "旧", scope: .library)
        let modelPlan = try firstModel.previewTagChange(modelRequest, target: "新")
        secondModel.mediaBusy = true
        try check(!firstModel.canEditTags, "同一素材库另一窗口保存视频时禁用标签编辑")
        try rejected("其他窗口正在保存时不能提交已有预览") { try firstModel.saveTagChange(modelPlan) }
        secondModel.mediaBusy = false; secondModel.importRunning = true
        try rejected("另一窗口正在收录时不能生成修改预览") { _ = try firstModel.previewTagChange(modelRequest, target: "新") }
        secondModel.importRunning = false
        try firstModel.saveTagChange(modelPlan)
        let selectedIDs: Set<String> = [ma.id]
        let synchronized = [firstModel, secondModel].allSatisfy { model in
            let filterMatches = model.section == LibrarySection.tag("新/子/叶") && model.query.tags == ["新/子"]
            let selectionMatches = model.selection == selectedIDs && model.previewID == ma.id
            return filterMatches && selectionMatches
        }
        try check(synchronized, "全局改名刷新所有窗口，结构筛选与选择预览保持对应")
        try check([firstModel, secondModel].allSatisfy { $0.expandedTagPaths.contains("新/子") && !$0.expandedTagPaths.contains("旧")
                  && $0.recentTagPaths.first == "新/子/叶" }, "各窗口的展开路径与最近使用同步映射")
        try check(secondModel.lastTagRename?.plan.remapped(["旧/子/叶", "其他"]) == ["新/子/叶", "其他"],
                  "向待收录标签草稿发布路径变更，避免沿用旧继承标签")
        firstModel.beginTagEdit("新/子/叶", scope: .assets([ma.id, mb.id]))
        let localModelPlan = try firstModel.previewTagChange(firstModel.tagEditRequest!, target: "替代")
        let event = secondModel.lastTagRename?.id
        try firstModel.saveTagChange(localModelPlan)
        try check(try asset(models, "b").tags == ["其他"] && models.tags().contains("新/子/叶"), "模型层局部编辑不误改其他素材或全局名称")
        try check(firstModel.selection.isEmpty && firstModel.previewID == nil && firstModel.recentTagPaths.first == "替代", "素材不再符合原标签筛选时正常离开结果，目标更新最近使用")
        try check(secondModel.lastTagRename?.id == event, "局部替换不发布全局重命名事件")
        print("\(passed) 项标签编辑检查通过；仅自有临时文件、临时库、隔离偏好与注入故障，未打开正式 App 或修改正式数据。")
    }
}
