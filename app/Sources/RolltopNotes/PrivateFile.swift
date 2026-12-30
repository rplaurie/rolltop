import Foundation

/// Keeps it in a file that only the user can read, and that backups leave out.
struct PrivateFile: Sendable {
    let url: URL
    /// Has a new copy until it is complete.
    private var newURL: URL { url.deletingLastPathComponent().appending(path: ".new-\(url.lastPathComponent)") }

    func load() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func save(_ copy: Data) throws {
        try remove(newURL)
        var new = newURL
        let fd = open(new.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try new.setResourceValues(values)
            try file.write(contentsOf: copy)
            try file.close()
            guard rename(new.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch {
            try? remove(newURL)
            throw error
        }
    }

    func delete() throws {
        // There is one only after a crash.
        try? remove(newURL)
        try remove(url)
    }

    private func remove(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
