import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct TagChip: View {
    let text: String
    var selected = false
    var onRemove: (() -> Void)? = nil
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        HStack(spacing: 4) {
            Button(action: action) { Text("# " + text).lineLimit(1) }
                .buttonStyle(.plain)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 9)).frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("移除标签，保留文件").accessibilityLabel("移除标签 \(text)")
            }
        }.font(.callout).padding(.horizontal, 9).padding(.vertical, 5)
            .foregroundStyle(hovered || selected ? VideotagPalette.hover : Color.secondary)
            .background(RoundedRectangle(cornerRadius: 5).fill(selected ? VideotagPalette.accent.opacity(0.18) : hovered ? VideotagPalette.soft : .clear))
            .onHover { hovered = $0 }.help(text)
    }
}

struct TagInput: NSViewRepresentable {
    @Binding var text: String
    var suggestions: [String]
    let submit: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSComboBox {
        let combo = NSComboBox()
        combo.completes = true
        combo.placeholderString = "输入标签，回车添加"
        combo.font = .systemFont(ofSize: 13)
        combo.delegate = context.coordinator
        combo.target = context.coordinator
        combo.action = #selector(Coordinator.commit)
        return combo
    }
    func updateNSView(_ combo: NSComboBox, context: Context) {
        context.coordinator.parent = self
        if combo.objectValues.compactMap({ $0 as? String }) != suggestions { combo.removeAllItems(); combo.addItems(withObjectValues: suggestions) }
        if combo.stringValue != text { combo.stringValue = text }
    }
    final class Coordinator: NSObject, NSComboBoxDelegate {
        var parent: TagInput
        init(_ parent: TagInput) { self.parent = parent }
        func controlTextDidChange(_ obj: Notification) { if let combo = obj.object as? NSComboBox { parent.text = combo.stringValue } }
        @objc func commit(_ combo: NSComboBox) { parent.text = combo.stringValue; if !combo.stringValue.isEmpty { parent.submit() } }
    }
}

struct TagEditor: View {
    @ObservedObject var model: LibraryModel
    let ids: Set<String>
    @State private var input = ""
    var tags: [String] { Array(Set(model.records.filter { ids.contains($0.id) }.flatMap(\.tags))).sorted() }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ids.count > 1 ? "标签 · 已选 \(ids.count) 项" : "标签").font(.headline)
            HStack {
                TagInput(text: $input, suggestions: model.tagPaths) { add() }.frame(height: 28)
                Button { add() } label: { Image(systemName: "plus") }.help("添加标签")
            }
            if ids.count > 1 { Text("添加或移除会应用于这 \(ids.count) 项素材").font(.caption).foregroundStyle(.secondary) }
            ForEach(tags, id: \.self) { tag in
                HStack { TagChip(text: tag, onRemove: { model.changeTags(ids: ids, remove: [tag]) }) { model.showTag(tag) }; Spacer() }
            }
        }
    }
    private func add() {
        guard !input.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.changeTags(ids: ids, add: [input]); input = ""
    }
}

struct CollectionSheet: View {
    @ObservedObject var parent: LibraryModel
    @StateObject private var discovery: DiscoveryModel
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String]
    @State private var tagInput = ""
    @State private var source = "文件夹"
    init(parent: LibraryModel) {
        self.parent = parent
        _discovery = StateObject(wrappedValue: DiscoveryModel(store: parent.store))
        if case .tag(let tag) = parent.section { _tags = State(initialValue: [tag]) } else { _tags = State(initialValue: []) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("收录素材", systemImage: "plus.circle").font(.title3.weight(.semibold)); Spacer()
                Text("只保存索引，文件保持原名原位").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("选择文件…") { discovery.chooseFiles() }.disabled(discovery.scanning)
                Picker("发现方式", selection: $source) {
                    Text("选择文件夹").tag("文件夹")
                    Text("扫描这台 Mac").tag("扫描")
                }.pickerStyle(.segmented).frame(width: 300).disabled(discovery.scanning)
                Spacer()
                if discovery.scanning { Button("停止扫描") { discovery.stop() } }
                Button("清空候选") { discovery.clear() }.disabled(discovery.scanning || discovery.allAssets.isEmpty)
            }
            if source == "文件夹" {
                HStack {
                    Toggle("包含子文件夹", isOn: $discovery.includeSubfolders).toggleStyle(.checkbox)
                    Button("选择文件夹并查找…") { discovery.chooseFolders() }.buttonStyle(.borderedProminent)
                    Spacer()
                    Text("支持多选文件夹").font(.caption).foregroundStyle(.secondary)
                }.disabled(discovery.scanning)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ScrollView(.horizontal) {
                        HStack(spacing: 16) {
                            ForEach($discovery.scopes) { $scope in
                                Toggle(scope.title, isOn: $scope.enabled).toggleStyle(.checkbox).help(scope.url.path)
                            }
                        }.padding(.vertical, 4)
                    }
                    Button("添加位置…") { discovery.addScopes() }
                    Button("开始扫描") { discovery.start(roots: discovery.scopes.filter(\.enabled).map(\.url), recursive: true) }
                        .buttonStyle(.borderedProminent).disabled(!discovery.scopes.contains { $0.enabled })
                }.disabled(discovery.scanning)
            }
            Text("跳过系统、应用包、缓存与照片图库内部；无法读取的位置会计数提示。扫描结果需选择并确认后才收录。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            DiscoveryResults(discovery: discovery)
            HStack {
                Text("收录时添加标签").font(.callout)
                TagInput(text: $tagInput, suggestions: parent.tagPaths) { addTag() }.frame(width: 220, height: 28)
                Button("添加") { addTag() }
                ScrollView(.horizontal) {
                    HStack { ForEach(tags, id: \.self) { tag in TagChip(text: tag, selected: true, onRemove: { tags.removeAll { $0 == tag } }) { } } }
                }.frame(maxWidth: .infinity, maxHeight: 32)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if discovery.scanning { ProgressView().controlSize(.small) }
                    Text(discovery.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { discovery.stop(); dismiss() }.keyboardShortcut(.cancelAction)
                    Button("收录 \(discovery.grid.selection.count) 项") {
                        discovery.stop()
                        if parent.collect(discovery.selectedAssets, tags: tags) { dismiss() }
                    }.buttonStyle(.borderedProminent).disabled(discovery.grid.selection.isEmpty).keyboardShortcut(.defaultAction)
                }
                if !discovery.currentDirectory.isEmpty {
                    Text(discovery.currentDirectory).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(discovery.currentDirectory)
                }
            }.frame(height: 48, alignment: .top)
        }.padding(20).frame(width: 1000, height: 730).tint(VideotagPalette.accent)
            .onDisappear { discovery.stop(); discovery.grid.stopDiscoveryPreviews() }
            .alert("未能完成收录", isPresented: Binding(get: { parent.error != nil }, set: { if !$0 { parent.error = nil } })) { Button("好") { parent.error = nil } } message: { Text(parent.error ?? "") }
    }
    private func addTag() {
        do { let normalized = try TagPath.normalize(tagInput); if !tags.contains(normalized) { tags.append(normalized) }; tagInput = "" }
        catch { parent.error = error.localizedDescription }
    }
}

struct DiscoveryResults: View {
    @ObservedObject var discovery: DiscoveryModel
    @ObservedObject private var grid: LibraryModel
    init(discovery: DiscoveryModel) { self.discovery = discovery; self.grid = discovery.grid }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("候选 \(discovery.allAssets.count) 项 · 当前 \(grid.assets.count) 项 · 已选 \(grid.selection.count) 项").font(.caption).foregroundStyle(.secondary)
                Button("全选当前结果") { grid.selection = Set(grid.assets.map(\.id)) }.font(.caption)
                Button("取消选择") { grid.selection = [] }.font(.caption)
                Spacer()
            }
            HStack {
                TextField("搜索文件名或路径", text: $discovery.search).textFieldStyle(.roundedBorder).frame(width: 230)
                Picker("类型", selection: $discovery.kind) {
                    Text("全部").tag("全部"); Text("视频").tag("视频"); Text("图片").tag("图片")
                }.labelsHidden().frame(width: 95)
                Picker("所在文件夹", selection: $discovery.folder) {
                    Text("全部位置").tag("")
                    ForEach(discovery.folders, id: \.self) { path in Text(path).tag(path) }
                }.lineLimit(1)
            }
            HStack(spacing: 12) {
                NativeAssetGrid(model: grid)
                    .overlay {
                        if grid.assets.isEmpty {
                            Text(discovery.scanning ? "正在查找素材…" : "选择文件、文件夹或扫描位置，候选素材会显示在这里")
                                .foregroundStyle(.secondary).padding().allowsHitTesting(false)
                        }
                    }
                if let asset = grid.preview {
                    DiscoveryPreview(asset: asset).frame(width: 210)
                }
            }.frame(maxHeight: .infinity)
        }.frame(maxHeight: .infinity)
    }
}

struct DiscoveryPreview: View {
    let asset: LibraryAsset
    @State private var player: AVPlayer?
    @State private var image: NSImage?
    @State private var unavailable = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let player { VideoPlayer(player: player) }
                else if let image { Image(nsImage: image).resizable().scaledToFit() }
                else { Text(unavailable ? "文件暂不可用，请先在 Finder 确认已下载" : "正在读取预览…").font(.caption).foregroundStyle(.secondary).padding() }
            }.frame(height: 230)
            Text(asset.url.lastPathComponent).font(.callout).lineLimit(2)
            Text(asset.url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled).help(asset.url.path)
            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([asset.url]) }
            Spacer()
        }
        .task(id: asset.id) {
            player?.pause(); player = nil; image = nil; unavailable = false
            guard (try? FileDelivery.prepare([asset])) != nil else { unavailable = true; return }
            if asset.isVideo { player = AVPlayer(url: asset.url) }
            else if let result = try? await MediaCatalog.thumbnail(asset) {
                guard !Task.isCancelled else { return }; image = NSImage(cgImage: result.0, size: .zero)
            } else { unavailable = true }
        }
        .onDisappear { player?.pause(); player = nil }
    }
}

struct LibraryPreview: View {
    @ObservedObject var model: LibraryModel
    let asset: LibraryAsset?
    @StateObject private var media = ClipModel()
    @State private var loadedID: String?
    @State private var mode = "保存为新视频"
    @AppStorage("videotag.saveMode") private var preferredMode = "保存为新视频"
    @AppStorage("videotag.rememberSaveMode") private var remember = false
    private var previewKey: String {
        guard let asset else { return "empty" }
        return asset.id + "|" + asset.url.path + "|" + (model.availability[asset.id]?.rawValue ?? "")
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("预览").font(.headline); Spacer()
                Button { saveDraft(); model.previewOpen = false } label: { Image(systemName: "sidebar.right") }.buttonStyle(.plain).help("收起预览")
            }.padding(16)
            if let asset {
                VStack(spacing: 10) {
                    PreviewSurface(media: media, image: model.thumbnails[asset.id], isVideo: asset.isVideo)
                    if asset.isVideo {
                        RangeTrack(model: media).disabled(media.url == nil)
                        HStack {
                            Spacer()
                            Text(String(format: "%.2f 秒", media.position)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        HStack {
                            if media.dirty, media.url != nil {
                                Menu {
                                    Button("保存为新视频") { chooseMode("保存为新视频") }
                                    Button("修改当前视频") { chooseMode("修改当前视频") }
                                    Divider()
                                    Toggle("记住选择", isOn: Binding(get: { remember }, set: { value in
                                        if value { preferredMode = mode }; remember = value
                                    }))
                                } label: { Text("方式") }
                                Button(mode) { save(asset) }.buttonStyle(.borderedProminent)
                            }
                        }.frame(height: 30)
                    }
                }.padding(.horizontal, 16).padding(.bottom, 12)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        TagEditor(model: model, ids: model.selection.count > 1 && model.selection.contains(asset.id) ? model.selection : [asset.id])
                        VStack(alignment: .leading, spacing: 8) {
                            if let record = model.record(asset.id) {
                                HStack(spacing: 6) {
                                    Image(systemName: model.availability[asset.id] == .available ? "checkmark.circle" : "exclamationmark.circle")
                                    Text(asset.url.lastPathComponent).lineLimit(2)
                                }.font(.caption).foregroundStyle(.secondary)
                                if let width = record.width, let height = record.height {
                                    Text("\(Int(width))×\(Int(height))" + (record.duration.map { String(format: " · %.1f 秒", $0) } ?? "")).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(asset.url.path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                                if model.availability[asset.id] != .available {
                                    Text(model.availability[asset.id]?.rawValue ?? "失联").font(.caption).foregroundStyle(.secondary)
                                    Button("重新关联文件") { model.relink(record) }
                                } else {
                                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([asset.url]) }
                                }
                            }
                        }
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if !model.selection.isEmpty {
                ScrollView { TagEditor(model: model, ids: model.selection).padding(16) }
            } else {
                Spacer(); Text("选择素材查看预览").foregroundStyle(.secondary); Spacer()
            }
        }.frame(width: 350).background(.background)
            .task(id: previewKey) {
                saveDraft(); media.clear(); loadedID = asset?.id
                mode = remember && preferredMode == "修改当前视频" ? "修改当前视频" : "保存为新视频"
                guard let asset, asset.isVideo, model.availability[asset.id] == .available else { return }
                do {
                    try await media.load(asset.url)
                    try Task.checkCancellation()
                    if let draft = model.clipDrafts[asset.id], draft.end <= media.duration, draft.end > draft.start {
                        media.start = draft.start; media.end = draft.end; media.seek(draft.start)
                    }
                } catch { if !Task.isCancelled { model.status = "预览读取失败：\(error.localizedDescription)" } }
            }
            .onDisappear { saveDraft(); media.clear() }
            .onChange(of: remember) { _, value in
                mode = value && preferredMode == "修改当前视频" ? "修改当前视频" : "保存为新视频"
            }
            .onChange(of: preferredMode) { _, value in
                mode = remember && value == "修改当前视频" ? "修改当前视频" : "保存为新视频"
            }

    }
    private func chooseMode(_ value: String) {
        mode = value
        if remember { preferredMode = value }
    }
    private func saveDraft() {
        if let id = loadedID, media.url != nil {
            if media.dirty { model.clipDrafts[id] = ClipDraft(start: media.start, end: media.end) }
            else { model.clipDrafts.removeValue(forKey: id) }
        }
    }
    private func save(_ asset: LibraryAsset) {
        guard let record = model.record(asset.id) else { return }
        if remember { preferredMode = mode }
        media.player.pause()
        let start = media.start, end = media.end
        saveDraft()
        model.saveClip(record, start: start, end: end, replace: mode == "修改当前视频", started: { media.clear() }, finished: {
            Task {
                try? await media.load(asset.url)
                if let draft = model.clipDrafts[asset.id], draft.end <= media.duration {
                    media.start = draft.start; media.end = draft.end; media.seek(draft.start)
                }
            }
        })
    }
}

struct FilterPanel: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("筛选").font(.headline); Spacer(); Button("清空") { let text = model.query.text; model.query = LibraryQuery(); model.query.text = text } }
            options("类型", values: ["全部", "视频", "图片"], selected: model.query.kind) { kind in
                model.query.kind = kind; if kind == "图片" { model.query.maximumDuration = nil }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("时长上限").font(.caption).foregroundStyle(.secondary)
                HStack {
                    ForEach(["不限", "30秒", "1分"], id: \.self) { label in
                        let value: Double? = label == "不限" ? nil : label == "30秒" ? 30 : 60
                        Button(label) { model.query.maximumDuration = value }.buttonStyle(.bordered).tint(model.query.maximumDuration == value ? VideotagPalette.accent : .gray)
                    }
                }.disabled(model.query.kind == "图片")
            }
            options("状态", values: ["全部", "可用", "离线", "失联"], selected: model.query.availability) { model.query.availability = $0 }
            Divider()
            Picker("标签条件", selection: $model.query.combination) { ForEach(TagCombination.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.tagPaths, id: \.self) { tag in
                        TagChip(text: tag, selected: model.query.tags.contains(tag)) {
                            if model.query.tags.contains(tag) { model.query.tags.removeAll { $0 == tag } } else { model.query.tags.append(tag) }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 190)
        }.padding(18).frame(width: 300)
    }
    private func options(_ title: String, values: [String], selected: String, action: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack { ForEach(values, id: \.self) { value in Button(value) { action(value) }.buttonStyle(.bordered).tint(value == selected ? VideotagPalette.accent : .gray) } }
        }
    }
}

struct LibraryView: View {
    @StateObject private var model = LibraryModel()
    @State private var navOpen = true
    @State private var collectOpen = false
    @State private var filterOpen = false
    @State private var batchOpen = false
    @State private var createTagOpen = false
    @State private var newTag = ""
    @FocusState private var searchFocused: Bool
    var body: some View {
        HStack(spacing: 0) {
            if navOpen { sidebar; Divider() }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    if !navOpen { Button { navOpen = true } label: { Image(systemName: "sidebar.left") }.buttonStyle(.plain) }
                    Text(model.section.title).font(.title3.weight(.semibold)).lineLimit(1)
                    Text("\(model.assets.count)").foregroundStyle(.secondary)
                    Button { collectOpen = true } label: { Label("收录素材", systemImage: "plus") }.buttonStyle(.borderedProminent).disabled(model.store == nil)
                    Spacer(minLength: 8)
                    if !model.previewOpen { Button { model.previewOpen = true } label: { Image(systemName: "sidebar.right") }.buttonStyle(.plain).help("展开预览") }
                }.padding(18)
                HStack {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索文件名或标签", text: $model.query.text).textFieldStyle(.plain).focused($searchFocused)
                        Button { filterOpen.toggle() } label: {
                            Image(systemName: "line.3.horizontal.decrease").overlay(alignment: .topTrailing) {
                                if model.query.isActive { Circle().fill(VideotagPalette.accent).frame(width: 5, height: 5).offset(x: 3, y: -3) }
                            }
                        }.buttonStyle(.plain).help("筛选").popover(isPresented: $filterOpen) { FilterPanel(model: model) }
                    }.padding(10).frame(maxWidth: 350).background(Color.gray.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                    Spacer(minLength: 8)
                    Slider(value: $model.cellWidth, in: 140...230).frame(width: 90).help("缩略图大小")
                    Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }.disabled(model.loading).help("刷新")
                }.padding(.horizontal, 18).padding(.bottom, 10)
                HStack {
                    Text(model.selection.isEmpty ? "\(model.assets.count) 项素材" : "已选 \(model.selection.count) 项").font(.caption).foregroundStyle(.secondary)
                    Button("选择全部") { model.selection = Set(model.assets.map(\.id)) }.font(.caption)
                    Spacer()
                    if !model.selection.isEmpty {
                        Button("编辑标签") { batchOpen = true }.popover(isPresented: $batchOpen) { ScrollView { TagEditor(model: model, ids: model.selection).padding(18) }.frame(width: 320, height: 330) }
                        Button("取消选择") { model.selection = []; model.previewID = nil }
                    }
                }.padding(.horizontal, 18).padding(.vertical, 6)
                NativeAssetGrid(model: model)
                    .overlay {
                        if model.assets.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "photo.on.rectangle.angled").font(.system(size: 30)).foregroundStyle(.tertiary)
                                Text(model.records.isEmpty ? "还没有收录素材" : "没有符合条件的素材").foregroundStyle(.secondary)
                                if model.records.isEmpty { Text("点击「收录素材」，选择文件、文件夹或扫描位置").font(.caption).foregroundStyle(.secondary) }
                            }.allowsHitTesting(false)
                        }
                    }
                Divider()
                HStack {
                    if model.loading || model.mediaBusy { ProgressView().controlSize(.small) }
                    Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                }.padding(12)
            }.frame(minWidth: 430)
            if model.previewOpen { Divider(); LibraryPreview(model: model, asset: model.preview) }
        }.disabled(model.mediaBusy).tint(VideotagPalette.accent).frame(minWidth: 1050, minHeight: 680).preferredColorScheme(.light)
            .focusedSceneValue(\.libraryActions, (model.mediaBusy || collectOpen) ? nil : LibraryActions(
                collect: { guard model.store != nil else { return }; collectOpen = true },
                search: { searchFocused = true },
                toggleNavigation: { navOpen.toggle() },
                togglePreview: { model.previewOpen.toggle() },
                refresh: { if !model.loading { model.reload() } },
                backup: { model.exportBackup() },
                restore: { model.restoreBackup() }
            ))
            .task { model.reload() }
            .sheet(isPresented: $collectOpen) { CollectionSheet(parent: model) }
            .alert("未能完成操作", isPresented: Binding(get: { model.error != nil && !collectOpen }, set: { if !$0 { model.error = nil } })) { Button("好") { model.error = nil } } message: { Text(model.error ?? "") }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Videotag").font(.headline); Spacer(); Button { navOpen = false } label: { Image(systemName: "sidebar.left") }.buttonStyle(.plain) }.padding(.bottom, 12)
            navRow("全部素材", count: model.records.count, section: .all)
            navRow("待打标签", count: model.records.filter { $0.tags.isEmpty }.count, section: .untagged)
            HStack { Text("标签").font(.caption).foregroundStyle(.secondary); Spacer(); Button { createTagOpen = true } label: { Image(systemName: "plus") }.buttonStyle(.plain) }
                .padding(.top, 18)
                .popover(isPresented: $createTagOpen) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("新标签").font(.headline)
                        TextField("例如 喂奶/冲奶", text: $newTag).frame(width: 220).onSubmit { model.createTag(newTag); newTag = ""; createTagOpen = false }
                        Button("创建") { model.createTag(newTag); newTag = ""; createTagOpen = false }.disabled(newTag.isEmpty)
                    }.padding(18)
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.tagPaths, id: \.self) { tag in
                        SidebarTagRow(tag: tag, count: model.count(tag: tag), selected: model.section == .tag(tag)) { model.showTag(tag) }
                            .padding(.leading, CGFloat(min(6, tag.split(separator: "/").count-1))*11)
                            .contextMenu { Button("删除标签…") { model.deleteTag(tag) } }
                    }
                }
            }
            Menu("备份与恢复") { Button("备份标签和索引…") { model.exportBackup() }; Button("恢复标签和索引…") { model.restoreBackup() } }
        }.padding(16).frame(width: 205).background(Color.gray.opacity(0.045))
    }
    private func navRow(_ name: String, count: Int, section: LibrarySection) -> some View {
        Button { model.section = section } label: {
            HStack { Text(name); Spacer(); Text("\(count)").font(.caption).foregroundStyle(.secondary) }
                .padding(9).background(model.section == section ? VideotagPalette.soft : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
    }
}

struct SidebarTagRow: View {
    let tag: String
    let count: Int
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "number").font(.caption).foregroundStyle(.secondary)
                Text(tag.split(separator: "/").last.map(String.init) ?? tag).lineLimit(1)
                Spacer(minLength: 2)
                Text("\(count)").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 8).frame(height: 36)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(selected ? 0.075 : hovered ? 0.04 : 0)))
        }.buttonStyle(.plain).onHover { hovered = $0 }.help(tag)
    }
}
