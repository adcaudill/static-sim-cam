import Foundation

public struct SimDevice: Codable, Equatable, Sendable {
    public let udid: String
    public let name: String
    public let runtime: String
    public let state: String
}

/// Thin wrapper over `xcrun simctl`. All simulator interaction goes through here.
public struct Simctl: Sendable {
    public init() {}

    @discardableResult
    func run(_ args: [String], environment: [String: String]? = nil) throws -> String {
        try Shell.run("/usr/bin/xcrun", ["simctl"] + args, environment: environment)
    }

    public func bootedDevices() throws -> [SimDevice] {
        struct Listing: Decodable {
            struct Device: Decodable { let udid: String; let name: String; let state: String }
            let devices: [String: [Device]]
        }
        let json = try run(["list", "devices", "booted", "--json"])
        let listing = try JSONDecoder().decode(Listing.self, from: Data(json.utf8))
        return listing.devices.flatMap { runtime, devices in
            devices.map {
                SimDevice(udid: $0.udid, name: $0.name,
                          runtime: runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: ""),
                          state: $0.state)
            }
        }.sorted { $0.name < $1.name }
    }

    /// Resolves `booted` (exactly one booted device), a UDID, or a device name
    /// to a concrete booted device. Config is keyed by UDID, so callers always
    /// need a concrete one.
    public func resolve(_ query: String) throws -> SimDevice {
        let booted = try bootedDevices()
        if query == "booted" {
            guard let only = booted.first else { throw StaticSimCamError.deviceNotFound(query) }
            guard booted.count == 1 else { throw StaticSimCamError.ambiguousDevice(booted.map(\.udid)) }
            return only
        }
        let matches = booted.filter { $0.udid.caseInsensitiveCompare(query) == .orderedSame || $0.name == query }
        guard let match = matches.first else { throw StaticSimCamError.deviceNotFound(query) }
        guard matches.count == 1 else { throw StaticSimCamError.ambiguousDevice(matches.map(\.udid)) }
        return match
    }

    // MARK: launchctl inside the simulator (simulator-wide, lost on shutdown)

    public func getenv(_ key: String, udid: String) throws -> String? {
        // `launchctl getenv` exits 0 with empty output when unset.
        let value = try run(["spawn", udid, "launchctl", "getenv", key])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public func setenv(_ key: String, _ value: String, udid: String) throws {
        try run(["spawn", udid, "launchctl", "setenv", key, value])
    }

    public func unsetenv(_ key: String, udid: String) throws {
        try run(["spawn", udid, "launchctl", "unsetenv", key])
    }

    // MARK: apps

    public func grantCamera(bundleID: String, udid: String) throws {
        try run(["privacy", udid, "grant", "camera", bundleID])
    }

    /// Launches with injection scoped to this one process via SIMCTL_CHILD_*.
    /// `arguments` are passed to the app (after the bundle ID).
    /// Returns simctl's output (`<bundle-id>: <pid>`).
    public func launch(bundleID: String, udid: String, environment: [String: String],
                       arguments: [String] = [], terminateRunning: Bool) throws -> String {
        var args = ["launch"]
        if terminateRunning { args.append("--terminate-running-process") }
        args += [udid, bundleID] + arguments
        let childEnv = Dictionary(uniqueKeysWithValues: environment.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
        return try run(args, environment: childEnv).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
