import SwiftUI
import AVKit

enum VideotagPalette {
    static let accent = Color(red: 88.0/255, green: 117.0/255, blue: 101.0/255)
    static let hover = Color(red: 72.0/255, green: 98.0/255, blue: 83.0/255)
    static let soft = Color(red: 237.0/255, green: 243.0/255, blue: 239.0/255)
}

@MainActor
final class ClipModel: ObservableObject {
    let player = AVPlayer()
    @Published var url: URL?
    @Published var duration = 1.0
    @Published var aspectRatio: CGFloat = 16.0/9
    private let playbackID = UUID()
    @Published var start = 0.0
    @Published var end = 1.0
    @Published var position = 0.0
    @Published var timelineFrames: [NSImage] = []
    @Published var frameStatus = ""
    @Published var isPlaying = false
    /// Segment previews loop inside their range instead of stopping at the end.
    var loops = false
    private var observer: Any?
    private var frameTask: Task<Void, Never>?
    var dirty: Bool { start > 0.005 || end < duration - 0.005 }
    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.04, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.position = time.seconds; self.isPlaying = self.player.rate > 0
                if self.isPlaying, time.seconds >= self.end {
                    if self.loops { self.seek(self.start) } else { self.player.pause(); self.seek(self.start) }
                }
            }
        }
    }
    deinit { if let observer { player.removeTimeObserver(observer) }; frameTask?.cancel() }
    func clear() { loops = false; PlaybackFocus.release(playbackID); isPlaying = false; player.pause(); player.replaceCurrentItem(with: nil); frameTask?.cancel(); url = nil; timelineFrames = [] }
    func load(_ file: URL) async throws {
        let info = try await MediaEngine.inspect(file)
        try Task.checkCancellation()
        clear()
        url = file; aspectRatio = CGFloat(info.width / max(1, info.height)); duration = info.duration; start = 0; end = duration; position = 0
        player.replaceCurrentItem(with: AVPlayerItem(url: file))
        frameStatus = "正在读取视频帧…"
        frameTask = Task { [weak self] in
            do {
                let images = try await MediaEngine.timelineFrames(file, duration: info.duration)
                try Task.checkCancellation()
                self?.timelineFrames = images.map { NSImage(cgImage: $0, size: .zero) }
                self?.frameStatus = ""
            } catch { if !Task.isCancelled { self?.frameStatus = "缩略帧读取失败，仍可截取" } }
        }
    }
    func seek(_ seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
        position = seconds
    }
    func scrub(fraction: Double) {
        guard url != nil else { return }
        player.pause(); isPlaying = false
        seek(min(duration, max(0, fraction * duration)))
    }
    func dragHandle(left: Bool, fraction: Double) {
        player.pause()
        let t = min(duration, max(0, fraction * duration))
        if left { start = min(t, end - 0.1); seek(start) } else { end = max(t, start + 0.1); seek(end) }
    }
    func playRange() {
        guard url != nil else { return }
        if position < start || position >= end { seek(start) }
        PlaybackFocus.claim(playbackID) { [weak self] in self?.player.pause(); self?.isPlaying = false }
        player.play(); isPlaying = true
    }
}

final class PlayerSurface: NSView {
    let surface = AVPlayerLayer()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect); wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor
        surface.videoGravity = .resizeAspect; surface.backgroundColor = NSColor.clear.cgColor; layer?.addSublayer(surface)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); surface.frame = bounds; CATransaction.commit() }
}
struct NativePlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> PlayerSurface { let view = PlayerSurface(); view.surface.player = player; return view }
    func updateNSView(_ view: PlayerSurface, context: Context) { view.surface.player = player }
}

struct PreviewSurface: View {
    @ObservedObject var media: ClipModel
    let image: NSImage?
    let isVideo: Bool
    @State private var hovered = false
    var body: some View {
        GeometryReader { geometry in
            let ratio = isVideo && media.url != nil ? media.aspectRatio : (image.map { $0.size.width / max(1, $0.size.height) } ?? 16.0/9)
            let width = min(geometry.size.width, geometry.size.height * max(0.01, ratio))
            let height = width / max(0.01, ratio)
            ZStack {
                if isVideo && media.url != nil { NativePlayer(player: media.player) }
                else if let image { Image(nsImage: image).resizable().scaledToFit() }
                else { Color.gray.opacity(0.07); Text("暂时无法预览").foregroundStyle(.secondary) }
                if isVideo, media.url != nil, !media.isPlaying || hovered {
                    Button {
                        if media.isPlaying { media.player.pause(); media.isPlaying = false } else { media.playRange() }
                    } label: {
                        Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 26, weight: .medium)).foregroundStyle(.white)
                            .frame(width: 54, height: 54).background(.black.opacity(0.28), in: Circle())
                    }.buttonStyle(.plain).help(media.isPlaying ? "暂停" : "播放选中范围")
                }
            }.frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 7))
                .shadow(color: .black.opacity(0.16), radius: 4, y: 1)
                .onHover { hovered = $0 }
                .position(x: geometry.size.width/2, y: geometry.size.height/2)
        }.frame(height: 220)
    }
}

struct RangeTrack: View {
    @ObservedObject var model: ClipModel
    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 24)
            let left = model.start / model.duration * width
            let right = model.end / model.duration * width
            ZStack(alignment: .topLeading) {
                ZStack {
                    Color.gray.opacity(0.15)
                    if model.timelineFrames.isEmpty { Text(model.frameStatus).font(.caption2).foregroundStyle(.secondary) }
                    else {
                        HStack(spacing: 0) {
                            ForEach(model.timelineFrames.indices, id: \.self) { index in
                                Image(nsImage: model.timelineFrames[index]).resizable().scaledToFill()
                                    .frame(width: width / CGFloat(model.timelineFrames.count), height: 48).clipped()
                            }
                        }
                    }
                }.frame(width: width, height: 48).clipShape(RoundedRectangle(cornerRadius: 5)).offset(x: 12)
                Rectangle().fill(.black.opacity(0.65)).frame(width: left, height: 48).offset(x: 12)
                Rectangle().fill(.black.opacity(0.65)).frame(width: max(0, width-right), height: 48).offset(x: right+12)
                RoundedRectangle(cornerRadius: 3).stroke(VideotagPalette.accent, lineWidth: 2).frame(width: max(1, right-left), height: 48).offset(x: left+12)
                Rectangle().fill(.white).frame(width: 2, height: 48).shadow(color: .black, radius: 1).offset(x: 12 + min(width, max(0, model.position/model.duration*width)))
                // A separate hit plane below the handles keeps scrubbing from trimming.
                Color.clear.frame(width: width, height: 48).contentShape(Rectangle()).offset(x: 12)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("track"))
                        .onChanged { model.scrub(fraction: ($0.location.x - 12) / width) })
                    .help("点击或拖动查看对应时间的画面，不改变截取范围")
                handle(left: true, width: width).offset(x: left)
                handle(left: false, width: width).offset(x: right)
            }.coordinateSpace(name: "track")
            .overlay(alignment: .bottom) {
                HStack {
                    Text(String(format: "%.2f", model.start)); Spacer()
                    Text(String(format: "选中 %.2f 秒", model.end-model.start)); Spacer()
                    Text(String(format: "%.2f", model.end))
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary).offset(y: 23)
            }
        }.frame(height: 48).padding(.bottom, 26)
    }
    private func handle(left: Bool, width: Double) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(VideotagPalette.accent)
            .overlay(Text("Ⅱ").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)).frame(width: 24, height: 48)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("track")).onChanged { model.dragHandle(left: left, fraction: ($0.location.x-12)/width) })
            .help(left ? "拖动选择起点" : "拖动选择终点")
    }
}
