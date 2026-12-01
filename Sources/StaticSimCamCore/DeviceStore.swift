import CryptoKit
import Foundation

/// Reads and writes a simulator's config. Writes are atomic (write + rename);
/// the dylib watches the device directory and reloads on change, so a new
/// source shows up in a running app without relaunching it.
public struct DeviceStore: Sendable {
    public let paths: Paths

    public init(paths: Paths = Paths()) {
        self.paths = paths
    }

    public func load(udid: String) throws -> CameraConfig? {
        let url = paths.configFile(udid)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try CameraConfig.load(from: url)
    }

    public func save(_ config: CameraConfig, udid: String) throws {
        try config.validate()
        let dir = paths.deviceDirectory(udid)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try config.encoded().write(to: paths.configFile(udid), options: .atomic)
    }

    public func reset(udid: String) throws {
        let dir = paths.deviceDirectory(udid)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Copies an image into the device's asset directory under a content hash,
    /// so the config never points at a file a test might delete or rewrite.
    public func importImage(at path: String, udid: String) throws -> String {
        let source = URL(fileURLWithPath: path).standardizedFileURL
        guard let data = FileManager.default.contents(atPath: source.path) else {
            throw StaticSimCamError.io("cannot read image '\(path)'")
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ext = source.pathExtension.isEmpty ? "img" : source.pathExtension.lowercased()
        let dir = paths.assetsDirectory(udid)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(hash).\(ext)")
        if !FileManager.default.fileExists(atPath: dest.path) {
            try data.write(to: dest, options: .atomic)
        }
        return dest.path
    }
}
