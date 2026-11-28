import SwiftUI
import AppKit

enum LibrarySection: Equatable {
    case all, untagged, tag(String), batch(String)
    var title: String {
        switch self { case .all: return "全部素材"; case .untagged: return "待打标签"; case .tag(let tag): return tag; case .batch: return "本次新增" }
    }
}
struct ClipDraft { var start: Double; var end: Double }

@MainActor
final class LibraryModel: ObservableObject {
    private static let openModels = NSHashTable<LibraryModel>.weakObjects()
    @Published var assets: [LibraryAsset] = []
    @Published var records: [MediaRecord] = [] {
        didSet {
            recordIndex = Dictionary(records.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            segmentIndex = Dictionary(records.flatMap(\.allSegments).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    private var recordIndex: [String: Int] = [:]
    private(set) var segmentIndex: [String: Segment] = [:]
    /// Segment files being generated for 剪映, keyed by segment id.
    @Published var segmentPreparing: Set<String> = []
    var segmentFileTasks: [String: Task<URL, Error>] = [:]
    var segmentRootOverride: URL?
    @Published var tagPaths: [String] = []
    @Published private(set) var recentTagPaths: [String] = []
    @Published private(set) var tagTree = TagTree()
    @Published private(set) var expandedTagPaths: Set<String> = []
    @Published private(set) var visibleTagRows: [TagTreeNode] = []
    @Published var sidebarReveal: TagRevealRequest?
    @Published private(set) var untaggedCount = 0
    @Published var thumbnails: [String: NSImage] = [:]
    @Published var durations: [String: Double] = [:]
    @Published var failures: Set<String> = []
    @Published var availability: [String: FileAvailability] = [:]
    @Published var selection: Set<String> = []
    @Published var previewID: String?
    @Published var previewOpen = false
    @Published var previewRevision = UUID()
    @Published var tagInputFocus: TagFocusRequest?
    let previewMedia = ClipModel()
    @Published var clipSaveResult: ClipSaveResult?
    @Published var gridReveal: AssetRevealRequest?
    @Published var cellWidth = 180.0
    @Published var loading = false
    @Published var mediaBusy = false { didSet { Self.broadcastActivity(except: self) } }
    // Every status message now surfaces as a short toast near the grid.
    @Published var status = "" { didSet { if !suppressStatusToast, !status.isEmpty { showToast(Toast(message: status)) } } }
    var suppressStatusToast = false
    @Published var toast: Toast?
    var toastTask: Task<Void, Never>?
    var undoStack: [UndoEntry] = []
    @Published var recentBatches: [LibraryStore.ImportBatchSummary] = []
    @Published var recentRemovals: [LibraryStore.RemovalSummary] = []
    @Published var importRunning = false { didSet { Self.broadcastActivity(except: self) } }
    @Published var importStatus = ""
    @Published var importDirectory = ""
    @Published var importAdded = 0
    var importExisting = 0
    var importIgnored = 0
    var importUnavailable = 0
    var importInaccessible = 0
    var importTask: Task<Void, Never>?
    var importGeneration = UUID()
    @Published var latestBatchID: String?
    @Published var canUndoRemoval = false
    @Published var error: String?
    @Published var tagEditRequest: TagEditRequest?
    @Published private(set) var lastTagRename: TagRenameEvent?
    @Published var section: LibrarySection = .all { didSet { applyFilters() } }
    @Published var query = LibraryQuery() { didSet { applyFilters() } }
    @Published var sort = LibrarySort() {
        didSet {
            guard sort != oldValue else { return }
            hasExplicitSort = sort.key != .relevance
            sort.save(sortDefaults); applyFilters()
            // Keep the same UUIDs selected and bring the previewed one back into view.
            if let id = previewID ?? assets.first(where: { selection.contains($0.id) })?.id { gridReveal = AssetRevealRequest(assetID: id) }
        }
    }
    var hasExplicitSort = false
    @Published var savedSearches: [SavedSearch] = []
    let savedSearchStore: SavedSearchStore
    private let sortDefaults: UserDefaults?
    let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
    let isDiscovery: Bool
    let store: LibraryStore?
    private let tagHistory: TagUsageHistory
    let tagExpansion: TagTreeExpansion
    private var suppressTagFilters = false
    var clipDrafts: [String: ClipDraft] = [:]
    private var task: Task<Void, Never>?
    private var discoveryPreviewGeneration = UUID()
    private var discoveryPreviews: [String: Task<Void, Never>] = [:]
    func requestDiscoveryThumbnail(_ asset: LibraryAsset) {
        guard (isDiscovery || importRunning), discoveryPreviews.count < 6, thumbnails[asset.id] == nil, !failures.contains(asset.id), discoveryPreviews[asset.id] == nil else { return }
        let token = discoveryPreviewGeneration
        discoveryPreviews[asset.id] = Task { [weak self] in
            defer { if self?.discoveryPreviewGeneration == token { self?.discoveryPreviews.removeValue(forKey: asset.id) } }
            do {
                let (image, duration) = try await MediaCatalog.thumbnail(asset)
                try Task.checkCancellation()
                guard let self, self.discoveryPreviewGeneration == token else { return }
                // Bound discovery-only memory, without touching persistent thumbnail data.
                if self.thumbnails.count >= 400 {
                    for key in Array(self.thumbnails.keys).prefix(100) {
                        self.thumbnails.removeValue(forKey: key); self.durations.removeValue(forKey: key)
                    }
                }
                if !self.isDiscovery, let store = self.store {
                    try store.cacheThumbnail(image, id: asset.id)
                }
                self.thumbnails[asset.id] = NSImage(cgImage: image, size: .zero)
                self.durations[asset.id] = duration
            } catch { if !Task.isCancelled { self?.failures.insert(asset.id) } }
        }
    }
    func stopDiscoveryPreviews() {
        discoveryPreviewGeneration = UUID()
        for work in discoveryPreviews.values { work.cancel() }
        discoveryPreviews.removeAll()
    }
    // A freshly marked or strip-selected segment can be previewed even while the
    // grid hides segments (全部素材 shows whole assets only).
    var preview: LibraryAsset? { assets.first { $0.id == previewID } ?? previewID.flatMap(segmentAsset) }
    var selectAllState: NSControl.StateValue {
        let visible = Set(assets.map(\.id))
        let count = selection.intersection(visible).count
        if count == 0 { return .off }
        return count == visible.count ? .on : .mixed
    }
    func setAllSelected(_ value: Bool) {
        selection = value ? Set(assets.map(\.id)) : []
        if !value { previewID = nil }
        else if !selection.isEmpty { previewOpen = true }
    }
    var selectedRecords: [MediaRecord] { records.filter { selection.contains($0.id) } }
    var selectedTags: [String] { Array(Set(selectedRecords.flatMap(\.tags))).sorted() }

    init(discovery: Bool = false, store: LibraryStore? = nil, sidebarDefaults: UserDefaults? = nil, sortDefaults: UserDefaults? = nil, savedSearchDefaults: UserDefaults? = nil) {
        isDiscovery = discovery
        let sortStore = sortDefaults ?? (store == nil && !discovery ? UserDefaults.standard : nil)
        self.sortDefaults = sortStore
        let loadedSort = LibrarySort.loadWithOrigin(sortStore)
        sort = loadedSort.sort
        hasExplicitSort = loadedSort.explicit
        savedSearchStore = SavedSearchStore(defaults: savedSearchDefaults ?? (store == nil && !discovery ? UserDefaults.standard : nil))
        savedSearches = savedSearchStore.items
        tagHistory = TagUsageHistory(defaults: store == nil && !discovery ? .standard : nil)
        recentTagPaths = tagHistory.paths
        tagExpansion = TagTreeExpansion(defaults: sidebarDefaults ?? (store == nil && !discovery ? .standard : nil))
        do { self.store = try store ?? LibraryStore() }
        catch { self.store = nil; self.error = error.localizedDescription; status = error.localizedDescription }
        Self.openModels.add(self)
    }

    deinit {
        task?.cancel(); importTask?.cancel()
        for work in discoveryPreviews.values { work.cancel() }
    }
    func applyFilters() {
        guard !isDiscovery, !suppressTagFilters else { return }
        let batchIDs: Set<String>
        if case .batch(let id) = section { batchIDs = (try? store?.importBatchIDs(id)) ?? [] } else { batchIDs = [] }
        var sectionTag: String?
        if case .tag(let path) = section { sectionTag = path }
        let activeSort = effectiveSort
        var result: [LibraryAsset] = []
        if activeSort.key == .relevance {
            // Rank by relevance score, breaking ties by segment-first, newest collected, name, UUID (same as agent).
            var ranked: [(asset: LibraryAsset, score: Double, isSegment: Bool, collectedAt: Double, name: String)] = []
            for record in records {
                switch section {
                case .untagged: if !record.tags.isEmpty || !record.allSegments.isEmpty { continue }
                case .batch: if !batchIDs.contains(record.id) { continue }
                case .all, .tag: break
                }
                let state = availability[record.id] ?? .missing
                let fileName = URL(fileURLWithPath: record.path).lastPathComponent
                if let score = query.relevanceScore(for: record, availability: state, sectionTag: sectionTag) {
                    ranked.append((record.asset, score, false, record.collectedAt, fileName))
                }
                for segment in record.allSegments {
                    if let score = query.relevanceScore(for: segment, parent: record, availability: state, sectionTag: sectionTag) {
                        ranked.append((segmentAsset(segment, parent: record), score, true, record.collectedAt, fileName))
                    }
                }
            }
            ranked.sort { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.isSegment != b.isSegment { return a.isSegment }
                if a.collectedAt != b.collectedAt { return a.collectedAt > b.collectedAt }
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return a.asset.id < b.asset.id
            }
            result = ranked.map(\.asset)
        } else {
            // Filter first, then sort; segment cards follow their parent's position.
            for record in activeSort.sorted(records) {
                switch section {
                case .untagged: if !record.tags.isEmpty || !record.allSegments.isEmpty { continue }
                case .batch: if !batchIDs.contains(record.id) { continue }
                case .all, .tag: break
                }
                let state = availability[record.id] ?? .missing
                if query.relevanceScore(for: record, availability: state, sectionTag: sectionTag) != nil {
                    result.append(record.asset)
                }
                for segment in record.allSegments where query.matchesSegment(segment, parent: record, availability: state, sectionTag: sectionTag) {
                    result.append(segmentAsset(segment, parent: record))
                }
            }
        }
        assets = result
        var keep = Set(result.map(\.id))
        if let id = previewID, segmentIndex[id] != nil { keep.insert(id) }
        selection.formIntersection(keep)
        if let id = previewID, !keep.contains(id) { previewID = nil }
    }
    func segment(_ id: String) -> Segment? { segmentIndex[id] }
    /// The record itself, or the parent video of a segment id.
    func parentRecord(_ id: String) -> MediaRecord? { record(id) ?? segmentIndex[id].flatMap { record($0.assetID) } }
    func segmentAsset(_ segment: Segment, parent: MediaRecord) -> LibraryAsset {
        LibraryAsset(url: URL(fileURLWithPath: parent.path), isVideo: true, recordID: parent.id, segment: segment.ref)
    }
    func segmentAsset(_ id: String) -> LibraryAsset? {
        guard let segment = segmentIndex[id], let parent = record(segment.assetID) else { return nil }
        return segmentAsset(segment, parent: parent)
    }
    func record(_ id: String) -> MediaRecord? {
        guard let index = recordIndex[id], records.indices.contains(index), records[index].id == id else { return nil }
        return records[index]
    }
    func showTag(_ tag: String, revealInSidebar: Bool = true) {
        guard tagTree.nodes[tag] != nil else { return }
        if revealInSidebar {
            tagExpansion.reveal(tag, in: tagTree)
            refreshVisibleTags()
        }
        section = .tag(tag)
        query = LibraryQuery()
        sidebarReveal = revealInSidebar ? TagRevealRequest(path: tag) : nil
    }
    func tags(for id: String) -> [String] { record(id)?.tags ?? segmentIndex[id]?.tags ?? [] }
    func count(tag: String) -> Int { tagTree.nodes[tag]?.count ?? 0 }
    func toggleTagExpansion(_ tag: String) {
        guard !mediaBusy, tagTree.nodes[tag]?.hasChildren == true else { return }
        tagExpansion.toggle(tag, in: tagTree)
        refreshVisibleTags()
    }
    func refreshVisibleTags() {
        expandedTagPaths = tagExpansion.paths
        visibleTagRows = tagTree.visibleRows(expanded: expandedTagPaths)
    }
    func reloadRecords(refreshAvailability: Bool = true) throws {
        guard let store else { return }
        records = try store.records()
        latestBatchID = try store.latestImportBatch()
        canUndoRemoval = try store.latestRemovalOperation() != nil
        refreshHistory()
        tagPaths = try store.tags()
        tagTree = TagTree(paths: tagPaths, records: records)
        tagExpansion.reconcile(tagTree)
        refreshVisibleTags()
        untaggedCount = records.filter { $0.tags.isEmpty && $0.allSegments.isEmpty }.count
        if let sidebarReveal, tagTree.nodes[sidebarReveal.path] == nil { self.sidebarReveal = nil }
        if refreshAvailability {
            availability = Dictionary(uniqueKeysWithValues: records.map { ($0.id, FileAvailability.of($0)) })
        } else {
            // Scan batches only check new entries, keeping the UI from re-reading
            // every previously collected file on every progress update.
            let ids = Set(records.map(\.id))
            availability = availability.filter { ids.contains($0.key) }
            for record in records where availability[record.id] == nil { availability[record.id] = FileAvailability.of(record) }
        }
        durations = Dictionary(uniqueKeysWithValues: records.compactMap { r in r.duration.map { (r.id, $0) } })
        // Segment cards share their parent's file state; their duration is the range.
        for record in records {
            for segment in record.allSegments {
                availability[segment.id] = availability[record.id] ?? .missing
                durations[segment.id] = segment.duration
            }
        }
        applyFilters()
    }

    func reload() {
        guard store != nil else { return }
        task?.cancel(); loading = true
        task = Task {
            do {
                if isDiscovery {
                    let directory = directory
                    assets = try await Task.detached { try MediaCatalog.discover(in: directory) }.value
                    try Task.checkCancellation()
                    selection.formIntersection(Set(assets.map(\.id)))
                    status = "仅发现影片文件夹顶层文件，选中后收录"
                    for asset in assets {
                        try Task.checkCancellation()
                        do {
                            let (image, duration) = try await MediaCatalog.thumbnail(asset)
                            try Task.checkCancellation()
                            thumbnails[asset.id] = NSImage(cgImage: image, size: .zero)
                            durations[asset.id] = duration
                        } catch { guard !Task.isCancelled else { return }; failures.insert(asset.id) }
                    }
                } else if let store {
                    try store.resolveMovedBookmarks()
                    try reloadRecords()
                    for record in records {
                        try Task.checkCancellation()
                        if let cached = NSImage(contentsOf: store.thumbnailURL(id: record.id)) { thumbnails[record.id] = cached }
                        guard availability[record.id] == .available else { continue }
                        let values = try? record.asset.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                        let unchanged = record.sourceModifiedAt == values?.contentModificationDate?.timeIntervalSince1970 && record.sourceSize == values?.fileSize.map(Int64.init)
                        if unchanged, thumbnails[record.id] != nil { continue }
                        do {
                            let (image, duration) = try await MediaCatalog.thumbnail(record.asset)
                            try Task.checkCancellation()
                            try store.cacheThumbnail(image, id: record.id)
                            let info = record.isVideo ? try await MediaEngine.inspect(record.asset.url) : nil
                            let imageSize = record.isVideo ? nil : MediaCatalog.imageDimensions(record.asset.url)
                            try Task.checkCancellation()
                            try store.updateMetadata(id: record.id, duration: duration, width: info?.width ?? imageSize.map { Double($0.width) } ?? Double(image.width), height: info?.height ?? imageSize.map { Double($0.height) } ?? Double(image.height), url: record.asset.url)
                            thumbnails[record.id] = NSImage(cgImage: image, size: .zero)
                            failures.remove(record.id)
                        } catch { guard !Task.isCancelled else { return }; failures.insert(record.id) }
                    }
                    try await refreshSegmentThumbnails()
                    try reloadRecords()
                    // Quiet daily safety net for tags and index (no thumbnails, newest 7 kept).
                    _ = try? store.autoBackupIfNeeded()
                }
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                loading = false; self.error = error.localizedDescription; status = error.localizedDescription
            }
        }
    }

    @discardableResult
    func collect(_ selected: [LibraryAsset], tags: [String]) -> Bool {
        do {
            guard let store else { return false }
            let added = try store.collect(selected, tags: tags)
            try reloadRecords()
            rememberTagUse(tags)
            reload()
            status = "已新增收录 \(added) 项，已有素材不会重复创建"
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    @discardableResult
    func changeTags(ids: Set<String>, add: [String] = [], remove: [String] = []) -> Bool {
        do {
            guard let store, !ids.isEmpty else { return false }
            // Undo only what actually changed: added where missing, removed where present.
            let before = Dictionary(uniqueKeysWithValues: ids.map { ($0, Set(tags(for: $0))) })
            try store.editTags(ids: ids, add: add, remove: remove)
            try reloadRecords(); rememberTagUse(add)
            let normalizedAdd = add.compactMap { try? TagPath.normalize($0) }, normalizedRemove = remove.compactMap { try? TagPath.normalize($0) }
            let added = Dictionary(uniqueKeysWithValues: ids.map { id in (id, normalizedAdd.filter { !(before[id] ?? []).contains($0) }) }).filter { !$0.value.isEmpty }
            let removed = Dictionary(uniqueKeysWithValues: ids.map { id in (id, normalizedRemove.filter { (before[id] ?? []).contains($0) }) }).filter { !$0.value.isEmpty }
            guard !added.isEmpty || !removed.isEmpty else { return true }
            let label = !removed.isEmpty ? "移除标签 #" + normalizedRemove.joined(separator: " #") : "添加标签 #" + normalizedAdd.joined(separator: " #")
            let message = ids.count > 1 ? "已给 \(ids.count) 项" + (removed.isEmpty ? "添加 #" + normalizedAdd.joined(separator: " #") : "移除 #" + normalizedRemove.joined(separator: " #")) : "已" + label
            // Adding one tag to one item is routine: keep ⌘Z, skip the toast.
            notify(message, undoTitle: label, silent: removed.isEmpty && ids.count == 1) {
                for (id, tags) in added { try store.editTags(ids: [id], remove: tags) }
                for (id, tags) in removed { try store.editTags(ids: [id], add: tags) }
            }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    @discardableResult
    func createTag(_ tag: String) -> Bool {
        do {
            guard let store else { return false }
            try store.createTag(tag); try reloadRecords(); rememberTagUse([tag])
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func rememberTagUse(_ tags: [String]) {
        guard !tags.isEmpty else { return }
        tagHistory.record(tags); recentTagPaths = tagHistory.paths
    }

    var canEditTags: Bool {
        guard let store else { return false }
        return !Self.openModels.allObjects.contains {
            $0.store?.databaseURL == store.databaseURL && ($0.mediaBusy || $0.importRunning)
        }
    }
    private static func broadcastActivity(except source: LibraryModel) {
        for model in openModels.allObjects where model !== source && model.store?.databaseURL == source.store?.databaseURL {
            model.objectWillChange.send()
        }
    }
    func beginTagEdit(_ source: String, scope: TagEditScope) {
        guard canEditTags, tagTree.nodes[source] != nil else { return }
        tagEditRequest = TagEditRequest(source: source, scope: scope)
    }
    func previewTagChange(_ request: TagEditRequest, target: String) throws -> TagChangePlan {
        guard canEditTags, let store else { throw MediaFailure.message("请等待收录或视频保存完成后再编辑标签") }
        return try store.planTagChange(request, target: target)
    }
    func saveTagChange(_ plan: TagChangePlan, allowMerge: Bool = false) throws {
        guard canEditTags, let store else { throw MediaFailure.message("请等待收录或视频保存完成后再编辑标签") }
        try store.applyTagChange(plan, allowMerge: allowMerge)
        var ownRefreshError: Error?
        for model in Self.openModels.allObjects where model.store?.databaseURL == store.databaseURL {
            do { try model.adoptTagChange(plan) }
            catch {
                if model === self { ownRefreshError = error }
                else { model.error = "标签已保存，但此窗口刷新失败，请刷新素材库。\n\(error.localizedDescription)" }
            }
        }
        if let ownRefreshError { throw MediaFailure.message("标签已保存，但界面刷新失败，请关闭编辑框并刷新素材库。\n\(ownRefreshError.localizedDescription)") }
        status = plan.isGlobal ? "标签路径已更新，涉及 \(plan.affectedCount) 项素材" : "已更新 \(plan.affectedCount) 项素材上的标签"
    }
    private func adoptTagChange(_ plan: TagChangePlan) throws {
        let oldSelection = selection, oldPreview = previewID
        suppressTagFilters = true
        defer { suppressTagFilters = false; applyFilters() }
        if plan.isGlobal {
            if var result = clipSaveResult { result.tags = plan.remapped(result.tags); clipSaveResult = result }
            tagHistory.remap(plan); recentTagPaths = tagHistory.paths
            tagExpansion.remap(plan)
            if case .tag(let path) = section { section = .tag(plan.remap(path)) }
            var updated = query; updated.tags = plan.remapped(updated.tags); query = updated
            savedSearchStore.remap(plan); savedSearches = savedSearchStore.items
        } else {
            tagHistory.record([plan.target]); recentTagPaths = tagHistory.paths
        }
        try reloadRecords(refreshAvailability: false)
        selection = oldSelection; previewID = oldPreview
        if plan.isGlobal {
            tagExpansion.reveal(plan.target, in: tagTree); refreshVisibleTags()
            sidebarReveal = TagRevealRequest(path: plan.target)
            lastTagRename = TagRenameEvent(plan: plan)
        }
    }
    /// No confirmation dialog: the toast and ⌘Z bring back the tags and every link.
    func deleteTag(_ tag: String) {
        guard let store else { return }
        do {
            let snapshot = try store.tagSnapshot(tag)
            try store.deleteTag(tag)
            if case .tag(let selected) = section, TagPath.includes(tag, selected) { section = .all }
            if query.tags.contains(where: { TagPath.includes(tag, $0) }) {
                query.tags.removeAll { TagPath.includes(tag, $0) }
            }
            try reloadRecords()
            let detail = snapshot.assetCount + snapshot.segmentCount == 0 ? "" : "，从 \(snapshot.assetCount) 项素材" + (snapshot.segmentCount > 0 ? "和 \(snapshot.segmentCount) 个片段" : "") + "上移除"
            notify("已删除 #\(tag)" + (snapshot.paths.count > 1 ? " 及 \(snapshot.paths.count - 1) 个子标签" : "") + detail, undoTitle: "删除标签 #" + tag) {
                try store.restoreTagSnapshot(snapshot)
            }
        } catch { self.error = error.localizedDescription }
    }
    func relink(_ record: MediaRecord) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = record.isVideo ? [.movie] : [.image]
        panel.message = "为此素材重新关联原文件，保留标签和收录记录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store?.relink(id: record.id, to: url, isVideo: record.isVideo); reload() }
        catch { self.error = error.localizedDescription }
    }
    func exportBackup() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Videotag-索引备份-\(Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))).videotag"
        panel.title = "备份标签和索引"
        panel.message = "包含标签、素材位置与缩略图，不包含原视频和图片。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { guard let store else { return }; try store.archiveData().write(to: url, options: .atomic); status = "索引备份已保存；原素材需单独备份" }
        catch { self.error = error.localizedDescription }
    }
    func restoreBackup() {
        guard !importRunning else { error = "请先停止扫描，再恢复索引备份。"; return }
        let panel = NSOpenPanel()
        panel.title = "恢复标签和索引"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let archive = try LibraryStore.readArchive(data)
            let alert = NSAlert()
            alert.messageText = "恢复 \(archive.records.count) 项素材的索引？"
            alert.informativeText = "将替换当前 \(records.count) 项的标签和索引。当前索引会先自动备份，磁盘原文件不受影响。"
            alert.addButton(withTitle: "恢复索引"); alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            task?.cancel(); stopDiscoveryPreviews()
            try store?.restore(data); reload()
        } catch { self.error = error.localizedDescription }
    }

    func saveClip(_ record: MediaRecord, start: Double, end: Double, replace: Bool, started: @escaping () -> Void) {
        guard !mediaBusy, store != nil else { return }
        guard clipSaveResult?.needsRetry != true else {
            error = "请先重试上次保存结果，或关闭结果提示后再保存新片段。"; return
        }
        var destination = record.asset.url
        if !replace {
            let panel = NSSavePanel()
            panel.title = "保存为新视频"
            panel.allowedContentTypes = [.quickTimeMovie, .mpeg4Movie]
            panel.directoryURL = destination.deletingLastPathComponent()
            panel.nameFieldStringValue = destination.deletingPathExtension().lastPathComponent + "_片段_" + String(Int(Date().timeIntervalSince1970)) + ".mov"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = url
        }
        Task { await performClipSave(record, start: start, end: end, replace: replace, destination: destination, started: started) }
    }

    // The panel wrapper and isolated checks share this same save pipeline.
    func performClipSave(_ record: MediaRecord, start: Double, end: Double, replace: Bool, destination: URL, started: () -> Void = {}) async {
        guard !mediaBusy, store != nil, clipSaveResult?.needsRetry != true else { return }
        let tags = self.tags(for: record.id)
        mediaBusy = true; task?.cancel(); loading = false
        clipSaveResult = nil
        started()
        defer { mediaBusy = false; previewRevision = UUID() }
        do {
            _ = try FileDelivery.prepare([record.asset])
            let info: MediaInfo
            if replace { info = try await MediaEngine.replaceCurrentFile(record.asset.url, start: start, end: end) }
            else { info = try await MediaEngine.export(record.asset.url, start: start, end: end, to: destination) }
            if replace {
                // The parent timeline changed: move segments onto it before anything reloads.
                for segment in record.allSegments { thumbnails.removeValue(forKey: segment.id) }
                if let trimmed = try? store?.applyTrim(assetID: record.id, start: start, end: end), trimmed.removed > 0 {
                    status = "已删除 \(trimmed.removed) 个落在保留范围之外的片段"
                }
            }
            let result = ClipSaveResult(url: replace ? record.asset.url : destination.standardizedFileURL,
                                        sourceID: record.id, tags: tags, replacing: replace, info: info)
            clipSaveResult = result
            clipDrafts.removeValue(forKey: record.id)
            if replace {
                thumbnails.removeValue(forKey: record.id)
                try? FileManager.default.removeItem(at: store!.thumbnailURL(id: record.id))
            }
            await finishClipIndex(result)
        } catch {
            // No result exists until the exporter has validated the saved file.
            self.error = "视频未保存：\(error.localizedDescription)"
        }
    }

    func retryClipIndex() async {
        guard !mediaBusy, let result = clipSaveResult, result.needsRetry else { return }
        mediaBusy = true; task?.cancel(); loading = false
        defer { mediaBusy = false; previewRevision = UUID() }
        await finishClipIndex(result)
    }

    private func finishClipIndex(_ saved: ClipSaveResult) async {
        guard let store else { return }
        var result = saved
        result.problem = nil
        do {
            _ = try FileDelivery.prepare([LibraryAsset(url: result.url, isVideo: true)])
            if !result.indexed {
                try store.collect([LibraryAsset(url: result.url, isVideo: true)], tags: result.tags)
                result.indexed = true
            }
            guard let record = try store.records().first(where: { $0.path == result.url.path }) else {
                throw MediaFailure.message("未找到已保存视频的素材记录")
            }
            result.recordID = record.id
            try store.updateMetadata(id: record.id, duration: result.info.duration, width: result.info.width, height: result.info.height, url: result.url)
            // Refresh the record even if thumbnail generation fails later.
            try reloadRecords()
            focusClipResult(record.id, clearFilters: false)
            let (image, _) = try await MediaCatalog.thumbnail(record.asset)
            try store.cacheThumbnail(image, id: record.id)
            thumbnails[record.id] = NSImage(cgImage: image, size: .zero)
            failures.remove(record.id)
            status = result.replacing ? "当前视频已修改，标签和素材记录保留" : "新视频已收录，并继承原素材标签"
        } catch {
            result.problem = error.localizedDescription
            status = result.indexed ? "文件已保存，素材信息更新未完成" : "新视频已保存，尚未收录"
        }
        clipSaveResult = result
        // Other windows refresh the shared index without changing their selection.
        for model in Self.openModels.allObjects where model !== self && model.store?.databaseURL == store.databaseURL {
            do {
                if result.replacing {
                    model.thumbnails.removeValue(forKey: result.sourceID)
                    if model.previewID == result.sourceID { model.previewRevision = UUID() }
                }
                try model.reloadRecords()
            }
            catch { model.error = "视频已保存，但此窗口刷新失败：\(error.localizedDescription)" }
        }
    }

    func showClipSaveResult() {
        guard let id = clipSaveResult?.recordID else { return }
        do { try reloadRecords(); focusClipResult(id, clearFilters: true) }
        catch { self.error = "视频已保存，但读取素材库失败：\(error.localizedDescription)" }
    }
    private func focusClipResult(_ id: String, clearFilters: Bool) {
        if clearFilters, !assets.contains(where: { $0.id == id }) {
            section = .all; query = LibraryQuery()
        }
        guard assets.contains(where: { $0.id == id }) else { return }
        selection = [id]; previewID = id; previewOpen = true
        gridReveal = AssetRevealRequest(assetID: id)
    }

    func didSelect(_ indices: Set<IndexPath>, preview index: Int? = nil, showPreview: Bool = true) {
        selection = Set(indices.compactMap { assets.indices.contains($0.item) ? assets[$0.item].id : nil })
        prepareSegmentFiles(selection)
        if !showPreview {
            if !selection.contains(previewID ?? "") { previewID = nil }
            return
        }
        if let index, assets.indices.contains(index), selection.contains(assets[index].id) { previewID = assets[index].id; previewOpen = true }
        else if !selection.contains(previewID ?? "") { previewID = assets.first { selection.contains($0.id) }?.id }
    }
}
