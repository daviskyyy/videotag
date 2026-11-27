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

// Draws its own wrapped text so long tags show in full; hover only changes
// colors, never the frame, so the card layout does not move.
final class HoverTagButton: NSButton {
    private var tracking: NSTrackingArea?
    private(set) var hovered = false
    var perform: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        super.init(frame: .zero)
        self.title = title; perform = action; target = self; self.action = #selector(activate)
        isBordered = false; font = TagStyle.font
        wantsLayer = true; layer?.cornerRadius = TagStyle.cornerRadius
        setAccessibilityLabel(title)
        updateAppearance(animated: false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func activate() { perform?() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updateAppearance(animated: true) }
    override func mouseExited(with event: NSEvent) { hovered = false; updateAppearance(animated: true) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateAppearance(animated: false) }
    override func draw(_ dirtyRect: NSRect) {
        let color = hovered ? TagStyle.hoverText : (isHighlighted ? TagStyle.hoverFill : NSColor.secondaryLabelColor)
        let rect = bounds.insetBy(dx: TagStyle.horizontalPadding, dy: TagStyle.verticalPadding)
        NSAttributedString(string: title, attributes: TagStyle.attributes(color: color))
            .draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
    private func updateAppearance(animated: Bool) {
        var fill: CGColor = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = (self.hovered ? TagStyle.hoverFill : TagStyle.restingFill).cgColor
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !TagStyle.reduceMotion ? TagStyle.hoverDuration : 0
            context.allowsImplicitAnimation = animated
            layer?.backgroundColor = fill
        }
        needsDisplay = true
    }
}

/// Small pill drawn over the picture (片段 / duration). Never takes clicks.
final class CardBadge: NSTextField {
    init(emphasis: Bool) {
        super.init(frame: .zero)
        isBordered = false; isEditable = false; isSelectable = false; drawsBackground = false
        font = .systemFont(ofSize: 10.5, weight: emphasis ? .semibold : .medium)
        textColor = .white; alignment = .center
        wantsLayer = true; layer?.cornerRadius = 4
        layer?.backgroundColor = (emphasis ? TagStyle.hoverFill : NSColor.black.withAlphaComponent(0.55)).cgColor
        layer?.zPosition = 9
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func fit(_ text: String) -> NSSize {
        stringValue = text
        let size = (text as NSString).size(withAttributes: [.font: font!])
        return NSSize(width: ceil(size.width) + 10, height: 16)
    }
}

final class MediaCardView: NSView {
    override var isFlipped: Bool { true }
    private let filename = NSTextField(labelWithString: "")
    let segmentBadge = CardBadge(emphasis: true)
    let durationBadge = CardBadge(emphasis: false)
    private var boundary: Any?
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
    private var durationText: String?
    private var laidOutTagWidth: CGFloat = -1
    var selected = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect); wantsLayer = true
        filename.font = .systemFont(ofSize: 12, weight: .medium); filename.lineBreakMode = .byTruncatingMiddle
        filename.isSelectable = false
        addSubview(mediaSurface); addSubview(filename)
        addSubview(segmentBadge, positioned: .above, relativeTo: mediaSurface)
        addSubview(durationBadge, positioned: .above, relativeTo: mediaSurface)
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
        if let ref = asset.segment, let segment = model.segment(ref.id) {
            filename.stringValue = segment.title
            filename.toolTip = segment.title + " · 来自 " + asset.url.lastPathComponent
        } else {
            filename.stringValue = asset.url.lastPathComponent
            filename.toolTip = asset.url.lastPathComponent
        }
        segmentBadge.isHidden = !asset.isSegment
        if let duration = model.durations[asset.id], asset.isVideo { durationText = Segment.shortDuration(duration) } else { durationText = nil }
        durationBadge.isHidden = durationText == nil || placeholder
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
        let box = CardLayout.mediaBox(width: bounds.width)
        let size = picture?.size ?? NSSize(width: 1, height: 1)
        let factor = min(box.width / max(1, size.width), box.height / max(1, size.height))
        let width = placeholder ? min(60, box.width) : size.width * factor
        let height = placeholder ? min(60, box.height) : size.height * factor
        imageRect = NSRect(x: box.midX-width/2, y: box.midY-height/2, width: width, height: height)
        mediaSurface.frame = imageRect
        filename.frame = CardLayout.filenameFrame(width: bounds.width)
        play.frame = NSRect(x: imageRect.midX-21, y: imageRect.midY-21, width: 42, height: 42)
        let segmentSize = segmentBadge.fit("片段")
        segmentBadge.frame = NSRect(x: imageRect.minX + 6, y: imageRect.minY + 6, width: segmentSize.width, height: segmentSize.height)
        if let durationText {
            let size = durationBadge.fit(durationText)
            durationBadge.frame = NSRect(x: imageRect.maxX - size.width - 6, y: imageRect.maxY - size.height - 6, width: size.width, height: size.height)
        }
        layoutTags()
    }
    // All tags, wrapped onto as many lines as needed; the grid reserves the height.
    private func layoutTags() {
        guard laidOutTagWidth != bounds.width || tagButtons.count != displayedTags.count else { return }
        laidOutTagWidth = bounds.width
        for button in tagButtons { button.removeFromSuperview() }; tagButtons = []
        let top = bounds.width + CardLayout.tagTopOffset
        let frames = CardLayout.tagFrames(displayedTags, width: bounds.width).frames
        for (tag, frame) in zip(displayedTags, frames) {
            let button = HoverTagButton(CardLayout.label(tag)) { [weak self] in self?.model?.filterByTag(tag) }
            button.toolTip = tag; button.frame = frame.offsetBy(dx: 0, dy: top)
            addSubview(button); tagButtons.append(button)
        }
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
        if let segment = asset.segment {
            // A segment card plays only its own range.
            player.seek(to: CMTime(seconds: segment.start, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
            boundary = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: segment.end, preferredTimescale: 60000))], queue: .main) { [weak self] in
                Task { @MainActor in self?.stopPlayback() }
            }
        }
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
        if let boundary, let player { player.removeTimeObserver(boundary) }; boundary = nil
        player?.pause(); player = nil
        mediaSurface.video.surface.player = nil; mediaSurface.video.isHidden = true; mediaSurface.poster.isHidden = false
        if let ended { NotificationCenter.default.removeObserver(ended); self.ended = nil }
        PlaybackFocus.release(playbackID); updatePlayButton()
    }
}
