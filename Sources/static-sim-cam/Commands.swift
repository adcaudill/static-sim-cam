import ArgumentParser
import Foundation
import StaticSimCamCore

// MARK: - set

struct SetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set the camera source for a simulator. Running injected apps pick it up live.",
        discussion: """
        The source can be omitted to change only other settings, e.g.
          static-sim-cam set --lenses ultrawide,wide,tele
          static-sim-cam set --photo-metadata iphone
        """)

    @Argument(help: "Source spec, e.g. pattern:grid, solid:#FF0000, image:./photo.png, qr:hello")
    var source: String?

    @Option(help: "Camera position: back or front. Front falls back to back when unset.")
    var position: CameraPosition = .back

    @Option(help: "Image scaling: fill (crop to cover) or fit (letterbox).")
    var fit = "fill"

    @Option(help: "Frame width in pixels.") var width: Int?
    @Option(help: "Frame height in pixels.") var height: Int?

    @Option(help: ArgumentHelp(
        "Back-camera lenses, e.g. ultrawide,wide,tele. More than one also adds the matching virtual device (triple, dual wide, dual). 'wide' restores the single camera.",
        valueName: "lenses"))
    var lenses: String?

    @Option(help: ArgumentHelp(
        "Photo metadata: minimal (default), iphone (capture time, lens and exposure EXIF, MakerNote) or iphone-location (iphone plus a fixed GPS block).",
        valueName: "profile"))
    var photoMetadata: String?

    @Option(help: ArgumentHelp(
        "JSON file of ImageIO properties merged over the photo metadata profile, e.g. {\"{Exif}\": {\"LensModel\": \"x\"}}.",
        valueName: "path"))
    var photoMetadataFile: String?

    @OptionGroup var common: CommonOptions

    func run() throws {
        if source == nil, width == nil, height == nil, lenses == nil, photoMetadata == nil, photoMetadataFile == nil {
            throw StaticSimCamError.invalidArgument("give a source spec, or at least one setting to change")
        }
        let device = try Simctl().resolve(common.device)
        let store = DeviceStore()
        var config = try store.load(udid: device.udid) ?? CameraConfig()
        if let source {
            var parsed = try Source.parse(spec: source, fit: fit)
            if parsed.type == "image", let path = parsed.path {
                parsed.path = try store.importImage(at: path, udid: device.udid)
            }
            config.sources[position.rawValue] = parsed
        }
        if let width { config.width = width }
        if let height { config.height = height }
        if let lenses {
            let parsed = try Lens.parse(lenses)
            config.lenses = parsed == ["wide"] ? nil : parsed
        }
        if photoMetadata != nil || photoMetadataFile != nil {
            // A new profile alone replaces earlier overrides; a file alone keeps the profile.
            let profile = photoMetadata ?? config.photoMetadata?.profile ?? "minimal"
            guard PhotoMetadata.profiles.contains(profile) else {
                throw StaticSimCamError.invalidArgument(
                    "unknown photo metadata profile '\(profile)' (expected \(PhotoMetadata.profiles.joined(separator: "|")))")
            }
            var properties = photoMetadata == nil ? config.photoMetadata?.properties : nil
            if let photoMetadataFile {
                let url = URL(fileURLWithPath: photoMetadataFile)
                let data: Data
                do { data = try Data(contentsOf: url) } catch {
                    throw StaticSimCamError.io("cannot read \(photoMetadataFile): \(error.localizedDescription)")
                }
                guard case .object? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                    throw StaticSimCamError.invalidArgument("\(photoMetadataFile) must contain a JSON object")
                }
                properties = try JSONDecoder().decode(JSONValue.self, from: data)
            }
            config.photoMetadata = profile == "minimal" && properties == nil
                ? nil : PhotoMetadata(profile: profile, properties: properties)
        }
        try store.save(config, udid: device.udid)

        struct Result: Encodable { let udid: String; let position: String; let config: CameraConfig }
        let what = source.map { "\(position.rawValue) camera ← \($0)" } ?? "settings updated"
        Output.emit(Result(udid: device.udid, position: position.rawValue, config: config),
                    human: "\(device.name) (\(device.udid)) \(what)")
    }
}

extension CameraPosition: ExpressibleByArgument {}

// MARK: - render

struct RenderCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "render",
        abstract: "Render a frame to PNG exactly as the simulator camera will show it.",
        discussion: "With a source spec, renders that spec. Without one, renders the simulator's current config.")

    @Argument(help: "Optional source spec. Omit to render the device's configured source.")
    var source: String?

    @Option(name: .shortAndLong, help: "Output PNG path.")
    var out: String

    @Option(help: "Camera position to render when using the device config.")
    var position: CameraPosition = .back

    @Option(help: "Image scaling for an image: spec (fill|fit).") var fit = "fill"
    @Option(help: "Frame width in pixels (default 1920).") var width: Int?
    @Option(help: "Frame height in pixels (default 1440).") var height: Int?

    @OptionGroup var common: CommonOptions

    func run() throws {
        var src: Source
        var config = CameraConfig()
        if let source {
            src = try Source.parse(spec: source, fit: fit)
            if src.type == "image", let path = src.path {
                src.path = URL(fileURLWithPath: path).standardizedFileURL.path
            }
        } else {
            let device = try Simctl().resolve(common.device)
            config = try DeviceStore().load(udid: device.udid) ?? CameraConfig()
            src = config.sources[position.rawValue] ?? config.sources["back"]
                ?? Source(type: "pattern", pattern: "grid")
        }
        let w = width ?? config.width, h = height ?? config.height
        do {
            try FrameRenderer.renderPNG(source: src, width: w, height: h, to: out)
        } catch let error as StaticSimCamError {
            throw error
        } catch {
            throw StaticSimCamError.invalidArgument(error.localizedDescription)
        }
        struct Result: Encodable { let path: String; let width: Int; let height: Int; let source: Source }
        Output.emit(Result(path: out, width: w, height: h, source: src), human: "wrote \(out) (\(w)×\(h))")
    }
}

// MARK: - launch

struct LaunchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch",
        abstract: "Launch an app with the virtual camera injected into that process only.",
        discussion: """
        Arguments after `--` are passed to the app, e.g.
          static-sim-cam launch com.example.app --grant-camera -- -someDebugFlag value
        """)

    @Argument(help: "Bundle identifier of the installed app.")
    var bundleID: String

    @Flag(help: "Grant camera permission first so no prompt blocks automation.")
    var grantCamera = false

    @Flag(inversion: .prefixedNo, help: "Terminate an already-running instance first.")
    var terminateRunning = true

    @Option(name: .customLong("env"), help: ArgumentHelp(
        "Extra environment variable for the app (repeatable). A DYLD_INSERT_LIBRARIES value is merged with ours.",
        valueName: "KEY=VALUE"))
    var environment: [String] = []

    @OptionGroup var common: CommonOptions

    @Argument(parsing: .postTerminator, help: "Arguments passed to the app (after `--`).")
    var appArguments: [String] = []

    func run() throws {
        let simctl = Simctl()
        let device = try simctl.resolve(common.device)
        let dylib = try DylibLocator.locate()
        let env = try InjectionEnvironment.launchVariables(
            dylib: dylib, config: DeviceStore().paths.configFile(device.udid), extra: environment)
        if grantCamera {
            try simctl.grantCamera(bundleID: bundleID, udid: device.udid)
        }
        let output = try simctl.launch(bundleID: bundleID, udid: device.udid, environment: env,
                                       arguments: appArguments, terminateRunning: terminateRunning)
        let pid = output.split(separator: ":").last.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        struct Result: Encodable { let udid: String; let bundleID: String; let pid: Int?; let dylib: String }
        Output.emit(Result(udid: device.udid, bundleID: bundleID, pid: pid, dylib: dylib.path),
                    human: "launched \(bundleID) on \(device.name)" + (pid.map { " (pid \($0))" } ?? ""))
    }
}

// MARK: - arm / disarm

struct ArmCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "arm",
        abstract: "Inject into every app launched on this simulator (e.g. by XCUITest) until it shuts down.",
        discussion: "Merges with any existing DYLD_INSERT_LIBRARIES. Apps already running must be relaunched.")

    @OptionGroup var common: CommonOptions

    func run() throws {
        let simctl = Simctl()
        let device = try simctl.resolve(common.device)
        let dylib = try DylibLocator.locate()
        let current = try simctl.getenv(InjectionEnvironment.dyldKey, udid: device.udid)
        let merged = InjectionEnvironment.adding(dylib.path, to: current)
        try simctl.setenv(InjectionEnvironment.dyldKey, merged, udid: device.udid)
        try simctl.setenv(InjectionEnvironment.configKey, DeviceStore().paths.configFile(device.udid).path,
                          udid: device.udid)
        struct Result: Encodable { let udid: String; let armed: Bool; let dyldInsertLibraries: String }
        Output.emit(Result(udid: device.udid, armed: true, dyldInsertLibraries: merged),
                    human: "armed \(device.name) (\(device.udid)); relaunch apps to pick it up")
    }
}

struct DisarmCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disarm",
        abstract: "Remove simulator-wide injection, leaving other tools' libraries in place.")

    @OptionGroup var common: CommonOptions

    func run() throws {
        let simctl = Simctl()
        let device = try simctl.resolve(common.device)
        let current = try simctl.getenv(InjectionEnvironment.dyldKey, udid: device.udid)
        if let remaining = InjectionEnvironment.removingOurs(from: current) {
            try simctl.setenv(InjectionEnvironment.dyldKey, remaining, udid: device.udid)
        } else {
            try simctl.unsetenv(InjectionEnvironment.dyldKey, udid: device.udid)
        }
        try simctl.unsetenv(InjectionEnvironment.configKey, udid: device.udid)
        struct Result: Encodable { let udid: String; let armed: Bool }
        Output.emit(Result(udid: device.udid, armed: false), human: "disarmed \(device.name) (\(device.udid))")
    }
}

// MARK: - env

struct EnvCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "env",
        abstract: "Print the environment variables that inject the camera into one process.",
        discussion: """
        For launchers this tool does not drive itself, e.g. an Xcode scheme's environment or \
        SIMCTL_CHILD_-prefixed variables for `xcrun simctl launch`.

        XCUITest: apps launched by XCUIApplication do not inherit `arm`. Pass --xctest and export \
        the output before `xcodebuild test`; the variables reach the test runner, and the \
        XCUIApplication extension in the README forwards them to the app.

        Human output is shell-quoted KEY='value' lines: `eval "$(static-sim-cam env | sed 's/^/export /')"`.
        """)

    @Flag(help: "Emit TEST_RUNNER_-prefixed variables for `xcodebuild test` (see discussion).")
    var xctest = false

    @OptionGroup var common: CommonOptions

    func run() throws {
        let device = try Simctl().resolve(common.device)
        let dylib = try DylibLocator.locate()
        let config = DeviceStore().paths.configFile(device.udid)
        let vars = xctest
            ? InjectionEnvironment.testRunnerVariables(dylib: dylib, config: config)
            : InjectionEnvironment.variables(dylib: dylib, config: config)
        struct Result: Encodable { let udid: String; let environment: [String: String] }
        Output.emit(Result(udid: device.udid, environment: vars),
                    human: vars.sorted { $0.key < $1.key }.map { "\($0.key)=\(shellQuote($0.value))" }
                        .joined(separator: "\n"))
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - status

struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show each booted simulator's camera config and whether it is armed.")

    @Flag(name: .long, help: "Emit a single JSON object on stdout.")
    var json = false

    func run() throws {
        let simctl = Simctl()
        let store = DeviceStore()
        struct Entry: Encodable { let device: SimDevice; let armed: Bool; let config: CameraConfig? }
        let entries = try simctl.bootedDevices().map { device in
            let env = try? simctl.getenv(InjectionEnvironment.dyldKey, udid: device.udid)
            return Entry(device: device, armed: InjectionEnvironment.containsOurs(env),
                         config: try store.load(udid: device.udid))
        }
        struct Result: Encodable { let devices: [Entry] }
        let human = entries.isEmpty ? "no booted simulators" : entries.map { e in
            let source = e.config?.sources["back"].map(describe) ?? "default (pattern:grid)"
            return "\(e.device.name) \(e.device.udid) [\(e.device.runtime)] armed=\(e.armed) back=\(source)"
        }.joined(separator: "\n")
        Output.emit(Result(devices: entries), human: human)
    }

    private func describe(_ s: Source) -> String {
        switch s.type {
        case "pattern": "pattern:\(s.pattern ?? "")"
        case "solid": "solid:\(s.color ?? "")"
        case "image": "image:\(s.path ?? "") (\(s.fit ?? "fill"))"
        default: "\(s.symbology ?? "code"):\(s.payload ?? "")"
        }
    }
}

// MARK: - reset

struct ResetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reset",
        abstract: "Delete a simulator's config and imported images (it reverts to the grid pattern).")

    @OptionGroup var common: CommonOptions

    func run() throws {
        let device = try Simctl().resolve(common.device)
        try DeviceStore().reset(udid: device.udid)
        struct Result: Encodable { let udid: String; let reset: Bool }
        Output.emit(Result(udid: device.udid, reset: true), human: "reset \(device.name) (\(device.udid))")
    }
}

// MARK: - doctor

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the toolchain, the injection dylib and booted simulators.")

    @Flag(name: .long, help: "Emit a single JSON object on stdout.")
    var json = false

    struct Check: Encodable { let name: String; let ok: Bool; let detail: String }

    func run() throws {
        var checks: [Check] = []

        func check(_ name: String, _ body: () throws -> String) {
            do { checks.append(Check(name: name, ok: true, detail: try body())) }
            catch let e as StaticSimCamError { checks.append(Check(name: name, ok: false, detail: e.description)) }
            catch { checks.append(Check(name: name, ok: false, detail: error.localizedDescription)) }
        }

        check("xcode") {
            try Shell.run("/usr/bin/xcrun", ["xcodebuild", "-version"])
                .split(separator: "\n").joined(separator: " ")
        }
        check("booted-simulators") {
            let devices = try Simctl().bootedDevices()
            return devices.isEmpty ? "none booted" : devices.map { "\($0.name) [\($0.runtime)]" }.joined(separator: ", ")
        }
        var dylibPath: String?
        check("dylib") {
            let url = try DylibLocator.locate()
            dylibPath = url.path
            return url.path
        }
        if let dylibPath {
            check("dylib-platform") {
                let out = try Shell.run("/usr/bin/xcrun", ["vtool", "-show-build", dylibPath])
                guard out.contains("IOSSIMULATOR") else {
                    throw StaticSimCamError.io("dylib is not built for the iOS Simulator")
                }
                return "IOSSIMULATOR"
            }
            check("dylib-archs") {
                try Shell.run("/usr/bin/lipo", ["-archs", dylibPath]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let ok = checks.allSatisfy(\.ok)
        struct Result: Encodable { let ok: Bool; let version: String; let checks: [Check] }
        Output.emit(Result(ok: ok, version: StaticSimCam.version, checks: checks),
                    human: checks.map { "\($0.ok ? "✓" : "✗") \($0.name): \($0.detail)" }.joined(separator: "\n"))
        if !ok { throw ExitCode(1) }
    }
}
