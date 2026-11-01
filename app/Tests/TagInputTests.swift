import AppKit
import SwiftUI

@main
struct TagInputTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    @MainActor static func main() {
        do { try run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let available = ["家庭", "家庭/喂奶", "旅行/家庭日记", "喂奶/夜班", "Work/Video", "旧 标签"]
        func candidates(_ text: String, excluded: Set<String> = [], creation: Bool = true) -> [TagCandidate] {
            TagCompletion.candidates(text: text, available: available, recent: ["已删除", "Work/Video", "家庭/喂奶"], excluded: excluded, allowsCreation: creation)
        }
        try check(candidates("喂奶").isEmpty && candidates(" ＃喂奶").isEmpty, "普通文字或非井号触发不创建标签")
        try check(candidates("#").map(\.path).prefix(2) == ["Work/Video", "家庭/喂奶"], "井号显示最近使用，忽略已删除历史")
        try check(candidates("#").count == available.count, "没有近期使用的已有标签也可发现")
        try check(candidates("#家庭").map(\.path) == ["家庭", "家庭/喂奶", "旅行/家庭日记"], "路径前缀优先于包含匹配且不重复创建同名标签")
        try check(candidates("#喂奶").prefix(2).map(\.path) == ["家庭/喂奶", "喂奶/夜班"], "末级名称前缀和完整路径前缀均可匹配")
        try check(candidates("#work/video") == [TagCandidate(path: "Work/Video")], "忽略大小写匹配并保留原标签拼写")
        try check(candidates("#新标签/子标签") == [TagCandidate(path: "新标签/子标签", isNew: true)], "完整新路径作为明确的新建候选")
        try check(candidates("#新标签／子标签").first?.path == "新标签/子标签", "全角路径分隔符规范化")
        try check(candidates("#新标签//子标签").isEmpty && candidates("#新 标签").isEmpty && candidates("##新标签").isEmpty, "不创建缺层级或含空白/额外井号的新标签")
        try check(candidates("#旧 标签") == [TagCandidate(path: "旧 标签")], "已有历史空格标签仍可通过候选选取")
        try check(candidates("#家庭", excluded: ["家庭"]).allSatisfy { $0.path != "家庭" }, "已关联标签不因被排除而变成新建候选")
        try check(candidates("#新标签", creation: false).isEmpty, "仅查找模式不提供新建")
        var state = TagCompletionState()
        state.update(text: "#", available: available, recent: [], excluded: [], allowsCreation: true)
        state.move(-1); try check(state.selectedIndex == 0, "向上到首项停止")
        state.move(999); try check(state.selectedIndex == available.count - 1, "向下到末项停止而不循环")
        state.dismiss()
        state.update(text: "#", available: available, recent: [], excluded: [], allowsCreation: true)
        try check(!state.isOpen && state.selection == nil, "Esc 后普通界面刷新不重开候选或确认隐藏项")
        state.update(text: "#喂奶", available: available, recent: [], excluded: [], allowsCreation: true)
        try check(state.isOpen && state.selectedIndex == 0, "继续键入重新打开匹配并重置高亮")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-tag-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        let files = ["a.mp4", "b.mp4"].map { root.appendingPathComponent($0) }
        for file in files { try Data("owned test fixture".utf8).write(to: file) }
        try store.collect(files.map { LibraryAsset(url: $0, isVideo: true) }, tags: [])
        let model = LibraryModel(store: store)
        try model.reloadRecords()
        let ids = Set(model.records.map(\.id))
        var text = "", validation = "", succeed = true, submitted: [String] = []
        let input = NativeTagInput(text: Binding(get: { text }, set: { text = $0 }),
            validation: Binding(get: { validation }, set: { validation = $0 }), suggestions: available,
            recent: [], excluded: [], allowsCreation: true) { path in
                submitted.append(path)
                return succeed && model.changeTags(ids: ids, add: [path])
            }
        let coordinator = NativeTagInput.Coordinator(input)
        let field = coordinator.makeField()
        defer { coordinator.teardown() }
        func type(_ value: String) {
            field.stringValue = value
            coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        let editor = NSTextView()
        func key(_ selector: Selector) -> Bool { coordinator.control(field, textView: editor, doCommandBy: selector) }
        type("不带井号")
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(submitted.isEmpty && !validation.isEmpty && text == "不带井号", "原生回车路径拦截无井号输入，保留文字并提示")
        type("#新标签/子标签")
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(submitted == ["新标签/子标签"] && text.isEmpty && field.stringValue.isEmpty, "回车确认新标签并清空输入，索引不带井号")
        try check(try store.records().allSatisfy { $0.tags == ["新标签/子标签"] }, "同一确认事务应用到全部已选素材")
        try check(try store.tags().contains("新标签"), "新建多级标签保留父层级")
        type("#家庭")
        _ = key(#selector(NSResponder.moveDown(_:)))
        _ = key(#selector(NSResponder.insertTab(_:)))
        try check(submitted.last == "家庭/喂奶" && text.isEmpty, "上下键高亮后 Tab 确认所选完整路径")
        type("#家庭")
        _ = key(#selector(NSResponder.cancelOperation(_:)))
        let count = submitted.count
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(submitted.count == count && text == "#家庭", "关闭候选后回车不意外添加隐藏项")
        type("#中文")
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try check(editor.hasMarkedText(), "构造真实 NSTextView 输入法组字状态")
        let composingEnter = key(#selector(NSResponder.insertNewline(_:)))
        let composingDown = key(#selector(NSResponder.moveDown(_:)))
        try check(!composingEnter && !composingDown && submitted.count == count, "中文组字回车和方向键交回输入法，不提交或改变标签选择")
        editor.unmarkText()
        succeed = false
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(text == "#中文" && !validation.isEmpty, "保存失败保留原始输入用于重试")
        succeed = true
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(text.isEmpty && model.recentTagPaths.first == "中文", "重试成功后才清空并更新最近使用")
        let before = try store.records()
        try check(!model.changeTags(ids: ids, add: ["无效//路径"]), "无效路径写入返回失败")
        try check(try store.records().map(\.tags) == before.map(\.tags), "失败事务不留下部分标签关联")
        try check(!model.changeTags(ids: [], add: ["无目标"]), "空选择不误报标签保存成功")
        type("#家庭/喂奶")
        _ = key(#selector(NSResponder.insertNewline(_:)))
        type("#家庭/喂奶")
        _ = key(#selector(NSResponder.insertNewline(_:)))
        try check(try store.records().allSatisfy { Set($0.tags).count == $0.tags.count }, "重复选择不会产生重复关联")
        let beforeCreate = try store.records().map(\.tags)
        try check(model.createTag("只创建/子标签"), "左侧创建标签使用相同的成功反馈接口")
        try check(try store.records().map(\.tags) == beforeCreate, "单独创建标签不自动关联到已选素材")
        let reopened = try LibraryStore(directory: root.appendingPathComponent("Index"))
        try check(try reopened.tags().contains("只创建/子标签") && reopened.records().map(\.tags) == beforeCreate, "关闭重开索引后保留新标签及已保存关联")

        // Exercise actual AppKit row/clip geometry, including the last visible
        // row before any wheel event and the final row after scrolling.
        let rows = CandidateRows()
        let list = TagCandidateListView()
        list.table.dataSource = rows
        for count in [1, 6, 8, 20] {
            rows.count = count; list.table.reloadData()
            list.setFrameSize(NSSize(width: 280, height: list.preferredHeight()))
            list.needsLayout = true; list.layoutSubtreeIfNeeded()
            let visible = list.scroll.documentVisibleRect
            let lastInitiallyVisible = list.table.rect(ofRow: min(count, 8) - 1)
            try check(lastInitiallyVisible.minY >= visible.minY && lastInitiallyVisible.maxY <= visible.maxY + 0.5,
                      "\(count) 个候选首次布局时最后一条可见行完整显示，无需先滚动")
        }
        list.table.scrollRowToVisible(19)
        let bottom = list.table.rect(ofRow: 19), viewport = list.scroll.documentVisibleRect
        try check(bottom.minY >= viewport.minY && bottom.maxY <= viewport.maxY + 0.5, "长候选列表滚动到底后最后一条完整显示")
        list.table.dataSource = nil

        // No window is ordered on screen. The empty field reproduces the focus
        // case in which there has never been a candidate panel to dismiss.
        type("")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        field.frame = NSRect(x: 20, y: 20, width: 240, height: 28)
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        try check(field.currentEditor() != nil, "隐藏测试窗口中空输入框获得原生编辑焦点")
        let outside = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 350, y: 130), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        coordinator.handleEditingClick(outside)
        try check(field.currentEditor() == nil && !coordinator.state.isOpen && text.isEmpty,
                  "未打开候选时点击外部也结束输入焦点，不提交或遗留高亮")
        field.removeFromSuperview(); window.close()

        let suite = "Videotag-tag-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = TagUsageHistory(defaults: defaults)
        history.record(["甲", "乙", "甲"]); history.record(["乙"])
        try check(TagUsageHistory(defaults: defaults).paths == ["乙", "甲"], "隔离偏好持久化最近使用并去重")
        history.record((0..<150).map { "标签\($0)" })
        try check(history.paths.count == 100 && TagUsageHistory().paths.isEmpty, "历史有数量上限，注入测试素材库不访问正式偏好")
        print("\(passed) 项标签输入检查通过；仅临时索引、自有文件、隔离偏好及未显示的测试窗口，未打开正式 App 或可见窗口。")
    }
}

private final class CandidateRows: NSObject, NSTableViewDataSource {
    var count = 0
    func numberOfRows(in tableView: NSTableView) -> Int { count }
}
