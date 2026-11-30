import Foundation
import UniformTypeIdentifiers

public struct PhotoItem: Equatable, Hashable, Sendable, Identifiable {
    public var id: URL { source }
    public let source: URL
    /// Selected folder this file came from; nil for a loose file.
    public let folder: URL?
    /// Path inside `folder` without the file name, "/"-separated; "" at the root or for a loose file.
    public let relativeDirectory: String

    public init(source: URL, folder: URL?, relativeDirectory: String) {
        self.source = source
        self.folder = folder
        self.relativeDirectory = relativeDirectory
    }
}

public enum PhotoBatch {
    private static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func contains(_ parent: String, _ child: String) -> Bool {
        child != parent && child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }

    /// Recursive, sorted by path, deduplicated. A file inside a selected folder, or a selected folder inside
    /// another selected folder, is absorbed by the outermost folder. Hidden files, symlinks and package
    /// contents (and packages themselves) are skipped, and so are mirror folders (`Name (без GPS)`, `… 2`)
    /// right inside a selected volume root, where `PhotoFiles.mirrorURL` puts them. Elsewhere a mirror is
    /// a sibling of its folder and is taken in only if the user selects it or a folder holding it.
    public static func items(from urls: [URL]) -> [PhotoItem] {
        items(from: urls, isVolume: PhotoFiles.isVolume)
    }

    static func items(from urls: [URL], isVolume: (URL) -> Bool) -> [PhotoItem] {
        let fm = FileManager.default
        var folders: [(url: URL, path: String)] = []
        var files: [(url: URL, path: String)] = []
        var seen = Set<String>()
        for url in urls {
            let path = canonical(url)
            guard seen.insert(path).inserted else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory == true {
                if values?.isPackage == true { continue }
                folders.append((url, path))
            } else {
                files.append((url, path))
            }
        }
        let outer = folders.filter { f in !folders.contains { contains($0.path, f.path) } }

        var result: [PhotoItem] = []
        for folder in outer {
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey]
            guard let walker = fm.enumerator(
                at: folder.url, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            let volumeRoot = isVolume(folder.url)
            for case let file as URL in walker {
                let values = try? file.resourceValues(forKeys: Set(keys))
                if volumeRoot, walker.level == 1, values?.isDirectory == true,
                   PhotoFiles.isMirrorName(file.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                // Regular files only: directories, packages and symlinks (which could point outside) are skipped.
                guard values?.isRegularFile == true, values?.isPackage != true else { continue }
                let parent = canonical(file.deletingLastPathComponent())
                let relative = parent == folder.path ? "" : String(parent.dropFirst(folder.path.count + 1))
                result.append(PhotoItem(source: file, folder: folder.url, relativeDirectory: relative))
            }
        }
        for file in files where !outer.contains(where: { contains($0.path, file.path) }) {
            result.append(PhotoItem(source: file.url, folder: nil, relativeDirectory: ""))
        }
        return result.sorted {
            $0.source.path.localizedStandardCompare($1.source.path) == .orderedAscending
        }
    }

    public static func isVideo(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .audiovisualContent) ?? false
    }

    public static func destination(for item: PhotoItem, mirrorRoot: URL?) -> URL {
        guard item.folder != nil, let mirrorRoot else { return PhotoFiles.copyURL(forFile: item.source) }
        var url = mirrorRoot
        if !item.relativeDirectory.isEmpty { url.appendPathComponent(item.relativeDirectory, isDirectory: true) }
        return url.appendingPathComponent(item.source.lastPathComponent)
    }
}
