import CoreGraphics
import Foundation
import ImageIO
import SSCRender
import Testing
@testable import StaticSimCamCore

@Suite struct SourceSpecTests {
    @Test func patterns() throws {
        #expect(try Source.parse(spec: "pattern:grid") == Source(type: "pattern", pattern: "grid"))
        #expect(throws: StaticSimCamError.self) { try Source.parse(spec: "pattern:plaid") }
    }

    @Test func solidNormalisesHex() throws {
        #expect(try Source.parse(spec: "solid:ff8800").color == "#FF8800")
        #expect(throws: StaticSimCamError.self) { try Source.parse(spec: "solid:#12345") }
    }

    @Test func codesKeepColonsInPayload() throws {
        let s = try Source.parse(spec: "qr:https://example.com/a:b")
        #expect(s.symbology == "qr")
        #expect(s.payload == "https://example.com/a:b")
    }

    @Test func rejectsMalformed() {
        #expect(throws: StaticSimCamError.self) { try Source.parse(spec: "grid") }
        #expect(throws: StaticSimCamError.self) { try Source.parse(spec: "qr:") }
        #expect(throws: StaticSimCamError.self) { try Source.parse(spec: "image:/x.png", fit: "stretch") }
    }
}

@Suite struct ConfigContractTests {
    @Test func swiftOutputIsAcceptedByObjCLoader() throws {
        let config = CameraConfig(width: 1280, height: 720, sources: [
            "back": Source(type: "code", symbology: "pdf417", payload: "hello"),
            "front": Source(type: "solid", color: "#00FF00"),
        ])
        let parsed = try SSCConfig(jsonData: config.encoded())
        #expect(parsed.width == 1280)
        #expect(parsed.source(forPosition: "front").type == .solid)
    }

    @Test func frontFallsBackToBack() throws {
        let config = CameraConfig(sources: ["back": Source(type: "pattern", pattern: "bars")])
        let parsed = try SSCConfig(jsonData: config.encoded())
        #expect(parsed.source(forPosition: "front").pattern == "bars")
    }

    @Test func objcRejectsUnknownSchemaVersion() {
        let json = Data(#"{"schemaVersion": 999, "sources": {}}"#.utf8)
        #expect(throws: (any Error).self) { try SSCConfig(jsonData: json) }
    }

    @Test func storeRoundTripsAndImportsImages() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssc-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = DeviceStore(paths: Paths(environment: ["STATIC_SIM_CAM_HOME": tmp.path]))

        let png = tmp.appendingPathComponent("in.png")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try FrameRenderer.renderPNG(source: Source(type: "solid", color: "#123456"),
                                    width: 32, height: 32, to: png.path)
        let imported = try store.importImage(at: png.path, udid: "UDID-1")
        #expect(imported.hasPrefix(tmp.path))

        let config = CameraConfig(sources: ["back": Source(type: "image", path: imported, fit: "fit")])
        try store.save(config, udid: "UDID-1")
        #expect(try store.load(udid: "UDID-1") == config)

        try store.reset(udid: "UDID-1")
        #expect(try store.load(udid: "UDID-1") == nil)
    }
}

@Suite struct InjectionEnvironmentTests {
    let ours = "/opt/homebrew/lib/static-sim-cam/libStaticSimCam.dylib"

    @Test func addingPreservesOthersAndReplacesStaleCopy() {
        let merged = InjectionEnvironment.adding(ours, to: "/a/other.dylib:/old/libStaticSimCam.dylib")
        #expect(merged == "/a/other.dylib:\(ours)")
    }

    @Test func addingToEmpty() {
        #expect(InjectionEnvironment.adding(ours, to: nil) == ours)
    }

    @Test func testRunnerVariablesAvoidDYLDNames() {
        let vars = InjectionEnvironment.testRunnerVariables(dylib: URL(fileURLWithPath: ours),
                                                            config: URL(fileURLWithPath: "/c/config.json"))
        #expect(vars == ["TEST_RUNNER_STATIC_SIM_CAM_DYLIB": ours,
                         "TEST_RUNNER_STATIC_SIM_CAM_CONFIG": "/c/config.json"])
        // A DYLD_ name here would inject into the test runner itself.
        #expect(!vars.keys.contains { $0.contains("DYLD") })
    }

    @Test func removingLeavesOthers() {
        #expect(InjectionEnvironment.removingOurs(from: "/a/other.dylib:\(ours)") == "/a/other.dylib")
        #expect(InjectionEnvironment.removingOurs(from: ours) == nil)
    }
}

@Suite struct RendererTests {
    /// Returns the RGB at (x, y) with y measured from the top of the image.
    func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        var rgba = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Shift so the requested pixel lands on the 1×1 context.
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (rgba[0], rgba[1], rgba[2])
    }

    func render(_ spec: String, _ w: Int = 320, _ h: Int = 240) throws -> CGImage {
        let config = try SSCConfig(jsonData: CameraConfig(width: w, height: h,
                                                          sources: ["back": Source.parse(spec: spec)]).encoded())
        return try SSCRenderer.copyImage(for: config.source(forPosition: "back"), width: w, height: h)
    }

    @Test func gridCornersEncodeOrientation() throws {
        let img = try render("pattern:grid")
        #expect(pixel(img, 5, 5) == (255, 0, 0))       // top-left red
        #expect(pixel(img, 314, 5) == (0, 255, 0))     // top-right green
        #expect(pixel(img, 5, 234) == (0, 0, 255))     // bottom-left blue
        #expect(pixel(img, 314, 234) == (255, 255, 0)) // bottom-right yellow
    }

    @Test func solidIsExact() throws {
        #expect(pixel(try render("solid:#336699", 16, 16), 8, 8) == (0x33, 0x66, 0x99))
    }

    @Test func barsStartWhiteEndBlue() throws {
        let img = try render("pattern:bars", 700, 100)
        #expect(pixel(img, 10, 50) == (191, 191, 191))
        #expect(pixel(img, 690, 50) == (0, 0, 191))
    }

    @Test func everySymbologyRenders() throws {
        for sym in Source.codeSymbologies {
            let img = try render("\(sym):HELLO-123")
            #expect(pixel(img, 0, 0) == (255, 255, 255), "\(sym) should have a white quiet zone")
        }
    }

    @Test func missingImageFails() {
        #expect(throws: (any Error).self) { try render("image:/nonexistent/file.png") }
    }
}

@Suite struct DylibLocatorTests {
    @Test func installedLayoutIsRelativeToTheBinary() {
        let exe = URL(fileURLWithPath: "/opt/homebrew/Cellar/static-sim-cam/1.0/bin/static-sim-cam")
        let c = DylibLocator.candidates(environment: [:], executable: exe)
        #expect(c.first?.path == "/opt/homebrew/Cellar/static-sim-cam/1.0/lib/static-sim-cam/libStaticSimCam.dylib")
    }

    @Test func overrideComesFirst() {
        let c = DylibLocator.candidates(environment: ["STATIC_SIM_CAM_DYLIB": "/x/lib.dylib"],
                                        executable: URL(fileURLWithPath: "/a/bin/tool"))
        #expect(c.first?.path == "/x/lib.dylib")
    }

    // argv[0] is a bare name when run from PATH; the locator must not use it.
    @Test func currentExecutableIsAbsolute() {
        #expect(DylibLocator.currentExecutable().path.hasPrefix("/"))
    }
}

@Suite struct CameraSettingsTests {
    @Test func lensesParseToCanonicalOrder() throws {
        #expect(try Lens.parse("tele, wide,ULTRAWIDE") == ["ultrawide", "wide", "tele"])
        #expect(throws: StaticSimCamError.self) { try Lens.parse("ultrawide,tele") }  // no wide
        #expect(throws: StaticSimCamError.self) { try Lens.parse("wide,fisheye") }
    }

    @Test func settingsRoundTripThroughTheDylibParser() throws {
        let overrides = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"{Exif}": {"LensModel": "x"}}"#.utf8))
        let config = CameraConfig(lenses: ["ultrawide", "wide", "tele"],
                                  photoMetadata: PhotoMetadata(profile: "iphone-location", properties: overrides))
        try config.validate()
        let parsed = try SSCConfig(jsonData: config.encoded())
        #expect(parsed.lenses == ["ultrawide", "wide", "tele"])
        #expect(parsed.photoMetadataProfile == "iphone-location")
        #expect((parsed.photoMetadataProperties?["{Exif}"] as? [String: String])?["LensModel"] == "x")
        #expect(try CameraConfig.load(json: config.encoded()) == config)
    }

    @Test func defaultsWhenAbsent() throws {
        let parsed = try SSCConfig(jsonData: CameraConfig().encoded())
        #expect(parsed.lenses == ["wide"])
        #expect(parsed.photoMetadataProfile == "minimal")
        #expect(parsed.photoMetadataProperties == nil)
    }

    @Test func dylibParserRejectsBadSettings() {
        let bad = [
            #"{"schemaVersion": 1, "lenses": ["tele"]}"#,
            #"{"schemaVersion": 1, "lenses": "wide"}"#,
            #"{"schemaVersion": 1, "photoMetadata": {"profile": "android"}}"#,
            #"{"schemaVersion": 1, "photoMetadata": {"profile": "iphone", "properties": [1]}}"#,
        ]
        for json in bad {
            #expect(throws: (any Error).self, "\(json)") { try SSCConfig(jsonData: Data(json.utf8)) }
        }
    }
}

@Suite struct LaunchEnvironmentTests {
    let dylib = URL(fileURLWithPath: "/opt/ssc/lib/static-sim-cam/libStaticSimCam.dylib")
    let config = URL(fileURLWithPath: "/state/config.json")

    @Test func extraVariablesAreAdded() throws {
        let env = try InjectionEnvironment.launchVariables(dylib: dylib, config: config, extra: ["A=1", "B=x=y"])
        #expect(env["A"] == "1")
        #expect(env["B"] == "x=y")
        #expect(env["DYLD_INSERT_LIBRARIES"] == dylib.path)
        #expect(env["STATIC_SIM_CAM_CONFIG"] == config.path)
    }

    @Test func callerDyldInsertIsMergedAndConfigWins() throws {
        let env = try InjectionEnvironment.launchVariables(
            dylib: dylib, config: config,
            extra: ["DYLD_INSERT_LIBRARIES=/other/lib.dylib", "STATIC_SIM_CAM_CONFIG=/elsewhere"])
        #expect(env["DYLD_INSERT_LIBRARIES"] == "/other/lib.dylib:\(dylib.path)")
        #expect(env["STATIC_SIM_CAM_CONFIG"] == config.path)
    }

    @Test func malformedPairsAreRejected() {
        for bad in ["NOEQUALS", "=value"] {
            #expect(throws: StaticSimCamError.self) {
                try InjectionEnvironment.launchVariables(dylib: dylib, config: config, extra: [bad])
            }
        }
    }
}
