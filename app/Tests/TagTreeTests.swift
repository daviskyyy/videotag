import Foundation

@main
struct TagTreeTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func record(_ id: String, _ tags: [String]) -> MediaRecord {
        MediaRecord(id: id, path: "/temporary-fixture/\(id).mp4", isVideo: true, collectedAt: 0,
                    duration: nil, width: nil, height: nil, sourceModifiedAt: nil, sourceSize: nil,
                    bookmark: nil, volumePath: nil, tags: tags)
    }
    @MainActor static func main() {
        do { try run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() throws {
        let records = [record("a", ["家庭", "家庭/喂奶/夜班", "家庭/喂奶/白班"]),
                       record("b", ["家庭/喂奶/夜班"]), record("c", ["家庭/睡觉", "工作/视频2"]),
                       record("a", ["工作/视频10"])]
        let paths = ["空标签", "家庭/喂奶/夜班", "家庭/喂奶/白班", "家庭/睡觉", "工作/视频2", "工作/视频10"]
        let tree = TagTree(paths: paths, records: records)
        try check(tree.nodes["家庭"]?.count == 3 && tree.nodes["家庭/喂奶"]?.count == 2,
                  "同一素材命中多个子标签或直接命中父标签时，各层按 UUID 去重")
        try check(tree.nodes["家庭/喂奶/夜班"]?.count == 2 && tree.nodes["家庭/喂奶/白班"]?.count == 1,
                  "叶子计数与父级聚合各自正确")
        try check(tree.nodes["工作"]?.count == 2, "重复 UUID 的多份关联合并后再统计")
        try check(tree.nodes["空标签"]?.count == 0 && tree.nodes["空标签"]?.hasChildren == false, "空标签保留零计数且没有三角")
        try check(tree.nodes["工作"]?.children == ["工作/视频2", "工作/视频10"], "同级数字名称按自然顺序排列")
        try check(TagTree(paths: paths.reversed(), records: records.reversed()).roots == tree.roots,
                  "输入顺序不影响标签树同级顺序")
        let onlyLeaf = TagTree(paths: ["祖先/子/叶"], records: [])
        try check(onlyLeaf.roots == ["祖先"] && onlyLeaf.nodes["祖先/子"]?.children == ["祖先/子/叶"],
                  "缺省祖先可从完整路径派生，层级不丢失")
        let repeatedTitle = TagTree(paths: ["同名/同名/叶"], records: [])
        try check(repeatedTitle.nodes["同名/同名"]?.title == "同名" && repeatedTitle.nodes.count == 3,
                  "同名层级使用完整路径作为独立身份")

        let expansion = TagTreeExpansion()
        expansion.reconcile(TagTree()); expansion.reconcile(tree)
        try check(expansion.paths == Set(tree.roots).intersection(tree.branches), "首次载入展开根层，空库初始化不提前覆盖默认值")
        try check(tree.visibleRows(expanded: expansion.paths).contains { $0.path == "家庭/喂奶" }
                  && !tree.visibleRows(expanded: expansion.paths).contains { $0.path == "家庭/喂奶/夜班" },
                  "首次展示一级子标签，未展开的更深层保持隐藏")
        expansion.toggle("家庭/喂奶", in: tree)
        try check(tree.visibleRows(expanded: expansion.paths).contains { $0.path == "家庭/喂奶/夜班" }, "三角展开只显示所属子树")
        expansion.toggle("家庭", in: tree)
        try check(!tree.visibleRows(expanded: expansion.paths).contains { $0.path.hasPrefix("家庭/") }, "收起父层隐藏所有后代")
        expansion.toggle("家庭", in: tree)
        try check(tree.visibleRows(expanded: expansion.paths).contains { $0.path == "家庭/喂奶/夜班" }, "重开父层恢复原子层展开状态")
        let beforeLeaf = expansion.paths
        expansion.toggle("空标签", in: tree)
        try check(expansion.paths == beforeLeaf, "叶子不执行折叠操作")
        expansion.toggle("家庭", in: tree)
        expansion.reveal("家庭/喂奶/夜班", in: tree)
        try check(expansion.paths.contains("家庭") && expansion.paths.contains("家庭/喂奶"), "跳转深层标签自动展开全部祖先")
        let beforeMissing = expansion.paths
        expansion.reveal("不存在/标签", in: tree)
        try check(expansion.paths == beforeMissing, "无效目标不留下虚假展开路径")

        let suite = "Videotag-tree-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let persisted = TagTreeExpansion(defaults: defaults)
        persisted.reconcile(tree)
        for path in persisted.paths { persisted.toggle(path, in: tree) }
        let reopened = TagTreeExpansion(defaults: defaults); reopened.reconcile(tree)
        try check(reopened.paths.isEmpty, "重开保留全部收起，不将空数组误当首次使用")
        reopened.reveal("家庭/喂奶/夜班", in: tree)
        let revealedAgain = TagTreeExpansion(defaults: defaults); revealedAgain.reconcile(tree)
        try check(revealedAgain.paths == ["家庭", "家庭/喂奶"], "自动定位产生的展开状态可持久化")
        revealedAgain.reconcile(TagTree(paths: ["空标签"], records: []))
        try check(revealedAgain.paths.isEmpty, "删除或恢复后清理已不存在的展开分支")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-tree-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["a.mp4", "b.mp4"].map { root.appendingPathComponent($0) }
        for url in urls { try Data("owned synthetic fixture".utf8).write(to: url) }
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect(urls.map { LibraryAsset(url: $0, isVideo: true) }, tags: [])
        let model = LibraryModel(store: store, sidebarDefaults: defaults)
        try model.reloadRecords()
        let ids = Set(model.records.map(\.id))
        try check(model.untaggedCount == 2, "载入时统一缓存待打标签数量")
        try check(model.changeTags(ids: ids, add: ["根/子/叶", "根/另一个"]), "批量标签操作接入现有事务")
        try check(model.count(tag: "根") == 2 && model.count(tag: "根/子") == 2 && model.untaggedCount == 0,
                  "标签保存后刷新树计数且不按关联数重复计数")
        model.query.kind = "视频"; model.selection = ids; model.previewID = ids.sorted().first
        let savedQuery = model.query, savedSection = model.section, savedAssets = model.assets.map(\.id), savedPreview = model.previewID
        model.toggleTagExpansion("根")
        try check(model.query == savedQuery && model.section == savedSection && model.assets.map(\.id) == savedAssets
                  && model.selection == ids && model.previewID == savedPreview,
                  "点击三角不改变筛选、选择、素材结果或预览")
        model.showTag("根/子/叶")
        try check(model.section == .tag("根/子/叶") && model.query == LibraryQuery(), "点击标签继续使用原有父子筛选导航")
        try check(model.visibleTagRows.contains { $0.path == "根/子/叶" } && model.sidebarReveal?.path == "根/子/叶",
                  "素材标签跳转生成可见目标和侧栏定位请求")
        let beforeSidebarClick = model.expandedTagPaths
        model.showTag("根", revealInSidebar: false)
        try check(model.sidebarReveal == nil && model.expandedTagPaths == beforeSidebarClick && model.section == .tag("根"),
                  "侧栏原地点击只筛选，不滚动定位或改动展开状态")
        model.showTag("根/子/叶")
        let request = model.sidebarReveal!.id
        model.toggleTagExpansion("根")
        try check(model.section == .tag("根/子/叶") && model.selection == ids, "收起当前标签祖先不会取消当前筛选或选择")
        model.showTag("根/子/叶")
        try check(model.sidebarReveal?.id != request && model.visibleTagRows.contains { $0.path == "根/子/叶" },
                  "重复跳转同一标签也重新展开和定位")
        model.toggleTagExpansion("根")
        try model.reloadRecords()
        try check(!model.expandedTagPaths.contains("根"), "普通索引刷新不擅自重开用户收起的分支")
        let secondModel = LibraryModel(store: store, sidebarDefaults: defaults)
        try secondModel.reloadRecords()
        try check(secondModel.expandedTagPaths == model.expandedTagPaths, "新素材库窗口读取同一隔离偏好的展开状态")
        model.mediaBusy = true
        let busyPaths = model.expandedTagPaths
        model.toggleTagExpansion("根")
        try check(model.expandedTagPaths == busyPaths, "互斥媒体操作期间不接收侧栏切换")
        model.mediaBusy = false
        let first = ids.sorted()[0], second = ids.sorted()[1]
        try store.editTags(ids: [first], remove: ["根/子/叶", "根/另一个"])
        try model.reloadRecords()
        try check(model.count(tag: "根") == 1 && model.untaggedCount == 1, "移除关联后父级计数与待打标签同步更新")
        let removal = try store.removeFromLibrary(ids: [second])!
        try model.reloadRecords()
        try check(model.count(tag: "根") == 0 && model.tagTree.nodes["根"] != nil, "移出素材后保留零计数标签节点")
        try store.undoRemoval(removal); try model.reloadRecords()
        try check(model.count(tag: "根") == 1 && !model.expandedTagPaths.contains("根"), "恢复素材刷新计数并保持折叠偏好")

        let deep = (1...32).map { "层\($0)" }.joined(separator: "/")
        let deepTree = TagTree(paths: [deep], records: [])
        try check(deepTree.visibleRows(expanded: deepTree.branches).count == 32 && deepTree.nodes[deep]?.depth == 31,
                  "最大支持层级完整派生，不因显示缩进限制丢失路径")
        let many = (0..<10_000).map { record("item\($0)", ["集合/标签\($0 % 50)/条目\($0 % 200)"]) }
        let start = Date()
        let large = TagTree(records: many)
        let milliseconds = Date().timeIntervalSince(start) * 1000
        try check(large.nodes.count == 251 && large.nodes["集合"]?.count == 10_000 && large.nodes["集合/标签1"]?.count == 200,
                  "一万条内存记录统一派生树与去重计数，无个人文件扫描")
        print(String(format: "一万条内存记录构建树与计数：%.1f ms（本机单次记录，不等于 GUI 性能验收）", milliseconds))
        print("\(passed) 项标签树检查通过；仅自有临时文件、临时索引与隔离偏好，未打开正式 App 或访问正式素材库。")
    }
}
