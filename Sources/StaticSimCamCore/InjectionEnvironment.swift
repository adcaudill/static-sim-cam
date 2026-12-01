import Foundation

/// `DYLD_INSERT_LIBRARIES` is a single colon-separated value shared by every
/// tool that injects into a simulator. Arming must merge, never overwrite,
/// and disarming must remove only our own entry.
public enum InjectionEnvironment {
    public static let dyldKey = "DYLD_INSERT_LIBRARIES"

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
