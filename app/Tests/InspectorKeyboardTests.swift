import AppKit

// R3 检查器与键盘隔离检查：多选标签三态、I/O 设入出点、回车标记片段并自动聚焦、片段范围自动保存与 ⌘Z 撤销、空格/逐帧/JKL。
@main
struct InspectorKeyboardTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }

    @MainActor static func main() {
        do { try run(); print("共 \(passed) 项通过") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }

    @MainActor static func run() throws {
        try triStateBatchTagChecks()
        try playbackAndRangeKeyboardChecks()
        try markSegmentAutoFocusAndAutoSaveChecks()
    }

    @MainActor static func triStateBatchTagChecks() throws {
        let map: [String: [String]] = [
            "a": ["场景/卧室", "动作/喂奶", "情绪/笑"],
            "b": ["场景/卧室", "动作/喂奶"],
            "c": ["场景/卧室", "人物/宝宝"],
        ]
        let summary = BatchTagSummary(ids: ["a", "b", "c"]) { map[$0] ?? [] }
        try check(summary.all == ["场景/卧室"], "全部已选项都有的标签归入「全部都有」")
        try check(summary.partial.map(\.tag) == ["人物/宝宝", "动作/喂奶", "情绪/笑"], "部分已选项带有的标签归入「部分有」并排序")
        try check(summary.partial.first(where: { $0.tag == "动作/喂奶" })?.count == 2 && summary.partial.first(where: { $0.tag == "动作/喂奶" })?.total == 3, "部分有标签记录准确数量（2/3）")
        try check(summary.commonSet == ["场景/卧室"], "输入框去重只排除全部都有的标签，允许补全部分有的标签")

        // Apply partial tag to all selected via LibraryModel + ⌘Z undo
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-r3-batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["1.mp4", "2.mp4", "3.mp4"].map { root.appendingPathComponent($0) }
        for url in urls { try Data("x".utf8).write(to: url) }
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect([LibraryAsset(url: urls[0], isVideo: true)], tags: ["场景/卧室", "动作/喂奶"])
        try store.collect([LibraryAsset(url: urls[1], isVideo: true)], tags: ["场景/卧室"])
        try store.collect([LibraryAsset(url: urls[2], isVideo: true)], tags: ["场景/卧室"])
        let model = LibraryModel(store: store)
        try model.reloadRecords()
        let ids = Set(model.records.map(\.id))
        let before = BatchTagSummary(ids: ids) { model.tags(for: $0) }
        try check(before.all == ["场景/卧室"] && before.partial.count == 1 && before.partial[0].tag == "动作/喂奶" && before.partial[0].count == 1, "多选初始三态识别正确")
        model.changeTags(ids: ids, add: ["动作/喂奶"])
        let after = BatchTagSummary(ids: ids) { model.tags(for: $0) }
        try check(after.all == ["动作/喂奶", "场景/卧室"] && after.partial.isEmpty, "补全到全部后该标签晋升为「全部都有」")
        model.undoLast()
        let undone = BatchTagSummary(ids: ids) { model.tags(for: $0) }
        try check(undone == before, "⌘Z 撤销补全只恢复原本缺少该标签的项")
    }

    @MainActor static func playbackAndRangeKeyboardChecks() throws {
        let clip = ClipModel()
        clip.url = URL(fileURLWithPath: "/temporary-fixture/demo.mp4")
        clip.duration = 10.0; clip.start = 0.0; clip.end = 10.0; clip.position = 3.0; clip.frameDuration = 1.0 / 30.0

        // I / O mark in & out
        try check(clip.markIn() && abs(clip.start - 3.0) < 0.001 && abs(clip.end - 10.0) < 0.001, "按 I 将当前时间设为入点")
        clip.position = 7.0
        try check(clip.markOut() && abs(clip.end - 7.0) < 0.001 && abs(clip.start - 3.0) < 0.001, "按 O 将当前时间设为出点")

        // Setting I past current O pushes O to duration cleanly
        clip.position = 8.5
        try check(clip.markIn() && abs(clip.start - 8.5) < 0.001 && abs(clip.end - 10.0) < 0.001, "I 落在当前出点之后时自动将出点推至片尾")
        // Setting O before current I pulls I to 0 cleanly
        clip.position = 2.0
        try check(clip.markOut() && abs(clip.start - 0.0) < 0.001 && abs(clip.end - 2.0) < 0.001, "O 落在当前入点之前时自动将入点拉回片头")

        // Frame stepping
        clip.position = 5.0
        clip.stepFrame(forward: true)
        try check(abs(clip.position - (5.0 + 1.0 / 30.0)) < 0.0001 && !clip.isPlaying, "右方向键向后步进一帧并保持暂停")
        clip.stepFrame(forward: false)
        try check(abs(clip.position - 5.0) < 0.0001, "左方向键向前退回一帧")
        clip.position = 0.0
        clip.stepFrame(forward: false)
        try check(clip.position == 0.0, "片头继续向左退帧不会小于 0")

        // J / K / L shuttle speeds
        clip.start = 0; clip.end = 10; clip.position = 4
        clip.shuttle(.l)
        try check(clip.playbackRate == 1 && clip.isPlaying, "首次按 L 以 1× 正常播放")
        clip.shuttle(.l)
        try check(clip.playbackRate == 2, "再按 L 加速到 2×")
        clip.shuttle(.l)
        try check(clip.playbackRate == 4, "再按 L 加速到 4×")
        clip.shuttle(.k)
        try check(clip.playbackRate == 0 && !clip.isPlaying, "按 K 立即暂停")
        clip.shuttle(.j)
        try check(clip.playbackRate == -1 && clip.isPlaying, "首次按 J 以 -1× 倒放")
        clip.shuttle(.j)
        try check(clip.playbackRate == -2, "再按 J 加速倒放到 -2×")
        clip.togglePlay()
        try check(!clip.isPlaying && clip.playbackRate == 0, "空格可暂停正在倒放或快进的视频")
        clip.togglePlay()
        try check(clip.isPlaying && clip.playbackRate == 1, "再次按空格恢复正常播放")
        clip.clear()
    }

    @MainActor static func markSegmentAutoFocusAndAutoSaveChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("videotag-r3-seg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("demo.mp4")
        try Data("x".utf8).write(to: file)
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try store.collect([LibraryAsset(url: file, isVideo: true)], tags: ["场景/卧室"])
        let recordID = try store.records()[0].id
        try store.updateMetadata(id: recordID, duration: 12.0, width: 1080, height: 1920, url: file)
        let model = LibraryModel(store: store)
        try model.reloadRecords()

        model.selection = [recordID]; model.previewID = recordID; model.previewOpen = true
        model.previewMedia.url = file; model.previewMedia.duration = 12.0; model.previewMedia.start = 0; model.previewMedia.end = 12.0

        // Not dirty yet -> Enter should not mark full video
        try check(!model.handleInspectorMarkSegmentFromKeyboard(), "未截取范围时按回车不会误标整条视频")

        // I / O then Enter marks segment and auto-focuses tag input with '#'
        model.previewMedia.position = 2.0
        try check(model.handleInspectorMarkIn(), "预览整条视频时按 I 设入点")
        model.previewMedia.position = 6.0
        try check(model.handleInspectorMarkOut(), "预览整条视频时按 O 设出点")
        let focusBefore = model.tagInputFocus?.id
        try check(model.handleInspectorMarkSegmentFromKeyboard(), "有范围时按回车直接标记为片段")
        try check(model.tagInputFocus?.id != focusBefore && model.tagInputFocus?.prefillHash == true, "标记片段后自动触发标签输入框聚焦并预填 #")
        guard let segID = model.previewID, let created = model.segment(segID) else {
            throw MediaFailure.message("未选中刚标记的片段")
        }
        try check(abs(created.start - 2.0) < 0.01 && abs(created.end - 6.0) < 0.01, "新片段范围与 I/O 一致")

        // Adjusting I/O on a segment auto-saves immediately and pushes ⌘Z undo
        model.previewMedia.start = created.start; model.previewMedia.end = created.end; model.previewMedia.position = 3.0
        try check(model.handleInspectorMarkIn(), "在片段预览里按 I 自动保存新入点")
        try check(abs((model.segment(segID)?.start ?? 0) - 3.0) < 0.01, "片段范围已自动写库，无需点确认按钮")
        try check(model.undoTitle == "调整片段范围", "自动保存的片段范围进入 ⌘Z 撤销栈")
        model.undoLast()
        try check(abs((model.segment(segID)?.start ?? 0) - 2.0) < 0.01, "⌘Z 撤销恢复之前的片段范围")

        // '#' shortcut opens preview and triggers tag focus
        model.previewOpen = false
        let prevFocus = model.tagInputFocus?.id
        model.requestTagInputFocus(prefillHash: true)
        try check(model.previewOpen && model.tagInputFocus?.id != prevFocus && model.tagInputFocus?.prefillHash == true, "按 # 自动打开检查器并聚焦标签输入")
    }
}
