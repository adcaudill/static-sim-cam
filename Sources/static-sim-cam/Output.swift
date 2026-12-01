import Foundation
import StaticSimCamCore

/// Every command prints either a human line or, with `--json`, exactly one
/// JSON object on stdout. Errors in JSON mode are also a single object on
/// stdout (`{"error": {...}}`) so a consumer only ever parses one stream;
/// the exit code carries the failure class (see `StaticSimCamError.exitCode`).
enum Output {
    static let jsonRequested = CommandLine.arguments.contains("--json")

    static func emit<T: Encodable>(_ value: T, human: @autoclosure () -> String) {
        if jsonRequested {
            print(encode(value))
        } else {
            print(human())
        }
    }

    static func fail(_ error: StaticSimCamError) -> Never {
        if jsonRequested {
            struct Envelope: Encodable {
                struct Body: Encodable { let code: String; let message: String; let exitCode: Int32 }
                let error: Body
            }
            print(encode(Envelope(error: .init(code: error.code, message: error.description,
                                               exitCode: error.exitCode))))
        } else {
            FileHandle.standardError.write(Data("error: \(error.description)\n".utf8))
        }
        exit(error.exitCode)
    }

    private static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
