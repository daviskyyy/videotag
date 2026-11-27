import AppKit

// R2 查询栏隔离检查：多词匹配、横竖屏、标签追加/切换、收藏搜索与改名同步、相关度与默认排序。
@main
struct QueryBarTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func record(_ id: String, _ name: String, video: Bool = true, collected: Double = 0,
                       duration: Double? = nil, width: Double? = nil, height: Double? = nil,
                       tags: [String] = [], segments: [Segment] = []) -> MediaRecord {
        MediaRecord(id: id, path: "/temporary-fixture/\(name)", isVideo: video, collectedAt: collected,
                    duration: duration, width: width, height: height, sourceModifiedAt: nil, sourceSize: nil,
                    bookmark: nil, volumePath: nil, tags: tags, segments: segments)
    }
    @MainActor static func main() {
        do { try run(); print("共 \(passed) 项通过") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }

    @MainActor static func run() throws {
        try orientationAndMultiWordChecks()
        try relevanceAndSortChecks()
        try sidebarTagAdditionChecks()
        try savedSearchChecks()
    }

    @MainActor static func orientationAndMultiWordChecks() throws {
        try check(MediaOrientation.of(width: 1080, height: 1920) == .vertical, "高大于宽判为竖屏")
        try check(MediaOrientation.of(width: 1920, height: 1080) == .horizontal, "宽大于高判为横屏")
        try check(MediaOrientation.of(width: 1080, height: 1080) == .square, "等宽等高判为方形")
        try check(MediaOrientation.of(width: nil, height: 1080) == nil, "缺失尺寸时方向为空")

        let seg = Segment(id: "seg1", assetID: "v1", start: 2, end: 8, label: "拍嗝特写", source: "manual", createdAt: 10, tags: ["动作/拍嗝"])
        let v1 = record("v1", "清晨卧室.mp4", collected: 1, duration: 40, width: 1080, height: 1920, tags: ["场景/卧室", "人物/宝宝"], segments: [seg])
        let v2 = record("v2", "客厅玩耍.mp4", collected: 2, duration: 20, width: 1920, height: 1080, tags: ["场景/客厅", "人物/宝宝"])
        let p1 = record("p1", "卧室合影.jpg", video: false, collected: 3, width: 1080, height: 1080, tags: ["场景/卧室"])

        // Multi-word AND matching (including full-width spaces)
        var q = LibraryQuery(); q.text = "卧室　宝宝"
        try check(q.matches(v1, availability: .available), "多词（含全角空格）同时命中路径/标签时匹配")
        try check(!q.matches(v2, availability: .available), "只命中其中一个词时不匹配")
        try check(!q.matches(p1, availability: .available), "缺少第二个词时不匹配")

        // Segment inherits parent tags/name for remaining words, requires own hit
        q = LibraryQuery(); q.text = "卧室 拍嗝"
        try check(q.matchesSegment(seg, parent: v1, availability: .available, sectionTag: nil), "多词跨父素材和片段自身时片段命中")
        q = LibraryQuery(); q.text = "卧室 宝宝"
        try check(!q.matchesSegment(seg, parent: v1, availability: .available, sectionTag: nil), "只命中父素材词时片段不单独出现")

        // Orientation filter on assets and segments
        q = LibraryQuery(); q.orientation = .vertical
        try check(q.matches(v1, availability: .available) && !q.matches(v2, availability: .available) && !q.matches(p1, availability: .available), "竖屏筛选只保留竖屏素材")
        q.kind = "片段"
        try check(q.matchesSegment(seg, parent: v1, availability: .available, sectionTag: nil), "片段继承父视频方向筛选（竖屏命中）")
        q.orientation = .horizontal
        try check(!q.matchesSegment(seg, parent: v1, availability: .available, sectionTag: nil), "竖屏视频的片段不命中横屏筛选")
    }

    @MainActor static func relevanceAndSortChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-r2-rel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(directory: root)
        let model = LibraryModel(store: store)

        let seg = Segment(id: "s1", assetID: "a1", start: 0, end: 5, label: "拍嗝", source: "manual", createdAt: 5, tags: ["动作/拍嗝"])
        let a1 = record("a1", "普通文件.mp4", collected: 10, duration: 30, tags: ["场景/卧室"], segments: [seg])
        let a2 = record("a2", "拍嗝记录.mp4", collected: 20, duration: 30, tags: ["场景/卧室"]) // filename hit = 2
        let a3 = record("a3", "日常.mp4", collected: 15, duration: 30, tags: ["动作/拍嗝记录"]) // tag contains = 3
        let a4 = record("a4", "清晨.mp4", collected: 5, duration: 30, tags: ["动作/拍嗝"]) // exact leaf tag = 4
        model.records = [a1, a2, a3, a4]
        model.availability = Dictionary(uniqueKeysWithValues: model.records.map { ($0.id, .available) })
        model.applyFilters()

        // No query conditions -> newest collected first
        try check(model.effectiveSort.key == .collected && !model.effectiveSort.ascending, "无条件时默认最新收录在前")
        try check(model.assets.map(\.id) == ["a2", "a3", "a1", "a4"], "无条件结果按最新收录排序")

        // With query -> automatically switches to relevance
        model.query.text = "拍嗝"
        try check(model.effectiveSort.key == .relevance, "有搜索条件时自动切到相关度排序")
        // s1 (exact leaf tag = 4, segment) > a4 (exact leaf tag = 4, whole) > a3 (tag contains = 3) > a2 (filename = 2)
        try check(model.assets.map(\.id) == ["s1", "a4", "a3", "a2"], "相关度排序：精确标签(片段优先) > 包含标签 > 文件名")

        // Explicit sort overrides auto-relevance
        model.sort = LibrarySort(key: .collected, ascending: true)
        try check(model.effectiveSort.key == .collected && model.effectiveSort.ascending, "用户显式选排序后尊重用户选择")
        try check(model.assets.first?.id == "a4", "显式按最早收录排序生效")

        // Switching back to relevance restores auto behavior
        model.sort = LibrarySort(key: .relevance, ascending: false)
        try check(model.effectiveSort.key == .relevance && model.assets.first?.id == "s1", "切回相关度重新按匹配度排")
        model.clearQuery()
        try check(model.effectiveSort.key == .collected && !model.effectiveSort.ascending, "清空条件后自动回到最新收录在前")
    }

    @MainActor static func sidebarTagAdditionChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-r2-tag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let u1 = root.appendingPathComponent("a.mp4"); let u2 = root.appendingPathComponent("b.mp4")
        try Data("x".utf8).write(to: u1); try Data("y".utf8).write(to: u2)
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect([LibraryAsset(url: u1, isVideo: true)], tags: ["场景/卧室", "人物/宝宝"])
        try store.collect([LibraryAsset(url: u2, isVideo: true)], tags: ["场景/卧室"])
        let model = LibraryModel(store: store)
        try model.reloadRecords()

        // Clicking tags in sidebar appends to query bar without clearing search text
        model.query.text = "a"
        model.toggleQueryTag("场景/卧室")
        try check(model.query.text == "a" && model.query.tags == ["场景/卧室"], "点左栏标签往查询栏加条件，不清空搜索词")
        model.toggleQueryTag("人物/宝宝")
        try check(model.query.tags == ["场景/卧室", "人物/宝宝"] && model.assets.count == 1, "连续点两个标签叠加筛选")
        model.toggleQueryTag("人物/宝宝")
        try check(model.query.tags == ["场景/卧室"], "再点一次已选标签将其从查询栏移除")

        // Clicking a tag while in untagged switches to all
        model.section = .untagged
        model.toggleQueryTag("人物/宝宝")
        try check(model.section == .all && model.query.tags.contains("人物/宝宝"), "在待打标签里点标签自动回到全部素材并加上条件")

        // Deleting a tag removes it from query bar chips
        model.deleteTag("人物/宝宝")
        try check(!model.query.tags.contains("人物/宝宝"), "删除标签后同步从查询栏移除对应条件")
    }

    @MainActor static func savedSearchChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-r2-saved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "videotag-saved-search-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let u1 = root.appendingPathComponent("clip.mp4")
        try Data("z".utf8).write(to: u1)
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect([LibraryAsset(url: u1, isVideo: true)], tags: ["旧场景/卧室"])
        let model = LibraryModel(store: store, savedSearchDefaults: defaults)
        try model.reloadRecords()

        var q = LibraryQuery()
        q.orientation = .vertical; q.tags = ["旧场景/卧室"]; q.text = "clip"
        model.query = q
        let autoName = SavedSearch.defaultName(for: q)
        try check(autoName.contains("竖屏") && autoName.contains("#卧室") && autoName.contains("clip"), "自动生成的收藏名称包含方向、标签和关键词")

        let saved = model.saveCurrentSearch(name: "")
        try check(saved != nil && model.savedSearches.count == 1 && model.activeSavedSearch?.id == saved?.id, "收藏当前搜索并立即可识别为当前激活")

        // Persistence across window reopen
        let reopened = LibraryModel(store: store, savedSearchDefaults: defaults)
        try check(reopened.savedSearches.count == 1 && reopened.savedSearches[0].query == q, "收藏的搜索持久化，重开后保留")

        // Rename
        model.renameSavedSearch(saved!.id, name: "竖屏卧室")
        try check(model.savedSearches[0].name == "竖屏卧室", "收藏的搜索支持重命名")

        // Global tag rename remaps saved search tags
        let plan = try model.previewTagChange(TagEditRequest(source: "旧场景", scope: .library), target: "新场景")
        try model.saveTagChange(plan)
        try check(model.savedSearches[0].query.tags == ["新场景/卧室"], "全局重命名标签时同步更新收藏的搜索里的标签路径")

        // Apply saved search
        model.clearQuery()
        try check(!model.query.hasConditions, "清空查询栏后无活跃条件")
        model.applySavedSearch(model.savedSearches[0])
        try check(model.query.orientation == .vertical && model.query.tags == ["新场景/卧室"] && model.query.text == "clip", "点击收藏的搜索完整恢复所有条件")

        // Delete & ⌘Z undo
        model.deleteSavedSearch(saved!.id)
        try check(model.savedSearches.isEmpty, "删除收藏的搜索立即生效")
        model.undoLast()
        try check(model.savedSearches.count == 1 && model.savedSearches[0].name == "竖屏卧室", "⌘Z 可撤销删除收藏的搜索")
    }
}
