import XCTest

final class AuthorizationTests: XCTestCase {
    @MainActor
    func testAuthorizeDisposableSimulator() throws {
        #if targetEnvironment(simulator)
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(device.hasPrefix("PhotoBridge-"), "Only for a disposable PhotoBridge simulator")
        let app = XCUIApplication()
        app.launchArguments = ["--test-authorization"]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let label = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH[c] %@ OR label BEGINSWITH %@", "允许完全访问", "Allow Full Access", "允许访问所有照片")
        let allow = springboard.buttons.matching(label).firstMatch
        let inApp = app.buttons.matching(label).firstMatch
        let granted = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "测试图库已授权")
        ).firstMatch
        for _ in 0..<5 {
            if granted.waitForExistence(timeout: 2) { break }
            // SpringBoard may expose the button during the opening animation
            // and ignore the first tap. Recheck the grant after each tap.
            if allow.waitForExistence(timeout: 3), allow.isHittable {
                allow.tap()
            } else if inApp.exists, inApp.isHittable {
                inApp.tap()
            }
        }
        if !granted.waitForExistence(timeout: 15) {
            add(XCTAttachment(screenshot: XCUIScreen.main.screenshot()))
            XCTFail("未能授权测试图库")
        }
        app.terminate()
        app.launchArguments = ["--test-usb", "--test-wifi"]
        app.launch()
        let pause = app.buttons["暂停"]
        XCTAssertTrue(pause.waitForExistence(timeout: 12))
        pause.tap()
        let reset = app.buttons["重置配对"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let cancel = alert.buttons["取消"], approve = alert.buttons["确认重置"]
        XCTAssertTrue(cancel.exists && approve.exists)
        XCTAssertLessThan(cancel.frame.midX, approve.frame.midX)
        XCTAssertLessThan(abs(alert.frame.midY - app.frame.midY), app.frame.height * 0.18)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Reset confirmation"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        cancel.tap()
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        app.terminate()
        #else
        throw XCTSkip("Simulator only")
        #endif
    }
}
