import Foundation
import UniformTypeIdentifiers

actor DiscoveryCapture {
    var assets: [LibraryAsset] = []
    var visited = 0
    var inaccessible = 0
    func receive(_ progress: DiscoveryProgress) { assets += progress.assets; visited = progress.visited; inaccessible = progress.inaccessible }
    func paths() -> Set<String> { Set(assets.map { $0.url.path }) }
}

@main
struct DiscoveryTests {
    static var passed = 0
    static func expect(_ value: Bool, _ label: String) throws {
        guard value else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func scan(_ roots: [URL], recursive: Bool) async throws -> DiscoveryCapture {
        let capture = DiscoveryCapture()
        try await MediaDiscovery.scan(roots: roots, recursive: recursive) { await capture.receive($0) }
        return capture
    }
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    @MainActor static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Videotag-discovery-tests-\(UUID())").standardizedFileURL
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func file(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("synthetic metadata-only fixture".utf8).write(to: url)
            return url
        }
        let top = try file("portrait.mp4")
        let nested = try file("Family/Trip/landscape.mov")
        let image = try file("Family/still.jpg")
        let other = try file("Another/clip.m4v")
        for path in ["Cache/a.mp4", "Caches/a.mp4", "Library/a.mov", "System/a.mp4", "Applications/a.mov", "App.app/Contents/a.mov", "Photos.photoslibrary/originals/a.mp4", ".hidden/a.mov", "node_modules/a.mp4", "notes.txt"] { _ = try file(path) }
        try fm.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked.mp4"), withDestinationURL: top)
        let shallow = try await scan([root], recursive: false)
        try expect(await shallow.paths() == [top.path], "不包含子文件夹时只发现顶层媒体，忽略符号链接")
        let recursive = try await scan([root], recursive: true)
        let expected: Set<String> = [top.path, nested.path, image.path, other.path]
        try expect(await recursive.paths() == expected, "递归发现图片和视频，排除系统、应用包、缓存、图库及隐藏目录")
        let overlap = try await scan([root.appendingPathComponent("Family"), root, root], recursive: true)
        try expect(await overlap.paths() == expected, "重叠和重复扫描范围不会漏掉其他文件夹或重复素材")
        try expect(await overlap.assets.count == expected.count, "重叠范围不产生重复候选")
        let deniedScope = try await scan([root.appendingPathComponent("NotThere")], recursive: true)
        try expect(await deniedScope.inaccessible == 1, "无法读取的范围被统计，不中断其他结果")
        let mixed = try await scan([root.appendingPathComponent("NotThere"), root], recursive: true)
        try expect(await mixed.paths() == expected, "某个范围失败后仍能扫描其余范围")
        let excluded = try await scan([root.appendingPathComponent("Photos.photoslibrary")], recursive: true)
        try expect(await excluded.paths().isEmpty, "直接选择照片图库也不遍历内部")
        let cancelled = Task {
            try Task.checkCancellation()
            try await MediaDiscovery.scan(roots: [root], recursive: true) { _ in }
        }
        cancelled.cancel()
        do { try await cancelled.value; throw MediaFailure.message("预先取消未生效") }
        catch is CancellationError { try expect(true, "取消扫描会终止任务") }
        for i in 0..<160 { _ = try file("Many/\(i).mp4") }
        let partial = DiscoveryCapture()
        let worker = Task {
            try await MediaDiscovery.scan(roots: [root.appendingPathComponent("Many")], recursive: true) { progress in
                await partial.receive(progress)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        while await partial.paths().isEmpty { await Task.yield() }
        worker.cancel()
        do { try await worker.value; throw MediaFailure.message("扫描中取消未生效") }
        catch is CancellationError {
            let count = await partial.assets.count
            try expect(count > 0 && count < 160, "扫描中停止保留已发现批次，不继续扫完整个范围")
        }
        try expect(String(data: Data(contentsOf: top), encoding: .utf8) == "synthetic metadata-only fixture", "发现不修改原文件")
        let store = try LibraryStore(directory: root.appendingPathComponent("Index"))
        let controller = DiscoveryModel(store: store)
        controller.start(roots: [root], recursive: true)
        for _ in 0..<3000 {
            if !controller.scanning { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try expect(!controller.scanning && controller.allAssets.count == 164, "扫描控制器把后台批次完整交付给候选网格")
        controller.grid.selection = Set(controller.grid.assets.map(\.id))
        controller.kind = "图片"
        try expect(controller.grid.assets.map(\.id) == [image.path] && controller.selectedAssets.map(\.id) == [image.path], "筛选变化同步确认范围，不会误收录隐藏候选")
        controller.kind = "全部"; controller.folder = nested.deletingLastPathComponent().path
        try expect(controller.grid.assets.map(\.id) == [nested.path], "按所在文件夹找回对应候选")
        controller.folder = ""; controller.search = "landscape"
        try expect(controller.grid.assets.map(\.id) == [nested.path], "按文件名或路径搜索候选")
        try expect(try store.records().isEmpty, "扫描、预览候选与筛选不会写入已收录索引")
        controller.start(roots: [root], recursive: true)
        controller.clear()
        try await Task.sleep(for: .milliseconds(30))
        try expect(controller.allAssets.isEmpty && controller.grid.assets.isEmpty && !controller.scanning, "停止并清空后旧任务不会回填候选")
        print("\(passed) 项发现检查通过；仅使用临时目录，没有访问正式素材库或个人媒体。")
    }
}
