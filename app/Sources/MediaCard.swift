import AppKit
import AVFoundation

@MainActor
enum PlaybackFocus {
    private static var owner: UUID?
    private static var stopCurrent: (() -> Void)?
    static func claim(_ id: UUID, stop: @escaping () -> Void) {
        if owner != id { stopCurrent?() }
        owner = id; stopCurrent = stop
    }
    static func release(_ id: UUID) {
        guard owner == id else { return }; owner = nil; stopCurrent = nil
    }
}

// Draw the control directly so AppKit image-cell padding cannot clip the glyph.
final class PlayOverlayButton: NSButton {
    var playing = false { didSet { needsDisplay = true } }
    override init(frame frameRect: NSRect) { super.init(frame: frameRect); isBordered = false; wantsLayer = true }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(isHighlighted ? 0.5 : 0.32).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
        NSColor.white.setFill()
        if playing {
            NSRect(x: bounds.midX-7, y: bounds.midY-8, width: 5, height: 16).fill()
            NSRect(x: bounds.midX+2, y: bounds.midY-8, width: 5, height: 16).fill()
        } else {
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: bounds.midX-5, y: bounds.midY-9))
            triangle.line(to: NSPoint(x: bounds.midX+9, y: bounds.midY))
            triangle.line(to: NSPoint(x: bounds.midX-5, y: bounds.midY+9))
            triangle.close(); triangle.fill()
        }
    }
}

final class CardMediaSurface: NSView {
    let poster = NSImageView()
    let video = PlayerSurface()
    private let content = NSView()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect); wantsLayer = true
        content.wantsLayer = true; content.layer?.cornerRadius = 6; content.layer?.masksToBounds = true
        poster.imageScaling = .scaleProportionallyUpOrDown
        addSubview(content)
        content.addSubview(poster)
        content.addSubview(video, positioned: .above, relativeTo: poster)
        video.isHidden = true
        layer?.shadowColor = NSColor.black.cgColor; layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 4; layer?.shadowOffset = NSSize(width: 0, height: -1)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout(); content.frame = bounds; poster.frame = content.bounds; video.frame = content.bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class HoverTagButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false
    var perform: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.title = title; perform = action; target = self; self.action = #selector(activate)
        isBordered = false; font = .systemFont(ofSize: 12); alignment = .left
        cell?.lineBreakMode = .byTruncatingTail
        wantsLayer = true; layer?.cornerRadius = 11.5
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func activate() { perform?() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateAppearance() }
    private func updateAppearance() {
        contentTintColor = hovered ? sage : .secondaryLabelColor
        layer?.backgroundColor = (hovered ? sage.withAlphaComponent(0.13) : NSColor.clear).cgColor
    }
}

final class MediaCardView: NSView {
    override var isFlipped: Bool { true }
    private let filename = NSTextField(labelWithString: "")
    let mediaSurface = CardMediaSurface()
    let play = PlayOverlayButton()
    private var tagButtons: [HoverTagButton] = []
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var asset: LibraryAsset?
    private weak var model: LibraryModel?
    private var picture: NSImage?
    private var placeholder = false
    private(set) var player: AVPlayer?
    private var readyObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var ended: NSObjectProtocol?
    private let playbackID = UUID()
    private(set) var imageRect = NSRect.zero
    private var displayedTags: [String] = []
    private var laidOutTagWidth: CGFloat = -1
    var selected = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect); wantsLayer = true
        filename.font = .systemFont(ofSize: 12, weight: .medium); filename.lineBreakMode = .byTruncatingMiddle
        filename.isSelectable = false
        addSubview(mediaSurface); addSubview(filename)
        play.target = self; play.action = #selector(togglePlayback)
        addSubview(play, positioned: .above, relativeTo: mediaSurface)
        play.layer?.zPosition = 10
        updatePlayButton()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let ended { NotificationCenter.default.removeObserver(ended) } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { stopPlayback() } }
    func configure(_ asset: LibraryAsset, model: LibraryModel) {
        if self.asset?.id != asset.id { stopPlayback() }
        self.asset = asset; self.model = model
        picture = model.thumbnails[asset.id]; placeholder = picture == nil
        if placeholder { picture = NSImage(systemSymbolName: asset.isVideo ? "video" : "photo", accessibilityDescription: nil) }
        mediaSurface.poster.image = picture
        mediaSurface.layer?.shadowOpacity = placeholder ? 0 : 0.18
        filename.stringValue = asset.url.lastPathComponent
        filename.toolTip = asset.url.lastPathComponent
        let tags = model.tags(for: asset.id)
        if displayedTags != tags {
            displayedTags = tags; laidOutTagWidth = -1
            for button in tagButtons { button.removeFromSuperview() }; tagButtons = []
        }
        toolTip = asset.url.path
        if let state = model.availability[asset.id], state != .available { toolTip = "\(state.rawValue) · " + asset.url.path }
        setAccessibilityLabel(asset.url.lastPathComponent)
        needsLayout = true; needsDisplay = true; updatePlayButton()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updatePlayButton() }
    override func mouseExited(with event: NSEvent) { hovered = false; updatePlayButton() }
    override func layout() {
        super.layout()
        let box = NSRect(x: 9, y: 9, width: max(1, bounds.width-18), height: max(1, bounds.height-68))
        let size = picture?.size ?? NSSize(width: 1, height: 1)
        let factor = min(box.width / max(1, size.width), box.height / max(1, size.height))
        let width = placeholder ? min(60, box.width) : size.width * factor
        let height = placeholder ? min(60, box.height) : size.height * factor
        imageRect = NSRect(x: box.midX-width/2, y: box.midY-height/2, width: width, height: height)
        mediaSurface.frame = imageRect
        filename.frame = NSRect(x: 7, y: bounds.height-51, width: bounds.width-14, height: 18)
        play.frame = NSRect(x: imageRect.midX-21, y: imageRect.midY-21, width: 42, height: 42)
        layoutTags()
    }
    private func layoutTags() {
        guard laidOutTagWidth != bounds.width else { return }; laidOutTagWidth = bounds.width
        for button in tagButtons { button.removeFromSuperview() }; tagButtons = []
        var x: CGFloat = 7
        for (index, tag) in displayedTags.enumerated() {
            let remaining = displayedTags.count-index-1
            let reserve: CGFloat = remaining > 0 ? 36 : 0
            let natural = ("# " + tag as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width + 14
            if index > 0 && (index >= 2 || x+natural+reserve > bounds.width-7) { addMore(displayedTags.count-index, x: x); break }
            let width = min(natural, max(20, bounds.width-14-x-reserve))
            let button = HoverTagButton("# " + tag) { [weak self] in self?.model?.showTag(tag) }
            button.toolTip = tag; button.frame = NSRect(x: x, y: bounds.height-28, width: width, height: 23)
            addSubview(button); tagButtons.append(button); x += width+4
        }
    }
    private func addMore(_ count: Int, x: CGFloat) {
        let button = HoverTagButton("+\(count)") { [weak self] in
            guard let self, let asset = self.asset else { return }
            self.model?.selection = [asset.id]; self.model?.previewID = asset.id; self.model?.previewOpen = true
        }
        button.frame = NSRect(x: x, y: bounds.height-28, width: max(22, min(34, bounds.width-x-7)), height: 23)
        button.toolTip = "在预览中查看全部标签"; addSubview(button); tagButtons.append(button)
    }
    // The item root must stay in AppKit's hit chain. Returning nil here makes
    // NSCollectionView lose the item under the pointer during native selection.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for button in tagButtons where button.frame.contains(local) { return button }
        if !play.isHidden && play.frame.contains(local) { return play }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var collection: NSCollectionView? {
        var ancestor = superview
        while let current = ancestor {
            if let collection = current as? NSCollectionView { return collection }
            ancestor = current.superview
        }
        return nil
    }
    override func mouseDown(with event: NSEvent) { collection?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { collection?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { collection?.mouseUp(with: event) }
    func containsContent(_ point: NSPoint) -> Bool {
        imageRect.contains(point) || filename.frame.contains(point) || tagButtons.contains { $0.frame.contains(point) }
    }
    override func draw(_ dirtyRect: NSRect) {
        if selected {
            sage.withAlphaComponent(0.10).setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
    }
    private func updatePlayButton() {
        play.isHidden = asset?.isVideo != true || (!hovered && player == nil)
        play.playing = player != nil
        play.setAccessibilityLabel(player == nil ? "播放视频" : "暂停视频")
        play.toolTip = player == nil ? "在缩略图中播放" : "暂停播放"
    }
    @objc func togglePlayback() {
        if player != nil { stopPlayback(); return }
        guard let asset, (try? FileDelivery.prepare([asset])) != nil else { model?.status = "文件暂不可用，请先确认文件位置或下载状态"; return }
        PlaybackFocus.claim(playbackID) { [weak self] in self?.stopPlayback() }
        let player = AVPlayer(url: asset.url); self.player = player
        mediaSurface.poster.isHidden = false
        mediaSurface.video.surface.player = player
        mediaSurface.video.isHidden = false
        mediaSurface.layoutSubtreeIfNeeded()
        readyObservation = mediaSurface.video.surface.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak player] layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in
                guard let self, let player, self.player === player else { return }
                self.mediaSurface.poster.isHidden = ready
            }
        }
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self, weak player] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "视频暂无法播放"
            Task { @MainActor in
                guard let self, let player, self.player === player else { return }
                self.model?.status = message; self.stopPlayback()
            }
        }
        ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stopPlayback() }
        }
        player.play(); updatePlayButton()
    }
    func stopPlayback() {
        readyObservation = nil; statusObservation = nil
        player?.pause(); player = nil
        mediaSurface.video.surface.player = nil; mediaSurface.video.isHidden = true; mediaSurface.poster.isHidden = false
        if let ended { NotificationCenter.default.removeObserver(ended); self.ended = nil }
        PlaybackFocus.release(playbackID); updatePlayButton()
    }
}
