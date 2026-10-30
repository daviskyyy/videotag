import Foundation
import UniformTypeIdentifiers

struct DiscoveryProgress: Sendable {
    var assets: [LibraryAsset] = []
    var visited = 0
    var skipped = 0
    var inaccessible = 0
    var directory = ""
}

// Metadata-only discovery. It never opens media, downloads iCloud files or writes an index.
enum MediaDiscovery {
    static let excludedNames: Set<String> = ["library", "system", "applications", "caches", "cache", "node_modules", "deriveddata", "vendor"]
    static let excludedExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "photolibrary", "aplibrary", "plugin", "pkg"]
    static let systemPaths: Set<String> = ["/System", "/Library", "/Applications", "/private", "/dev", "/bin", "/sbin", "/usr", "/cores", "/Network"]
    static let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .contentTypeKey]

    static func excludes(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasPrefix(".") || excludedNames.contains(name) || excludedExtensions.contains(url.pathExtension.lowercased()) || systemPaths.contains(url.path)
    }

    static func media(at url: URL, values: URLResourceValues) -> LibraryAsset? {
        guard values.isRegularFile == true, values.isSymbolicLink != true, let type = values.contentType else { return nil }
        if type.conforms(to: .movie) { return LibraryAsset(url: url.standardizedFileURL, isVideo: true) }
        if type.conforms(to: .image) { return LibraryAsset(url: url.standardizedFileURL, isVideo: false) }
        return nil
    }

    static func scan(roots: [URL], recursive: Bool, emit: @Sendable (DiscoveryProgress) async -> Void) async throws {
        var progress = DiscoveryProgress()
        var seenFiles = Set<String>()
        var seenDirectories = Set<String>()
        var lastEmission = Date.distantPast
        for input in roots {
            try Task.checkCancellation()
            let root = input.standardizedFileURL
            progress.directory = root.path
            guard !excludes(root) else { progress.skipped += 1; continue }
            do {
                let values = try root.resourceValues(forKeys: keys)
                guard values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true else { progress.skipped += 1; continue }
            } catch { progress.inaccessible += 1; continue }
            // A descendant root already visited by a recursive scan needs no second walk.
            if recursive && seenDirectories.contains(root.path) { continue }
            seenDirectories.insert(root.path)
            let options: FileManager.DirectoryEnumerationOptions = recursive ? [.skipsHiddenFiles, .skipsPackageDescendants] : [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants]
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: options, errorHandler: { _, _ in
                progress.inaccessible += 1
                return true
            }) else { progress.inaccessible += 1; continue }
            while let url = enumerator.nextObject() as? URL {
                try Task.checkCancellation()
                progress.visited += 1
                do {
                    let values = try url.resourceValues(forKeys: keys)
                    if values.isSymbolicLink == true || values.isPackage == true || excludes(url) {
                        // Calling skipDescendants on a file/symlink can skip the next
                        // sibling directory. Only prune real directory entries.
                        if values.isDirectory == true && values.isSymbolicLink != true { enumerator.skipDescendants() }
                        progress.skipped += 1
                    } else if values.isDirectory == true {
                        progress.directory = url.path
                        if !seenDirectories.insert(url.standardizedFileURL.path).inserted { enumerator.skipDescendants() }
                    } else if let asset = media(at: url, values: values), seenFiles.insert(url.standardizedFileURL.path).inserted {
                        progress.assets.append(asset)
                    }
                } catch { progress.inaccessible += 1 }
                if progress.assets.count >= 80 || Date().timeIntervalSince(lastEmission) >= 0.15 {
                    await emit(progress)
                    progress.assets = []
                    lastEmission = Date()
                }
            }
        }
        try Task.checkCancellation()
        await emit(progress)
    }
}
