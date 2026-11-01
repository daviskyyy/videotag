import SwiftUI
import AppKit

struct PreviewHeader: View {
    @ObservedObject var model: LibraryModel
    let asset: LibraryAsset?
    @State private var detailsOpen = false

    var body: some View {
        HStack(spacing: 7) {
            Text("预览").font(.headline).fixedSize()
            if let asset {
                Text(asset.url.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                PreviewHeaderButton(symbol: "exclamationmark.circle", label: "素材信息") { detailsOpen.toggle() }
                    .popover(isPresented: $detailsOpen) {
                        PreviewDetails(asset: asset, record: model.record(asset.id), availability: model.availability[asset.id] ?? .missing) {
                            guard let record = model.record(asset.id) else { return }
                            detailsOpen = false
                            DispatchQueue.main.async { model.relink(record) }
                        }
                    }
                PreviewHeaderButton(symbol: "folder", label: "在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([asset.url])
                }.disabled(model.availability[asset.id] != .available)
            } else {
                Spacer()
            }
        }.padding(16)
            .onChange(of: asset?.id) { _, _ in detailsOpen = false }
            .onChange(of: asset?.url) { _, _ in detailsOpen = false }
    }
}

private struct PreviewHeaderButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundStyle(enabled ? Color.secondary : Color.secondary.opacity(0.4))
                .frame(width: 24, height: 26)
                .background(RoundedRectangle(cornerRadius: 5).fill(hovered && enabled ? Color(white: 0.90) : .clear))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .help(label).accessibilityLabel(label)
    }
}

private struct PreviewDetails: View {
    let asset: LibraryAsset
    let record: MediaRecord?
    let availability: FileAvailability
    let relink: () -> Void
    private var dimensions: String {
        guard let width = record?.width, let height = record?.height,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return "尚未读取" }
        return "\(Int(width)) × \(Int(height))"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("素材信息").font(.headline)
            info("名称", asset.url.lastPathComponent)
            info("大小", record?.sourceSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "尚未读取")
            info("尺寸", dimensions)
            if asset.isVideo { info("时长", record?.duration.map { String(format: "%.2f 秒", $0) } ?? "尚未读取") }
            info("位置", asset.url.path)
            info("状态", availability.rawValue)
            if availability != .available, record != nil { Button("重新关联文件…", action: relink) }
        }.padding(18).frame(width: 340, alignment: .leading)
    }
    private func info(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
