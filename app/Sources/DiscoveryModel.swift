import SwiftUI
import AppKit

struct DiscoveryScope: Identifiable {
    let url: URL
    let title: String
    var enabled = true
    var id: String { url.standardizedFileURL.path }
}

@MainActor
final class DiscoveryModel: ObservableObject {
    let grid: LibraryModel
    @Published var scopes: [DiscoveryScope]
    @Published var includeSubfolders = true
    @Published var scanning = false
    @Published var status = "选择文件或文件夹，也可以扫描这台 Mac 的常用位置。"
    @Published var currentDirectory = ""
    @Published var visited = 0
    @Published var inaccessible = 0
    @Published var skipped = 0
    @Published var allAssets: [LibraryAsset] = []
    @Published var folder = "" { didSet { filter() } }
    @Published var kind = "全部" { didSet { filter() } }
    @Published var search = "" { didSet { filter() } }
    private var known = Set<String>()
    private var work: Task<Void, Never>?
    private var generation = UUID()

    init(store: LibraryStore?) {
        grid = LibraryModel(discovery: true, store: store)
        let home = FileManager.default.homeDirectoryForCurrentUser
        scopes = [("影片", "Movies"), ("图片", "Pictures"), ("桌面", "Desktop"), ("下载", "Downloads")].map {
            DiscoveryScope(url: home.appendingPathComponent($0.1, isDirectory: true), title: $0.0)
        }
    }
    var folders: [String] { Set(allAssets.map { $0.url.deletingLastPathComponent().path }).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    var selectedAssets: [LibraryAsset] { allAssets.filter { grid.selection.contains($0.id) } }

    func filter() {
        grid.assets = allAssets.filter {
            (folder.isEmpty || $0.url.deletingLastPathComponent().path == folder) &&
            (kind == "全部" || (kind == "视频" ? $0.isVideo : !$0.isVideo)) &&
            (search.isEmpty || $0.url.path.localizedStandardContains(search))
        }
        grid.selection.formIntersection(Set(grid.assets.map(\.id)))
        if let id = grid.previewID, !grid.assets.contains(where: { $0.id == id }) { grid.previewID = nil }
    }
    private func append(_ assets: [LibraryAsset], select: Bool = false) {
        let added = assets.filter { known.insert($0.id).inserted }
        allAssets.append(contentsOf: added)
        filter()
        if select { grid.selection.formUnion(assets.filter { asset in grid.assets.contains { $0.id == asset.id } }.map(\.id)) }
    }
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择要收录的素材"; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .image]
        guard panel.runModal() == .OK else { return }
        folder = ""; kind = "全部"; search = ""
        let files = panel.urls.compactMap { url -> LibraryAsset? in
            guard let values = try? url.resourceValues(forKeys: MediaDiscovery.keys) else { return nil }
            return MediaDiscovery.media(at: url, values: values)
        }
        append(files, select: true)
        status = "已选择文件，确认后才收录。"
    }
    func chooseFolders() {
        let panel = folderPanel(title: "选择要查找素材的文件夹")
        guard panel.runModal() == .OK else { return }
        start(roots: panel.urls, recursive: includeSubfolders)
    }
    func addScopes() {
        let panel = folderPanel(title: "添加扫描位置（文件夹或外接硬盘）")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !scopes.contains(where: { $0.id == url.standardizedFileURL.path }) {
            scopes.append(DiscoveryScope(url: url, title: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent))
        }
    }
    private func folderPanel(title: String) -> NSOpenPanel {
        let panel = NSOpenPanel(); panel.title = title
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.message = "只发现素材，不移动原文件；跳过系统、应用包、缓存和照片图库内部。"
        return panel
    }
    func start(roots: [URL], recursive: Bool) {
        guard !roots.isEmpty, !scanning else { return }
        let token = UUID(); generation = token
        scanning = true; visited = 0; inaccessible = 0; skipped = 0
        currentDirectory = ""; status = "正在查找素材，可随时停止；结果不会自动收录。"
        let receive: @Sendable (DiscoveryProgress) async -> Void = { [weak self] progress in
            await self?.receive(progress, token: token)
        }
        work = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                try await MediaDiscovery.scan(roots: roots, recursive: recursive, emit: receive)
            }
            do {
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard let self, self.generation == token else { return }
                self.scanning = false; self.currentDirectory = ""
                self.status = "扫描完成 · \(self.allAssets.count) 项候选 · \(self.visited) 项已检查 · 跳过 \(self.skipped) 项 · 无法读取 \(self.inaccessible) 处"
            } catch {
                guard let self, self.generation == token else { return }
                self.scanning = false; self.currentDirectory = ""
                self.status = "已停止，保留已发现的 \(self.allAssets.count) 项候选。"
            }
        }
    }
    private func receive(_ progress: DiscoveryProgress, token: UUID) {
        guard generation == token else { return }
        append(progress.assets)
        visited = progress.visited; inaccessible = progress.inaccessible; skipped = progress.skipped
        currentDirectory = progress.directory
        status = "已检查 \(visited) 项 · 发现 \(allAssets.count) 项候选 · 无法读取 \(inaccessible) 处"
    }
    func stop() {
        work?.cancel(); generation = UUID(); scanning = false; currentDirectory = ""
        status = "已停止，保留已发现的 \(allAssets.count) 项候选。"
    }
    func clear() {
        stop(); grid.stopDiscoveryPreviews(); known = []; allAssets = []; grid.assets = []; grid.selection = []; grid.previewID = nil
        grid.thumbnails = [:]; grid.durations = [:]; grid.failures = []; folder = ""
        status = "已清空本次候选，不影响已收录的素材。"
    }
}
