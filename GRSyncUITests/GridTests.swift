import XCTest

/// Taps through the grid against tools/fake_camera.py on port 8765, for screenshots taken alongside.
final class GridTests: XCTestCase {
	func testSelectAndSync() {
		let app = XCUIApplication()
		app.launchArguments = ["-cameraHost", "127.0.0.1:8765"]
		app.launch()
		app.buttons["Connect"].tap()
		XCTAssertTrue(app.buttons["Select"].waitForExistence(timeout: 20))
		sleep(3)
		app.buttons["Select"].tap()
		for name in ["R0000224.JPG", "R0000222.JPG", "R0000219.JPG"] { app.otherElements[name].firstMatch.tap() }
		sleep(2)
		app.buttons["Sync 3"].tap()
		XCTAssertTrue(app.buttons["Stop"].waitForExistence(timeout: 10))
		XCTAssertTrue(app.buttons["Select"].waitForExistence(timeout: 60))
		sleep(3)
		app.otherElements["R0000223.JPG"].firstMatch.tap()
		sleep(4)
		app.swipeDown(velocity: .fast)
		sleep(1)
		app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sync everything'")).firstMatch.tap()
		sleep(6)
	}
}
