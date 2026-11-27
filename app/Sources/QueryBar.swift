import SwiftUI
import AppKit

// R2 查询栏：搜索与筛选合成一条（关键词、#标签、方向、时长、类型、状态都可见可删），
// 多词分开匹配（与 agent 一致），点左栏标签往查询栏追加条件，支持收藏的搜索和相关度排序。

struct SavedSearch: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var query: LibraryQuery
    var createdAt: Date

    init(id: UUID = UUID(), name: String, query: LibraryQuery, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.query = query; self.createdAt = createdAt
    }

    static func defaultName(for query: LibraryQuery) -> String {
        var parts: [String] = []
        if let orientation = query.orientation { parts.append(orientation.rawValue) }
        if query.kind != "全部" { parts.append(query.kind) }
        if let limit = query.maximumDuration { parts.append("≤" + Segment.shortDuration(limit)) }
        if query.availability != "全部" { parts.append(query.availability) }
        if !query.tags.isEmpty {
            let prefix = query.combination == .exclude ? "排除 " : ""
            parts.append(prefix + query.tags.prefix(2).map { "#" + ($0.split(separator: "/").last.map(String.init) ?? $0) }.joined(separator: " "))
            if query.tags.count > 2 { parts[parts.count - 1] += "…" }
        }
        let words = query.tokens
        if !words.isEmpty { parts.append(words.joined(separator: " ")) }
        return parts.isEmpty ? "自定义搜索" : parts.joined(separator: " · ")
    }
}

/// Local preference store for saved searches (not part of SQLite schema).
final class SavedSearchStore {
    private static let key = "videotag.savedSearches"
    private let defaults: UserDefaults?
    private(set) var items: [SavedSearch]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([SavedSearch].self, from: data) {
            items = decoded
        } else {
            items = []
        }
    }

    func save(_ list: [SavedSearch]) {
        items = list
        if let data = try? JSONEncoder().encode(list) { defaults?.set(data, forKey: Self.key) }
    }

    func remap(_ plan: TagChangePlan) {
        var changed = false
        var next = items
        for index in next.indices {
            let mapped = plan.remapped(next[index].query.tags)
            if mapped != next[index].query.tags {
                next[index].query.tags = mapped
                changed = true
            }
        }
        if changed { save(next) }
    }
}

@MainActor
extension LibraryModel {
    var totalSegmentCount: Int { records.reduce(0) { $0 + $1.allSegments.count } }

    /// Whether current search/filters are active (including legacy .tag section).
    var hasActiveSearch: Bool {
        if case .tag = section { return true }
        return query.hasConditions
    }

    /// Automatic relevance sorting when search/filter conditions are active and
    /// the user has not explicitly picked another sort key; newest collected first otherwise.
    var effectiveSort: LibrarySort {
        if hasActiveSearch && !hasExplicitSort { return LibrarySort(key: .relevance, ascending: false) }
        if sort.key == .relevance && !hasActiveSearch { return LibrarySort(key: .collected, ascending: false) }
        return sort
    }

    /// Sidebar tag click: add or remove the tag in the unified query bar without clearing text or other filters.
    func toggleQueryTag(_ tag: String) {
        guard tagTree.nodes[tag] != nil else { return }
        if case .tag(let existing) = section {
            section = .all
            if !query.tags.contains(existing) { query.tags.append(existing) }
        } else if section == .untagged {
            section = .all
        }
        if query.tags.contains(tag) {
            query.tags.removeAll { $0 == tag }
        } else {
            query.tags.append(tag)
        }
    }

    /// Card/preview tag click: add tag to query bar and reveal it in the sidebar.
    func filterByTag(_ tag: String, revealInSidebar: Bool = true) {
        guard tagTree.nodes[tag] != nil else { return }
        if revealInSidebar {
            tagExpansion.reveal(tag, in: tagTree)
            refreshVisibleTags()
            sidebarReveal = TagRevealRequest(path: tag)
        }
        if case .tag(let existing) = section {
            section = .all
            if !query.tags.contains(existing) { query.tags.append(existing) }
        } else if section == .untagged {
            section = .all
        }
        if !query.tags.contains(tag) { query.tags.append(tag) }
    }

    func clearQuery() {
        query = LibraryQuery()
        if case .tag = section { section = .all }
    }

    var activeSavedSearch: SavedSearch? {
        guard section == .all, query.hasConditions else { return nil }
        return savedSearches.first { $0.query == query }
    }

    @discardableResult
    func saveCurrentSearch(name: String) -> SavedSearch? {
        guard query.hasConditions else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? SavedSearch.defaultName(for: query) : trimmed
        let item = SavedSearch(name: title, query: query)
        var next = savedSearches
        next.insert(item, at: 0)
        savedSearchStore.save(next)
        savedSearches = next
        showToast(Toast(message: "已收藏搜索「\(title)」", style: .success))
        return item
    }

    func applySavedSearch(_ saved: SavedSearch) {
        section = .all
        query = saved.query
    }

    func renameSavedSearch(_ id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = savedSearches.firstIndex(where: { $0.id == id }) else { return }
        var next = savedSearches
        next[index].name = trimmed
        savedSearchStore.save(next)
        savedSearches = next
    }

    func deleteSavedSearch(_ id: UUID) {
        guard let index = savedSearches.firstIndex(where: { $0.id == id }) else { return }
        let removed = savedSearches[index]
        var next = savedSearches
        next.remove(at: index)
        savedSearchStore.save(next)
        savedSearches = next
        notify("已删除收藏「\(removed.name)」", undoTitle: "删除收藏搜索") { [weak self] in
            guard let self else { return }
            var restored = self.savedSearches
            let pos = min(index, restored.count)
            restored.insert(removed, at: pos)
            self.savedSearchStore.save(restored)
            self.savedSearches = restored
        }
    }
}

// MARK: - Unified Query Bar View

struct QueryBarView: View {
    @ObservedObject var model: LibraryModel
    var searchFocused: FocusState<Bool>.Binding
    @State private var filterOpen = false
    @State private var saveOpen = false
    @State private var saveName = ""
    @State private var tagSuggestionsOpen = false
    @State private var selectedSuggestion = 0

    /// Detect trailing `#query` in the text box so typing `#卧室` offers instant tag completion.
    private var trailingHashQuery: (prefix: String, hashToken: String)? {
        let raw = model.query.text
        guard let range = raw.range(of: "#", options: .backwards) else { return nil }
        // Only trigger when # is at the start or immediately after whitespace.
        if range.lowerBound > raw.startIndex {
            let before = raw[raw.index(before: range.lowerBound)]
            guard before.isWhitespace else { return nil }
        }
        let token = String(raw[range.lowerBound...])
        guard !token.contains(where: { $0.isWhitespace }) else { return nil }
        let prefix = String(raw[..<range.lowerBound])
        return (prefix, token)
    }

    private var tagCandidates: [TagCandidate] {
        guard let (_, token) = trailingHashQuery else { return [] }
        return TagCompletion.candidates(
            text: token,
            available: model.tagPaths,
            recent: model.recentTagPaths,
            excluded: Set(model.query.tags),
            allowsCreation: false
        )
    }

    private var hasAnyChip: Bool {
        model.query.isActive || { if case .tag = model.section { return true }; return false }()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
                if case .tag(let path) = model.section {
                    queryChip("# " + path, accent: true) { model.section = .all }
                }
                if !model.query.tags.isEmpty, model.query.tags.count > 1 || model.query.combination != .all {
                    Menu {
                        ForEach(TagCombination.allCases, id: \.self) { mode in
                            Button {
                                model.query.combination = mode
                            } label: {
                                if model.query.combination == mode { Label(mode.rawValue, systemImage: "checkmark") }
                                else { Text(mode.rawValue) }
                            }
                        }
                    } label: {
                        Text(model.query.combination.rawValue)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    }.menuStyle(.borderlessButton).fixedSize().help("切换多标签匹配方式")
                }
                ForEach(model.query.tags, id: \.self) { tag in
                    let prefix = model.query.combination == .exclude ? "排除 # " : "# "
                    queryChip(prefix + tag, accent: model.query.combination != .exclude, destructive: model.query.combination == .exclude) {
                        model.query.tags.removeAll { $0 == tag }
                    }
                }
                if let orientation = model.query.orientation {
                    queryChip(orientation.rawValue, symbol: orientation.symbol) { model.query.orientation = nil }
                }
                if model.query.kind != "全部" {
                    queryChip(model.query.kind) { model.query.kind = "全部" }
                }
                if let limit = model.query.maximumDuration {
                    queryChip("≤ " + Segment.shortDuration(limit)) { model.query.maximumDuration = nil }
                }
                if model.query.availability != "全部" {
                    queryChip(model.query.availability) { model.query.availability = "全部" }
                }
                TextField(hasAnyChip ? "继续输入关键词或 #标签…" : "搜索关键词（空格分隔多词）或输入 # 选标签", text: $model.query.text)
                    .textFieldStyle(.plain)
                    .focused(searchFocused)
                    .frame(minWidth: 150, maxWidth: .infinity)
                    .onSubmit { commitTagSuggestionIfNeeded() }
                    .onKeyPress(.downArrow) {
                        guard !tagCandidates.isEmpty else { return .ignored }
                        selectedSuggestion = min(selectedSuggestion + 1, tagCandidates.count - 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard !tagCandidates.isEmpty else { return .ignored }
                        selectedSuggestion = max(selectedSuggestion - 1, 0)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        if tagSuggestionsOpen { tagSuggestionsOpen = false; return .handled }
                        return .ignored
                    }
                    .onChange(of: model.query.text) { _, _ in
                        selectedSuggestion = 0
                        tagSuggestionsOpen = !tagCandidates.isEmpty
                    }
                    .popover(isPresented: $tagSuggestionsOpen, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(tagCandidates.prefix(10).enumerated()), id: \.element.path) { index, candidate in
                                Button {
                                    applyTagCandidate(candidate.path)
                                } label: {
                                    HStack {
                                        Text("# " + candidate.path).lineLimit(1)
                                        Spacer()
                                        Text("\(model.count(tag: candidate.path))").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(index == selectedSuggestion ? VideotagPalette.soft : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }.padding(6).frame(minWidth: 220, maxWidth: 320)
                    }
            }
            if model.hasActiveSearch {
                Button {
                    if let existing = model.activeSavedSearch {
                        model.deleteSavedSearch(existing.id)
                    } else {
                        saveName = SavedSearch.defaultName(for: model.query)
                        saveOpen = true
                    }
                } label: {
                    Image(systemName: model.activeSavedSearch != nil ? "star.fill" : "star")
                        .foregroundStyle(model.activeSavedSearch != nil ? Color.orange : Color.secondary)
                }.buttonStyle(.plain).help(model.activeSavedSearch != nil ? "取消收藏此搜索" : "收藏当前搜索")
                    .popover(isPresented: $saveOpen, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("收藏搜索").font(.headline)
                            TextField("搜索名称", text: $saveName).textFieldStyle(.roundedBorder)
                                .onSubmit { saveAndClose() }
                            HStack {
                                Spacer()
                                Button("取消") { saveOpen = false }
                                Button("保存") { saveAndClose() }.buttonStyle(.borderedProminent)
                            }
                        }.padding(16).frame(width: 260)
                    }
                Button { model.clearQuery() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("清空全部搜索和筛选条件")
            }
            Button { filterOpen.toggle() } label: {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(model.query.isActive ? VideotagPalette.accent : Color.secondary)
            }.buttonStyle(.plain).help("添加筛选条件")
                .popover(isPresented: $filterOpen, arrowEdge: .bottom) { QueryFilterPopover(model: model) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.gray.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(searchFocused.wrappedValue ? VideotagPalette.accent.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func queryChip(_ title: String, symbol: String? = nil, accent: Bool = false, destructive: Bool = false, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 14, height: 14).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("移除条件 \(title)")
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .foregroundStyle(destructive ? Color.red : accent ? VideotagPalette.hover : Color.primary)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(destructive ? Color.red.opacity(0.10) : accent ? VideotagPalette.accent.opacity(0.16) : Color.primary.opacity(0.08))
        )
    }

    private func commitTagSuggestionIfNeeded() {
        let items = tagCandidates
        guard tagSuggestionsOpen, items.indices.contains(selectedSuggestion) else { return }
        applyTagCandidate(items[selectedSuggestion].path)
    }

    private func applyTagCandidate(_ path: String) {
        guard let (prefix, _) = trailingHashQuery else { return }
        model.query.text = prefix.trimmingCharacters(in: .whitespaces)
        if !model.query.tags.contains(path) { model.query.tags.append(path) }
        tagSuggestionsOpen = false
    }

    private func saveAndClose() {
        model.saveCurrentSearch(name: saveName)
        saveOpen = false
    }
}

struct QueryFilterPopover: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("筛选条件").font(.headline)
                Spacer()
                if model.query.isActive {
                    Button("清空筛选") {
                        let text = model.query.text
                        model.query = LibraryQuery()
                        model.query.text = text
                    }.buttonStyle(.plain).font(.caption).foregroundStyle(VideotagPalette.accent)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("画面方向").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    optionButton("不限", active: model.query.orientation == nil) { model.query.orientation = nil }
                    ForEach(MediaOrientation.allCases, id: \.self) { item in
                        optionButton(item.rawValue, active: model.query.orientation == item) {
                            model.query.orientation = model.query.orientation == item ? nil : item
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("类型").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(["全部", "视频", "图片", "片段"], id: \.self) { kind in
                        optionButton(kind, active: model.query.kind == kind) {
                            model.query.kind = kind
                            if kind == "图片" { model.query.maximumDuration = nil }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("时长上限").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach([("不限", nil as Double?), ("15秒", 15), ("30秒", 30), ("1分", 60), ("3分", 180)], id: \.0) { label, value in
                        optionButton(label, active: model.query.maximumDuration == value) { model.query.maximumDuration = value }
                    }
                }.disabled(model.query.kind == "图片")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("文件状态").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(["全部", "可用", "离线", "失联"], id: \.self) { value in
                        optionButton(value, active: model.query.availability == value) { model.query.availability = value }
                    }
                }
            }
            if !model.tagPaths.isEmpty {
                Divider()
                HStack {
                    Text("标签").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $model.query.combination) {
                        ForEach(TagCombination.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 185)
                }
                ScrollView {
                    FlowLayout(spacing: 5) {
                        ForEach(model.tagPaths, id: \.self) { tag in
                            TagChip(text: tag, selected: model.query.tags.contains(tag)) {
                                model.toggleQueryTag(tag)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 150)
            }
        }.padding(16).frame(width: 330)
    }

    private func optionButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(active ? VideotagPalette.accent : .gray)
    }
}

// MARK: - Sidebar Saved Searches

struct SavedSearchesSection: View {
    @ObservedObject var model: LibraryModel
    @State private var renaming: SavedSearch?
    @State private var renameDraft = ""

    var body: some View {
        if !model.savedSearches.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("收藏的搜索").font(.caption).foregroundStyle(.secondary).padding(.leading, 9).padding(.bottom, 2)
                ForEach(model.savedSearches) { item in
                    let selected = model.section == .all && model.query == item.query
                    Button { model.applySavedSearch(item) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(selected ? VideotagPalette.accent : Color.secondary.opacity(0.75))
                            Text(item.name).lineLimit(1).truncationMode(.tail)
                            Spacer()
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(selected ? VideotagPalette.soft : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .contextMenu {
                            Button("重命名…") { renameDraft = item.name; renaming = item }
                            Divider()
                            Button("删除收藏") { model.deleteSavedSearch(item.id) }
                        }
                }
            }
            .popover(item: $renaming) { item in
                VStack(alignment: .leading, spacing: 12) {
                    Text("重命名收藏的搜索").font(.headline)
                    TextField("名称", text: $renameDraft).textFieldStyle(.roundedBorder)
                        .onSubmit { model.renameSavedSearch(item.id, name: renameDraft); renaming = nil }
                    HStack {
                        Spacer()
                        Button("取消") { renaming = nil }
                        Button("保存") { model.renameSavedSearch(item.id, name: renameDraft); renaming = nil }.buttonStyle(.borderedProminent)
                    }
                }.padding(16).frame(width: 260)
            }
        }
    }
}
