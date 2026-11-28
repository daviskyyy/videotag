import SwiftUI
import AppKit

// Scope commands to the active library window, never another window's model.
struct LibraryActions {
    var canCollect: Bool
    var collect: () -> Void
    var collectFiles: () -> Void
    var search: () -> Void
    var toggleNavigation: () -> Void
    var togglePreview: () -> Void
    var refresh: () -> Void
    var backup: () -> Void
    var restore: () -> Void
    var undoTitle: String?
    var undo: () -> Void
}
private struct LibraryActionsKey: FocusedValueKey { typealias Value = LibraryActions }
extension FocusedValues {
    var libraryActions: LibraryActions? {
        get { self[LibraryActionsKey.self] }
        set { self[LibraryActionsKey.self] = newValue }
    }
}

enum AppIdentity {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }
    static var versionLabel: String { "版本 \(version)（\(build)）" }
    static let dataURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Videotag", isDirectory: true)
    static func copySupportInfo() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Videotag \(versionLabel)\n\(ProcessInfo.processInfo.operatingSystemVersionString)\nApple Silicon\n请描述操作步骤、预期结果和实际结果。", forType: .string)
    }
}

struct AppCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.libraryActions) private var actions
    var body: some Commands {
        CommandGroup(replacing: .appInfo) { Button("关于 Videotag") { openWindow(id: "about") } }
        CommandGroup(replacing: .newItem) {
            Button("收录素材…") { actions?.collect() }.keyboardShortcut("i").disabled(actions?.canCollect != true)
            Button("选择文件并收录…") { actions?.collectFiles() }.disabled(actions?.canCollect != true)
            Divider()
            Button("备份标签和索引…") { actions?.backup() }.disabled(actions == nil)
            Button("从备份恢复…") { actions?.restore() }.disabled(actions == nil)
        }
        // Text fields keep their own typing undo; elsewhere ⌘Z undoes the last library action.
        CommandGroup(replacing: .undoRedo) {
            Button(actions?.undoTitle.map { "撤销" + $0 } ?? "撤销") {
                if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
                else { actions?.undo() }
            }.keyboardShortcut("z")
            Button("重做") { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .textEditing) {
            Button("搜索素材") { actions?.search() }.keyboardShortcut("f").disabled(actions == nil)
        }
        CommandMenu("素材库") {
            Button("刷新素材状态") { actions?.refresh() }.keyboardShortcut("r").disabled(actions == nil)
        }
        CommandGroup(after: .sidebar) {
            Button("切换左侧导航") { actions?.toggleNavigation() }.keyboardShortcut("s", modifiers: [.command, .control]).disabled(actions == nil)
            Button("切换右侧预览") { actions?.togglePreview() }.keyboardShortcut("p", modifiers: [.command, .control]).disabled(actions == nil)
        }
        CommandGroup(replacing: .help) { Button("Videotag 使用帮助") { openWindow(id: "help") } }
    }
}

struct AboutView: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 100, height: 100)
            Text("Videotag").font(.largeTitle.weight(.semibold))
            Text(AppIdentity.versionLabel).foregroundStyle(.secondary).textSelection(.enabled)
            Text("用标签整理本地素材，找到值得再次使用的画面。")
                .multilineTextAlignment(.center)
            Text("收录原文件位置 · 多级标签 · 轻量截取 · 多选拖出").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("使用帮助") { openWindow(id: "help") }
                Button("复制反馈信息") { AppIdentity.copySupportInfo() }
            }
            Text("开发预览版 · 本机临时签名").font(.caption).foregroundStyle(.secondary)
        }.padding(30).frame(width: 420).tint(VideotagPalette.accent).preferredColorScheme(.light)
    }
}

struct AppSettingsView: View {
    @AppStorage("videotag.rememberSaveMode") private var remember = false
    @AppStorage("videotag.saveMode") private var mode = ClipSaveMode.segment.rawValue
    @AppStorage(LibraryModel.segmentDirectoryKey) private var segmentDirectory = ""
    private var defaultMode: Binding<String> {
        Binding(get: { remember ? mode : "每次选择" }, set: { value in
            if value == "每次选择" { remember = false; mode = ClipSaveMode.segment.rawValue }
            else { mode = value; remember = true }
        })
    }
    private var segmentFolder: URL { segmentDirectory.isEmpty ? LibraryModel.defaultSegmentRoot : URL(fileURLWithPath: segmentDirectory, isDirectory: true) }
    var body: some View {
        Form {
            Section("截取保存") {
                Picker("默认保存方式", selection: defaultMode) {
                    Text("每次选择").tag("每次选择")
                    ForEach(ClipSaveMode.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }
                Text(remember ? (ClipSaveMode(rawValue: mode) ?? .segment).help : "默认「标记为片段」：只记下起止，不生成文件。也可在预览里改用另外两种方式。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("剪映片段文件") {
                LabeledContent("片段目录") { Text(segmentFolder.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                HStack {
                    Button("更改位置…") {
                        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
                        panel.message = "选择片段文件的长期存放位置，例如外接硬盘。已生成的文件不会被移动。"
                        if panel.runModal() == .OK, let url = panel.url { segmentDirectory = url.path }
                    }
                    if !segmentDirectory.isEmpty { Button("恢复默认") { segmentDirectory = "" } }
                    Spacer()
                    Button("在 Finder 中打开") {
                        try? FileManager.default.createDirectory(at: segmentFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([segmentFolder])
                    }
                }
                Text("剪映按路径引用导入的文件，所以片段文件会一直保留，不会自动清理。确认剪映工程不再使用后，可以自己在 Finder 里删除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("本地数据") {
                LabeledContent("标签与索引") { Text("保存在这台 Mac 上") }
                Text(AppIdentity.dataURL.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Button("在 Finder 中显示数据文件夹") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: AppIdentity.dataURL.path) }
                Text("每天第一次打开时自动备份标签和索引（保留最近 7 份，在数据文件夹的 Backups 里）。手动备份和恢复在「文件」菜单。备份不包含原视频和图片。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).padding(12).frame(width: 540, height: 500)
            .tint(VideotagPalette.accent).preferredColorScheme(.light)
    }
}

struct AppHelpView: View {
    @State private var copied = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Videotag 使用帮助").font(.title2.weight(.semibold))
                Text("收录 → 打标签 → 搜索 → 截取或拖出").font(.headline)
                Text("点击「＋ 收录素材」，选择文件夹或扫描这台 Mac。导入在后台进行，不打断你当前的搜索；进度在右上角的「活动」里，可以随时停止。完成后会弹出提示，可直接查看或撤销这批；左侧「最近导入」里也能随时查看或撤销某一批。单个文件可从「文件 → 选择文件并收录」添加。仅记录原文件位置。")
                Text("先输入 # 选择或新建标签，多级路径如「#喂奶/冲奶」，父标签包含子标签。左侧三角只展开或收起，点击标签名称会往顶部查询栏里追加标签条件（再点一次移除），不会清空已输入的关键词。顶部查询栏把关键词、#标签、横竖屏、时长、类型和状态合为一条，支持空格分隔多词匹配；有搜索条件时自动按相关度排序，无条件时最新收录在前。点查询栏里的星标可存为「收藏的搜索」，放在左侧随时一键打开。")
                Text("左侧标签的「··· → 重命名或移动」修改整个标签及子层级，输入新的完整路径可移动位置；同名目标需要确认合并。右侧标签的「··· → 编辑所选素材的标签」只替换带有此标签的已选素材关联。选择候选只预览，点击保存才生效，取消不改数据。")
                Text("视频悬停显示中央播放按钮，点击可在缩略图里播放；右侧预览也使用中央播放控制。同一时间只播放一条。")
                Text("片段").font(.headline)
                Text("拖动预览轨道两端选一段，点「标记为片段」：只记下起止，不生成文件。片段可以单独打标签、起名字；轨道下方的浅绿色块就是已有片段，点一下切换。搜索或点标签时，片段自己的标签命中才会单独出现；筛选「类型 → 片段」可列出全部片段。选中片段会在后台生成剪映可用的文件，之后直接拖进剪映即可。")
                Text("视频截取").font(.headline)
                Text("点击或拖动轨道中间查看对应时间的画面，不改变截取范围。拖动预览下方轨道的两端，再点击明确标注方式的保存按钮。另存生成新条目并继承标签；修改当前视频会在验证成功后替换原文件，不保留裁前副本。退出应用不保留未保存的截取范围。")
                Text("移出与撤销").font(.headline)
                Text("选中后底部会浮出操作条，移出在「⋯」里，也可以右键或按 ⌘⌫。原文件始终保留。操作后提示条里有「撤销」，也可以按 ⌘Z；更早的移出在右上角「活动 → 最近移出」里逐条恢复。删除标签、删除片段、批量改标签同样可以 ⌘Z 撤销。")
                Text("数据和备份").font(.headline)
                Text("标签与索引独立保存。使用「素材库 → 备份标签和索引」创建备份，原媒体需另行备份。失联文件可在预览中重新关联。")
                Text("拖动预览轨道两端，或按 I / O 设入点和出点，按回车即可标记为片段，并自动聚焦标签输入。改片段范围松手即自动保存，按 ⌘Z 可撤销。多选时右侧检查器切换为「批量编辑」，标签区分为「全部都有」与「部分有」，可一键补全到全部。")
                Text("常用快捷键").font(.headline)
                ForEach(["空格　播放 / 暂停预览视频", "← / →　逐帧微调（预览焦点时）", "J / K / L　倒放、暂停、快进", "I / O　设片段入点、出点", "回车　标记为片段并自动聚焦打标签", "#　打开检查器并聚焦标签输入", "⌘I　收录素材", "⌘F　查询栏", "⌘Z　撤销上一步操作", "⌘R　刷新素材状态", "⌃⌘S　切换左侧导航", "⌃⌘P　切换右侧预览", "⌘,　设置"], id: \.self) { Text($0) }
                Divider()
                Text("问题反馈").font(.headline)
                Text("复制版本与系统信息，再补充操作步骤和遇到的问题。反馈信息不包含素材路径、标签或数据库。")
                HStack {
                    Button(copied ? "已复制反馈信息" : "复制反馈信息") { AppIdentity.copySupportInfo(); copied = true }
                    Link("GitHub 问题反馈", destination: URL(string: "https://github.com/daviskyyy/videotag/issues")!)
                }
                Text("仓库为私有，GitHub 入口需要有访问权限的账号。也可以将反馈信息直接发给开发协作对话。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: 580, height: 630).tint(VideotagPalette.accent).preferredColorScheme(.light)
    }
}
