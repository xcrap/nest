import Foundation

/// Writes a file without breaking a symbolic link at its path. An atomic write renames a new file
/// into place, which would turn a config linked into a dotfiles folder into a plain, detached copy.
enum LinkedFile {
    /// The real file behind `path`: the path itself unless it is a link, even one whose target
    /// does not exist yet.
    static func target(of path: String) -> URL {
        var url = URL(fileURLWithPath: path)
        for _ in 0..<32 {
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { break }
            // A relative destination counts from the link's real folder, which may be linked too.
            let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
            url = URL(fileURLWithPath: destination, relativeTo: folder).standardizedFileURL
        }
        return url
    }

    static func write(_ data: Data, to path: String) throws {
        let target = target(of: path)
        // Creating the folder here could hide an unmounted disk or a moved dotfiles folder.
        guard FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path) else {
            throw ConfigurationFailure("\(path) links to \(target.path), but that folder does not exist. Restore the folder or remove the link.")
        }
        try data.write(to: target, options: .atomic)
    }

    /// Removes the file behind `path`, leaving a link in place.
    static func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: target(of: path))
    }
}
