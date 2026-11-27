import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct LibraryAsset: Identifiable, Sendable {
    let url: URL
    let isVideo: Bool
    var recordID: String? = nil
    /// Set for a segment card: `url` stays the parent's original file.
    var segment: SegmentRef? = nil
    var id: String { segment?.id ?? recordID ?? url.path }
    var isSegment: Bool { segment != nil }
}

enum MediaCatalog {
    static func imageDimensions(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        let rotated = [5, 6, 7, 8].contains((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        return CGSize(width: rotated ? height.doubleValue : width.doubleValue, height: rotated ? width.doubleValue : height.doubleValue)
    }
    // Intentionally shallow: no app/project/cache directories or library packages.
    static func discover(in directory: URL) throws -> [LibraryAsset] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentTypeKey]
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            .compactMap { url in
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let type = values.contentType else { return nil }
                if type.conforms(to: .movie) { return LibraryAsset(url: url, isVideo: true) }
                if type.conforms(to: .image) { return LibraryAsset(url: url, isVideo: false) }
                return nil
            }
            .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    static func thumbnail(_ asset: LibraryAsset) async throws -> (CGImage, Double?) {
        _ = try FileDelivery.prepare([asset])
        if asset.isVideo {
            let info = try await MediaEngine.inspect(asset.url)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: asset.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 320)
            let result = try await generator.image(at: CMTime(seconds: min(1, info.duration / 2), preferredTimescale: 600))
            return (result.image, info.duration)
        }
        guard let source = CGImageSourceCreateWithURL(asset.url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary) else { throw MediaFailure.message("图片缩略图读取失败") }
        return (image, nil)
    }
}

struct PreparedDelivery: Codable {
    let id: UUID
    let fileURLs: [URL]
    let preparedAt: Date
}

enum FileDelivery {
    // Editor-independent boundary: future MCP adapters consume this same snapshot.
    // This is a synchronous preflight for already-local files, never a cloud download.
    static func prepare(_ assets: [LibraryAsset]) throws -> PreparedDelivery {
        guard !assets.isEmpty else { throw MediaFailure.message("请先选择素材") }
        for asset in assets {
            let values = try asset.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  FileManager.default.isReadableFile(atPath: asset.url.path) else {
                throw MediaFailure.message("有文件已失联或不可读取，请刷新素材；此次未开始拖出")
            }
            if values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus != .current,
               values.ubiquitousItemDownloadingStatus != .downloaded {
                throw MediaFailure.message("有文件尚未下载到本机，请先在 Finder 下载；此次未开始拖出")
            }
        }
        return PreparedDelivery(id: UUID(), fileURLs: assets.map(\.url), preparedAt: Date())
    }
}
