import Foundation

public enum Shell {
    /// Runs an executable and returns stdout; throws `commandFailed` on non-zero exit.
    @discardableResult
    public static func run(_ executable: String, _ args: [String],
                           environment: [String: String]? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            throw StaticSimCamError.commandFailed(command: executable, status: -1,
                                                  stderr: error.localizedDescription)
        }
        // Drain stderr concurrently so neither pipe can fill and deadlock.
        let errBox = DataBox()
        let errHandle = err.fileHandleForReading
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errBox.data = errHandle.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        let errData = errBox.data
        guard process.terminationStatus == 0 else {
            throw StaticSimCamError.commandFailed(
                command: ([(executable as NSString).lastPathComponent] + args).joined(separator: " "),
                status: process.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self)
    }
}

/// Written once on a background queue, read after `group.wait()`.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
