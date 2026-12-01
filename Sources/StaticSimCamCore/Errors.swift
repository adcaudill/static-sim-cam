import Foundation

/// Errors carry a stable exit code so CI scripts and agents can branch on
/// the failure class without parsing messages.
public enum StaticSimCamError: Error, CustomStringConvertible, Sendable {
    case invalidArgument(String)
    case deviceNotFound(String)
    case ambiguousDevice([String])
    case dylibNotFound([String])
    case commandFailed(command: String, status: Int32, stderr: String)
    case io(String)

    public var exitCode: Int32 {
        switch self {
        case .invalidArgument: 64        // EX_USAGE
        case .deviceNotFound, .ambiguousDevice: 65
        case .dylibNotFound: 66
        case .commandFailed: 70
        case .io: 74                     // EX_IOERR
        }
    }

    public var code: String {
        switch self {
        case .invalidArgument: "invalid_argument"
        case .deviceNotFound: "device_not_found"
        case .ambiguousDevice: "ambiguous_device"
        case .dylibNotFound: "dylib_not_found"
        case .commandFailed: "command_failed"
        case .io: "io_error"
        }
    }

    public var description: String {
        switch self {
        case .invalidArgument(let m): m
        case .deviceNotFound(let d): "no booted simulator matches '\(d)'"
        case .ambiguousDevice(let udids):
            "multiple simulators are booted (\(udids.joined(separator: ", "))); pass --device <udid>"
        case .dylibNotFound(let searched):
            "injection dylib not found; searched: \(searched.joined(separator: ", ")). Set STATIC_SIM_CAM_DYLIB or run `make build`"
        case .commandFailed(let cmd, let status, let stderr):
            "`\(cmd)` exited \(status): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .io(let m): m
        }
    }
}
