import SwiftUI

struct TagEditSheet: View {
    @ObservedObject var model: LibraryModel
    let request: TagEditRequest
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var plan: TagChangePlan?
    @State private var mergeConfirmed = false
    @State private var failure = ""

    init(model: LibraryModel, request: TagEditRequest) {
        self.model = model; self.request = request
        _input = State(initialValue: "#" + request.source)
    }
    private var isGlobal: Bool { request.scope == .library }
    private var suggestions: [String] {
        model.tagPaths.filter { isGlobal ? !TagPath.includes(request.source, $0) : $0 != request.source }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isGlobal ? "重命名或移动标签" : "编辑所选素材的标签").font(.title2.weight(.semibold))
            Text(isGlobal ? "修改整个标签库中的此标签及其子层级。修改完整路径可移动层级。" : "只替换所选素材上此标签的关联，不重命名全局标签，也不改动其他素材或子标签。")
                .font(.callout).foregroundStyle(.secondary)
            Text("原标签：#" + request.source).font(.callout).textSelection(.enabled)
            TagInput(text: $input, suggestions: suggestions, recent: model.recentTagPaths) { target in
                do {
                    plan = try model.previewTagChange(request, target: target)
                    mergeConfirmed = false; failure = ""
                    return true
                } catch { plan = nil; failure = error.localizedDescription; return false }
            }
            if let plan {
                Text("修改为：#" + plan.target).font(.headline).textSelection(.enabled)
                if plan.isNoOp {
                    Text("新旧路径相同，无需保存。").font(.callout).foregroundStyle(.secondary)
                } else if isGlobal {
                    Text("将更新 \(plan.catalogMapping.count) 个标签路径、\(plan.affectedCount - plan.affectedSegmentCount) 项素材" + (plan.affectedSegmentCount > 0 ? "、\(plan.affectedSegmentCount) 个片段" : "") + "及 \(plan.removedTags.count) 项移出恢复记录。").font(.callout)
                    if plan.requiresMerge {
                        Text("目标中已有 \(plan.collisions.count) 个同名标签路径；保存后会合并关联并去重。").font(.callout).foregroundStyle(.orange)
                        Toggle("确认合并同名标签", isOn: $mergeConfirmed).toggleStyle(.checkbox)
                    }
                } else {
                    Text("实际替换 \(plan.affectedCount) 项带有原标签的素材；已含目标标签的关联会去重。").font(.callout)
                }
                if !input.isEmpty { Text("请先确认新的输入，再保存。").font(.caption).foregroundStyle(.secondary) }
            }
            if !failure.isEmpty { Text(failure).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Text("素材文件保持原名原位。选择候选只预览修改，点击保存才生效。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(plan?.requiresMerge == true ? "合并并保存" : "保存修改") {
                    guard let plan else { return }
                    do { try model.saveTagChange(plan, allowMerge: mergeConfirmed); dismiss() }
                    catch { failure = error.localizedDescription; self.plan = nil }
                }.buttonStyle(.borderedProminent)
                    .disabled(plan == nil || plan?.isNoOp == true || !input.isEmpty || !model.canEditTags || (plan?.requiresMerge == true && !mergeConfirmed))
            }
        }.padding(26).frame(width: 490).tint(VideotagPalette.accent).preferredColorScheme(.light)
    }
}

struct EditableAssetTagRow: View {
    @ObservedObject var model: LibraryModel
    let ids: Set<String>
    let tag: String
    var body: some View {
        HStack {
            TagChip(text: tag, onRemove: { model.changeTags(ids: ids, remove: [tag]) }) { model.filterByTag(tag) }
            Spacer(minLength: 4)
            Menu {
                Button("编辑所选素材的标签…") { model.beginTagEdit(tag, scope: .assets(ids)) }
                    .disabled(!model.canEditTags)
            } label: { Image(systemName: "ellipsis").frame(width: 20, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("只编辑所选素材的标签").accessibilityLabel("编辑标签 " + tag)
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
            .contextMenu {
                Button("编辑所选素材的标签…") { model.beginTagEdit(tag, scope: .assets(ids)) }.disabled(!model.canEditTags)
            }
    }
}
