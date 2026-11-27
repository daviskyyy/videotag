import AppKit

// 第 6 项（卡片标签全部换行）与第 8 项（排序）的隔离检查：临时库、虚构路径，不读正式库。
@main
struct GridSortTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func record(_ id: String, _ name: String, video: Bool = true, collected: Double = 0, modified: Double? = nil,
                       duration: Double? = nil, tags: [String] = []) -> MediaRecord {
        MediaRecord(id: id, path: "/temporary-fixture/\(name)", isVideo: video, collectedAt: collected, duration: duration,
                    width: nil, height: nil, sourceModifiedAt: modified, sourceSize: nil, bookmark: nil, volumePath: nil, tags: tags)
    }
    @MainActor static func main() {
        do { try run(); print("共 \(passed) 项通过") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() throws {
        try layoutChecks()
        try sortChecks()
        try modelChecks()
    }

    @MainActor static func layoutChecks() throws {
        let width: CGFloat = 180
        let many = (1...9).map { "家庭/宝宝/动作\($0)" }
        let (frames, height) = CardLayout.tagFrames(many, width: width)
        try check(frames.count == many.count, "九个标签全部有位置，没有 +N 截断")
        try check(frames.allSatisfy { $0.minX >= CardLayout.inset - 0.01 && $0.maxX <= width - CardLayout.inset + 0.01 }, "所有标签都在卡片左右边距之内")
        var overlaps = false
        for i in frames.indices { for j in frames.indices where i < j { if frames[i].intersects(frames[j]) { overlaps = true } } }
        try check(!overlaps, "标签之间互不重叠")
        try check(height > CardLayout.pillHeight * 2, "标签多时自动换成多行")
        let long = String(repeating: "超长的标签名称", count: 8)
        let longFrame = CardLayout.tagFrames([long], width: width)
        try check(longFrame.frames[0].width <= width - CardLayout.inset*2 + 0.01 && longFrame.frames[0].height > CardLayout.pillHeight, "超长标签在卡片宽度内折行，而不是截断")
        try check(CardLayout.cardHeight(width: width, tags: []) == width + 64, "无标签时卡片高度与原先一致（宽 + 64）")
        try check(CardLayout.cardHeight(width: width, tags: ["卧室"]) == width + 64, "单行标签卡片高度与原先一致")
        try check(CardLayout.cardHeight(width: width, tags: many) > width + 64, "多行标签卡片自动加高")
        // Narrower and wider grids keep every tag and never overlap.
        for size in [140.0, 230.0] as [CGFloat] {
            let result = CardLayout.tagFrames(many + [long], width: size)
            try check(result.frames.count == 10 && result.frames.allSatisfy { $0.maxX <= size - CardLayout.inset + 0.01 }, "缩略图 \(Int(size)) 宽时标签全部可见且不越界")
        }
        // Row heights: same row takes the tallest card.
        let lists: [[String]] = [[], many, ["卧室"], [], []]
        let heights = CardLayout.itemHeights(lists, cellWidth: width, columns: 3)
        try check(heights[0] == heights[1] && heights[1] == heights[2] && heights[0] == CardLayout.cardHeight(width: width, tags: many), "同一行取最高卡片的高度，保持行对齐")
        try check(heights[3] == width + 64 && heights[4] == width + 64, "下一行不受上一行高度影响")
        try check(CardLayout.columns(collectionWidth: 18+180+14+180+18, cellWidth: 180, spacing: 14, horizontalInsets: 36) == 2
                  && CardLayout.columns(collectionWidth: 100, cellWidth: 180, spacing: 14, horizontalInsets: 36) == 1, "列数与网格的边距和间距一致")

        // Real card: buttons match the shared frames and keep independent hit areas.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-grid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(directory: root)
        let model = LibraryModel(store: store)
        let card = MediaCardView(frame: NSRect(x: 0, y: 0, width: width, height: CardLayout.cardHeight(width: width, tags: many)))
        let fake = record("card", "card.mp4", tags: many)
        model.records = [fake]
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 700))
        container.addSubview(card)
        card.configure(fake.asset, model: model); card.layoutSubtreeIfNeeded()
        let buttons = card.subviews.compactMap { $0 as? HoverTagButton }
        try check(buttons.count == many.count, "卡片里实际创建了全部标签按钮")
        try check(buttons.allSatisfy { $0.frame.maxY <= card.bounds.height + 0.01 && $0.frame.minY > card.imageRect.maxY }, "标签按钮都在卡片内、画面下方")
        try check(buttons.allSatisfy { card.hitTest(card.convert(NSPoint(x: $0.frame.midX, y: $0.frame.midY), to: container)) === $0 }, "每个标签都有独立的点击区域")
        try check(buttons.allSatisfy { card.containsContent(NSPoint(x: $0.frame.midX, y: $0.frame.midY)) }, "标签区域算作卡片内容，点击不会误触发框选")
        let before = buttons[0].frame
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        buttons[0].mouseEntered(with: event)
        try check(buttons[0].hovered && buttons[0].frame == before, "悬停只变色，不改变标签尺寸和位置")
        buttons[0].mouseExited(with: event)
        try check(!buttons[0].hovered, "移开后恢复常态")
    }

    static func sortChecks() throws {
        let rows = [
            record("u3", "视频10.mp4", collected: 3, modified: 30, duration: 12),
            record("u1", "视频2.mp4", collected: 1, modified: nil, duration: 5),
            record("u2", "视频1.mp4", collected: 2, modified: 10, duration: nil),
            record("u4", "视频0.jpg", video: false, collected: 4, modified: 20, duration: nil),
            record("u5", "视频2.mp4", collected: 5, modified: 30, duration: 5),
        ]
        func ids(_ sort: LibrarySort) -> [String] { sort.sorted(rows).map(\.id) }
        try check(ids(LibrarySort(key: .collected, ascending: true)) == ["u1", "u2", "u3", "u4", "u5"], "收录时间：最早在前")
        try check(ids(LibrarySort(key: .collected, ascending: false)) == ["u5", "u4", "u3", "u2", "u1"], "收录时间：最新在前")
        try check(ids(LibrarySort(key: .name, ascending: true)) == ["u4", "u2", "u1", "u5", "u3"], "文件名自然排序：视频0 < 视频1 < 视频2 < 视频10，同名按收录先后")
        try check(ids(LibrarySort(key: .name, ascending: false)) == ["u3", "u1", "u5", "u2", "u4"], "文件名倒序，同名仍按收录先后稳定")
        try check(ids(LibrarySort(key: .duration, ascending: true)) == ["u1", "u5", "u3", "u4", "u2"], "时长短在前，同值稳定，图片和未知时长排最后")
        try check(ids(LibrarySort(key: .duration, ascending: false)) == ["u3", "u1", "u5", "u4", "u2"], "时长长在前，图片和未知时长仍排最后")
        try check(ids(LibrarySort(key: .modified, ascending: false)) == ["u5", "u3", "u4", "u2", "u1"], "修改时间最新在前，同值按文件名，未知排最后")
        try check(LibrarySort(key: .duration).sorted(rows.reversed()).map(\.id) == ids(LibrarySort(key: .duration)), "输入顺序不影响结果（排序稳定）")
    }

    @MainActor static func modelChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-sort-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "videotag-sort-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = try LibraryStore(directory: root)
        let model = LibraryModel(store: store, sortDefaults: defaults)
        model.records = [record("a", "视频10.mp4", collected: 1, tags: ["卧室"]), record("b", "视频2.mp4", collected: 2, tags: ["卧室"]),
                         record("c", "视频1.mp4", collected: 3, tags: ["客厅"])]
        model.applyFilters()
        try check(model.assets.map(\.id) == ["a", "b", "c"], "默认按收录时间、最早在前（与原先顺序一致）")
        model.selection = ["b"]; model.previewID = "b"
        model.sort = LibrarySort(key: .name, ascending: true)
        try check(model.assets.map(\.id) == ["c", "b", "a"], "切换排序后网格顺序更新")
        try check(model.selection == ["b"] && model.previewID == "b", "切换排序不丢选中和预览（按 UUID 保留）")
        try check(model.gridReveal?.assetID == "b", "切换排序后网格滚到正在预览的素材")
        model.section = .tag("卧室")
        try check(model.assets.map(\.id) == ["b", "a"], "先筛选后排序")
        let reopened = LibraryModel(store: store, sortDefaults: defaults)
        try check(reopened.sort == LibrarySort(key: .name, ascending: true), "排序偏好保存，重开窗口后仍然生效")
        // Scan filling in a duration re-sorts on the next refresh.
        model.section = .all; model.sort = LibrarySort(key: .duration, ascending: true)
        try check(model.assets.map(\.id) == ["c", "b", "a"], "未知时长都排最后时按文件名兜底")
        model.records[0].duration = 3; model.applyFilters()
        try check(model.assets.first?.id == "a", "扫描补上时长后刷新即重新排序")
        try check(model.record("b")?.path.hasSuffix("视频2.mp4") == true && model.tags(for: "c") == ["客厅"], "按 UUID 查找素材和标签")
    }
}
