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
    /// Back-camera lenses (`ultrawide`, `wide`, `tele`); nil means a single wide camera.
    public var lenses: [String]?
    /// Photo metadata profile and overrides; nil means the minimal profile.
    public var photoMetadata: PhotoMetadata?

    public init(width: Int = 1920, height: Int = 1440, sources: [String: Source] = [:],
                lenses: [String]? = nil, photoMetadata: PhotoMetadata? = nil) {
        self.schemaVersion = SSCConfigSchemaVersion
        self.width = width
        self.height = height
        self.sources = sources
        self.lenses = lenses
        self.photoMetadata = photoMetadata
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
        try load(json: Data(contentsOf: url))
    }

    public static func load(json: Data) throws -> CameraConfig {
        try JSONDecoder().decode(CameraConfig.self, from: json)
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

public struct PhotoMetadata: Codable, Equatable, Sendable {
    public static let profiles = ["minimal", "iphone", "iphone-location"]

    /// `minimal`, `iphone` or `iphone-location` (`iphone` plus a fixed GPS block).
    public var profile: String
    /// ImageIO properties merged over the profile, e.g. `{"{Exif}": {"LensModel": "…"}}`.
    public var properties: JSONValue?

    public init(profile: String, properties: JSONValue? = nil) {
        self.profile = profile
        self.properties = properties
    }
}

public enum Lens {
    public static let all = ["ultrawide", "wide", "tele"]

    /// Parses `ultrawide,wide,tele` (any order) into canonical order.
    public static func parse(_ list: String) throws -> [String] {
        let given = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        for lens in given where !all.contains(lens) {
            throw StaticSimCamError.invalidArgument("unknown lens '\(lens)' (expected \(all.joined(separator: "|")))")
        }
        guard given.contains("wide") else {
            throw StaticSimCamError.invalidArgument("lenses must include wide (the main back camera)")
        }
        return all.filter(given.contains)
    }
}

/// Arbitrary JSON, for metadata overrides that are passed through verbatim.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), null
    case array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}
