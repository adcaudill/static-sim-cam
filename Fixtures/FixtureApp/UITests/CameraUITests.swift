import XCTest

/// Launches the fixture via XCUIApplication, as a CI UI-test suite would, and
/// checks it sees the virtual camera. Injection uses the documented
/// `injectStaticSimCam()` helper, fed by `static-sim-cam env --xctest`.
///
/// Optional input (TEST_RUNNER_-prefixed for xcodebuild):
///   SSC_EXPECT_CODE expected decoded code, e.g. "org.iso.QRCode:hello"
final class CameraUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAppSeesVirtualCamera() throws {
        let env = ProcessInfo.processInfo.environment
        let app = XCUIApplication()
        app.injectStaticSimCam()
        // Diagnostics for Scripts/e2e-xcuitest.sh when a run fails.
        print("SSC-DIAG runner has STATIC_SIM_CAM_DYLIB: \(env["STATIC_SIM_CAM_DYLIB"] != nil); "
              + "app DYLD_INSERT_LIBRARIES: \(app.launchEnvironment["DYLD_INSERT_LIBRARIES"] ?? "<unset>")")
        app.launch()

        let device = app.staticTexts["device"]
        XCTAssertTrue(device.waitForExistence(timeout: 15), "fixture UI did not appear")
        wait(for: device, label: "device: Static Sim Cam (Back)")

        let frames = app.staticTexts["frames"]
        let flowing = NSPredicate(format: "label != %@", "frames: 0")
        wait(for: [XCTNSPredicateExpectation(predicate: flowing, object: frames)], timeout: 10)

        if let code = env["SSC_EXPECT_CODE"] {
            wait(for: app.staticTexts["code"], label: "code: \(code)")
        }
    }

    @MainActor
    private func wait(for element: XCUIElement, label: String, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label),
                                                    object: element)
        if XCTWaiter().wait(for: [expectation], timeout: timeout) != .completed {
            XCTFail("expected label '\(label)', got '\(element.label)'")
        }
    }
}
