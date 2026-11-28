import SwiftUI
import AppKit

// R1 反馈与撤销：操作结果在原地以提示条出现（带撤销），⌘Z 随时撤销；
// 进行中的任务进活动中心；更早的导入和移出在「最近导入 / 最近移出」里。

struct ToastAction: Identifiable {
    let id = UUID()
    let title: String
    let run: () -> Void
}
struct Toast: Identifiable {
    enum Style { case info, success, warning }
    let id = UUID()
    let message: String
    var style: Style = .info
    var actions: [ToastAction] = []
    var seconds: Double { actions.isEmpty ? 3.5 : 8 }
}
struct UndoEntry: Identifiable {
    let id = UUID()
    let title: String
    let run: () throws -> Void
}

@MainActor
extension LibraryModel {
    func showToast(_ toast: Toast) {
        self.toast = toast
        toastTask?.cancel()
        let id = toast.id, seconds = toast.seconds
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, self?.toast?.id == id else { return }
            self?.toast = nil
        }
    }
    /// Records an undoable action and shows it with an 撤销 button.
    func notify(_ message: String, undoTitle: String, extra: [ToastAction] = [], silent: Bool = false, undo: @escaping () throws -> Void) {
        let entry = UndoEntry(title: undoTitle, run: undo)
        undoStack.append(entry)
        if undoStack.count > 30 { undoStack.removeFirst(undoStack.count - 30) }
        guard !silent else { return }
        suppressStatusToast = true; status = message; suppressStatusToast = false
        showToast(Toast(message: message, style: .success, actions: extra + [ToastAction(title: "撤销") { [weak self] in self?.performUndo(entry.id) }]))
    }
    var undoTitle: String? { undoStack.last?.title }
    func undoLast() { if let last = undoStack.last { performUndo(last.id) } }
    func performUndo(_ id: UUID) {
        guard !mediaBusy, !importRunning, let index = undoStack.firstIndex(where: { $0.id == id }) else { return }
        let entry = undoStack.remove(at: index)
        do {
            try entry.run()
            try reloadRecords()
            showToast(Toast(message: "已撤销：" + entry.title, style: .info))
        } catch { self.error = "撤销失败：\(error.localizedDescription)" }
    }
    func refreshHistory() {
        guard let store else { return }
        recentBatches = (try? store.recentImportBatches()) ?? []
        recentRemovals = (try? store.recentRemovals()) ?? []
    }

    // MARK: Undoable versions of destructive actions

    func removeAssets(_ ids: Set<String>) {
        guard !mediaBusy, let store, !ids.isEmpty else { return }
        do {
            guard let operation = try store.removeFromLibrary(ids: ids) else { return }
            selection.subtract(ids); if let id = previewID, ids.contains(id) { previewID = nil }
            try reloadRecords()
            notify("已移出 \(ids.count) 项，原文件保留", undoTitle: "移出 \(ids.count) 项") { [weak self] in
                try store.undoRemoval(operation); self?.reload()
            }
        } catch { self.error = error.localizedDescription }
    }
    func restoreRemoval(_ operation: String) {
        guard !mediaBusy, let store else { return }
        do {
            let restored = try store.undoRemoval(operation)
            undoStack.removeAll { $0.title.hasPrefix("移出") }   // that removal is no longer undoable twice
            try reloadRecords(); reload()
            showToast(Toast(message: "已恢复 \(restored) 项，标签和片段一起回来", style: .success))
        } catch { self.error = error.localizedDescription }
    }
    func undoImport(_ batch: String, confirm: Bool = true) {
        guard let store else { return }
        if importRunning && batch == latestBatchID { stopImport() }
        do {
            let ids = try store.importBatchIDs(batch).intersection(Set(records.map(\.id)))
            guard !ids.isEmpty else { return }
            if confirm {
                let alert = NSAlert()
                alert.messageText = "撤销这批导入的 \(ids.count) 项？"
                alert.informativeText = "只从素材库移出这批新增的索引，原文件保留在原处，之前就有的素材不受影响。之后仍可在「最近移出」里恢复。"
                alert.addButton(withTitle: "撤销导入"); alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            guard let operation = try store.removeFromLibrary(ids: ids, ignoreFutureScans: false) else { return }
            if case .batch(let current) = section, current == batch { section = .all }
            try reloadRecords()
            notify("已撤销导入 \(ids.count) 项，原文件保留", undoTitle: "撤销导入") { [weak self] in
                try store.undoRemoval(operation); self?.reload()
            }
        } catch { self.error = error.localizedDescription }
    }

    var sectionTitle: String {
        if case .batch(let id) = section, let batch = recentBatches.first(where: { $0.id == id }) { return "导入 · " + Self.batchTime(batch.createdAt) }
        return section.title
    }
    static func batchTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDateInToday(date) { return "今天 " + time }
        if calendar.isDateInYesterday(date) { return "昨天 " + time }
        return date.formatted(.dateTime.month().day()) + " " + time
    }
}

// MARK: - Views

struct ToastView: View {
    let toast: Toast
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: toast.style == .warning ? "exclamationmark.triangle.fill" : toast.style == .success ? "checkmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(toast.style == .warning ? Color.orange : Color(nsColor: TagStyle.hoverFill).opacity(0.95))
            Text(toast.message).font(.callout).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            ForEach(toast.actions) { action in
                Button(action.title) { action.run(); dismiss() }.buttonStyle(.plain).font(.callout.weight(.semibold))
                    .foregroundStyle(VideotagPalette.accent)
            }
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("关闭")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .frame(maxWidth: 520)
    }
}

/// Appears only while something is selected; replaces the always-visible red button.
struct SelectionBar: View {
    @ObservedObject var model: LibraryModel
    private var segmentIDs: Set<String> { model.selection.filter { model.segment($0) != nil } }
    var body: some View {
        let segments = segmentIDs
        let wholes = model.selection.subtracting(segments)
        let preparing = segments.filter { model.segmentPreparing.contains($0) || model.readySegmentFile($0) == nil }.count
        HStack(spacing: 14) {
            Text("已选 \(model.selection.count) 项").font(.callout.weight(.semibold))
            Divider().frame(height: 16)
            Button { model.requestTagInputFocus(prefillHash: true) } label: { Label("打标签", systemImage: "number") }
                .help("在右侧检查器里用 # 给所选项加标签（快捷键 #）")
            Label(preparing > 0 ? "片段文件准备中 \(segments.count - preparing)/\(segments.count)" : "拖动卡片到剪映", systemImage: preparing > 0 ? "hourglass" : "arrow.up.forward.app")
                .foregroundStyle(.secondary).help("整条素材交付原文件；片段交付长期保留的片段文件")
            Spacer(minLength: 8)
            Menu {
                if !wholes.isEmpty { Button("移出素材库（保留原文件）") { model.removeAssets(wholes) } }
                if !segments.isEmpty { Button(segments.count == 1 ? "删除片段" : "删除 \(segments.count) 个片段") { model.deleteSegments(segments) } }
                Divider()
                Button("取消选择") { model.setAllSelected(false) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多操作")
            Button { model.setAllSelected(false) } label: { Image(systemName: "xmark") }.help("取消选择（在网格里按 Esc）")
        }
        .buttonStyle(.plain).font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .frame(maxWidth: 560)
    }
}

/// Sidebar list of recent imports, newest first. Click to view, right-click to undo.
struct RecentImportsSection: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        if !model.recentBatches.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("最近导入").font(.caption).foregroundStyle(.secondary).padding(.leading, 9).padding(.bottom, 2)
                ForEach(model.recentBatches.prefix(3)) { batch in
                    let selected = model.section == .batch(batch.id)
                    Button { model.query = LibraryQuery(); model.section = .batch(batch.id) } label: {
                        HStack {
                            Image(systemName: "tray.and.arrow.down").font(.system(size: 11)).foregroundStyle(.secondary)
                            Text(LibraryModel.batchTime(batch.createdAt)).lineLimit(1)
                            Spacer()
                            if model.importRunning && batch.id == model.latestBatchID { ProgressView().controlSize(.mini) }
                            Text("\(batch.count)").font(.caption).foregroundStyle(.secondary)
                        }.padding(.horizontal, 9).padding(.vertical, 6)
                            .background(selected ? VideotagPalette.soft : .clear, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .contextMenu {
                            Button("查看这批") { model.query = LibraryQuery(); model.section = .batch(batch.id) }
                            Button("撤销这批导入…") { model.undoImport(batch.id) }
                        }
                }
            }
        }
    }
}

/// Toolbar entry for running work (import, segment files) and recent history.
struct ActivityButton: View {
    @ObservedObject var model: LibraryModel
    @State private var open = false
    private var busy: Bool { model.importRunning || !model.segmentPreparing.isEmpty || model.mediaBusy }
    var body: some View {
        Button { open.toggle() } label: {
            ZStack {
                if busy { ProgressView().controlSize(.small) }
                else { Image(systemName: "clock.arrow.circlepath").font(.system(size: 14)).foregroundStyle(Color.primary.opacity(0.75)) }
            }.frame(width: 30, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).help(busy ? "正在进行的任务" : "活动与最近记录")
            .popover(isPresented: $open, arrowEdge: .bottom) { ActivityPanel(model: model) }
    }
}

struct ActivityPanel: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("活动").font(.headline)
            if model.importRunning || !model.segmentPreparing.isEmpty || model.mediaBusy {
                VStack(alignment: .leading, spacing: 8) {
                    if model.importRunning {
                        HStack(alignment: .top) {
                            ProgressView().controlSize(.small)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("正在导入").font(.callout.weight(.medium))
                                Text(model.importStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                if !model.importDirectory.isEmpty { Text(model.importDirectory).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle) }
                            }
                            Spacer()
                            Button("停止") { model.stopImport() }
                        }
                    }
                    if !model.segmentPreparing.isEmpty {
                        HStack { ProgressView().controlSize(.small); Text("正在生成 \(model.segmentPreparing.count) 个剪映片段文件").font(.callout) }
                    }
                    if model.mediaBusy { HStack { ProgressView().controlSize(.small); Text("正在保存视频…").font(.callout) } }
                }
            } else {
                Text(model.importStatus.isEmpty ? "当前没有进行中的任务" : model.importStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.recentBatches.isEmpty {
                Divider()
                Text("最近导入").font(.caption).foregroundStyle(.secondary)
                ForEach(model.recentBatches) { batch in
                    HStack {
                        Text(LibraryModel.batchTime(batch.createdAt)); Text("\(batch.count) 项").foregroundStyle(.secondary)
                        Spacer()
                        Button("查看") { model.query = LibraryQuery(); model.section = .batch(batch.id) }
                        Button("撤销…") { model.undoImport(batch.id) }.disabled(model.mediaBusy)
                    }.font(.callout)
                }
            }
            if !model.recentRemovals.isEmpty {
                Divider()
                Text("最近移出（原文件都还在）").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.recentRemovals) { removal in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(removal.names.prefix(2).joined(separator: "、") + (removal.names.count > 2 ? " 等 \(removal.names.count) 项" : "")).lineLimit(1).truncationMode(.middle)
                                    Text(LibraryModel.batchTime(removal.removedAt)).font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Button("恢复") { model.restoreRemoval(removal.id) }.disabled(model.mediaBusy || model.importRunning)
                            }.font(.callout)
                        }
                    }
                }.frame(maxHeight: 200)
            }
        }.padding(18).frame(width: 360).buttonStyle(.borderless)
    }
}
