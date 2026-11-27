import Foundation
import AVFoundation
import CoreGraphics

// A1 最小验证：片段直接复制（passthrough）与重新编码两种导出，用自造视频
// 检查时长误差和首帧是否就是截取起点那一帧。参数：<工作目录> [给剪映验证的输出目录]
@main
struct PassthroughTests {
    static var passed = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try value() else { throw MediaFailure.message("检查失败：" + label) }
        passed += 1; print("通过：" + label)
    }
    static func frame(_ url: URL, at seconds: Double) async throws -> [UInt8] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60000)).image
        var pixels = [UInt8](repeating: 0, count: 64*36*4)
        let context = CGContext(data: &pixels, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 64*4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 36))
        return pixels
    }
    static func distance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }
    static func main() async {
        do { try await run(); print("共 \(passed) 项通过") }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
    static func run() async throws {
        let args = CommandLine.arguments
        let work = URL(fileURLWithPath: args[1], isDirectory: true)
        let share = args.count > 2 && !args[2].isEmpty ? URL(fileURLWithPath: args[2], isDirectory: true) : nil
        let start = 3.3, end = 8.3
        for gop in [15, 60] {
            let source = work.appendingPathComponent("gop\(gop).mov")
            let before = try FileManager.default.attributesOfItem(atPath: source.path)
            for (name, passthrough) in [("直接复制", true), ("重新编码", false)] {
                let output = work.appendingPathComponent("gop\(gop)_\(passthrough ? "passthrough" : "reencode")_3.3-8.3.mov")
                let info = passthrough ? try await MediaEngine.exportPassthrough(source, start: start, end: end, to: output)
                                       : try await MediaEngine.exportReencoded(source, start: start, end: end, to: output)
                try check(abs(info.duration - (end - start)) <= 0.15, "GOP \(gop) \(name)：时长 \(String(format: "%.3f", info.duration)) 秒，误差 ≤ 0.15")
                // The first shown frame must be the source frame at the start, not the keyframe before it.
                let first = try await frame(output, at: 0)
                let candidates = [start - 1.0, start - 0.5, start, start + 0.5]
                var scores: [Double] = []
                for t in candidates { scores.append(distance(first, try await frame(source, at: t))) }
                let best = candidates[scores.indices.min { scores[$0] < scores[$1] }!]
                try check(best == start, "GOP \(gop) \(name)：首帧对应原片 3.3 秒，没有提前到关键帧（差异 \(scores.map { String(format: "%.1f", $0) }.joined(separator: "/"))）")
                let last = try await frame(output, at: info.duration - 0.1)
                let lastSource = try await frame(source, at: end - 0.1)
                let earlier = try await frame(source, at: end - 1.1)
                try check(distance(last, lastSource) < distance(last, earlier), "GOP \(gop) \(name)：末尾画面对应原片 8.2 秒")
                if let share {
                    try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
                    let target = share.appendingPathComponent("GOP\(gop)_\(name)_应为5秒_首帧3.3.mov")
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.copyItem(at: output, to: target)
                }
            }
            let after = try FileManager.default.attributesOfItem(atPath: source.path)
            try check((before[.size] as? Int) == (after[.size] as? Int) && (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date), "GOP \(gop)：原片大小和修改时间没有变化")
        }
    }
}
