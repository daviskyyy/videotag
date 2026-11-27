import SwiftUI

private enum SidebarMotion {
    static let standard = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.18)
    static let fast = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.12)
}

struct SidebarTagTree: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.visibleTagRows) { node in
                        SidebarTagRow(node: node, expanded: model.expandedTagPaths.contains(node.path), selected: model.query.tags.contains(node.path) || model.section == .tag(node.path),
                                      select: { model.toggleQueryTag(node.path) }, toggle: { model.toggleTagExpansion(node.path) }, remove: { model.deleteTag(node.path) }, edit: { model.beginTagEdit(node.path, scope: .library) }, canEdit: model.canEditTags)
                            .id(node.path)
                            .transition(.opacity)
                    }
                }.frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : SidebarMotion.standard, value: model.expandedTagPaths)
            }
            .onChange(of: model.sidebarReveal) { _, request in
                guard let request else { return }
                if reduceMotion { proxy.scrollTo(request.path, anchor: .center) }
                else { withAnimation(SidebarMotion.standard) { proxy.scrollTo(request.path, anchor: .center) } }
            }
            .onAppear {
                if let request = model.sidebarReveal, model.visibleTagRows.contains(where: { $0.path == request.path }) {
                    proxy.scrollTo(request.path, anchor: .center)
                }
            }
        }
    }
}

private struct SidebarTagRow: View {
    let node: TagTreeNode
    let expanded: Bool
    let selected: Bool
    let select: () -> Void
    let toggle: () -> Void
    let remove: () -> Void
    let edit: () -> Void
    let canEdit: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Keep deep paths operable within the fixed sidebar width; the tooltip
    // and accessibility label always retain the complete hierarchy.
    private var indent: CGFloat { CGFloat(min(node.depth, 6)) * 10 }

    var body: some View {
        ZStack {
            // A full-width main button preserves clicks in the indentation
            // and trailing blank space. Triangle/menu buttons sit above it.
            Button(action: select) {
                HStack(spacing: 5) {
                    Image(systemName: "number").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text(node.title).font(.system(size: 14)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 2)
                    Text("\(node.count)").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                }.foregroundStyle(selected ? Color.primary : Color.secondary)
                    .padding(.leading, indent + 24).padding(.trailing, 25)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
                    .contentShape(Rectangle())
            }.buttonStyle(SidebarPressStyle())
                .accessibilityLabel("标签 \(node.path)，\(node.count) 项素材")
                .accessibilityAddTraits(selected ? .isSelected : [])

            HStack(spacing: 0) {
                Spacer().frame(width: indent).allowsHitTesting(false)
                if node.hasChildren {
                    Button(action: toggle) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : SidebarMotion.standard, value: expanded)
                            .frame(width: 18, height: 28).contentShape(Rectangle())
                    }.buttonStyle(SidebarPressStyle())
                        .help((expanded ? "收起" : "展开") + node.path)
                        .accessibilityLabel((expanded ? "收起标签 " : "展开标签 ") + node.path)
                        .accessibilityValue(expanded ? "已展开" : "已收起")
                }
                Spacer().allowsHitTesting(false)
                Menu {
                    Button("重命名或移动…", action: edit).disabled(!canEdit)
                    Divider()
                    Button("删除标签…", action: remove)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).frame(width: 18, height: 28)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .opacity(hovered || selected ? 1 : 0)
                    .allowsHitTesting(hovered || selected)
                    .accessibilityHidden(!hovered && !selected)
                    .help("标签操作").accessibilityLabel("\(node.path) 的标签操作")
            }.padding(.horizontal, 4).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(selected ? 0.075 : hovered ? 0.04 : 0)))
            .animation(reduceMotion ? nil : SidebarMotion.standard, value: hovered)
            .animation(reduceMotion ? nil : SidebarMotion.standard, value: selected)
            .onHover { hovered = $0 }.help(node.path)
            .contextMenu {
                Button("重命名或移动…", action: edit).disabled(!canEdit)
                Divider()
                Button("删除标签…", action: remove)
            }
    }
}

private struct SidebarPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : SidebarMotion.fast, value: configuration.isPressed)
    }
}
