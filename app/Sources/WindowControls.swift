import SwiftUI

// Use one ordered toolbar region with a flexible space, rather than relying
// on the system's grouping of navigation and primary-action placements.
struct LibraryWindowToolbar: ToolbarContent {
    @ObservedObject var model: LibraryModel
    @Binding var navigationOpen: Bool
    @Binding var previewOpen: Bool
    let enabled: Bool

    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(id: "library.navigation", placement: .automatic) {
                navigationButton
            }.sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .automatic)
            ToolbarItem(id: "library.activity", placement: .automatic) {
                ActivityButton(model: model)
            }.sharedBackgroundVisibility(.hidden)
            ToolbarItem(id: "library.preview", placement: .automatic) {
                previewButton
            }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItemGroup(placement: .automatic) {
                navigationButton
                Spacer()
                ActivityButton(model: model)
                previewButton
            }
        }
    }

    private var navigationButton: some View {
        WindowSidebarButton(symbol: "sidebar.left", label: navigationOpen ? "收起左侧导航" : "展开左侧导航", enabled: enabled) {
            navigationOpen.toggle()
        }
    }

    private var previewButton: some View {
        WindowSidebarButton(symbol: "sidebar.right", label: previewOpen ? "收起预览" : "展开预览", enabled: enabled) {
            previewOpen.toggle()
        }
    }
}

private struct WindowSidebarButton: View {
    let symbol: String
    let label: String
    let enabled: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(enabled ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.45))
                .frame(width: 30, height: 28)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovered && enabled ? Color(white: 0.88) : Color.clear)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}
