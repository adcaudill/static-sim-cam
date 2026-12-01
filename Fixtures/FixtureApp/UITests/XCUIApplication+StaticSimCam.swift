// Copy this file into your UI-test target to use static-sim-cam with XCUITest.
//
// Apps launched by XCUIApplication do not inherit `static-sim-cam arm`, so the
// camera is injected per launch instead:
//
//   eval "$(static-sim-cam env --xctest | sed 's/^/export /')"
//   xcodebuild test ...
//
// and in the test:
//
//   let app = XCUIApplication()
//   app.injectStaticSimCam()
//   app.launch()
//
// Without those variables (e.g. on a device, or when not set up) this is a no-op.

import Foundation
import XCTest

extension XCUIApplication {
    /// Forwards static-sim-cam's injection variables from the test runner's
    /// environment to the app's launch environment.
    func injectStaticSimCam() {
        let env = ProcessInfo.processInfo.environment
        guard let dylib = env["STATIC_SIM_CAM_DYLIB"], let config = env["STATIC_SIM_CAM_CONFIG"] else { return }
        let existing = launchEnvironment["DYLD_INSERT_LIBRARIES"]
        launchEnvironment["DYLD_INSERT_LIBRARIES"] = [existing, dylib].compactMap { $0 }.joined(separator: ":")
        launchEnvironment["STATIC_SIM_CAM_CONFIG"] = config
    }
}
