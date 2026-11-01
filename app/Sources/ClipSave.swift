import SwiftUI
import AppKit

struct AssetRevealRequest: Equatable {
    let token = UUID()
    let assetID: String
}

struct ClipSaveResult {
    let url: URL
    let sourceID: String
    var tags: [String]
    let replacing: Bool
    let info: MediaInfo
    var indexed = false
    var recordID: String?
    var problem: String?
    var needsRetry: Bool { problem != nil }

    init(url: URL, sourceID: String, tags: [String], replacing: Bool, info: MediaInfo) {
        self.url = url; self.sourceID = sourceID; self.tags = tags
        self.replacing = replacing; self.info = info; indexed = replacing
    }
}

struct ClipSaveResultBanner: View {
    @ObservedObject var model: LibraryModel
    let result: ClipSaveResult
    private var hidden: Bool {
        guard let id = result.recordID else { return false }
        return !model.assets.contains { $0.id == id }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(result.replacing ? "当前视频已保存" : result.indexed ? "新视频已保存并收录" : "新视频已保存，尚未收录")
                .font(.callout.weight(.semibold))
            Text(result.url.lastPathComponent).font(.caption).lineLimit(2).textSelection(.enabled).help(result.url.path)
            if hidden { Text("当前筛选未显示此视频，点击查看会切换到全部素材并清空搜索和筛选。").font(.caption).foregroundStyle(.secondary) }
            if let problem = result.problem {
                Text((result.indexed ? "素材信息更新未完成：" : "收录失败：") + problem)
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                if result.needsRetry {
                    Button(result.indexed ? "重试更新" : "重试收录") { Task { await model.retryClipIndex() } }
                }
                if result.recordID != nil {
                    Button(result.replacing ? "查看视频" : "查看新视频") { model.showClipSaveResult() }
                }
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
                Spacer(minLength: 0)
                Button { model.clipSaveResult = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("关闭保存结果提示").accessibilityLabel("关闭保存结果提示")
            }.font(.caption)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(VideotagPalette.soft, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 18).padding(.vertical, 6)
    }
}
