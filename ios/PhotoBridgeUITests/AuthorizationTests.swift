import XCTest

final class AuthorizationTests: XCTestCase {
    @MainActor
    func testAuthorizeDisposableSimulator() throws {
        #if targetEnvironment(simulator)
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(device.hasPrefix("PhotoBridge-"), "Only for a disposable PhotoBridge simulator")
        let app = XCUIApplication()
        app.launchArguments = ["--test-usb", "--test-wifi", "--test-authorization"]
        app.launch()
        XCTAssertFalse(app.buttons["允许导出"].exists)
        let settings = app.buttons["connectionSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()
        let export = app.switches["allowAlbumExport"]
        XCTAssertTrue(export.waitForExistence(timeout: 8))
        XCTAssertEqual(export.value as? String, "0")
        let switchControl = export.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH[c] %@ OR label BEGINSWITH %@",
                                     "允许完全访问", "Allow Full Access", "允许访问所有照片")
        let allow = springboard.buttons.matching(fullAccess).firstMatch
        let inApp = app.buttons.matching(fullAccess).firstMatch
        switchControl.tap()
        for _ in 0..<6 {
            if allow.waitForExistence(timeout: 2), allow.isHittable {
                allow.tap()
                continue
            }
            if inApp.exists, inApp.isHittable {
                inApp.tap()
                continue
            }
            if export.value as? String == "1" { break }
        }
        guard export.value as? String == "1" else {
            add(XCTAttachment(screenshot: XCUIScreen.main.screenshot()))
            XCTFail("未能通过连接设置开启导出和照片完整访问")
            return
        }
        switchControl.tap()
        XCTAssertEqual(export.value as? String, "0")
        app.buttons["完成"].tap()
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
