import AppKit
import XCTest
@testable import Knippi

/// Michael 14.12.: „Ich möchte zukünftig auch Pop-Ups screenshotten können“ — an open Knippi
/// popover stays until the screen was sampled, then closes.
@MainActor
final class PopoverCaptureCloseTests: XCTestCase {
    private var item: NSStatusItem?

    override func tearDown() {
        item.map(NSStatusBar.system.removeStatusItem)
        item = nil
        super.tearDown()
    }

    private func openPopover() throws -> MenuBarPopoverController {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        let button = try XCTUnwrap(item.button)
        let controller = MenuBarPopoverController()
        controller.show(below: button)
        spin(0.1)
        XCTAssertTrue(controller.isShown, "precondition: popover open")
        return controller
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testStaysOpenUntilTheScreenIsSampledThenCloses() throws {
        let controller = try openPopover()
        controller.closeAfterCapture()
        spin(0.2)
        XCTAssertTrue(controller.isShown, "still open while the capture has not sampled the screen")
        NotificationCenter.default.post(name: .knippiCaptureDidSampleScreen, object: nil)
        spin(0.1)
        XCTAssertFalse(controller.isShown)
    }

    func testClosesAfterThreeSecondsWhenNothingIsSampled() throws {
        let controller = try openPopover()
        controller.closeAfterCapture()
        spin(2.5)
        XCTAssertTrue(controller.isShown)
        spin(0.8)
        XCTAssertFalse(controller.isShown)
    }

    func testPopoverIsVisibleToScreenshots() throws {
        let controller = try openPopover()
        XCTAssertEqual(controller.panelSharingType, .readOnly)
    }

    func testPopoverIsHiddenFromCapturesDuringARecording() throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        let controller = MenuBarPopoverController()
        controller.model.currentRecording = { .init(elapsed: 5, isPaused: false) }
        controller.show(below: try XCTUnwrap(item.button))
        spin(0.1)
        XCTAssertEqual(controller.panelSharingType, NSWindow.SharingType.none)
    }

    func testLiveCapturesStillCloseFirst() throws {
        let controller = try openPopover()
        controller.closeBeforeCapture()
        XCTAssertFalse(controller.isShown)
    }
}
