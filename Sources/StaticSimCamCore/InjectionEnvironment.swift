import Foundation

/// `DYLD_INSERT_LIBRARIES` is a single colon-separated value shared by every
/// tool that injects into a simulator. Arming must merge, never overwrite,
/// and disarming must remove only our own entry.
public enum InjectionEnvironment {
    public static let dyldKey = "DYLD_INSERT_LIBRARIES"
    /// Tells the dylib where this simulator's config lives (see SSCRender.h).
    public static let configKey = "STATIC_SIM_CAM_CONFIG"

    /// Carries the dylib path through the XCUITest runner to the app.
    public static let dylibKey = "STATIC_SIM_CAM_DYLIB"

    /// The variables that inject the camera into one process.
    public static func variables(dylib: URL, config: URL) -> [String: String] {
        [dyldKey: dylib.path, configKey: config.path]
    }

    /// Variables for `xcodebuild test`: xcodebuild hands TEST_RUNNER_-prefixed
    /// variables (minus the prefix) to the UI-test runner, whose
    /// XCUIApplication extension forwards them to the app. The dylib travels
    /// under a non-DYLD name so it is not injected into the runner itself,
    /// where it would replace XCTest's own DYLD_INSERT_LIBRARIES.
    public static func testRunnerVariables(dylib: URL, config: URL) -> [String: String] {
        ["TEST_RUNNER_" + dylibKey: dylib.path, "TEST_RUNNER_" + configKey: config.path]
    }

    /// The injection variables plus the caller's own `KEY=VALUE` pairs for one
    /// launch. A caller-supplied DYLD_INSERT_LIBRARIES is kept, with ours
    /// added; our config path always wins.
    public static func launchVariables(dylib: URL, config: URL, extra: [String]) throws -> [String: String] {
        var env: [String: String] = [:]
        for pair in extra {
            guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else {
                throw StaticSimCamError.invalidArgument("--env expects KEY=VALUE, got '\(pair)'")
            }
            env[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }
        env[dyldKey] = adding(dylib.path, to: env[dyldKey])
        env[configKey] = config.path
        return env
    }

    public static func adding(_ path: String, to current: String?) -> String {
        var entries = split(current).filter { !isOurs($0) }
        entries.append(path)
        return entries.joined(separator: ":")
    }

    /// Returns nil when nothing remains, meaning the variable should be unset.
    public static func removingOurs(from current: String?) -> String? {
        let entries = split(current).filter { !isOurs($0) }
        return entries.isEmpty ? nil : entries.joined(separator: ":")
    }

    public static func containsOurs(_ current: String?) -> Bool {
        split(current).contains(where: isOurs)
    }

    /// Matched by file name so a stale path from an older install is replaced.
    static func isOurs(_ entry: String) -> Bool {
        (entry as NSString).lastPathComponent == DylibLocator.fileName
    }

    static func split(_ value: String?) -> [String] {
        (value ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }
}
