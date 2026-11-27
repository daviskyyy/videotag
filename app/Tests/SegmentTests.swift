import AppKit
import SQLite3

// A1 片段（schema=3）隔离检查：只用临时目录、临时库和 ffmpeg 自造视频。
// 参数：<自造视频路径> <给 agent 读取的 v3 库输出目录>
@main
struct SegmentTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func fails(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }
    static func temp(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    static func sql(_ path: URL, _ statements: [String]) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK else { throw MediaFailure.message("无法打开测试库") }
        defer { sqlite3_close(db) }
        for statement in statements {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw MediaFailure.message("SQL 失败：" + String(cString: sqlite3_errmsg(db))) }
        }
    }
    static func scalar(_ path: URL, _ query: String) throws -> String? {
        var db: OpaquePointer?, stmt: OpaquePointer?
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }
    static let v2Schema = [
        "CREATE TABLE assets(id TEXT PRIMARY KEY,path TEXT NOT NULL UNIQUE,is_video INTEGER NOT NULL,collected_at REAL NOT NULL,duration REAL,width REAL,height REAL,source_modified REAL,source_size INTEGER,bookmark BLOB,volume_path TEXT)",
        "CREATE TABLE tags(path TEXT PRIMARY KEY)",
        "CREATE TABLE asset_tags(asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,tag_path TEXT NOT NULL REFERENCES tags(path) ON DELETE CASCADE,PRIMARY KEY(asset_id,tag_path))",
        "CREATE INDEX asset_tags_tag ON asset_tags(tag_path,asset_id)",
        "CREATE TABLE auto_import_ignored(path TEXT PRIMARY KEY,ignored_at REAL NOT NULL)",
        "CREATE TABLE removed_records(id TEXT PRIMARY KEY,operation_id TEXT NOT NULL,record BLOB NOT NULL,removed_at REAL NOT NULL,was_ignored INTEGER NOT NULL)",
        "CREATE INDEX removed_operation ON removed_records(operation_id,removed_at)",
        "CREATE TABLE import_batches(id TEXT PRIMARY KEY,created_at REAL NOT NULL)",
        "CREATE TABLE import_batch_assets(batch_id TEXT NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,asset_id TEXT NOT NULL,PRIMARY KEY(batch_id,asset_id))",
    ]
    static let a = "11111111-1111-1111-1111-111111111111", b = "22222222-2222-2222-2222-222222222222"
    static func makeV2(_ dir: URL) throws -> URL {
        let db = dir.appendingPathComponent("library.sqlite")
        try sql(db, v2Schema + [
            "INSERT INTO assets(id,path,is_video,collected_at,duration,width,height) VALUES('\(a)','/temporary-fixture/卧室.mp4',1,100,20,1080,1920)",
            "INSERT INTO assets(id,path,is_video,collected_at) VALUES('\(b)','/temporary-fixture/图.jpg',0,200)",
            "INSERT INTO tags VALUES('场景'),('场景/卧室'),('产品')",
            "INSERT INTO asset_tags VALUES('\(a)','场景/卧室'),('\(b)','产品')",
            "INSERT INTO import_batches VALUES('batch-1',100)", "INSERT INTO import_batch_assets VALUES('batch-1','\(a)')",
            "INSERT INTO removed_records VALUES('44444444-4444-4444-4444-444444444444','op','{\"id\":\"44444444-4444-4444-4444-444444444444\",\"path\":\"/temporary-fixture/旧.mp4\",\"isVideo\":true,\"collectedAt\":1,\"tags\":[\"场景/卧室\"]}',1,0)",
            "PRAGMA user_version=2"])
        return db
    }

    @MainActor static func main() async {
        do { try await run(); print("共 \(passed) 项片段检查通过；只用临时库和自造视频，未打开正式 App 或正式库。") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        try migrationChecks()
        try storeChecks()
        try filterChecks()
        try await exportChecks(video: URL(fileURLWithPath: args[1]), agentOut: URL(fileURLWithPath: args[2], isDirectory: true))
    }

    // MARK: 迁移
    static func migrationChecks() throws {
        let dir = try temp("migrate"); defer { try? FileManager.default.removeItem(at: dir) }
        let db = try makeV2(dir)
        let store = try LibraryStore(directory: dir)
        try check(try scalar(db, "PRAGMA user_version") == "3", "schema=2 的库打开后升级到 3")
        let records = try store.records()
        try check(records.count == 2 && records.first { $0.id == a }?.tags == ["场景/卧室"] && records.first { $0.id == b }?.tags == ["产品"], "迁移后原有素材、UUID 和标签不变")
        try check(try store.importBatchIDs("batch-1") == [a] && (try scalar(db, "SELECT count(*) FROM removed_records")) == "1", "迁移后收录批次与移出记录不变")
        try check(try store.tags() == ["产品", "场景", "场景/卧室"], "迁移后标签目录不变")
        try check(store.migrationBackupURL.map { FileManager.default.fileExists(atPath: $0.path) } == true && store.migrationBackupURL!.lastPathComponent.hasPrefix("pre-schema3-"), "迁移前用 VACUUM INTO 生成了备份 Backups/pre-schema3-时间.sqlite")
        try check(try scalar(store.migrationBackupURL!, "PRAGMA user_version") == "2" && (try scalar(store.migrationBackupURL!, "SELECT count(*) FROM assets")) == "2", "备份仍是 schema=2 且素材完整")
        for table in ["segments", "segment_tags", "media_text", "suggestions", "visual_prints", "analysis_state", "segment_exports"] {
            guard try scalar(db, "SELECT name FROM sqlite_master WHERE name='\(table)'") == table else { throw MediaFailure.message("缺少表 " + table) }
        }
        try check(true, "七张 schema=3 新表全部建好")

        // 注入失败：完整回滚，库仍是 v2，且下次可以正常升级。
        let failDir = try temp("migrate-fail"); defer { try? FileManager.default.removeItem(at: failDir) }
        let failDB = try makeV2(failDir)
        LibraryStore.migrationFailureForTesting = { throw MediaFailure.message("注入的迁移失败") }
        try check(fails { _ = try LibraryStore(directory: failDir) }, "迁移中途失败时打开报错")
        LibraryStore.migrationFailureForTesting = nil
        try check(try scalar(failDB, "PRAGMA user_version") == "2" && (try scalar(failDB, "SELECT name FROM sqlite_master WHERE name='segments'")) == nil, "失败后完整回滚：仍是 schema=2，没有残留新表")
        try check(try scalar(failDB, "SELECT count(*) FROM asset_tags") == "2", "失败后原有标签关联完好")
        let retried = try LibraryStore(directory: failDir)
        try check(try retried.records().count == 2 && (try scalar(failDB, "PRAGMA user_version")) == "3", "去掉故障后可以正常升级")

        let futureDir = try temp("future"); defer { try? FileManager.default.removeItem(at: futureDir) }
        try sql(futureDir.appendingPathComponent("library.sqlite"), ["PRAGMA user_version=4"])
        try check(fails { _ = try LibraryStore(directory: futureDir) }, "遇到 schema=4 的库拒绝打开，不会重建空库")
        let freshDir = try temp("fresh"); defer { try? FileManager.default.removeItem(at: freshDir) }
        let fresh = try LibraryStore(directory: freshDir)
        try check(fresh.migrationBackupURL == nil && (try scalar(fresh.databaseURL, "PRAGMA user_version")) == "3", "全新库直接建成 3，不生成多余备份")
    }

    // MARK: 片段增删改与已有逻辑同步
    static func storeChecks() throws {
        let dir = try temp("store"); defer { try? FileManager.default.removeItem(at: dir) }
        _ = try makeV2(dir)
        let store = try LibraryStore(directory: dir)
        let s1 = try store.createSegment(assetID: a, start: 2, end: 5.5, label: "  拍嗝特写 ", tags: ["动作/拍嗝"])
        try check(s1.label == "拍嗝特写" && s1.tags == ["动作/拍嗝"] && (try store.tags()).contains("动作"), "创建片段：名称去空格，标签和祖先标签写入")
        try check(fails { try store.createSegment(assetID: a, start: 5, end: 5) } && fails { try store.createSegment(assetID: a, start: 6, end: 3) }, "end ≤ start 被拒绝")
        try check(fails { try store.createSegment(assetID: a, start: 1, end: 1.05) }, "短于 0.1 秒被拒绝")
        try check(fails { try store.createSegment(assetID: a, start: 18, end: 25) }, "超出视频时长被拒绝")
        try check(fails { try store.createSegment(assetID: b, start: 0, end: 1) }, "图片不能标记片段")
        try check(fails { try sql(store.databaseURL, ["INSERT INTO segments(id,asset_id,start,\"end\",created_at) VALUES('x','\(a)',3,2,0)"]) }, "数据库 CHECK 约束也挡住 end ≤ start")
        let s2 = try store.createSegment(assetID: a, start: 8, end: 12)
        try store.updateSegment(id: s2.id, start: 9, end: 13, label: "抱起")
        try check(try store.segment(s2.id).map { "\($0.start)-\($0.end)-\($0.label ?? "")" } == "9.0-13.0-抱起", "修改片段范围和名称")
        try store.editTags(ids: [s2.id], add: ["人物/宝宝"])
        try check(try store.segment(s2.id)?.tags == ["人物/宝宝"] && (try store.records().first { $0.id == a })?.tags == ["场景/卧室"], "给片段加标签只写片段，不动原视频")

        let tree = TagTree(paths: try store.tags(), records: try store.records())
        try check(tree.nodes["场景/卧室"]?.count == 1 && tree.nodes["动作/拍嗝"]?.count == 1 && tree.nodes["人物"]?.count == 1, "标签计数 = 素材数 + 自身带此标签的片段数")
        try store.editTags(ids: [a], add: ["动作/拍嗝"])
        try check(TagTree(paths: try store.tags(), records: try store.records()).nodes["动作/拍嗝"]?.count == 2, "素材和它的片段带同一标签时各算一次（与 agent 一致）")
        try store.editTags(ids: [a], remove: ["动作/拍嗝"])

        // 全局重命名、移动到祖先、合并
        let rename = try store.planTagChange(TagEditRequest(source: "动作", scope: .library), target: "行为")
        try check(rename.affectedSegmentCount == 1 && rename.affectedCount == 1, "全局改名预览的影响数量包含片段")
        try store.applyTagChange(rename)
        try check(try store.segment(s1.id)?.tags == ["行为/拍嗝"], "全局改名同步映射片段标签")
        let toAncestor = try store.planTagChange(TagEditRequest(source: "行为/拍嗝", scope: .library), target: "行为")
        try store.applyTagChange(toAncestor, allowMerge: true)
        try check(try store.segment(s1.id)?.tags == ["行为"], "移动到祖先时片段标签一次映射，不丢失")
        try store.createTag("人物/大人")
        try store.editTags(ids: [s2.id], add: ["人物/大人"])
        let merge = try store.planTagChange(TagEditRequest(source: "人物/宝宝", scope: .library), target: "人物/大人")
        try check(merge.requiresMerge, "合并到已有标签需要确认")
        try store.applyTagChange(merge, allowMerge: true)
        try check(try store.segment(s2.id)?.tags == ["人物/大人"], "合并后片段标签去重")
        // 失败回滚
        LibraryStore.tagChangeFailureForTesting = { throw MediaFailure.message("注入失败") }
        let failing = try store.planTagChange(TagEditRequest(source: "行为", scope: .library), target: "动作2")
        try check(fails { try store.applyTagChange(failing) }, "改名中途失败报错")
        LibraryStore.tagChangeFailureForTesting = nil
        try check(try store.segment(s1.id)?.tags == ["行为"] && (try store.tags()).contains("行为") && !(try store.tags()).contains("动作2"), "失败后片段标签和标签目录完整回滚")
        // 局部编辑（右侧「编辑所选素材的标签」选中的是片段）
        let local = try store.planTagChange(TagEditRequest(source: "行为", scope: .assets([s1.id])), target: "动作/拍嗝")
        try store.applyTagChange(local)
        try check(try store.segment(s1.id)?.tags == ["动作/拍嗝"] && (try store.tags()).contains("行为"), "选中片段时局部编辑只替换该片段的关联")

        // 移出与恢复：片段、片段标签、建议一起回来，ID 不变
        try sql(store.databaseURL, ["INSERT INTO suggestions(id,asset_id,start,\"end\",tags,created_at) VALUES('sg1','\(a)',1,2,'[]',5)"])
        let operation = try store.removeFromLibrary(ids: [a])!
        try check(try store.segment(s1.id) == nil && (try scalar(store.databaseURL, "SELECT count(*) FROM segment_tags")) == "0", "移出素材时片段和片段标签级联删除")
        let renameWhileRemoved = try store.planTagChange(TagEditRequest(source: "动作", scope: .library), target: "动作类")
        try store.applyTagChange(renameWhileRemoved)
        try store.undoRemoval(operation)
        let restored = try store.records().first { $0.id == a }
        try check(restored?.allSegments.map(\.id).sorted() == [s1.id, s2.id].sorted(), "恢复后片段完整回来，片段 ID 不变")
        try check(try store.segment(s1.id)?.tags == ["动作类/拍嗝"], "移出期间的全局改名也作用于快照里的片段标签")
        try check(try scalar(store.databaseURL, "SELECT id FROM suggestions") == "sg1", "移出恢复带回建议记录")

        // 原位裁剪：平移、裁短、删除
        let s3 = try store.createSegment(assetID: a, start: 0.5, end: 1.5)
        let impact = try store.trimImpact(assetID: a, start: 3, end: 11)
        try check(impact.shifted == 2 && impact.removed == 1, "修改当前视频前能算出受影响片段数")
        try store.applyTrim(assetID: a, start: 3, end: 11)
        let afterTrim = try store.records().first { $0.id == a }!.allSegments
        try check(afterTrim.count == 2 && afterTrim.first { $0.id == s1.id }.map { "\($0.start)-\($0.end)" } == "0.0-2.5" && afterTrim.first { $0.id == s2.id }.map { "\($0.start)-\($0.end)" } == "6.0-8.0"
                  && !afterTrim.contains { $0.id == s3.id }, "裁剪后片段平移/裁短，完全落在外面的删除")

        try check(try scalar(store.databaseURL, "SELECT count(*) FROM suggestions") == "0", "裁剪后时间对不上的建议被清除（阶段 B 会重新分析）")

        // 备份 v3 往返、读取 v2 备份
        try sql(store.databaseURL, ["INSERT INTO suggestions(id,asset_id,start,\"end\",tags,created_at) VALUES('sg2','\(a)',1,2,'[]',6)",
                                    "INSERT INTO media_text(asset_id,segment_id,start,\"end\",kind,text,created_at) VALUES('\(a)','\(s1.id)',0,1,'transcript','拍一拍',1)"])
        let archive = try store.archiveData()
        try check(try LibraryStore.readArchive(archive).version == 3, "备份写成 v3")
        try store.deleteSegments(ids: [s1.id])
        try store.restore(archive)
        try check(try store.segment(s1.id)?.tags == ["动作类/拍嗝"] && (try scalar(store.databaseURL, "SELECT id FROM suggestions")) == "sg2"
                  && (try scalar(store.databaseURL, "SELECT text FROM media_text WHERE segment_id='\(s1.id)'")) == "拍一拍", "从 v3 备份恢复：片段、片段标签、建议、口播文字都回来")
        let v2Archive = #"{"format":"VideotagIndex","version":2,"exportedAt":0,"records":[{"id":"\#(a)","path":"/temporary-fixture/卧室.mp4","isVideo":true,"collectedAt":1,"tags":["场景/卧室"]}],"tags":["场景","场景/卧室"],"thumbnails":{}}"#
        try store.restore(Data(v2Archive.utf8))
        try check(try store.records().count == 1 && (try store.records().first?.allSegments.isEmpty == true), "仍能读取并恢复 v2 备份")
        let bad = #"{"format":"VideotagIndex","version":3,"exportedAt":0,"records":[{"id":"\#(a)","path":"/x.mp4","isVideo":true,"collectedAt":1,"tags":[],"segments":[{"id":"\#(b)","assetID":"\#(a)","start":5,"end":3,"source":"manual","createdAt":0,"tags":[]}]}],"tags":[],"thumbnails":{}}"#
        try check(fails { _ = try LibraryStore.readArchive(Data(bad.utf8)) }, "备份里 end ≤ start 的片段被拒绝")
    }

    // MARK: 筛选（与 agent V3Tests 同样场景）
    @MainActor static func filterChecks() throws {
        let dir = try temp("filter"); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LibraryStore(directory: dir)
        let model = LibraryModel(store: store)
        let video = MediaRecord(id: a, path: "/temporary-fixture/喂奶全过程.mp4", isVideo: true, collectedAt: 1, duration: 12, width: nil, height: nil, sourceModifiedAt: nil, sourceSize: nil, bookmark: nil, volumePath: nil,
                                tags: ["场景/卧室", "动作/喂奶"],
                                segments: [Segment(id: "33333333-3333-3333-3333-333333333333", assetID: a, start: 2, end: 5, label: "拍嗝特写", source: "manual", createdAt: 0, tags: ["动作/拍嗝"])])
        let other = MediaRecord(id: b, path: "/temporary-fixture/厨房.mp4", isVideo: true, collectedAt: 2, duration: 6, width: nil, height: nil, sourceModifiedAt: nil, sourceSize: nil, bookmark: nil, volumePath: nil, tags: ["场景/厨房"])
        model.records = [video, other]
        model.availability = [a: .available, b: .available, "33333333-3333-3333-3333-333333333333": .available]
        func ids() -> [String] { model.assets.map { $0.isSegment ? "片段" : ($0.id == a ? "整条" : "其他") } }
        model.applyFilters()
        try check(ids() == ["其他", "整条"], "全部素材默认只显示整条素材（最新收录在前）")
        model.section = .tag("场景/卧室")
        try check(ids() == ["整条"], "点「卧室」只出整条视频（片段只继承到卧室）")
        model.section = .tag("动作/拍嗝")
        try check(ids() == ["片段"], "点「拍嗝」只出片段")
        model.section = .all
        var query = LibraryQuery(); query.tags = ["场景/卧室", "动作/拍嗝"]; model.query = query
        try check(ids() == ["片段"], "卧室 + 拍嗝：父标签补足条件，只出片段")
        query = LibraryQuery(); query.text = "拍嗝特写"; model.query = query
        try check(ids() == ["片段"], "搜片段名能找到片段")
        query = LibraryQuery(); query.text = "喂奶全过程"; model.query = query
        try check(ids() == ["整条"], "只搜原文件名不单独列出片段")
        query = LibraryQuery(); query.kind = "片段"; model.query = query
        try check(ids() == ["片段"], "类型「片段」列出所有片段")
        query = LibraryQuery(); query.tags = ["动作/拍嗝"]; query.combination = .exclude; model.query = query
        try check(ids() == ["其他", "整条"], "排除条件不会把片段单独列出")
        query = LibraryQuery(); query.tags = ["动作/拍嗝"]; query.maximumDuration = 2; model.query = query
        try check(ids().isEmpty, "时长上限按片段自身长度判断")
        model.query = LibraryQuery(); model.section = .untagged
        try check(ids().isEmpty, "待打标签不含带片段的素材")
        model.section = .all
        model.openSegment("33333333-3333-3333-3333-333333333333")
        try check(model.preview?.isSegment == true && model.previewID == "33333333-3333-3333-3333-333333333333", "网格不显示片段时也能预览刚标记的片段")
        try check(model.tags(for: "33333333-3333-3333-3333-333333333333") == ["动作/拍嗝"] && model.parentRecord("33333333-3333-3333-3333-333333333333")?.id == a, "片段 ID 能查到自身标签和原视频")
    }

    // MARK: 导出复用、不覆盖、原片不变；agent 读真实 v3 库
    @MainActor static func exportChecks(video: URL, agentOut: URL) async throws {
        let dir = try temp("export"); defer { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("素材", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let source = media.appendingPathComponent("喂奶全过程.mov")
        try FileManager.default.copyItem(at: video, to: source)
        let before = try FileManager.default.attributesOfItem(atPath: source.path)
        let store = try LibraryStore(directory: dir.appendingPathComponent("库", isDirectory: true))
        try store.collect([LibraryAsset(url: source, isVideo: true)], tags: ["场景/卧室"])
        let model = LibraryModel(store: store)
        model.segmentRootOverride = dir.appendingPathComponent("Videotag片段", isDirectory: true)
        try model.reloadRecords()
        let record = model.records[0]
        let info = try await MediaEngine.inspect(source)
        try store.updateMetadata(id: record.id, duration: info.duration, width: info.width, height: info.height, url: source)
        try model.reloadRecords()
        guard let segment = model.markSegment(model.records[0], start: 3.3, end: 8.3, label: "拍嗝/特写") else { throw MediaFailure.message("检查失败：标记片段") }
        try check(model.previewID == segment.id && model.selection == [segment.id], "标记后新片段自动选中并预览")
        try check(model.changeTags(ids: [segment.id], add: ["动作/拍嗝"]) && model.tags(for: segment.id) == ["动作/拍嗝"] && model.tags(for: record.id) == ["场景/卧室"], "右侧 # 输入作用于新片段，不动原视频")
        let first = try await model.segmentFile(segment.id)
        try check(first.path.hasPrefix(model.segmentRoot.path) && first.deletingLastPathComponent().lastPathComponent == "喂奶全过程" && first.lastPathComponent == "喂奶全过程_拍嗝-特写.mov",
                  "片段文件放在 片段目录/原文件名/原文件名_片段名.mov（非法字符已替换）")
        let exported = try await MediaEngine.inspect(first)
        try check(abs(exported.duration - 5) <= 0.15, "片段文件时长 5 秒（误差 ≤ 0.15）")
        let again = try await model.segmentFile(segment.id)
        try check(again == first && model.readySegmentFile(segment.id) == first, "范围没变时复用已有文件，不重复生成")
        try check(model.updateSegmentRange(segment.id, start: 4, end: 7), "更新片段范围")
        try check(model.readySegmentFile(segment.id) == nil, "范围变了不再复用旧文件")
        let second = try await model.segmentFile(segment.id)
        try check(second != first && FileManager.default.fileExists(atPath: first.path) && second.lastPathComponent == "喂奶全过程_拍嗝-特写_2.mov", "范围变了生成新文件，旧文件保留不覆盖")
        let secondInfo = try await MediaEngine.inspect(second)
        try check(abs(secondInfo.duration - 3) <= 0.15, "新文件时长对应新范围")
        let after = try FileManager.default.attributesOfItem(atPath: source.path)
        try check((before[.size] as? Int) == (after[.size] as? Int) && (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date)
                  && FileManager.default.fileExists(atPath: source.path), "原片原名原位，大小和修改时间不变")
        try check(model.thumbnails[segment.id] != nil || FileManager.default.fileExists(atPath: store.thumbnailURL(id: segment.id).path), "片段缩略图按片段 ID 保存")

        // 给 agent 读：用 App 代码真实创建的 v3 库。
        try FileManager.default.createDirectory(at: agentOut, withIntermediateDirectories: true)
        let agentDB = agentOut.appendingPathComponent("library.sqlite")
        try? FileManager.default.removeItem(at: agentDB)
        try sql(store.databaseURL, ["VACUUM INTO '\(agentDB.path)'"])
        try "\(segment.id)\n\(record.id)\n".write(to: agentOut.appendingPathComponent("ids.txt"), atomically: true, encoding: .utf8)
        try check(FileManager.default.fileExists(atPath: agentDB.path), "导出一份 App 真实创建的 v3 库给 agent 检查")
    }
}
