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
    @Environment(\.dismiss) private var dismiss
    @State private var step = ""
    @State private var recursive = true
    @State private var tags: [String]
    @State private var scopes: [DiscoveryScope]
    init(parent: LibraryModel) {
        self.parent = parent
        if case .tag(let tag) = parent.section { _tags = State(initialValue: [tag]) } else { _tags = State(initialValue: []) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        _scopes = State(initialValue: [("影片", "Movies"), ("图片", "Pictures"), ("桌面", "Desktop"), ("下载", "Downloads")].map {
            DiscoveryScope(url: home.appendingPathComponent($0.1), title: $0.0)
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                if !step.isEmpty { Button { step = "" } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain) }
                Text(step.isEmpty ? "收录素材" : step).font(.title2.weight(.semibold))
                Spacer()
            }
            if step.isEmpty {
                entry("选择文件夹", symbol: "folder", detail: "收录指定文件夹中的图片和视频")
                entry("扫描这台 Mac", symbol: "internaldrive", detail: "从常用位置或外接硬盘查找素材")
            } else if step == "选择文件夹" {
                Text("选定后直接收录到全部素材，原文件保持原名原位。").foregroundStyle(.secondary)
                Toggle("包含子文件夹", isOn: $recursive)
                tagContext
                Button("选择文件夹并收录…") { chooseFolders() }.buttonStyle(.borderedProminent)
            } else {
                Text("选择扫描范围，发现的素材会直接加入全部素材。").foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach($scopes) { $scope in
                            Toggle(isOn: $scope.enabled) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(scope.title)
                                    Text(scope.url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                            }.toggleStyle(.checkbox)
                        }
                    }.padding(2)
                }.frame(height: 160)
                HStack {
                    Button("添加位置…") { addScopes() }
                    Spacer()
                    Button("开始扫描并收录") {
                        parent.startImport(roots: scopes.filter(\.enabled).map(\.url), recursive: true, tags: tags, respectIgnored: true)
                        dismiss()
                    }.buttonStyle(.borderedProminent).disabled(!scopes.contains { $0.enabled })
                }
                tagContext
            }
            Text("仅保存索引，不移动或复制原文件。跳过系统、应用包、缓存与照片图库内部。可在主界面停止，或撤销本次新增。").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("取消") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(26).frame(width: 510).tint(VideotagPalette.accent)
    }
    private var tagContext: some View {
        Group {
            if !tags.isEmpty {
                HStack {
                    Text("新增素材添加标签").font(.caption).foregroundStyle(.secondary)
                    ForEach(tags, id: \.self) { tag in
                        TagChip(text: tag, onRemove: { tags.removeAll { $0 == tag } }) { }
                    }
                }
            }
        }
    }
    private func entry(_ title: String, symbol: String, detail: String) -> some View {
        Button { step = title } label: {
            HStack(spacing: 16) {
                Image(systemName: symbol).font(.system(size: 28)).frame(width: 40)
                VStack(alignment: .leading, spacing: 5) { Text(title).font(.headline); Text(detail).font(.callout).foregroundStyle(.secondary) }
                Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(Color.gray.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }
    private func panel(_ title: String) -> NSOpenPanel {
        let panel = NSOpenPanel(); panel.title = title
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        return panel
    }
    private func chooseFolders() {
        let chooser = panel("选择文件夹并收录")
        guard chooser.runModal() == .OK else { return }
        parent.startImport(roots: chooser.urls, recursive: recursive, tags: tags, respectIgnored: false)
        dismiss()
    }
    private func addScopes() {
        let chooser = panel("添加扫描位置")
        guard chooser.runModal() == .OK else { return }
        for url in chooser.urls where !scopes.contains(where: { $0.id == url.standardizedFileURL.path }) {
            scopes.append(DiscoveryScope(url: url, title: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent))
        }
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
    @State private var createTagOpen = false
    @State private var newTag = ""
    @FocusState private var searchFocused: Bool
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
            if navOpen { sidebar; Divider() }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Text(model.section.title).font(.title3.weight(.semibold)).lineLimit(1)
                    Text("\(model.assets.count)").foregroundStyle(.secondary)
                    Button { collectOpen = true } label: { Label("收录素材", systemImage: "plus") }.buttonStyle(.borderedProminent).disabled(model.store == nil || model.importRunning)
                    Spacer(minLength: 8)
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
                    SelectAllCheckbox(state: model.selectAllState, enabled: !model.assets.isEmpty) { model.setAllSelected($0) }.frame(width: 58, height: 20)
                    Button("移出素材库", role: .destructive) { model.removeSelectionFromLibrary() }
                        .buttonStyle(.plain).foregroundStyle(.red).disabled(model.selection.isEmpty)
                        .help("保留原文件，可撤销移出")
                    Text(model.selection.isEmpty ? "\(model.assets.count) 项素材" : "已选 \(model.selection.count) 项").font(.caption).foregroundStyle(.secondary)
                    Spacer()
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
                if !model.importStatus.isEmpty || model.canUndoRemoval || model.latestBatchID != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if !model.importStatus.isEmpty {
                            HStack {
                                if model.importRunning { ProgressView().controlSize(.small) }
                                Text(model.importStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Spacer()
                                if model.importRunning { Button("停止") { model.stopImport() } }
                            }
                        }
                        HStack {
                            if model.latestBatchID != nil {
                                Button("查看本次新增") { model.showLatestImport() }
                                Button("撤销本次新增") { model.undoLatestImport() }
                            }
                            if model.canUndoRemoval { Button("撤销移出") { model.undoRemoval() } }
                            Spacer()
                        }.font(.caption)
                        if model.importRunning, !model.importDirectory.isEmpty {
                            Text(model.importDirectory).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(model.importDirectory)
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                    Divider()
                }
                HStack {
                    if model.loading || model.mediaBusy { ProgressView().controlSize(.small) }
                    Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                }.padding(12)
            }.frame(minWidth: 430)
            if model.previewOpen { Divider(); LibraryPreview(model: model, asset: model.preview) }
            }
        }.disabled(model.mediaBusy).tint(VideotagPalette.accent).frame(minWidth: 1050, minHeight: 680).preferredColorScheme(.light)
            // Keep both controls in the native window toolbar, outside the
            // conditional columns. AppKit owns titlebar dragging and double-clicks.
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { navOpen.toggle() } label: {
                        Image(systemName: "sidebar.left").frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .help(navOpen ? "收起左侧导航" : "展开左侧导航")
                    .accessibilityLabel(navOpen ? "收起左侧导航" : "展开左侧导航")
                    .disabled(model.mediaBusy)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.previewOpen.toggle() } label: {
                        Image(systemName: "sidebar.right").frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .help(model.previewOpen ? "收起预览" : "展开预览")
                    .accessibilityLabel(model.previewOpen ? "收起预览" : "展开预览")
                    .disabled(model.mediaBusy)
                }
            }
            .focusedSceneValue(\.libraryActions, (model.mediaBusy || collectOpen) ? nil : LibraryActions(
                canCollect: model.store != nil && !model.importRunning,
                collect: { guard model.store != nil, !model.importRunning else { return }; collectOpen = true },
                collectFiles: { model.chooseAndCollectFiles() },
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
                .padding(9).frame(maxWidth: .infinity).background(model.section == section ? VideotagPalette.soft : .clear, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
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
            }.padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(selected ? 0.075 : hovered ? 0.04 : 0)))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }.help(tag)
    }
}
