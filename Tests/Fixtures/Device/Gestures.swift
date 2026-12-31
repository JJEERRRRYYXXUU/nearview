#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
import XCTest

final class PhoneGestures: XCTestCase {
    @MainActor func testMagnifyDragAndFit() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = try XCTUnwrap(ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"])
        app.launchArguments = ["nearview-check", request, "gestures", "h264_realtime"]
        app.launch()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 45))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.exists)
        let fit = app.buttons["Viewport mode"]
        XCTAssertTrue(fit.isHittable)
        XCTAssertEqual(fit.value as? String, "Readable")
        Thread.sleep(forTimeInterval: 1.0)
        window.pinch(withScale: 2.0, velocity: 2.0)
        Thread.sleep(forTimeInterval: 0.5)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        start.press(forDuration: 0.2, thenDragTo: end)
        Thread.sleep(forTimeInterval: 0.6)
        fit.tap()
        XCTAssertTrue(disconnect.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.state, .runningForeground)
        Thread.sleep(forTimeInterval: 1.0)
    }
}
#endif
