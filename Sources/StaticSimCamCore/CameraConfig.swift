import Foundation
import SSCRender

/// Swift mirror of the JSON contract the dylib reads (see `SSCRender.h`).
/// `SSCConfig` in ObjC is the authority on validation; `validate()` round-trips
/// through it so the CLI never writes a file the dylib would reject.
public struct CameraConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var width: Int
    public var height: Int
    public var sources: [String: Source]

    public init(width: Int = 1920, height: Int = 1440, sources: [String: Source] = [:]) {
        self.schemaVersion = SSCConfigSchemaVersion
        self.width = width
        self.height = height
        self.sources = sources
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Parses through the ObjC loader the dylib uses, so both sides agree.
    public func validate() throws {
        _ = try SSCConfig(jsonData: encoded())
    }

    public static func load(from url: URL) throws -> CameraConfig {
        try JSONDecoder().decode(CameraConfig.self, from: Data(contentsOf: url))
    }
}

public enum CameraPosition: String, CaseIterable, Codable, Sendable {
    case back, front
}

public struct Source: Codable, Equatable, Sendable {
    public var type: String
    public var pattern: String?
    public var color: String?
    public var path: String?
    public var fit: String?
    public var symbology: String?
    public var payload: String?

    public init(type: String, pattern: String? = nil, color: String? = nil, path: String? = nil,
                fit: String? = nil, symbology: String? = nil, payload: String? = nil) {
        self.type = type
        self.pattern = pattern
        self.color = color
        self.path = path
        self.fit = fit
        self.symbology = symbology
        self.payload = payload
    }

    public static let codeSymbologies = ["qr", "code128", "pdf417", "aztec"]
    public static let patterns = ["bars", "grid"]

    /// Parses the CLI's source spec:
    ///
    ///     pattern:bars | pattern:grid
    ///     solid:#RRGGBB
    ///     image:<path>
    ///     qr:<text> | code128:<text> | pdf417:<text> | aztec:<text>
    ///
    /// Image paths are returned as given; the caller resolves and copies them.
    public static func parse(spec: String, fit: String = "fill") throws -> Source {
        guard let colon = spec.firstIndex(of: ":") else {
            throw StaticSimCamError.invalidArgument("source spec '\(spec)' must be <kind>:<value>")
        }
        let kind = String(spec[..<colon])
        let value = String(spec[spec.index(after: colon)...])
        guard !value.isEmpty else {
            throw StaticSimCamError.invalidArgument("source spec '\(spec)' has an empty value")
        }
        switch kind {
        case "pattern":
            guard patterns.contains(value) else {
                throw StaticSimCamError.invalidArgument(
                    "unknown pattern '\(value)' (expected \(patterns.joined(separator: "|")))")
            }
            return Source(type: "pattern", pattern: value)
        case "solid":
            let hex = value.hasPrefix("#") ? value : "#" + value
            guard hex.count == 7, hex.dropFirst().allSatisfy(\.isHexDigit) else {
                throw StaticSimCamError.invalidArgument("solid colour must be #RRGGBB, got '\(value)'")
            }
            return Source(type: "solid", color: hex.uppercased())
        case "image":
            guard ["fill", "fit"].contains(fit) else {
                throw StaticSimCamError.invalidArgument("fit must be 'fill' or 'fit'")
            }
            return Source(type: "image", path: value, fit: fit)
        case let k where codeSymbologies.contains(k):
            return Source(type: "code", symbology: k, payload: value)
        default:
            throw StaticSimCamError.invalidArgument(
                "unknown source kind '\(kind)' (expected pattern|solid|image|\(codeSymbologies.joined(separator: "|")))")
        }
    }
}
