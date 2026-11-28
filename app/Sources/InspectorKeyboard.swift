import SwiftUI
import AppKit

// R3 检查器与键盘：多选批量编辑（标签三态）、I/O 与回车标记片段并自动聚焦标签输入、
// 片段范围自动保存（可 ⌘Z 撤销）、空格 / 方向键 / JKL 播放控制、# 快捷键打标签。

struct BatchTagSummary: Equatable {
    struct PartialTag: Equatable, Identifiable {
        let tag: String
        let count: Int
        let total: Int
        var id: String { tag }
    }
    let total: Int
    let all: [String]
    let partial: [PartialTag]
    var commonSet: Set<String> { Set(all) }
    var isEmpty: Bool { all.isEmpty && partial.isEmpty }

    init(ids: Set<String>, tagsFor: (String) -> [String]) {
        total = ids.count
        guard !ids.isEmpty else { all = []; partial = []; return }
        var counts: [String: Int] = [:]
        for id in ids {
            for tag in Set(tagsFor(id)) {
                counts[tag, default: 0] += 1
            }
        }
        var full: [String] = []
        var some: [PartialTag] = []
        for (tag, count) in counts {
            if count == ids.count { full.append(tag) }
            else if count > 0 { some.append(PartialTag(tag: tag, count: count, total: ids.count)) }
        }
        all = full.sorted()
        partial = some.sorted { $0.tag < $1.tag }
    }
}

@MainActor
extension LibraryModel {
    func requestTagInputFocus(prefillHash: Bool = true) {
        guard !selection.isEmpty || previewID != nil else { return }
        previewOpen = true
        tagInputFocus = TagFocusRequest(prefillHash: prefillHash)
    }

    @discardableResult
    func handleInspectorMarkIn() -> Bool {
        guard previewOpen, previewMedia.markIn() else { return false }
        if let segID = preview?.segment?.id {
            return updateSegmentRange(segID, start: previewMedia.start, end: previewMedia.end)
        }
        return true
    }

    @discardableResult
    func handleInspectorMarkOut() -> Bool {
        guard previewOpen, previewMedia.markOut() else { return false }
        if let segID = preview?.segment?.id {
            return updateSegmentRange(segID, start: previewMedia.start, end: previewMedia.end)
        }
        return true
    }

    @discardableResult
    func handleInspectorMarkSegmentFromKeyboard() -> Bool {
        guard previewOpen, !mediaBusy, selection.count <= 1,
              let asset = preview, !asset.isSegment, asset.isVideo,
              let record = record(asset.id),
              previewMedia.url != nil, previewMedia.dirty else { return false }
        previewMedia.pause()
        return markSegment(record, start: previewMedia.start, end: previewMedia.end) != nil
    }
}

// MARK: - Multi-Selection Batch Inspector Header

struct BatchInspectorHeader: View {
    @ObservedObject var model: LibraryModel
    let ids: Set<String>

    private var orderedIDs: [String] {
        let visible = model.assets.map(\.id).filter { ids.contains($0) }
        let rest = ids.subtracting(visible).sorted()
        return visible + rest
    }

    private var summaryText: String {
        var videos = 0, images = 0, segments = 0
        for id in ids {
            if model.segment(id) != nil { segments += 1 }
            else if let record = model.record(id) {
                if record.isVideo { videos += 1 } else { images += 1 }
            }
        }
        var parts: [String] = []
        if videos > 0 { parts.append("\(videos) 条视频") }
        if images > 0 { parts.append("\(images) 张图片") }
        if segments > 0 { parts.append("\(segments) 个片段") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                let sample = Array(orderedIDs.prefix(4))
                ForEach(Array(sample.enumerated().reversed()), id: \.element) { idx, id in
                    let img = model.thumbnails[id] ?? model.segment(id).flatMap { model.thumbnails[$0.assetID] }
                    Group {
                        if let img {
                            Image(nsImage: img).resizable().scaledToFill()
                        } else {
                            Color.gray.opacity(0.14)
                                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                        }
                    }
                    .frame(width: 96, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    .rotationEffect(.degrees(Double(idx - (sample.count - 1) / 2) * 5.0))
                    .offset(x: CGFloat(idx) * 10 - CGFloat(sample.count - 1) * 5, y: CGFloat(idx) * 2)
                }
            }.frame(height: 92)
            VStack(spacing: 3) {
                Text("批量编辑 · 已选 \(ids.count) 项").font(.headline)
                if !summaryText.isEmpty {
                    Text(summaryText).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Partial Tag Row (Tri-State)

struct PartialAssetTagRow: View {
    @ObservedObject var model: LibraryModel
    let ids: Set<String>
    let item: BatchTagSummary.PartialTag

    var body: some View {
        HStack(spacing: 6) {
            TagChip(text: item.tag, onRemove: { model.changeTags(ids: ids, remove: [item.tag]) }) {
                model.filterByTag(item.tag)
            }.opacity(0.82)
            Text("\(item.count)/\(item.total)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button {
                model.changeTags(ids: ids, add: [item.tag])
            } label: {
                Text("补全到全部").font(.caption2.weight(.medium))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(VideotagPalette.soft, in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(VideotagPalette.hover)
            }.buttonStyle(.plain).help("给其余 \(item.total - item.count) 项也加上 #\(item.tag)")
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
            .contextMenu {
                Button("补全到全部已选项") { model.changeTags(ids: ids, add: [item.tag]) }
                Button("编辑所选素材的标签…") { model.beginTagEdit(item.tag, scope: .assets(ids)) }.disabled(!model.canEditTags)
                Divider()
                Button("从已选项移除此标签") { model.changeTags(ids: ids, remove: [item.tag]) }
            }
    }
}

// MARK: - Window-Scoped Keyboard Shortcut Monitor

struct KeyboardShortcutMonitor: NSViewRepresentable {
    @ObservedObject var model: LibraryModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        context.coordinator.attach(to: view)
        return view
    }
    func updateNSView(_ nsView: HostView, context: Context) {
        context.coordinator.model = model
    }
    static func dismantleNSView(_ nsView: HostView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class HostView: NSView {
        override var isHidden: Bool { get { true } set {} }
    }

    @MainActor
    final class Coordinator {
        var model: LibraryModel
        private weak var hostView: NSView?
        private var monitor: Any?

        init(model: LibraryModel) { self.model = model }

        func attach(to view: NSView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event) ? nil : event
            }
        }

        func teardown() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }

        func handle(_ event: NSEvent) -> Bool {
            guard let window = hostView?.window, event.window === window else { return false }
            guard !model.mediaBusy, window.attachedSheet == nil else { return false }
            // Never steal keystrokes while typing in any text field or search box.
            if window.firstResponder is NSText { return false }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return false }

            // `#` opens the inspector and focuses the tag input ready for completion.
            if event.characters == "#" {
                guard !model.selection.isEmpty || model.previewID != nil else { return false }
                model.requestTagInputFocus(prefillHash: true)
                return true
            }

            // Playback and range shortcuts apply while a single video is previewed.
            let singleVideoPreview = model.previewOpen && model.selection.count <= 1 && model.preview?.isVideo == true && model.previewMedia.url != nil
            guard singleVideoPreview else { return false }

            switch event.keyCode {
            case 49: // Space
                model.previewMedia.togglePlay()
                return true
            case 36, 76: // Return / Enter
                return model.handleInspectorMarkSegmentFromKeyboard()
            case 123, 124: // Left / Right arrows — yield to grid navigation when grid has focus
                if window.firstResponder is NSCollectionView { return false }
                model.previewMedia.stepFrame(forward: event.keyCode == 124)
                return true
            default:
                break
            }

            guard let char = event.charactersIgnoringModifiers?.lowercased() else { return false }
            switch char {
            case "j": model.previewMedia.shuttle(.j); return true
            case "k": model.previewMedia.shuttle(.k); return true
            case "l": model.previewMedia.shuttle(.l); return true
            case "i": return model.handleInspectorMarkIn()
            case "o": return model.handleInspectorMarkOut()
            default: return false
            }
        }
    }
}
