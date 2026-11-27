import Foundation
import AVFoundation

struct MediaInfo: Codable {
    let duration: Double
    let width: Double
    let height: Double
    let fps: Float
    let audioTracks: Int
}

enum MediaFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}

enum MediaEngine {
    // Evenly spaced real video frames; generated once on load, never per drag.
    static func timelineFrames(_ url: URL, duration: Double, count: Int = 16) async throws -> [CGImage] {
        guard duration.isFinite, duration > 0 else { throw MediaFailure.message("无法读取缩略帧时长") }
        let count = min(60, max(1, count))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 192, height: 108)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)
        defer { generator.cancelAllCGImageGeneration() }
        var frames: [CGImage] = []
        for index in 0..<count {
            try Task.checkCancellation()
            let seconds = duration * (Double(index) + 0.5) / Double(count)
            let result = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60000))
            frames.append(result.image)
        }
        return frames
    }

    static func still(_ url: URL, at seconds: Double, maximumWidth: CGFloat = 480) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumWidth, height: maximumWidth)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        return try await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 60000)).image
    }

    static func inspect(_ url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videos = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, let video = videos.first else {
            throw MediaFailure.message("没有可用的视频轨道")
        }
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let fps = try await video.load(.nominalFrameRate)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        return MediaInfo(duration: duration, width: abs(rect.width), height: abs(rect.height), fps: fps, audioTracks: audio.count)
    }

    // Both saving paths use the same exporter and validation. HighestQuality can
    // re-encode; format/HDR support requires separate samples.
    static func export(_ source: URL, start: Double, end: Double, to destination: URL) async throws -> MediaInfo {
        try await export(source, start: start, end: end, to: destination, preset: AVAssetExportPresetHighestQuality)
    }
    // Segment files for 剪映: copy samples without re-encoding. A start between
    // keyframes is handled by an edit list, which the target app must honour;
    // that is validated in 剪映 itself before this becomes the default.
    static func exportPassthrough(_ source: URL, start: Double, end: Double, to destination: URL) async throws -> MediaInfo {
        try await export(source, start: start, end: end, to: destination, preset: AVAssetExportPresetPassthrough)
    }
    // HighestQuality alone still copies samples for compatible H.264/HEVC sources
    // (verified: byte-for-byte the same pre-roll as passthrough). A video
    // composition forces a real decode/encode, so the file starts exactly at the
    // cut with no edit list for the target app to honour.
    static func exportReencoded(_ source: URL, start: Double, end: Double, to destination: URL) async throws -> MediaInfo {
        try await export(source, start: start, end: end, to: destination, preset: AVAssetExportPresetHighestQuality, reencode: true)
    }
    static func export(_ source: URL, start: Double, end: Double, to destination: URL, preset: String, reencode: Bool = false) async throws -> MediaInfo {
        let original = try await inspect(source)
        guard start.isFinite, end.isFinite, start >= 0, end <= original.duration + 0.001, end - start >= 0.1 else {
            throw MediaFailure.message("截取范围无效，至少保留 0.1 秒")
        }
        guard source.standardizedFileURL != destination.standardizedFileURL,
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw MediaFailure.message("输出必须是一个尚不存在的新文件")
        }
        let asset = AVURLAsset(url: source)
        let type: AVFileType = destination.pathExtension.lowercased() == "mov" ? .mov : .mp4
        guard let session = AVAssetExportSession(asset: asset, presetName: preset),
              session.supportedFileTypes.contains(type) else {
            throw MediaFailure.message("此素材暂不能导出为所选格式")
        }
        if reencode { session.videoComposition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset) }
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000), end: CMTime(seconds: end, preferredTimescale: 60000))
        do {
            try await session.export(to: destination, as: type)
            let output = try await inspect(destination)
            guard abs(output.duration - (end - start)) <= 0.15,
                  abs(output.width - original.width) < 1, abs(output.height - original.height) < 1,
                  output.audioTracks == original.audioTracks else {
                throw MediaFailure.message("输出时长、尺寸或声音轨道检查未通过")
            }
            // Decode frames at both ends before any replacement.
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: destination))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
            for seconds in [0.0, max(0, output.duration - 0.1)] {
                _ = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60000))
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    static func replaceTestCopy(_ source: URL, start: Double, end: Double, allowedDirectory: URL) async throws -> MediaInfo {
        // The validation app may replace only dedicated working copies.
        let parent = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard parent == allowedDirectory.resolvingSymlinksInPath().standardizedFileURL,
              source.pathExtension.lowercased() == "mov" else {
            throw MediaFailure.message("验证阶段仅允许替换工作目录中的 MOV 测试副本")
        }
        let temporary = parent.appendingPathComponent(".export-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let result = try await export(source, start: start, end: end, to: temporary)
        _ = try FileManager.default.replaceItemAt(source, withItemAt: temporary, backupItemName: nil, options: [])
        return result
    }

    static func replaceCurrentFile(_ source: URL, start: Double, end: Double) async throws -> MediaInfo {
        guard ["mov", "mp4", "m4v"].contains(source.pathExtension.lowercased()),
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw MediaFailure.message("这种格式暂不支持原位修改，请保存为新视频")
        }
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".videotag-\(UUID().uuidString)." + source.pathExtension)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let result = try await export(source, start: start, end: end, to: temporary)
        _ = try FileManager.default.replaceItemAt(source, withItemAt: temporary, backupItemName: nil, options: [])
        return result
    }
}
