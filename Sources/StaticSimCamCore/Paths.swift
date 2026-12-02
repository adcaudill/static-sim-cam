import Foundation

/// On-disk layout. Everything lives under one state directory so `reset` and
/// uninstall are trivial, and so the dylib (which runs inside the simulator,
/// where HOME points at the simulator's data container) can be handed an
/// absolute host path via `STATIC_SIM_CAM_CONFIG`.
///
///     <state>/devices/<UDID>/config.json
///     <state>/devices/<UDID>/assets/<sha256>.<ext>
public struct Paths: Sendable {
    public let stateDirectory: URL

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let override = environment["STATIC_SIM_CAM_HOME"], !override.isEmpty {
            stateDirectory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            stateDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/static-sim-cam", isDirectory: true)
        }
    }

    public func deviceDirectory(_ udid: String) -> URL {
        stateDirectory.appendingPathComponent("devices/\(udid)", isDirectory: true)
    }

    public func configFile(_ udid: String) -> URL {
        deviceDirectory(udid).appendingPathComponent("config.json")
    }

    public func assetsDirectory(_ udid: String) -> URL {
        deviceDirectory(udid).appendingPathComponent("assets", isDirectory: true)
    }
}

/// Finds the iOS-Simulator injection dylib.
public enum DylibLocator {
    public static let fileName = "libStaticSimCam.dylib"

    public static func candidates(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executable: URL = currentExecutable()
    ) -> [URL] {
        var result: [URL] = []
        if let override = environment["STATIC_SIM_CAM_DYLIB"], !override.isEmpty {
            result.append(URL(fileURLWithPath: override))
        }
        let bin = executable.deletingLastPathComponent()
        // Installed layout (Homebrew / release tarball): <prefix>/bin + <prefix>/lib/static-sim-cam
        result.append(bin.appendingPathComponent("../lib/static-sim-cam/\(fileName)").standardizedFileURL)
        // Alongside the binary.
        result.append(bin.appendingPathComponent(fileName))
        return result
    }

    /// This process's executable, with symlinks resolved (a Homebrew-style
    /// `bin/` symlink must lead to the real install prefix). Not argv[0]:
    /// when run from PATH that is just "static-sim-cam".
    public static func currentExecutable() -> URL {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let all = candidates(environment: environment)
        if let found = all.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            return found
        }
        throw StaticSimCamError.dylibNotFound(all.map(\.path))
    }
}
