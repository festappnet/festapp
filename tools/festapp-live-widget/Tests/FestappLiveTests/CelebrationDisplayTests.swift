import AppKit
@testable import FestappLive
import XCTest

final class CelebrationDisplayTests: XCTestCase {
    private let laptop = CelebrationDisplay(id: "laptop", name: "MacBook",
        frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 875))
    private let projector = CelebrationDisplay(id: "projector", name: "Projector",
        frame: NSRect(x: -1920, y: 100, width: 1920, height: 1080),
        visibleFrame: NSRect(x: -1920, y: 100, width: 1920, height: 1055))

    func testExplicitSelectionRemainsOnProjectorUntilItDisconnects() {
        let widget = laptop.widgetPosition(for: NSSize(width: 350, height: 224))
        XCTAssertEqual(CelebrationDisplay.target(in: [laptop, projector],
            selectedID: projector.id, widgetFrame: widget)?.frame, projector.frame)
        XCTAssertNil(CelebrationDisplay.target(in: [laptop], selectedID: projector.id, widgetFrame: widget))
        XCTAssertEqual(CelebrationDisplay.target(in: [projector, laptop],
            selectedID: projector.id, widgetFrame: widget)?.id, projector.id)
    }

    func testAutomaticSelectionFollowsMostOfWidgetAndRecoversOffscreen() {
        let widget = NSRect(x: -270, y: 500, width: 350, height: 224)
        XCTAssertEqual(CelebrationDisplay.target(in: [laptop, projector],
            selectedID: "", widgetFrame: widget)?.id, projector.id)
        XCTAssertEqual(CelebrationDisplay.target(in: [laptop], selectedID: "",
            widgetFrame: projector.widgetPosition(for: widget.size))?.id, laptop.id)
    }
}
