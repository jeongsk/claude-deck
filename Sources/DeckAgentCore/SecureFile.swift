#if os(macOS)
import Foundation

public enum SecureFileError: Error, Equatable, CustomStringConvertible {
    case notOwnedByUser(String)
    case writableByOthers(String)
    case notRegularFile(String)

    public var description: String {
        switch self {
        case .notOwnedByUser(let p): "\(p) is not owned by this user"
        case .writableByOthers(let p): "\(p) is writable by group or others (chmod 600)"
        case .notRegularFile(let p): "\(p) is not a regular file"
        }
    }
}

/// Reads and writes the agent's private files (0600, owned by this user).
public enum SecureFile {
    /// Throws when the file exists but is not safe to trust.
    public static func checkTrusted(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }  // missing: caller decides
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw SecureFileError.notRegularFile(url.lastPathComponent) }
        guard st.st_uid == getuid() else { throw SecureFileError.notOwnedByUser(url.lastPathComponent) }
        guard st.st_mode & 0o022 == 0 else { throw SecureFileError.writableByOthers(url.lastPathComponent) }
    }

    /// Returns nil when the file does not exist.
    public static func read(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try checkTrusted(url)
        return try Data(contentsOf: url)
    }

    public static func write(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
        chmod(url.path, 0o600)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
#endif
