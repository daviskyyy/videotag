import SwiftUI
import AppKit

struct TagInput: View {
    @Binding var text: String
    let suggestions: [String]
    var recent: [String] = []
    var excluded: Set<String> = []
    var allowsCreation = true
    var showsHint = true
    var focusRequest: TagFocusRequest? = nil
    let submit: (String) -> Bool
    @State private var validation = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            NativeTagInput(text: $text, validation: $validation, suggestions: suggestions, recent: recent,
                           excluded: excluded, allowsCreation: allowsCreation, focusRequest: focusRequest, submit: submit).frame(height: 28)
            if showsHint {
                Text(validation.isEmpty ? "输入 # 选择或新建标签 · ↑↓ 选择 · 回车确认" : validation)
                    .font(.caption2).foregroundStyle(validation.isEmpty ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct TagFocusRequest: Equatable {
    let id = UUID()
    var prefillHash: Bool = true
}

struct NativeTagInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    @Binding var text: String
    @Binding var validation: String
    let suggestions: [String]
    let recent: [String]
    let excluded: Set<String>
    let allowsCreation: Bool
    var focusRequest: TagFocusRequest? = nil
    let submit: (String) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> CompletionTextField { context.coordinator.makeField() }
    func updateNSView(_ field: CompletionTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        field.isEnabled = enabled
        field.toolTip = validation.isEmpty ? nil : validation
        if let request = focusRequest, coordinator.lastFocusID != request.id {
            coordinator.lastFocusID = request.id
            DispatchQueue.main.async { coordinator.focus(prefillHash: request.prefillHash) }
        }
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        if field.stringValue != text { field.stringValue = text }
        // Do not publish SwiftUI validation state during a view update.
        coordinator.refresh(reportValidation: false)
    }
    static func dismantleNSView(_ field: CompletionTextField, coordinator: Coordinator) { coordinator.teardown() }

    final class Coordinator: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeTagInput
        var lastFocusID: UUID?
        private(set) var state = TagCompletionState()
        private weak var field: CompletionTextField?
        private var panel: CompletionPanel?
        private var candidateList: TagCandidateListView?
        private var table: NSTableView?
        private var clickMonitor: Any?
        private var windowObservers: [NSObjectProtocol] = []
        private var selecting = false

        init(_ parent: NativeTagInput) { self.parent = parent }
        func makeField() -> CompletionTextField {
            let field = CompletionTextField()
            field.placeholderString = "输入 # 选择或新建标签"
            field.font = .systemFont(ofSize: 13)
            field.focusRingType = .none
            field.delegate = self
            field.stringValue = parent.text
            field.setAccessibilityLabel("输入 # 选择或新建标签")
            field.clicked = { [weak self] in self?.watchEditingClicks(); self?.refresh(reopen: true) }
            field.detached = { [weak self] in self?.finishEditing() }
            self.field = field
            return field
        }

        func focus(prefillHash: Bool) {
            guard let field, field.isEnabled, let window = field.window else { return }
            window.makeFirstResponder(field)
            if prefillHash, field.stringValue.isEmpty {
                field.stringValue = "#"
                parent.text = "#"
            }
            if let editor = field.currentEditor() {
                editor.string = field.stringValue
                editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            }
            watchEditingClicks()
            refresh(reopen: true)
        }

        func controlTextDidBeginEditing(_ obj: Notification) { watchEditingClicks(); refresh(reopen: true) }
        func controlTextDidEndEditing(_ obj: Notification) { finishEditing() }
        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            parent.text = field.stringValue
            guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { hidePanel(); return }
            refresh()
        }
        func refresh(reopen: Bool = false, reportValidation: Bool = true) {
            guard let field else { return }
            guard field.isEnabled else { dismiss(); return }
            guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { hidePanel(); return }
            state.update(text: field.stringValue, available: parent.suggestions, recent: parent.recent,
                         excluded: parent.excluded, allowsCreation: parent.allowsCreation, reopen: reopen)
            if reportValidation {
                if field.stringValue.isEmpty || field.stringValue == "#" { parent.validation = "" }
                else if TagCompletion.query(field.stringValue) == nil { parent.validation = "请先输入 #，再输入标签名称" }
                else if state.items.isEmpty { parent.validation = "没有可添加的标签；请检查是否已添加，或多级路径是否完整" }
                else { parent.validation = "" }
            }
            guard state.isOpen, field.currentEditor() != nil else { hidePanel(); return }
            showPanel()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Leave marked-text navigation and confirmation entirely to the IME.
            guard control.isEnabled, !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
                guard state.isOpen else { return false }
                state.move(commandSelector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
                syncSelection(); return true
            case #selector(NSResponder.insertNewline(_:)):
                if let selected = state.selection { accept(selected) }
                else if !state.text.isEmpty { parent.validation = "输入 # 后，选择已有标签或键入新标签，再按回车" }
                return true // Do not submit a sheet or trigger an unrelated default action.
            case #selector(NSResponder.insertTab(_:)):
                guard let selected = state.selection else { return false }
                accept(selected); return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard state.isOpen else { return false }; dismiss(); return true
            default: return false
            }
        }

        func accept(_ candidate: TagCandidate) {
            guard field?.isEnabled == true, state.items.contains(candidate), TagCompletion.query(state.text) != nil else { return }
            // Close before the callback: it can remove this editor by changing
            // a filter result or dismissing the enclosing creation popover.
            hidePanel()
            guard parent.submit(candidate.path) else { parent.validation = "未能保存标签，输入已保留，请重试"; return }
            parent.text = ""; parent.validation = ""
            field?.stringValue = ""
            if let editor = field?.currentEditor() { editor.string = ""; editor.selectedRange = NSRange(location: 0, length: 0) }
            state.update(text: "", available: [], recent: [], excluded: [], allowsCreation: false)
        }

        private func showPanel() {
            guard let field, let window = field.window else { return }
            if panel == nil {
                let panel = CompletionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = true
                panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
                panel.hasShadow = true; panel.isOpaque = false; panel.backgroundColor = .clear
                let list = TagCandidateListView()
                let table = list.table
                table.allowsEmptySelection = false; table.allowsMultipleSelection = false
                table.dataSource = self; table.delegate = self; table.target = self; table.action = #selector(clickedCandidate)
                table.setAccessibilityLabel("标签候选，使用上下键选择，回车或 Tab 确认")
                panel.contentView = list
                self.panel = panel; self.table = table; candidateList = list
            }
            guard let panel, let table, let candidateList else { return }
            selecting = true; table.reloadData(); selecting = false
            let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
            let anchor = window.convertToScreen(field.convert(field.bounds, to: nil))
            let width = min(max(260, anchor.width), min(420, screen.width - 20))
            let height = candidateList.preferredHeight()
            var y = anchor.minY - height - 6
            if y < screen.minY + 10 { y = min(anchor.maxY + 6, screen.maxY - height - 10) }
            let x = max(screen.minX + 10, min(anchor.minX, screen.maxX - width - 10))
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
            candidateList.needsLayout = true; candidateList.layoutSubtreeIfNeeded(); syncSelection()
            if panel.parent !== window {
                panel.parent?.removeChildWindow(panel)
                panel.level = window.level; window.addChildWindow(panel, ordered: .above)
            }
            // Non-activating child panel leaves the field editor as first responder.
            panel.orderFront(nil)
            if windowObservers.isEmpty {
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                    windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.dismiss() })
                }
                // A scrolled-away editor must not leave a floating candidate list.
                if let clip = field.enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    windowObservers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in self?.dismiss() })
                }
            }
        }

        // Watch from the start of editing, even when the text is empty or the
        // candidate panel is closed. Clicking blank SwiftUI space otherwise
        // leaves the native field editor (and its focus appearance) active.
        private func watchEditingClicks() {
            guard clickMonitor == nil else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.handleEditingClick(event)
                return event
            }
        }
        func handleEditingClick(_ event: NSEvent) {
            guard let field, let window = field.window else { return }
            if let panel, panel.isVisible, event.window === panel { return }
            if event.window === window, field.bounds.contains(field.convert(event.locationInWindow, from: nil)) { return }
            if field.currentEditor() != nil { window.makeFirstResponder(nil) }
            finishEditing()
        }
        private func finishEditing() {
            dismiss()
            if let monitor = clickMonitor { NSEvent.removeMonitor(monitor); clickMonitor = nil }
        }

        private func syncSelection() {
            guard let table, state.items.indices.contains(state.selectedIndex) else { return }
            selecting = true
            table.selectRowIndexes(IndexSet(integer: state.selectedIndex), byExtendingSelection: false)
            table.scrollRowToVisible(state.selectedIndex)
            selecting = false
            field?.setAccessibilityHelp(state.selection.map { "当前候选：\($0.path)\($0.isNew ? "，新建" : "")，回车确认" })
        }
        func numberOfRows(in tableView: NSTableView) -> Int { state.items.count }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !selecting, let table else { return }; state.select(table.selectedRow)
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { TagCandidateRow() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard state.items.indices.contains(row) else { return nil }
            let item = state.items[row]
            let label = NSTextField(labelWithString: "#" + item.path + (item.isNew ? "    新建" : ""))
            label.font = .systemFont(ofSize: 13); label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = "#" + item.path; label.setAccessibilityLabel(label.stringValue)
            let view = NSTableCellView(); view.textField = label; view.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10), label.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
            return view
        }
        @objc private func clickedCandidate() {
            guard let table, state.items.indices.contains(table.clickedRow) else { return }
            accept(state.items[table.clickedRow])
        }
        func dismiss() { state.dismiss(); hidePanel() }
        private func hidePanel() {
            if let panel { panel.orderOut(nil); panel.parent?.removeChildWindow(panel) }
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }; windowObservers = []
            field?.setAccessibilityHelp(nil)
        }
        func teardown() {
            finishEditing(); field?.delegate = nil; field?.clicked = nil; field?.detached = nil
            table?.delegate = nil; table?.dataSource = nil; panel = nil; table = nil; candidateList = nil
        }
    }
}

// Explicit table style and padding avoid automatic source-list insets and
// rounded-corner clipping. Measure native row geometry instead of assuming
// that rowCount * rowHeight equals the visible scroll viewport.
final class TagCandidateListView: NSView {
    let table = NSTableView()
    let scroll = NSScrollView()
    private let padding: CGFloat = 6
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder; scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero; scroll.drawsBackground = true
        scroll.backgroundColor = .controlBackgroundColor
        table.style = .plain; table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false; table.rowHeight = 30
        table.intercellSpacing = .zero; table.headerView = nil
        table.backgroundColor = .controlBackgroundColor
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tag")))
        scroll.documentView = table; addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func preferredHeight(maxVisibleRows: Int = 8) -> CGFloat {
        let last = min(table.numberOfRows, maxVisibleRows) - 1
        return (last >= 0 ? table.rect(ofRow: last).maxY : 0) + padding * 2
    }
    override func layout() {
        super.layout()
        scroll.frame = bounds.insetBy(dx: padding, dy: padding)
        scroll.tile()
        let last = table.numberOfRows - 1
        let contentHeight = last >= 0 ? table.rect(ofRow: last).maxY : 0
        table.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, contentHeight)))
        table.sizeLastColumnToFit()
    }
}

final class CompletionTextField: NSTextField {
    var clicked: (() -> Void)?
    var detached: (() -> Void)?
    override func mouseDown(with event: NSEvent) { super.mouseDown(with: event); clicked?() }
    override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { detached?() }; super.viewWillMove(toWindow: newWindow) }
}
private final class CompletionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
private final class TagCandidateRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor(srgbRed: 237/255, green: 243/255, blue: 239/255, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}
