import AppKit

// 片段：标记、改范围、删除、缩略图，以及给剪映用的长期保留片段文件。
extension LibraryModel {
    static let segmentDirectoryKey = "videotag.segmentDirectory"
    static var defaultSegmentRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Videotag片段", isDirectory: true)
    }
    /// 剪映 references imported files by path, so this folder must not be a cache.
    var segmentRoot: URL {
        if let segmentRootOverride { return segmentRootOverride }
        if let path = UserDefaults.standard.string(forKey: Self.segmentDirectoryKey), !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return Self.defaultSegmentRoot
    }

    // MARK: Editing

    @discardableResult
    func markSegment(_ record: MediaRecord, start: Double, end: Double, label: String? = nil) -> Segment? {
        guard let store, !mediaBusy else { return nil }
        do {
            let segment = try store.createSegment(assetID: record.id, start: start, end: end, label: label)
            clipDrafts.removeValue(forKey: record.id)
            try reloadRecords()
            openSegment(segment.id)
            requestTagInputFocus(prefillHash: true)
            notify("已标记片段 \(segment.rangeText)，可以直接输入标签", undoTitle: "标记片段") { [weak self] in
                try store.deleteSegments(ids: [segment.id])
                if self?.previewID == segment.id { self?.previewID = record.id }
            }
            Task { await refreshThumbnail(segment) }
            return segment
        } catch { self.error = error.localizedDescription; return nil }
    }
    func openSegment(_ id: String) {
        guard segmentIndex[id] != nil else { return }
        selection = [id]; previewID = id; previewOpen = true
        if assets.contains(where: { $0.id == id }) { gridReveal = AssetRevealRequest(assetID: id) }
        prepareSegmentFiles([id])
    }
    func openParent(of id: String) {
        guard let segment = segmentIndex[id] else { return }
        guard assets.contains(where: { $0.id == segment.assetID }) else {
            status = "原视频不在当前结果中，可在「全部素材」里找到"; return
        }
        selection = [segment.assetID]; previewID = segment.assetID; previewOpen = true
        gridReveal = AssetRevealRequest(assetID: segment.assetID)
    }
    /// Lists one video's segments in the grid (类型「片段」 + its file name).
    func showSegments(of assetID: String) {
        guard let record = record(assetID) else { return }
        section = .all
        var query = LibraryQuery(); query.kind = "片段"; query.text = URL(fileURLWithPath: record.path).lastPathComponent
        self.query = query
    }
    @discardableResult
    func updateSegmentRange(_ id: String, start: Double, end: Double) -> Bool {
        guard let store, let segment = segmentIndex[id] else { return false }
        let oldStart = segment.start, oldEnd = segment.end
        guard abs(oldStart - start) > 0.005 || abs(oldEnd - end) > 0.005 else { return true }
        do {
            try store.updateSegment(id: id, start: start, end: end, label: segment.label)
            try reloadRecords()
            if let updated = segmentIndex[id] { Task { await refreshThumbnail(updated) } }
            prepareSegmentFiles([id])
            notify("片段范围已自动保存：\(Segment.clock(start))–\(Segment.clock(end))", undoTitle: "调整片段范围") { [weak self] in
                try store.updateSegment(id: id, start: oldStart, end: oldEnd, label: self?.segmentIndex[id]?.label ?? segment.label)
                if let self {
                    Task { @MainActor in
                        if let restored = self.segmentIndex[id] { await self.refreshThumbnail(restored) }
                        self.prepareSegmentFiles([id])
                    }
                }
            }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func renameSegment(_ id: String, label: String) {
        guard let store, segmentIndex[id]?.label != LibraryStore.normalizedLabel(label) else { return }
        do { try store.renameSegment(id: id, label: label); try reloadRecords() }
        catch { self.error = error.localizedDescription }
    }
    func deleteSegments(_ ids: Set<String>, confirm: Bool = false) {
        let targets = ids.filter { segmentIndex[$0] != nil }
        guard let store, !targets.isEmpty else { return }
        if confirm {
            let alert = NSAlert()
            alert.messageText = targets.count == 1 ? "删除这个片段？" : "删除 \(targets.count) 个片段？"
            alert.informativeText = "只删除片段标记和它的标签，原视频和已经生成给剪映的片段文件都保留。"
            alert.addButton(withTitle: "删除片段"); alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            let parent = targets.first.flatMap { segmentIndex[$0]?.assetID }
            let snapshot = targets.compactMap { segmentIndex[$0] }
            try store.deleteSegments(ids: targets)
            for id in targets { thumbnails.removeValue(forKey: id) }
            selection.subtract(targets)
            if let id = previewID, targets.contains(id) { previewID = parent }
            try reloadRecords()
            notify("已删除 \(targets.count) 个片段，原视频和已生成的文件都还在", undoTitle: "删除 \(targets.count) 个片段") { [weak self] in
                try store.restoreSegments(snapshot)
                Task { @MainActor in for segment in snapshot { await self?.refreshThumbnail(segment) } }
            }
        } catch { self.error = error.localizedDescription }
    }
    /// How a 修改当前视频 trim would affect the parent's segments; the UI asks first.
    func trimImpact(_ record: MediaRecord, start: Double, end: Double) -> (shifted: Int, removed: Int) {
        (try? store?.trimImpact(assetID: record.id, start: start, end: end)) ?? (0, 0)
    }

    // MARK: Thumbnails (middle frame, stored as Thumbnails/<segment id>.jpg)

    func refreshThumbnail(_ segment: Segment) async {
        guard let store, let parent = record(segment.assetID), FileAvailability.of(parent) == .available else { return }
        do {
            let image = try await MediaEngine.still(parent.asset.url, at: (segment.start + segment.end) / 2)
            try store.cacheThumbnail(image, id: segment.id)
            thumbnails[segment.id] = NSImage(cgImage: image, size: .zero)
        } catch { failures.insert(segment.id) }
    }
    func refreshSegmentThumbnails() async throws {
        guard let store else { return }
        for record in records {
            for segment in record.allSegments where thumbnails[segment.id] == nil {
                try Task.checkCancellation()
                if let cached = NSImage(contentsOf: store.thumbnailURL(id: segment.id)) { thumbnails[segment.id] = cached; continue }
                await refreshThumbnail(segment)
            }
        }
    }

    // MARK: Files for 剪映

    /// An already generated file for the segment's current range, if it still exists.
    func readySegmentFile(_ id: String) -> URL? {
        guard let segment = segmentIndex[id] else { return nil }
        return try? store?.segmentExport(segmentID: id, start: segment.start, end: segment.end)
    }
    /// Pre-generates in the background when a segment is selected, so dragging is instant.
    func prepareSegmentFiles(_ ids: Set<String>) {
        let targets = ids.filter { segmentIndex[$0] != nil && readySegmentFile($0) == nil }
        guard !targets.isEmpty, targets.count <= 20 else { return }
        for id in targets { Task { _ = try? await segmentFile(id) } }
    }
    func segmentFile(_ id: String) async throws -> URL {
        guard let store, let segment = segmentIndex[id], let parent = record(segment.assetID) else { throw MediaFailure.message("片段已不存在") }
        if let ready = readySegmentFile(id) { return ready }
        let key = "\(id)|\(segment.start)|\(segment.end)"
        if let running = segmentFileTasks[key] { return try await running.value }
        let root = segmentRoot
        let work = Task<URL, Error> { @MainActor in
            _ = try FileDelivery.prepare([parent.asset])
            let source = parent.asset.url
            let stem = source.deletingPathExtension().lastPathComponent
            let folder = root.appendingPathComponent(Self.safeName(stem), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let tail = segment.label.map(Self.safeName) ?? (Self.fileClock(segment.start) + "-" + Self.fileClock(segment.end))
            let target = Self.unique(folder.appendingPathComponent(Self.safeName(stem) + "_" + tail + ".mov"), taken: (try? store.exportedPaths()) ?? [])
            let temporary = folder.appendingPathComponent(".videotag-\(UUID().uuidString).mov")
            defer { try? FileManager.default.removeItem(at: temporary) }
            // Passthrough was confirmed in 剪映 (GOP 15/60, edit list honoured). Re-encode
            // only when the source codec cannot be copied into a .mov container.
            do { _ = try await MediaEngine.exportPassthrough(source, start: segment.start, end: segment.end, to: temporary) }
            catch {
                try? FileManager.default.removeItem(at: temporary)
                _ = try await MediaEngine.exportReencoded(source, start: segment.start, end: segment.end, to: temporary)
            }
            try FileManager.default.moveItem(at: temporary, to: target)
            try store.recordSegmentExport(segmentID: segment.id, start: segment.start, end: segment.end, url: target)
            return target
        }
        segmentFileTasks[key] = work; segmentPreparing.insert(id)
        defer { segmentFileTasks.removeValue(forKey: key); segmentPreparing.remove(id) }
        return try await work.value
    }
    func revealSegmentFile(_ id: String) {
        status = "正在生成片段文件…"
        Task {
            do {
                let url = try await segmentFile(id)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                status = "片段文件已在 Finder 中选中，可直接拖进剪映：\(url.lastPathComponent)"
            } catch { self.error = "片段文件未生成：\(error.localizedDescription)" }
        }
    }
    func revealSegmentRoot() {
        try? FileManager.default.createDirectory(at: segmentRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([segmentRoot])
    }

    static func safeName(_ text: String) -> String {
        let banned = CharacterSet(charactersIn: "/:\\?%*|\"<>\n\r\t")
        let cleaned = text.components(separatedBy: banned).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "片段" : String(cleaned.prefix(80))
    }
    static func fileClock(_ seconds: Double) -> String {
        String(format: "%02dm%04.1fs", Int(seconds) / 60, seconds - Double(Int(seconds) / 60 * 60)).replacingOccurrences(of: ".", with: "_")
    }
    /// Never overwrite: an older file may still be used by a 剪映 project.
    static func unique(_ url: URL, taken: Set<String>) -> URL {
        func free(_ candidate: URL) -> Bool { !FileManager.default.fileExists(atPath: candidate.path) && !taken.contains(candidate.standardizedFileURL.path) }
        if free(url) { return url }
        let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        for index in 2..<10_000 {
            let candidate = url.deletingLastPathComponent().appendingPathComponent("\(stem)_\(index).\(ext)")
            if free(candidate) { return candidate }
        }
        return url.deletingLastPathComponent().appendingPathComponent("\(stem)_\(UUID().uuidString.prefix(6)).\(ext)")
    }
}
