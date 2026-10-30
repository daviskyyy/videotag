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

final class HoverTagButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false
    var perform: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.title = title; perform = action; target = self; self.action = #selector(activate)
        isBordered = false; font = .systemFont(ofSize: 12); alignment = .left
        cell?.lineBreakMode = .byTruncatingTail
        wantsLayer = true; layer?.cornerRadius = 4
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
        contentTintColor = hovered ? .white : sage
        layer?.backgroundColor = (hovered ? sage : sage.withAlphaComponent(0.08)).cgColor
    }
}

final class MediaCardView: NSView {
    override var isFlipped: Bool { true }
    private let filename = NSTextField(labelWithString: "")
    private let facts = NSTextField(labelWithString: "")
    private let play = NSButton()
    private var tagButtons: [HoverTagButton] = []
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var asset: LibraryAsset?
    private weak var model: LibraryModel?
    private var picture: NSImage?
    private var placeholder = false
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var ended: NSObjectProtocol?
    private let playbackID = UUID()
    private(set) var imageRect = NSRect.zero
    private var displayedTags: [String] = []
    private var laidOutTagWidth: CGFloat = -1
    var selected = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        filename.font = .systemFont(ofSize: 12, weight: .medium); filename.lineBreakMode = .byTruncatingMiddle
        facts.font = .systemFont(ofSize: 11); facts.textColor = .secondaryLabelColor; facts.lineBreakMode = .byTruncatingTail
        for label in [filename, facts] { label.isSelectable = false; addSubview(label) }
        play.isBordered = false; play.bezelStyle = .regularSquare
        play.target = self; play.action = #selector(togglePlayback); play.contentTintColor = .white
        play.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放视频")
        play.imageScaling = .scaleProportionallyUpOrDown
        play.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 23, weight: .medium)
        play.wantsLayer = true; play.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor; play.layer?.cornerRadius = 19
        addSubview(play); updatePlayButton()
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let ended { NotificationCenter.default.removeObserver(ended) } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { stopPlayback() } }
    func configure(_ asset: LibraryAsset, model: LibraryModel) {
        if self.asset?.id != asset.id { stopPlayback() }
        self.asset = asset; self.model = model
        picture = model.thumbnails[asset.id]; placeholder = picture == nil
        if placeholder { picture = NSImage(systemSymbolName: asset.isVideo ? "video" : "photo", accessibilityDescription: nil) }
        filename.stringValue = asset.url.lastPathComponent; filename.toolTip = asset.url.lastPathComponent
        let duration = model.durations[asset.id].map { String(format: " · %.1f 秒", $0) } ?? ""
        facts.stringValue = model.failures.contains(asset.id) ? "预览读取失败" : (asset.isVideo ? "视频" : "图片") + duration
        if let state = model.availability[asset.id], state != .available { facts.stringValue = state.rawValue + " · " + facts.stringValue }
        if model.isDiscovery { facts.stringValue += " · " + asset.url.deletingLastPathComponent().lastPathComponent }
        let tags = model.tags(for: asset.id)
        if displayedTags != tags {
            displayedTags = tags; laidOutTagWidth = -1
            for button in tagButtons { button.removeFromSuperview() }; tagButtons = []
        }
        toolTip = asset.url.path; setAccessibilityLabel(asset.url.lastPathComponent)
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
        let box = NSRect(x: 9, y: 33, width: max(1, bounds.width-18), height: max(1, bounds.height-86))
        let size = picture?.size ?? NSSize(width: 1, height: 1)
        let factor = min(box.width / max(1, size.width), box.height / max(1, size.height))
        let width = placeholder ? min(60, box.width) : size.width * factor
        let height = placeholder ? min(60, box.height) : size.height * factor
        imageRect = NSRect(x: box.midX-width/2, y: box.midY-height/2, width: width, height: height)
        filename.frame = NSRect(x: 7, y: bounds.height-45, width: bounds.width-14, height: 18)
        facts.frame = NSRect(x: 7, y: bounds.height-25, width: bounds.width-14, height: 15)
        play.frame = NSRect(x: imageRect.midX-19, y: imageRect.midY-19, width: 38, height: 38)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer?.frame = imageRect; CATransaction.commit()
        layoutTags()
    }
    private func layoutTags() {
        guard laidOutTagWidth != bounds.width else { return }; laidOutTagWidth = bounds.width
        for button in tagButtons { button.removeFromSuperview() }; tagButtons = []
        var x: CGFloat = 7
        for (index, tag) in displayedTags.enumerated() {
            let remaining = displayedTags.count-index-1
            let reserve: CGFloat = remaining > 0 ? 36 : 0
            let natural = ("# " + tag as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width + 12
            if index > 0 && (index >= 2 || x+natural+reserve > bounds.width-7) { addMore(displayedTags.count-index, x: x); break }
            let width = min(natural, max(20, bounds.width-14-x-reserve))
            let button = HoverTagButton("# " + tag) { [weak self] in self?.model?.showTag(tag) }
            button.toolTip = tag; button.frame = NSRect(x: x, y: 5, width: width, height: 23)
            addSubview(button); tagButtons.append(button); x += width+4
        }
    }
    private func addMore(_ count: Int, x: CGFloat) {
        let button = HoverTagButton("+\(count)") { [weak self] in
            guard let self, let asset = self.asset else { return }
            self.model?.selection = [asset.id]; self.model?.previewID = asset.id; self.model?.previewOpen = true
        }
        button.frame = NSRect(x: x, y: 5, width: max(22, min(34, bounds.width-x-7)), height: 23)
        button.toolTip = "在预览中查看全部标签"; addSubview(button); tagButtons.append(button)
    }
    // Only explicit buttons consume clicks. The collection handles selection/dragging.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        for button in tagButtons where button.frame.contains(local) { return button }
        if !play.isHidden && play.frame.contains(local) { return play }
        return nil
    }
    func containsContent(_ point: NSPoint) -> Bool {
        imageRect.contains(point) || filename.frame.contains(point) || facts.frame.contains(point) || tagButtons.contains { $0.frame.contains(point) }
    }
    override func draw(_ dirtyRect: NSRect) {
        if selected {
            sage.withAlphaComponent(0.10).setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        guard let picture, !imageRect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        if !placeholder {
            let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.19); shadow.shadowBlurRadius = 5; shadow.shadowOffset = NSSize(width: 0, height: -1); shadow.set()
            NSColor.white.setFill(); NSBezierPath(roundedRect: imageRect, xRadius: 6, yRadius: 6).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: imageRect, xRadius: 6, yRadius: 6).addClip()
        picture.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }
    private func updatePlayButton() {
        play.isHidden = asset?.isVideo != true || (!hovered && player == nil)
        play.image = NSImage(systemSymbolName: player == nil ? "play.fill" : "pause.fill", accessibilityDescription: player == nil ? "播放视频" : "暂停视频")
        play.toolTip = player == nil ? "在缩略图中播放" : "暂停播放"
    }
    @objc private func togglePlayback() {
        if player != nil { stopPlayback(); return }
        guard let asset, (try? FileDelivery.prepare([asset])) != nil else { model?.status = "文件暂不可用，请先确认文件位置或下载状态"; return }
        PlaybackFocus.claim(playbackID) { [weak self] in self?.stopPlayback() }
        let player = AVPlayer(url: asset.url); self.player = player
        let surface = AVPlayerLayer(player: player); surface.videoGravity = .resizeAspect; surface.frame = imageRect
        surface.cornerRadius = 6; surface.masksToBounds = true
        layer?.insertSublayer(surface, at: 0); playerLayer = surface
        ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stopPlayback() }
        }
        player.play(); updatePlayButton()
    }
    func stopPlayback() {
        player?.pause(); player = nil; playerLayer?.removeFromSuperlayer(); playerLayer = nil
        if let ended { NotificationCenter.default.removeObserver(ended); self.ended = nil }
        PlaybackFocus.release(playbackID); updatePlayButton()
    }
}
