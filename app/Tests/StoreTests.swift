import Foundation
import AppKit
import CryptoKit
import AVFoundation

@main
struct StoreTests {
    static var passed: [String] = []
    static func expect(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw MediaFailure.message("检查失败：" + description) }
        passed.append(description)
    }
    static func fingerprint(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }
    static func child(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = arguments
        let pipe = Pipe(); process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MediaFailure.message("独立进程的数据库检查失败") }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func main() async throws {
        if CommandLine.arguments[1] == "--write-db" {
            let store = try LibraryStore(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
            try store.collect([LibraryAsset(url: URL(fileURLWithPath: CommandLine.arguments[3]), isVideo: true)], tags: ["重启/保留"])
            print(try store.records().first!.id)
            return
        }
        if CommandLine.arguments[1] == "--read-db" {
            let store = try LibraryStore(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
            let record = try store.records().first!
            guard record.tags == ["重启/保留"] else { throw MediaFailure.message("重启后标签丢失") }
            print(record.id)
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Videotag-store-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = URL(fileURLWithPath: CommandLine.arguments[1])
        let originalHash = try fingerprint(original)
        let a = root.appendingPathComponent("a.mov"), b = root.appendingPathComponent("b.mov"), c = root.appendingPathComponent("c.mov")
        for target in [a, b, c] { try FileManager.default.copyItem(at: original, to: target) }
        let restartDB = root.appendingPathComponent("restart-db").path
        let writtenID = try child(["--write-db", restartDB, a.path])
        let recoveredID = try child(["--read-db", restartDB])
        try expect(writtenID == recoveredID && UUID(uuidString: recoveredID) != nil, "写入进程完全退出后，新进程仍读回相同素材身份与标签")
        let assets = [a, b].map { LibraryAsset(url: $0, isVideo: true) }
        let dbDirectory = root.appendingPathComponent("db", isDirectory: true)
        let store = try LibraryStore(directory: dbDirectory)
        try expect(try store.records().isEmpty, "新数据库为空，不自动收录发现文件")
        try expect(try store.collect(assets, tags: [" 喂奶 ／ 冲奶 "]) == 2, "人工收录且规范化多级标签")
        let first = try store.records()
        let ids = Set(first.map(\.id))
        try expect(first.allSatisfy { $0.tags == ["喂奶/冲奶"] && UUID(uuidString: $0.id) != nil }, "素材使用稳定UUID且只保存显式标签")
        try expect(try store.tags() == ["喂奶", "喂奶/冲奶"], "派生父标签可导航")
        try expect(try store.collect([assets[0]], tags: ["物品/奶瓶"]) == 0, "重复收录不新增记录并可追加标签")
        try store.editTags(ids: ids, add: ["O'Brien", "共同标签"])
        let reopened = try LibraryStore(directory: dbDirectory)
        try expect(Set(try reopened.records().map(\.id)) == ids && reopened.records().allSatisfy { $0.tags.contains("O'Brien") && $0.tags.contains("共同标签") }, "新连接读回收录记录与批量标签，参数绑定保留引号")
        try reopened.editTags(ids: ids, remove: ["共同标签"])
        try expect(try store.records().allSatisfy { !$0.tags.contains("共同标签") }, "批量移除标签持久保存")
        try expect(TagPath.includes("喂奶", "喂奶/冲奶") && !TagPath.includes("喂奶", "喂奶粉/冲奶"), "父标签匹配以层级边界为准")
        var query = LibraryQuery(); query.tags = ["喂奶"]
        try expect(query.matches(try store.records()[0], availability: .available), "父标签筛选包含子标签")
        query.tags = ["不存在", "喂奶"]; query.combination = .all
        try expect(!query.matches(try store.records()[0], availability: .available), "全部组合要求所有条件")
        query.combination = .any
        try expect(query.matches(try store.records()[0], availability: .available), "任意组合接受一个命中")
        query.combination = .exclude; query.tags = ["喂奶"]
        try expect(!query.matches(try store.records()[0], availability: .available), "排除组合拒绝父标签命中")
        query = LibraryQuery(); query.text = "a.mov"
        try expect(query.matches(try store.records()[0], availability: .available), "文件名搜索")
        query.text = "冲奶"
        try expect(query.matches(try store.records()[0], availability: .available), "标签内容搜索")
        query.text = ""; query.maximumDuration = 5
        try expect(!query.matches(try store.records()[0], availability: .available), "未知时长不误入时长筛选")
        var failed = false
        do { try store.editTags(ids: [first[0].id, "missing-id"], add: ["必须回滚"]) } catch { failed = true }
        try expect(failed && !(try store.tags()).contains("必须回滚"), "标签事务失败后整体回滚")
        failed = false
        do { _ = try store.collect([LibraryAsset(url: c, isVideo: true), LibraryAsset(url: root.appendingPathComponent("missing.mov"), isVideo: true)], tags: ["收录回滚"]) } catch { failed = true }
        try expect(failed && (try store.records()).count == 2 && !(try store.tags()).contains("收录回滚"), "收录事务遇到缺失文件时不留下部分记录")

        let image = try await MediaCatalog.thumbnail(assets[1]).0
        let bID = first[1].id
        try store.cacheThumbnail(image, id: bID)
        try FileManager.default.removeItem(at: b)
        let missingRecord = try store.records().first { $0.id == bID }!
        try expect(missingRecord.tags.contains("喂奶/冲奶") && FileAvailability.of(missingRecord) == .missing && FileManager.default.fileExists(atPath: store.thumbnailURL(id: bID).path), "文件失联后保留记录、标签和磁盘缩略图")
        var offlineRecord = missingRecord; offlineRecord.volumePath = "/Volumes/Videotag-not-mounted-\(UUID())"
        try expect(FileAvailability.of(offlineRecord) == .offline, "未连接的外置卷与普通失联区分")
        try store.relink(id: bID, to: c, isVideo: true)
        try expect(try store.records().first { $0.id == bID }?.path == c.path && store.records().first { $0.id == bID }?.tags == missingRecord.tags, "重新关联保留素材身份与标签")
        let moved = root.appendingPathComponent("a-renamed.mov")
        try FileManager.default.moveItem(at: a, to: moved)
        try store.resolveMovedBookmarks()
        if try store.records().first(where: { $0.id == first[0].id })?.path != moved.path { try store.relink(id: first[0].id, to: moved, isVideo: true) }
        try expect(try store.records().first { $0.id == first[0].id }?.tags.contains("喂奶/冲奶") == true, "移动文件后重新定位仍保留标签")

        let archived = try store.archiveData()
        let restored = try LibraryStore(directory: root.appendingPathComponent("restored"))
        try restored.restore(archived)
        try expect(Set(try restored.records().map(\.id)) == ids && (try restored.tags()) == store.tags(), "备份恢复保留稳定身份和完整标签")
        try expect(FileManager.default.fileExists(atPath: restored.thumbnailURL(id: bID).path), "备份恢复包含缩略图缓存")
        let keptIDs = Set(try restored.records().map(\.id))
        var bad = try JSONSerialization.jsonObject(with: archived) as! [String: Any]
        var badRecords = bad["records"] as! [[String: Any]]; badRecords[0]["id"] = "../../escape"; bad["records"] = badRecords
        failed = false
        do { try restored.restore(JSONSerialization.data(withJSONObject: bad)) } catch { failed = true }
        try expect(failed && Set(try restored.records().map(\.id)) == keptIDs, "拒绝无效备份并保留现有索引")
        try restored.deleteTag("喂奶")
        try expect(try restored.records().allSatisfy { !$0.tags.contains(where: { TagPath.includes("喂奶", $0) }) } && FileManager.default.fileExists(atPath: moved.path), "删除父标签仅移除标签及子标签，不删除源文件")
        let prepared = try FileDelivery.prepare([LibraryAsset(url: moved, isVideo: true, recordID: first[0].id), LibraryAsset(url: c, isVideo: true, recordID: bID)])
        let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
        _ = pasteboard.writeObjects(prepared.fileURLs.map { $0 as NSURL })
        let read = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        try expect(read.map(\.path) == prepared.fileURLs.map(\.path), "稳定ID素材仍通过独立粘贴板交付原位文件URL")

        let output = root.appendingPathComponent("clip.mp4")
        let info = try await MediaEngine.export(moved, start: 2.37, end: 7.83, to: output)
        try expect(abs(info.duration - 5.46) < 0.05 && info.audioTracks == 1, "真实素材导出MP4并保留时长与音轨")
        let replacement = root.appendingPathComponent("replace.mp4")
        try FileManager.default.copyItem(at: output, to: replacement)
        _ = try await MediaEngine.replaceCurrentFile(replacement, start: 0.37, end: 3.83)
        let replacedInfo = try await MediaEngine.inspect(replacement)
        try expect(abs(replacedInfo.duration - 3.46) < 0.05, "仅在测试副本验证MP4原位替换")
        let hashBeforeFailure = try fingerprint(replacement)
        failed = false
        do { _ = try await MediaEngine.replaceCurrentFile(replacement, start: 8, end: 2) } catch { failed = true }
        try expect(failed && (try fingerprint(replacement)) == hashBeforeFailure, "截取失败保持测试副本字节不变")
        try expect(try fingerprint(original) == originalHash, "真实影片源文件SHA256保持不变")
        let report: [String: Any] = ["checks": passed, "passed": passed.count, "sourceSHA256Unchanged": true, "databaseTestLocation": "isolated temporary directory, removed after run", "UIReview": "pending user", "actualEditorDrag": "prior version passed per user; updated app pending user"]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        print(String(decoding: data, as: UTF8.self))
    }
}
