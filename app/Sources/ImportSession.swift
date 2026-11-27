import SwiftUI
import AppKit

@MainActor
extension LibraryModel {
    func startImport(roots: [URL], recursive: Bool, tags: [String], respectIgnored: Bool) {
        guard let store, !importRunning, !mediaBusy, !roots.isEmpty else { return }
        do {
            let batch = try store.createImportBatch()
            latestBatchID = batch; importAdded = 0; importExisting = 0; importIgnored = 0; importUnavailable = 0
            importInaccessible = 0
            importRunning = true; importStatus = "正在扫描并收录，可随时停止…"; importDirectory = ""
            // Importing runs in the background; the user's current search and filters stay.
            showToast(Toast(message: "开始导入，进度在右上角的活动里，可以继续做别的"))
            let token = UUID(); importGeneration = token
            let receive: @Sendable (DiscoveryProgress) async -> Void = { [weak self] progress in
                await self?.receiveImport(progress, batch: batch, token: token, tags: tags, respectIgnored: respectIgnored)
            }
            importTask = Task { [weak self] in
                let worker = Task.detached(priority: .utility) {
                    try await MediaDiscovery.scan(roots: roots, recursive: recursive, emit: receive)
                }
                do {
                    try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    guard let self, self.importGeneration == token else { return }
                    self.finishImport(stopped: false)
                } catch {
                    guard let self, self.importGeneration == token else { return }
                    self.finishImport(stopped: true)
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    private func receiveImport(_ progress: DiscoveryProgress, batch: String, token: UUID, tags: [String], respectIgnored: Bool) {
        guard token == importGeneration, let store else { return }
        do {
            if !progress.assets.isEmpty {
                let result = try store.importDiscovered(progress.assets, batch: batch, tags: tags, respectIgnored: respectIgnored)
                importAdded += result.added; importExisting += result.existing; importIgnored += result.ignored; importUnavailable += result.unavailable
                try reloadRecords(refreshAvailability: false)
                if result.added > 0 { rememberTagUse(tags) }
            }
            importInaccessible = progress.inaccessible
            importDirectory = progress.directory
            importStatus = "已检查 \(progress.visited) 项 · 新增 \(importAdded) 项 · 已有 \(importExisting) 项 · 已忽略 \(importIgnored) 项 · 无法读取 \(progress.inaccessible+importUnavailable) 处"
        } catch {
            stopImport()
            importStatus = "收录已停止，已完成的 \(importAdded) 项保留。"; self.error = error.localizedDescription
        }
    }
    func stopImport() {
        guard importRunning else { return }
        importTask?.cancel(); importGeneration = UUID()
        finishImport(stopped: true)
    }
    private func finishImport(stopped: Bool) {
        importRunning = false; importDirectory = ""
        importStatus = (stopped ? "已停止" : "扫描完成") + " · 新增 \(importAdded) 项 · 已有 \(importExisting) 项 · 已忽略 \(importIgnored) 项 · 未下载或不可用 \(importUnavailable) 项 · 无法读取 \(importInaccessible) 处"
        if let batch = latestBatchID {
            let added = importAdded
            let headline = (stopped ? "导入已停止" : "导入完成") + (added > 0 ? " · 新增 \(added) 项" : " · 没有新素材")
            showToast(Toast(message: headline, style: .success, actions: added > 0 ? [
                ToastAction(title: "查看") { [weak self] in self?.query = LibraryQuery(); self?.section = .batch(batch) },
                ToastAction(title: "撤销…") { [weak self] in self?.undoImport(batch) },
            ] : []))
        }
        // Refresh metadata after discovery; the first visible thumbnails load on demand too.
        reload()
    }
    func showLatestImport() {
        guard let latestBatchID else { return }; query = LibraryQuery(); section = .batch(latestBatchID)
    }
    func undoLatestImport() {
        stopImport()
        guard let latestBatchID else { return }
        undoImport(latestBatchID, confirm: false)
    }
    func removeSelectionFromLibrary() {
        guard !mediaBusy, store != nil, !selection.isEmpty else { return }
        let segments = selection.filter { segment($0) != nil }
        if !segments.isEmpty { deleteSegments(segments) }
        let wholes = selection.subtracting(segments)
        if !wholes.isEmpty { removeAssets(wholes) }
    }
    func undoRemoval() {
        guard !mediaBusy, let store else { return }
        do {
            guard let operation = try store.latestRemovalOperation() else { return }
            let restored = try store.undoRemoval(operation)
            try reloadRecords(); reload(); status = "已恢复 \(restored) 项收录及标签。"
        } catch { self.error = error.localizedDescription }
    }
    func chooseAndCollectFiles() {
        guard !mediaBusy, !importRunning else { return }
        let panel = NSOpenPanel(); panel.title = "选择文件并收录"
        panel.allowsMultipleSelection = true; panel.allowedContentTypes = [.movie, .image]
        guard panel.runModal() == .OK else { return }
        let assets = panel.urls.compactMap { url -> LibraryAsset? in
            guard let values = try? url.resourceValues(forKeys: MediaDiscovery.keys) else { return nil }
            return MediaDiscovery.media(at: url, values: values)
        }
        let tags: [String]; if case .tag(let tag) = section { tags = [tag] } else { tags = [] }
        _ = collect(assets, tags: tags)
    }
}
