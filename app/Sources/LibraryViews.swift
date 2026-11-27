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
            Button(action: action) { Text("# " + text).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) }
                .buttonStyle(.plain)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 9)).frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("移除标签，保留文件").accessibilityLabel("移除标签 \(text)")
            }
        }.font(.system(size: TagStyle.fontSize)).padding(.horizontal, TagStyle.horizontalPadding).padding(.vertical, TagStyle.verticalPadding)
            .foregroundStyle(hovered ? Color.white : selected ? VideotagPalette.hover : Color.secondary)
            .background(RoundedRectangle(cornerRadius: TagStyle.cornerRadius).fill(hovered ? VideotagPalette.tagHoverFill : selected ? VideotagPalette.accent.opacity(0.18) : Color.primary.opacity(0.06)))
            .animation(TagStyle.reduceMotion ? nil : .easeOut(duration: TagStyle.hoverDuration), value: hovered)
            .onHover { hovered = $0 }.help(text)
    }
}

struct TagEditor: View {
    @ObservedObject var model: LibraryModel
    let ids: Set<String>
    @State private var input = ""
    var tags: [String] { Array(Set(ids.flatMap { model.tags(for: $0) })).sorted() }
    private var isSegments: Bool { !ids.isEmpty && ids.allSatisfy { model.segment($0) != nil } }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ids.count > 1 ? "标签 · 已选 \(ids.count) 项" : isSegments ? "片段标签" : "标签").font(.headline)
            TagInput(text: $input, suggestions: model.tagPaths, recent: model.recentTagPaths, excluded: commonTags, showsHint: false) { tag in
                model.changeTags(ids: ids, add: [tag])
            }.id(ids.sorted().joined(separator: "|"))
            if ids.count > 1 { Text("添加或移除会应用于这 \(ids.count) 项素材").font(.caption).foregroundStyle(.secondary) }
            ForEach(tags, id: \.self) { tag in
                EditableAssetTagRow(model: model, ids: ids, tag: tag)
            }
        }.onChange(of: ids) { _, _ in input = "" }
    }
    private var commonTags: Set<String> {
        let lists = ids.map { model.tags(for: $0) }
        guard let first = lists.first else { return [] }
        return lists.dropFirst().reduce(Set(first)) { $0.intersection($1) }
    }
}

struct CollectionSheet: View {
    @ObservedObject var parent: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var step = ""
    @State private var recursive = true
    @State private var tags: [String]
    @State private var tagInput = ""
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
                Button("选择文件夹并收录…") { chooseFolders() }.buttonStyle(.borderedProminent).disabled(!tagInput.isEmpty)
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
                    }.buttonStyle(.borderedProminent).disabled(!tagInput.isEmpty || !scopes.contains { $0.enabled })
                }
                tagContext
            }
            Text("仅保存索引，不移动或复制原文件。跳过系统、应用包、缓存与照片图库内部。可在主界面停止，或撤销本次新增。").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("取消") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(26).frame(width: 510).tint(VideotagPalette.accent)
            .onChange(of: parent.lastTagRename) { _, event in
                if let event { tags = event.plan.remapped(tags) }
            }
    }
    private var tagContext: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("新增素材添加标签").font(.caption).foregroundStyle(.secondary)
            TagInput(text: $tagInput, suggestions: parent.tagPaths + tags, recent: parent.recentTagPaths, excluded: Set(tags)) { tag in
                if !tags.contains(tag) { tags.append(tag) }
                return true
            }
            if !tagInput.isEmpty { Text("请先回车确认标签，或清空输入，再开始收录").font(.caption).foregroundStyle(.secondary) }
            ForEach(tags, id: \.self) { tag in
                TagChip(text: tag, onRemove: { tags.removeAll { $0 == tag } }) { }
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
    @State private var mode = ClipSaveMode.segment
    @State private var labelDraft = ""
    @AppStorage("videotag.saveMode") private var preferredMode = ClipSaveMode.segment.rawValue
    @AppStorage("videotag.rememberSaveMode") private var remember = false
    private var segment: Segment? { asset?.segment.flatMap { model.segment($0.id) } }
    private var parent: MediaRecord? { asset.flatMap { model.parentRecord($0.id) } }
    private var previewKey: String {
        guard let asset else { return "empty" }
        let range = segment.map { "\($0.start)-\($0.end)" } ?? ""
        return asset.id + "|" + asset.url.path + "|" + range + "|" + (model.availability[asset.id]?.rawValue ?? "") + "|" + model.previewRevision.uuidString
    }
    private var rangeChanged: Bool {
        guard let segment, media.url != nil else { return false }
        return abs(media.start - segment.start) > 0.005 || abs(media.end - segment.end) > 0.005
    }
    var body: some View {
        VStack(spacing: 0) {
            PreviewHeader(model: model, asset: asset)
            if let asset {
                VStack(spacing: 10) {
                    PreviewSurface(media: media, image: model.thumbnails[asset.id] ?? asset.segment.flatMap { model.thumbnails[$0.assetID] }, isVideo: asset.isVideo)
                    if asset.isVideo {
                        RangeTrack(model: media).disabled(media.url == nil)
                        if let parent, !parent.allSegments.isEmpty, media.url != nil {
                            SegmentStrip(segments: parent.allSegments, duration: media.duration, current: segment?.id) { model.openSegment($0) }
                        }
                        if let segment { segmentControls(segment) } else { wholeControls(asset) }
                    }
                }.padding(.horizontal, 16).padding(.bottom, 12)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let segment, let parent { inheritedTags(segment, parent) }
                        TagEditor(model: model, ids: model.selection.count > 1 && model.selection.contains(asset.id) ? model.selection : [asset.id])
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if !model.selection.isEmpty {
                ScrollView { TagEditor(model: model, ids: model.selection).padding(16) }
            } else {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 28)).foregroundStyle(.tertiary)
                    Text("选择素材查看预览").foregroundStyle(.secondary)
                    Text("拖动下方把手选一段，标记为片段，再用 # 给它打标签").font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                }.padding(.horizontal, 30)
                Spacer()
            }
        }.frame(width: 350).background(.background)
            .task(id: previewKey) {
                saveDraft(); media.clear(); loadedID = asset?.id
                mode = remember ? (ClipSaveMode(rawValue: preferredMode) ?? .segment) : .segment
                labelDraft = segment?.label ?? ""
                guard let asset, asset.isVideo, model.availability[asset.id] == .available else { return }
                do {
                    try await media.load(asset.url)
                    try Task.checkCancellation()
                    if let segment = asset.segment.flatMap({ model.segment($0.id) }) {
                        media.start = min(segment.start, media.duration); media.end = min(segment.end, media.duration)
                        media.loops = true; media.seek(media.start)
                    } else if let draft = model.clipDrafts[asset.id], draft.end <= media.duration, draft.end > draft.start {
                        media.start = draft.start; media.end = draft.end; media.seek(draft.start)
                    }
                } catch { if !Task.isCancelled { model.status = "预览读取失败：\(error.localizedDescription)" } }
            }
            .onDisappear { saveDraft(); media.clear() }
            .onChange(of: remember) { _, value in mode = value ? (ClipSaveMode(rawValue: preferredMode) ?? .segment) : .segment }
    }

    // Whole video: trim, then mark a segment (default) or save a file.
    @ViewBuilder private func wholeControls(_ asset: LibraryAsset) -> some View {
        HStack(spacing: 8) {
            if let parent, !parent.allSegments.isEmpty {
                Button { model.showSegments(of: parent.id) } label: {
                    Label("\(parent.allSegments.count) 个片段", systemImage: "square.stack")
                }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary).help("在网格中列出这条视频的全部片段")
            }
            Spacer()
            if media.dirty, media.url != nil {
                Menu {
                    ForEach(ClipSaveMode.allCases, id: \.self) { item in
                        Button { chooseMode(item) } label: {
                            if item == mode { Label(item.menuTitle, systemImage: "checkmark") } else { Text(item.menuTitle) }
                        }
                    }
                    Divider()
                    Toggle("记住选择", isOn: Binding(get: { remember }, set: { value in
                        if value { preferredMode = mode.rawValue }; remember = value
                    }))
                } label: { Text("方式") }.fixedSize()
                Button(mode.rawValue) { save(asset) }.buttonStyle(.borderedProminent)
                    .help(mode.help)
            } else if media.url != nil {
                Text("拖动两端把手选取一段").font(.caption).foregroundStyle(.tertiary)
            }
        }.frame(height: 30)
    }

    // Segment: rename, adjust range, get the 剪映 file, or delete.
    @ViewBuilder private func segmentControls(_ segment: Segment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { model.openParent(of: segment.id) } label: { Label("整条视频", systemImage: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(VideotagPalette.accent).help("回到原视频")
                Spacer()
                Text("片段 · " + Segment.shortDuration(segment.duration)).font(.caption.weight(.medium))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(VideotagPalette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
            }
            TextField("片段名称（可选，例如：拍嗝特写）", text: $labelDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.renameSegment(segment.id, label: labelDraft) }
                .onChange(of: segment.id) { _, _ in labelDraft = model.segment(segment.id)?.label ?? "" }
            HStack(spacing: 8) {
                if rangeChanged {
                    Button("更新片段范围") { model.updateSegmentRange(segment.id, start: media.start, end: media.end) }.buttonStyle(.borderedProminent)
                    Button("还原") { media.start = segment.start; media.end = segment.end; media.seek(segment.start) }
                } else {
                    segmentFileButton(segment)
                }
                Spacer()
                Button(role: .destructive) { model.deleteSegments([segment.id]) } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("删除片段（原视频和已生成的文件都保留）")
            }.frame(height: 28)
        }
        .onDisappear { if labelDraft != (segment.label ?? "") { model.renameSegment(segment.id, label: labelDraft) } }
    }
    @ViewBuilder private func segmentFileButton(_ segment: Segment) -> some View {
        if model.segmentPreparing.contains(segment.id) {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在准备剪映文件…").font(.caption).foregroundStyle(.secondary) }
        } else if model.readySegmentFile(segment.id) != nil {
            Button { model.revealSegmentFile(segment.id) } label: { Label("剪映文件已就绪", systemImage: "checkmark.circle") }
                .buttonStyle(.plain).font(.caption).foregroundStyle(VideotagPalette.accent).help("可以直接从网格拖进剪映；点此在 Finder 中显示")
        } else {
            Button { model.revealSegmentFile(segment.id) } label: { Label("生成剪映文件", systemImage: "square.and.arrow.down") }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func inheritedTags(_ segment: Segment, _ parent: MediaRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("原视频标签（片段会一起被搜到）").font(.caption).foregroundStyle(.secondary)
            if parent.tags.isEmpty { Text("原视频还没有标签").font(.caption).foregroundStyle(.tertiary) }
            else {
                FlowLayout(spacing: TagStyle.spacing) {
                    ForEach(parent.tags, id: \.self) { tag in TagChip(text: tag) { model.showTag(tag) }.opacity(0.75) }
                }
            }
        }
    }
    private func chooseMode(_ value: ClipSaveMode) {
        mode = value
        if remember { preferredMode = value.rawValue }
    }
    private func saveDraft() {
        if let id = loadedID, media.url != nil, model.segment(id) == nil {
            if media.dirty { model.clipDrafts[id] = ClipDraft(start: media.start, end: media.end) }
            else { model.clipDrafts.removeValue(forKey: id) }
        }
    }
    private func save(_ asset: LibraryAsset) {
        guard let record = model.record(asset.id) else { return }
        if remember { preferredMode = mode.rawValue }
        media.player.pause()
        let start = media.start, end = media.end
        switch mode {
        case .segment:
            model.markSegment(record, start: start, end: end)
        case .newVideo, .replace:
            if mode == .replace {
                let impact = model.trimImpact(record, start: start, end: end)
                if impact.shifted + impact.removed > 0 {
                    let alert = NSAlert()
                    alert.messageText = "这条视频有 \(impact.shifted + impact.removed) 个片段"
                    alert.informativeText = (impact.shifted > 0 ? "\(impact.shifted) 个会跟着剪切移到新的时间位置（超出部分裁掉）。" : "")
                        + (impact.removed > 0 ? "\(impact.removed) 个完全在保留范围之外，会被删除。" : "")
                        + "已经生成给剪映的片段文件不受影响。"
                    alert.addButton(withTitle: "继续修改"); alert.addButton(withTitle: "取消")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
            }
            saveDraft()
            model.saveClip(record, start: start, end: end, replace: mode == .replace, started: { media.clear() })
        }
    }
}

enum ClipSaveMode: String, CaseIterable {
    case segment = "标记为片段", newVideo = "保存为新视频", replace = "修改当前视频"
    var menuTitle: String { self == .segment ? "标记为片段（不生成文件）" : rawValue }
    var help: String {
        switch self {
        case .segment: return "只记下这一段的起止，不生成文件；可以单独打标签、搜索，拖进剪映时自动生成片段文件"
        case .newVideo: return "另存为一条新视频并收录，原视频不变"
        case .replace: return "用选中的这段替换原视频文件"
        }
    }
}

/// Light blocks for a video's segments, aligned with RangeTrack's frame strip.
struct SegmentStrip: View {
    let segments: [Segment]
    let duration: Double
    let current: String?
    let onSelect: (String) -> Void
    @State private var hovered: String?
    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 24)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.06)).frame(width: width, height: 4).offset(x: 12)
                ForEach(segments) { segment in
                    SegmentBlock(segment: segment, duration: duration, width: width, active: segment.id == current, hovered: $hovered, onSelect: onSelect)
                }
            }.frame(height: 14)
        }.frame(height: 14).accessibilityLabel("这条视频的片段")
    }
}

private struct SegmentBlock: View {
    let segment: Segment
    let duration: Double
    let width: CGFloat
    let active: Bool
    @Binding var hovered: String?
    let onSelect: (String) -> Void
    private var isHovered: Bool { hovered == segment.id }
    private var tip: String {
        let tags = segment.tags.isEmpty ? "" : " · #" + segment.tags.joined(separator: " #")
        return segment.title + " · " + segment.rangeText + tags
    }
    var body: some View {
        let span = max(0.01, duration)
        let x = CGFloat(segment.start / span) * width
        let w = max(6, CGFloat(segment.duration / span) * width)
        let fill: Color = active ? VideotagPalette.accent : VideotagPalette.accent.opacity(isHovered ? 0.6 : 0.32)
        RoundedRectangle(cornerRadius: 3).fill(fill)
            .frame(width: w, height: active || isHovered ? 12 : 9)
            .offset(x: 12 + x)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = segment.id } else if isHovered { hovered = nil }
            }
            .onTapGesture { if !active { onSelect(segment.id) } }
            .help(tip)
            .animation(TagStyle.reduceMotion ? nil : .easeOut(duration: TagStyle.hoverDuration), value: hovered)
    }
}

/// Wrapping row layout for SwiftUI chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing; line = max(line, size.height)
        }
        return CGSize(width: width, height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            x += size.width + spacing; line = max(line, size.height)
        }
    }
}

struct SortMenu: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        Menu {
            Picker("排序方式", selection: $model.sort.key) { ForEach(SortKey.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
            Picker("方向", selection: $model.sort.ascending) {
                Text(model.sort.key.ascendingLabel).tag(true)
                Text(model.sort.key.descendingLabel).tag(false)
            }.pickerStyle(.inline)
            if model.sort.key == .duration { Text("图片和未知时长排在最后").font(.caption) }
        } label: {
            Label(model.sort.key.rawValue, systemImage: model.sort.ascending ? "arrow.up" : "arrow.down").labelStyle(.titleAndIcon)
        }.menuStyle(.borderlessButton).fixedSize().help("排序：\(model.sort.key.rawValue) · \(model.sort.ascending ? model.sort.key.ascendingLabel : model.sort.key.descendingLabel)")
    }
}

struct FilterPanel: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("筛选").font(.headline); Spacer(); Button("清空") { let text = model.query.text; model.query = LibraryQuery(); model.query.text = text } }
            options("类型", values: ["全部", "视频", "图片", "片段"], selected: model.query.kind) { kind in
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
                        TextField("搜索文件名、标签或片段名", text: $model.query.text).textFieldStyle(.plain).focused($searchFocused)
                        Button { filterOpen.toggle() } label: {
                            Image(systemName: "line.3.horizontal.decrease").overlay(alignment: .topTrailing) {
                                if model.query.isActive { Circle().fill(VideotagPalette.accent).frame(width: 5, height: 5).offset(x: 3, y: -3) }
                            }
                        }.buttonStyle(.plain).help("筛选").popover(isPresented: $filterOpen) { FilterPanel(model: model) }
                    }.padding(10).frame(maxWidth: 350).background(Color.gray.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                    Spacer(minLength: 8)
                    SortMenu(model: model)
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
                if let result = model.clipSaveResult { ClipSaveResultBanner(model: model, result: result) }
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
                LibraryWindowToolbar(navigationOpen: $navOpen, previewOpen: $model.previewOpen, enabled: !model.mediaBusy)
            }
            .focusedSceneValue(\.libraryActions, (model.mediaBusy || collectOpen || model.tagEditRequest != nil) ? nil : LibraryActions(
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
            .sheet(item: $model.tagEditRequest) { request in TagEditSheet(model: model, request: request) }
            .alert("未能完成操作", isPresented: Binding(get: { model.error != nil && !collectOpen && model.tagEditRequest == nil }, set: { if !$0 { model.error = nil } })) { Button("好") { model.error = nil } } message: { Text(model.error ?? "") }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            navRow("全部素材", count: model.records.count, section: .all)
            navRow("待打标签", count: model.untaggedCount, section: .untagged)
            HStack { Text("标签").font(.caption).foregroundStyle(.secondary); Spacer(); Button { createTagOpen = true } label: { Image(systemName: "plus") }.buttonStyle(.plain) }
                .padding(.top, 18)
                .popover(isPresented: $createTagOpen) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("新标签").font(.headline)
                        TagInput(text: $newTag, suggestions: model.tagPaths, recent: model.recentTagPaths) { tag in
                            guard model.createTag(tag) else { return false }
                            createTagOpen = false
                            return true
                        }.frame(width: 270)
                    }.padding(18)
                }
            SidebarTagTree(model: model)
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
