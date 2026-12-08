import XCTest

final class VirtHarborUITests: XCTestCase {
    @MainActor
    func testConnectFormInEnglish() {
        checkConnectForm(
            language: "en", locale: "en_US",
            heading: "Connect to a QEMU Host", connectLabel: "Connect", cancelLabel: "Cancel"
        )
    }

    @MainActor
    func testConnectFormInRussian() {
        checkConnectForm(
            language: "ru", locale: "ru_RU",
            heading: "Подключить хост QEMU", connectLabel: "Подключиться", cancelLabel: "Отмена"
        )
    }

    @MainActor
    private func checkConnectForm(
        language: String, locale: String, heading: String, connectLabel: String, cancelLabel: String
    ) {
        let app = XCUIApplication()
        app.launchArguments = ["-sshHostProfiles", "", "-sshProfile", "", "-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        app.launch()
        let openForm = app.buttons["connectHost"]
        XCTAssertTrue(openForm.waitForExistence(timeout: 5))
        XCTAssertEqual(openForm.label, connectLabel)
        openForm.click()

        let host = app.textFields["sshHost"]
        XCTAssertTrue(host.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(app.staticTexts[heading].exists)
        let connect = app.buttons["submitForm"]
        XCTAssertEqual(connect.label, connectLabel)
        XCTAssertFalse(connect.isEnabled)

        let cancel = app.buttons["cancelConnection"]
        XCTAssertEqual(cancel.label, cancelLabel)
        cancel.click()
        XCTAssertTrue(host.waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testConsoleInLibrary() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["HARBOR_TEST_SSH_HOST"], let name = env["HARBOR_TEST_DOMAIN"] else {
            throw XCTSkip("Set an SSH profile and a running test domain.")
        }
        let profile = ["host": host, "user": env["HARBOR_TEST_SSH_USER"] ?? "", "port": ""]
        let bytes = try JSONEncoder().encode(profile)
        let app = XCUIApplication()
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        app.launchArguments = ["-sshHostProfiles", "", "-sshProfile", "<" + hex + ">"]
        app.launch()
        let library = app.windows.firstMatch
        let machine = library.staticTexts[name].firstMatch
        XCTAssertTrue(machine.waitForExistence(timeout: 20))
        machine.click()
        for _ in 0..<2 {
            library.buttons["heroPlayButton"].click()
            let display = library.descendants(matching: .any)["guestFramebuffer"].firstMatch
            XCTAssertTrue(display.waitForExistence(timeout: 15))
            XCTAssertEqual(app.windows.count, 1)
            library.buttons["showVMDetails"].click()
            XCTAssertTrue(library.buttons["heroPlayButton"].waitForExistence(timeout: 5))
        }
    }
}
