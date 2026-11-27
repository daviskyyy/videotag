import SwiftUI
import AppKit
import AVKit

let sage = NSColor(srgbRed: 88.0/255, green: 117.0/255, blue: 101.0/255, alpha: 1)

// Own background marquee selection; item clicks, modifier selection and file drags
// stay with NSCollectionView's native event handling.
final class SelectionOverlay: NSView {
    var selectionRect: NSRect = .zero { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard !selectionRect.isEmpty else { return }
        sage.withAlphaComponent(0.12).setFill(); selectionRect.fill()
        sage.setStroke(); let path = NSBezierPath(rect: selectionRect.insetBy(dx: 0.5, dy: 0.5)); path.lineWidth = 1; path.stroke()
    }
}

final class MarqueeCollectionView: NSCollectionView {
    var interactionEnabled = true
    var onSelection: ((Set<IndexPath>, Int?) -> Void)?
    var onRemove: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    let marquee = SelectionOverlay()
    override func menu(for event: NSEvent) -> NSMenu? {
        guard interactionEnabled, onRemove != nil else { return nil }
        if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)), !selectionIndexPaths.contains(path) {
            selectionIndexPaths = [path]; onSelection?([path], nil)
        }
        guard !selectionIndexPaths.isEmpty else { return nil }
        return menuProvider?()
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51, event.modifierFlags.contains(.command), onRemove != nil { onRemove?(); return }
        if event.keyCode == 53, !selectionIndexPaths.isEmpty { selectionIndexPaths = []; onSelection?([], nil); return }
        super.keyDown(with: event)
    }
    override func selectAll(_ sender: Any?) {
        guard interactionEnabled else { return }
        super.selectAll(sender)
        onSelection?(selectionIndexPaths, nil)
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, enclosingScrollView?.contentSize.height ?? 0)))
        marquee.frame = bounds
    }
    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled else { return }
        let anchor = convert(event.locationInWindow, from: nil)
        if let index = indexPathForItem(at: anchor), let item = item(at: index) as? AssetCollectionItem,
           item.card.containsContent(item.card.convert(event.locationInWindow, from: nil)) {
            super.mouseDown(with: event)
            // Re-clicking an already selected item has no didSelect delegate event.
            // Explicitly re-emit the clicked index so preview always opens.
            if !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift), !selectionIndexPaths.contains(index) {
                selectionIndexPaths = [index]
            }
            onSelection?(selectionIndexPaths, index.item)
            return
        }
        window?.makeFirstResponder(self)
        let adding = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift)
        let baseline = adding ? selectionIndexPaths : []
        selectionIndexPaths = baseline
        onSelection?(baseline, nil)
        marquee.frame = bounds
        addSubview(marquee, positioned: .above, relativeTo: nil)
        defer { marquee.removeFromSuperview(); marquee.selectionRect = .zero }
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            autoscroll(with: next)
            let point = convert(next.locationInWindow, from: nil)
            let rect = NSRect(x: min(anchor.x, point.x), y: min(anchor.y, point.y), width: abs(point.x-anchor.x), height: abs(point.y-anchor.y))
            marquee.selectionRect = rect
            marquee.displayIfNeeded()
            var selected = baseline
            for index in 0..<numberOfItems(inSection: 0) {
                let path = IndexPath(item: index, section: 0)
                if let attributes = collectionViewLayout?.layoutAttributesForItem(at: path), rect.intersects(attributes.frame) { selected.insert(path) }
            }
            selectionIndexPaths = selected
            onSelection?(selected, nil)
        }
    }
}

final class AssetCollectionItem: NSCollectionViewItem {
    var card: MediaCardView { view as! MediaCardView }
    override var isSelected: Bool { didSet { card.selected = isSelected } }
    override func loadView() { view = MediaCardView(frame: .zero) }
    override func prepareForReuse() { super.prepareForReuse(); card.stopPlayback() }
    func configure(_ asset: LibraryAsset, model: LibraryModel) {
        if model.isDiscovery || model.importRunning { model.requestDiscoveryThumbnail(asset) }
        card.configure(asset, model: model); card.selected = isSelected
    }
}

final class GridScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let collection = documentView as? MarqueeCollectionView else { return }
        let width = contentSize.width
        if width > 0, abs(collection.frame.width - width) > 0.5 {
            collection.setFrameSize(NSSize(width: width, height: collection.frame.height))
            collection.collectionViewLayout?.invalidateLayout()
        }
    }
}

struct NativeAssetGrid: NSViewRepresentable {
    @ObservedObject var model: LibraryModel
    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = GridScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let collection = MarqueeCollectionView()
        collection.autoresizingMask = [.width]
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 18, left: 18, bottom: 80, right: 18)
        collection.collectionViewLayout = layout
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.backgroundColors = [.windowBackgroundColor]
        collection.register(AssetCollectionItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("asset"))
        collection.dataSource = context.coordinator
        collection.delegate = context.coordinator
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.setDraggingSourceOperationMask(.copy, forLocal: true)
        collection.onSelection = { [weak coordinator = context.coordinator] paths, index in coordinator?.model.didSelect(paths, preview: index, showPreview: index != nil) }
        scroll.documentView = collection
        context.coordinator.collection = collection
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        guard let collection = coordinator.collection else { return }
        collection.interactionEnabled = !model.mediaBusy
        collection.onRemove = model.isDiscovery ? nil : { [weak model] in model?.removeSelectionFromLibrary() }
        collection.menuProvider = { [weak model] in
            guard let model else { return nil }
            return GridMenu.make(model)
        }
        coordinator.syncing = true
        defer { coordinator.syncing = false }
        let ids = model.assets.map(\.id)
        // Card heights follow every tag; rebuild only when tags or size change.
        let tagLists = model.assets.map { model.tags(for: $0.id) }
        let geometryChanged = coordinator.tagLists != tagLists || coordinator.cellWidth != CGFloat(model.cellWidth)
        if geometryChanged { coordinator.tagLists = tagLists; coordinator.cellWidth = CGFloat(model.cellWidth); coordinator.heightCache = nil }
        if coordinator.ids != ids { coordinator.ids = ids; collection.reloadData() }
        else if geometryChanged { collection.collectionViewLayout?.invalidateLayout() }
        // Updating visible items preserves selection and avoids a reload per thumbnail.
        for item in collection.visibleItems() {
            if let index = collection.indexPath(for: item)?.item, model.assets.indices.contains(index) {
                (item as? AssetCollectionItem)?.configure(model.assets[index], model: model)
            }
        }
        let wanted = Set(model.assets.enumerated().compactMap { model.selection.contains($0.element.id) ? IndexPath(item: $0.offset, section: 0) : nil })
        if collection.selectionIndexPaths != wanted { collection.selectionIndexPaths = wanted }
        if let request = model.gridReveal, coordinator.revealToken != request.token,
           let index = model.assets.firstIndex(where: { $0.id == request.assetID }) {
            collection.layoutSubtreeIfNeeded()
            collection.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
            coordinator.revealToken = request.token
        }
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        var model: LibraryModel
        weak var collection: MarqueeCollectionView?
        var ids: [String] = []
        var tagLists: [[String]] = []
        var cellWidth: CGFloat = 180
        var heightCache: (width: CGFloat, heights: [CGFloat])?
        func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> NSSize {
            let width = collectionView.bounds.width
            if heightCache?.width != width || heightCache?.heights.count != tagLists.count {
                let flow = collectionViewLayout as? NSCollectionViewFlowLayout
                let columns = CardLayout.columns(collectionWidth: width, cellWidth: cellWidth, spacing: flow?.minimumInteritemSpacing ?? 14,
                                                 horizontalInsets: (flow?.sectionInset.left ?? 18) + (flow?.sectionInset.right ?? 18))
                heightCache = (width, CardLayout.itemHeights(tagLists, cellWidth: cellWidth, columns: columns))
            }
            let heights = heightCache!.heights
            let height = heights.indices.contains(indexPath.item) ? heights[indexPath.item] : CardLayout.cardHeight(width: cellWidth, tags: [])
            return NSSize(width: cellWidth, height: height)
        }
        var syncing = false
        var revealToken: UUID?
        private var delivery: PreparedDelivery?
        init(_ model: LibraryModel) { self.model = model }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { model.assets.count }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("asset"), for: indexPath) as! AssetCollectionItem
            item.configure(model.assets[indexPath.item], model: model)
            return item
        }
        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            (item as? AssetCollectionItem)?.card.stopPlayback()
        }
        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard !syncing else { return }
            model.didSelect(collectionView.selectionIndexPaths, preview: indexPaths.sorted().last?.item)
        }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { if !syncing { model.didSelect(collectionView.selectionIndexPaths) } }
        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
            guard !model.mediaBusy else { return false }
            do {
                let assets = indexPaths.sorted().compactMap { model.assets.indices.contains($0.item) ? model.assets[$0.item] : nil }
                // Whole assets travel as their original file; segments as their
                // long-lived exported file. Any item not ready rejects the whole batch.
                let pending = assets.filter { $0.isSegment && model.readySegmentFile($0.id) == nil }
                if !pending.isEmpty {
                    model.prepareSegmentFiles(Set(pending.map(\.id)))
                    delivery = nil; model.status = "片段准备中…（\(pending.count) 个），稍候再拖"
                    return false
                }
                delivery = try FileDelivery.prepare(assets.map { asset in
                    asset.isSegment ? LibraryAsset(url: model.readySegmentFile(asset.id)!, isVideo: true) : asset
                })
                let segments = assets.filter(\.isSegment).count
                model.status = segments > 0 ? "已准备 \(assets.count) 个文件（含 \(segments) 个片段文件），可拖入剪映的媒体区" : "已准备 \(assets.count) 个原位文件，可拖入剪映的媒体区"
                return true
            } catch { delivery = nil; model.status = error.localizedDescription; return false }
        }
        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard model.assets.indices.contains(indexPath.item) else { return nil }
            let asset = model.assets[indexPath.item]
            guard let url = asset.isSegment ? model.readySegmentFile(asset.id) : asset.url else { return nil }
            guard delivery?.fileURLs.contains(url) == true else { return nil }
            return url as NSURL
        }
        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            session.draggingFormation = .stack
            model.status = "正在拖出 \(indexPaths.count) 项；是否导入成功请在剪映中确认"
        }
        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            model.status = operation.isEmpty ? "已取消拖动" : "拖放已结束，请在剪映中确认素材数量和内容"
            delivery = nil
        }
    }
}


/// NSMenuItem that runs a closure, so grid menus stay declarative.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self; isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { handler() }
}

@MainActor
enum GridMenu {
    static func make(_ model: LibraryModel) -> NSMenu? {
        let ids = model.selection
        guard !ids.isEmpty else { return nil }
        let menu = NSMenu(); menu.autoenablesItems = false
        let segments = ids.filter { model.segment($0) != nil }
        let wholes = ids.subtracting(segments)
        if segments.count == 1, let id = segments.first, wholes.isEmpty {
            let available = model.availability[id] == .available
            menu.addItem(ActionMenuItem("生成剪映可用文件并在 Finder 中显示", enabled: available) { model.revealSegmentFile(id) })
            menu.addItem(ActionMenuItem("在 Finder 中显示原片", enabled: available) {
                if let parent = model.parentRecord(id) { NSWorkspace.shared.activateFileViewerSelecting([parent.asset.url]) }
            })
            menu.addItem(ActionMenuItem("查看整条视频") { model.openParent(of: id) })
            menu.addItem(.separator())
        }
        if wholes.count == 1, let id = wholes.first, let record = model.record(id), record.isVideo, !record.allSegments.isEmpty {
            menu.addItem(ActionMenuItem("显示这条视频的 \(record.allSegments.count) 个片段") { model.showSegments(of: id) })
            menu.addItem(.separator())
        }
        if !segments.isEmpty {
            menu.addItem(ActionMenuItem(segments.count == 1 ? "删除片段（不影响原片）" : "删除 \(segments.count) 个片段（不影响原片）") { model.deleteSegments(segments) })
        }
        if !wholes.isEmpty {
            menu.addItem(ActionMenuItem("移出素材库（保留原文件）") { model.removeSelectionFromLibrary() })
        }
        return menu
    }
}
