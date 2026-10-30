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
    let marquee = SelectionOverlay()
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
        if indexPathForItem(at: anchor) != nil {
            super.mouseDown(with: event)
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
    private let picture = NSImageView()
    private let filename = NSTextField(labelWithString: "")
    private let facts = NSTextField(labelWithString: "")
    override var isSelected: Bool { didSet { updateSelection() } }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 9
        view.layer?.borderWidth = 1
        picture.translatesAutoresizingMaskIntoConstraints = false
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.backgroundColor = NSColor.clear.cgColor
        picture.layer?.cornerRadius = 6
        picture.layer?.masksToBounds = true
        filename.font = .systemFont(ofSize: 12, weight: .medium)
        filename.lineBreakMode = .byTruncatingMiddle
        facts.font = .systemFont(ofSize: 11)
        facts.textColor = .secondaryLabelColor
        for subview in [picture, filename, facts] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
            picture.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 7),
            picture.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -7),
            picture.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -49),
            filename.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 7),
            filename.leadingAnchor.constraint(equalTo: picture.leadingAnchor),
            filename.trailingAnchor.constraint(equalTo: picture.trailingAnchor),
            facts.topAnchor.constraint(equalTo: filename.bottomAnchor, constant: 3),
            facts.leadingAnchor.constraint(equalTo: picture.leadingAnchor),
            facts.trailingAnchor.constraint(equalTo: picture.trailingAnchor)
        ])
        updateSelection()
    }

    func configure(_ asset: LibraryAsset, model: LibraryModel) {
        if model.isDiscovery { model.requestDiscoveryThumbnail(asset) }
        filename.stringValue = asset.url.lastPathComponent
        filename.toolTip = asset.url.lastPathComponent
        if let image = model.thumbnails[asset.id] { picture.image = image }
        else { picture.image = NSImage(systemSymbolName: asset.isVideo ? "video" : "photo", accessibilityDescription: nil) }
        let duration = model.durations[asset.id].map { String(format: " · %.1f 秒", $0) } ?? ""
        facts.stringValue = model.failures.contains(asset.id) ? "预览读取失败" : (asset.isVideo ? "视频" : "图片") + duration
        if let state = model.availability[asset.id], state != .available { facts.stringValue = state.rawValue + " · " + facts.stringValue }
        if model.isDiscovery { facts.stringValue += " · " + asset.url.deletingLastPathComponent().lastPathComponent }
        else if let tag = model.tags(for: asset.id).first { facts.stringValue += " · #" + tag }
        facts.lineBreakMode = .byTruncatingTail
        view.setAccessibilityLabel(asset.url.lastPathComponent)
        view.toolTip = asset.url.path
    }

    private func updateSelection() {
        view.layer?.borderColor = (isSelected ? sage : NSColor.clear).cgColor
        view.layer?.borderWidth = isSelected ? 2 : 0
        view.layer?.backgroundColor = (isSelected ? sage.withAlphaComponent(0.10) : NSColor.clear).cgColor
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
        collection.onSelection = { [weak coordinator = context.coordinator] paths, index in coordinator?.model.didSelect(paths, preview: index, showPreview: false) }
        scroll.documentView = collection
        context.coordinator.collection = collection
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        guard let collection = coordinator.collection else { return }
        collection.interactionEnabled = !model.mediaBusy
        coordinator.syncing = true
        defer { coordinator.syncing = false }
        let ids = model.assets.map(\.id)
        if let layout = collection.collectionViewLayout as? NSCollectionViewFlowLayout {
            let size = NSSize(width: model.cellWidth, height: model.cellWidth + 56)
            if layout.itemSize != size { layout.itemSize = size; layout.invalidateLayout() }
        }
        if coordinator.ids != ids { coordinator.ids = ids; collection.reloadData() }
        // Updating visible items preserves selection and avoids a reload per thumbnail.
        for item in collection.visibleItems() {
            if let index = collection.indexPath(for: item)?.item, model.assets.indices.contains(index) {
                (item as? AssetCollectionItem)?.configure(model.assets[index], model: model)
            }
        }
        let wanted = Set(model.assets.enumerated().compactMap { model.selection.contains($0.element.id) ? IndexPath(item: $0.offset, section: 0) : nil })
        if collection.selectionIndexPaths != wanted { collection.selectionIndexPaths = wanted }
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var model: LibraryModel
        weak var collection: MarqueeCollectionView?
        var ids: [String] = []
        var syncing = false
        private var delivery: PreparedDelivery?
        init(_ model: LibraryModel) { self.model = model }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { model.assets.count }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("asset"), for: indexPath) as! AssetCollectionItem
            item.configure(model.assets[indexPath.item], model: model)
            return item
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
                delivery = try FileDelivery.prepare(assets)
                model.status = "已准备 \(assets.count) 个原位文件，可拖入剪映的媒体区"
                return true
            } catch { delivery = nil; model.status = error.localizedDescription; return false }
        }
        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard model.assets.indices.contains(indexPath.item) else { return nil }
            let url = model.assets[indexPath.item].url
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

