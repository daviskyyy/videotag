import AppKit
import SwiftUI
import AVKit

@main
struct InteractionTests {
    static var passed = 0
    static func check(_ value: @autoclosure () -> Bool, _ label: String) throws {
        guard value() else { throw MediaFailure.message("检查失败："+label) }
        passed += 1; print("通过："+label)
    }
    @MainActor static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-interaction-tests-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let videoURL = root.appendingPathComponent("moving.mp4")
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=144x256:rate=30", "-t", "3", "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", videoURL.path]
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MediaFailure.message("自有测试视频生成失败") }
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        let input = LibraryAsset(url: videoURL, isVideo: true)
        try store.collect([input], tags: ["测试/标签"])
        let model = LibraryModel(store: store); try model.reloadRecords()
        let asset = model.assets[0]
        model.thumbnails[asset.id] = NSImage(size: NSSize(width: 144, height: 256))
        let collection = MarqueeCollectionView(frame: NSRect(x: 0, y: 0, width: 600, height: 1000))
        collection.setFrameSize(NSSize(width: 720, height: 1500))
        try check(collection.marquee.frame == collection.bounds, "框选层随网格文档区域同步大小")
        try check(collection.marquee.isFlipped == collection.isFlipped, "框选与网格坐标方向一致")
        try check(collection.marquee.hitTest(NSPoint(x: 10, y: 10)) == nil, "框选覆盖层不吞点击")
        let clip = ClipModel()
        clip.url = videoURL; clip.duration = 20; clip.start = 4; clip.end = 12
        clip.scrub(fraction: 0.4)
        try check(clip.position == 8 && clip.start == 4 && clip.end == 12, "定位播放头不改变截取范围")
        clip.scrub(fraction: -1); try check(clip.position == 0, "定位限制在起点以内")
        clip.scrub(fraction: 2); try check(clip.position == 20, "定位限制在终点以内")
        clip.dragHandle(left: true, fraction: 0.25)
        try check(clip.start == 5 && clip.end == 12, "起点把手只修改起点")
        clip.dragHandle(left: false, fraction: 0.5)
        try check(clip.start == 5 && clip.end == 10, "终点把手只修改终点")
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let card = MediaCardView(frame: NSRect(x: 240, y: 100, width: 180, height: 244))
        container.addSubview(card); card.configure(asset, model: model); card.layoutSubtreeIfNeeded()
        let picturePoint = card.convert(NSPoint(x: card.imageRect.midX, y: card.imageRect.minY+5), to: container)
        try check(card.hitTest(picturePoint) === card, "偏移位置的卡片画面返回根视图供原生选择")
        let blankLocal = NSPoint(x: 2, y: 2)
        try check(!card.containsContent(blankLocal) && card.hitTest(card.convert(blankLocal, to: container)) === card, "卡片空白保留事件链并可由网格识别为框选区域")
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        card.mouseEntered(with: event)
        let playPoint = card.convert(NSPoint(x: card.play.frame.midX, y: card.play.frame.midY), to: container)
        try check(card.hitTest(playPoint) === card.play, "悬停播放按钮有独立完整点击区域")
        try check(card.play.frame.width == 42 && card.play.layer!.zPosition > card.mediaSurface.layer!.zPosition, "播放按钮高于媒体层且有足够绘制空间")
        let tag = card.subviews.compactMap { $0 as? HoverTagButton }.first!
        try check(tag.frame.minY > card.imageRect.maxY && tag.frame.minY > card.bounds.height-51, "标签位于文件名下方而非画面上方")
        try check(card.hitTest(card.convert(NSPoint(x: tag.frame.midX,y: tag.frame.midY),to:container)) === tag, "标签与卡片选择使用独立命中区域")
        model.didSelect([IndexPath(item: 0, section: 0)], preview: 0)
        try check(model.previewOpen && model.preview?.id == asset.id, "选中素材打开对应预览")
        model.previewOpen = false
        model.didSelect([IndexPath(item: 0, section: 0)], preview: 0)
        try check(model.previewOpen && model.preview?.id == asset.id, "重复点击已选素材仍可重新打开预览")
        model.setAllSelected(false); try check(model.selection.isEmpty && model.selectAllState == .off, "取消全选复选框清空选择")
        model.setAllSelected(true); try check(model.selection == [asset.id] && model.selectAllState == .on, "勾选全选复选框选择当前结果")
        let another = LibraryAsset(url: root.appendingPathComponent("other.mp4"), isVideo: true)
        model.assets.append(another)
        try check(model.selectAllState == .mixed, "部分选中显示半选状态")
        var checkboxValues: [Bool] = []
        let checkbox = SelectAllCheckbox(state: .mixed, enabled: true) { checkboxValues.append($0) }
        let coordinator = SelectAllCheckbox.Coordinator(checkbox)
        let nativeCheckbox = NSButton(checkboxWithTitle: "全选", target: nil, action: nil)
        coordinator.changed(nativeCheckbox)
        try check(nativeCheckbox.state == .on && checkboxValues == [true], "点击半选复选框全选")
        coordinator.changed(nativeCheckbox)
        try check(nativeCheckbox.state == .off && checkboxValues == [true, false], "连续点击无需等待界面刷新也能取消全选")
        let inspector = ClipModel()
        try await inspector.load(videoURL)
        try check(inspector.url == videoURL && inspector.player.currentItem != nil && inspector.aspectRatio < 1, "右侧预览实际读取竖屏测试视频并保留比例")
        inspector.clear()
        card.togglePlayback()
        try check(card.player != nil && card.mediaSurface.video.surface.player === card.player && !card.mediaSurface.video.isHidden, "播放动作绑定独立的视频视图")
        let children = card.mediaSurface.poster.superview!.subviews
        try check(children.firstIndex(of: card.mediaSurface.video)! > children.firstIndex(of: card.mediaSurface.poster)!, "视频视图位于静态缩略图上方")
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        card.player!.currentItem!.add(output)
        for _ in 0..<100 {
            if (card.player?.currentTime().seconds ?? 0) > 0.25 { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let time = card.player?.currentTime() ?? .zero
        try check(time.seconds > 0.25, "点击播放后自有测试视频时间实际前进")
        var displayedTime = CMTime.zero
        let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayedTime)
        try check(buffer != nil, "播放时可读取实际解码视频帧")
        card.stopPlayback()
        try check(card.player == nil && card.mediaSurface.video.isHidden && !card.mediaSurface.poster.isHidden, "停止恢复静态缩略图")
        var stopped = 0
        let first = UUID(), second = UUID()
        PlaybackFocus.claim(first) { stopped += 1 }; PlaybackFocus.claim(second) { stopped += 1 }
        try check(stopped == 1, "缩略图与预览仅保留一个播放者")
        PlaybackFocus.release(first); PlaybackFocus.claim(UUID()) { }
        try check(stopped == 2, "旧播放器释放不会取消新播放焦点")
        print("\(passed) 项交互/播放检查通过；使用自有临时短视频和临时索引，未打开窗口或操作正式 App。实际界面仍待用户体验。")
    }
}
