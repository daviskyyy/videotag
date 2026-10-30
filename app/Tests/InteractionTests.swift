import AppKit
import SwiftUI
import AVKit

@main
struct InteractionTests {
    @MainActor static func main() throws {
        let collection = MarqueeCollectionView(frame: NSRect(x: 0, y: 0, width: 600, height: 1000))
        collection.setFrameSize(NSSize(width: 720, height: 1500))
        precondition(collection.marquee.frame == collection.bounds, "框选覆盖层必须随文档区域同步大小")
        precondition(collection.marquee.isFlipped == collection.isFlipped, "框选绘制与网格坐标方向一致")
        precondition(collection.marquee.hitTest(NSPoint(x: 10, y: 10)) == nil, "框选层不截获选择和拖动")
        let clip = ClipModel()
        clip.url = URL(fileURLWithPath: "/private/tmp/unused-test-fixture.mp4")
        clip.duration = 20; clip.start = 4; clip.end = 12
        clip.scrub(fraction: 0.4)
        precondition(clip.position == 8 && clip.start == 4 && clip.end == 12, "拖动播放头不能改变截取范围")
        clip.scrub(fraction: -1); precondition(clip.position == 0)
        clip.scrub(fraction: 2); precondition(clip.position == 20)
        clip.dragHandle(left: true, fraction: 0.25)
        precondition(clip.start == 5 && clip.end == 12, "起点把手仍只修改起点")
        clip.dragHandle(left: false, fraction: 0.5)
        precondition(clip.start == 5 && clip.end == 10, "终点把手仍只修改终点")
        print("8 项交互状态/坐标检查通过；未打开窗口、读取媒体或修改正式数据库。界面手感待用户体验。")
    }
}
