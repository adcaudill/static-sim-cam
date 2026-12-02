import ArgumentParser
import Foundation
import StaticSimCamCore

@main
struct StaticSimCam: ParsableCommand {
    static let version = staticSimCamVersion

    static let configuration = CommandConfiguration(
        commandName: "static-sim-cam",
        abstract: "Feed static images and test patterns to the iOS Simulator camera.",
        discussion: """
        Sources are still images, test patterns and generated barcodes only. \
        This tool never accesses a host camera.

        Source specs:
          pattern:bars | pattern:grid
          solid:#RRGGBB
          image:<path>
          qr:<text> | code128:<text> | pdf417:<text> | aztec:<text>

        Pass --json to any command for a single machine-readable JSON object on stdout.
        """,
        version: version,
        subcommands: [
            SetCommand.self, RenderCommand.self, LaunchCommand.self, ArmCommand.self,
            DisarmCommand.self, EnvCommand.self, StatusCommand.self, ResetCommand.self, DoctorCommand.self,
        ]
    )

    static func main() {
        do {
            var command = try parseAsRoot()
            try command.run()
        } catch let error as StaticSimCamError {
            Output.fail(error)
        } catch {
            // Usage errors, --help/--version and ExitCode are ArgumentParser's to report.
            exit(withError: error)
        }
    }
}

struct CommonOptions: ParsableArguments {
    @Option(name: .long, help: "Simulator: 'booted' (exactly one booted), a UDID, or a device name.")
    var device = "booted"

    @Flag(name: .long, help: "Emit a single JSON object on stdout.")
    var json = false
}
