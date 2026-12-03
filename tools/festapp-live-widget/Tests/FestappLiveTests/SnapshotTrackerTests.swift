import FestappLiveCore
import XCTest

final class SnapshotTrackerTests: XCTestCase {
    func testInitialSnapshotCountsUniqueParticipantsWithoutCelebrating() {
        var tracker = SnapshotTracker()
        let first = participant("first", seconds: "01")
        let second = participant("second", seconds: "02")

        let initial = tracker.update([first, second, first])

        XCTAssertEqual(initial.count, 2)
        XCTAssertTrue(initial.arrivals.isEmpty)
        XCTAssertTrue(tracker.update([second, first]).arrivals.isEmpty)
    }

    func testNewParticipantCelebratesEvenWhenTheCountStaysTheSame() {
        var tracker = SnapshotTracker()
        let departing = participant("departing", seconds: "01")
        let arriving = participant("arriving", seconds: "02", name: "Eliška Veselá")
        _ = tracker.update([departing])

        let change = tracker.update([arriving, arriving])

        XCTAssertEqual(change.count, 1)
        XCTAssertEqual(change.arrivals.map(\.id), ["arriving"])
        XCTAssertEqual(change.arrivals.first?.name, "Eliška Veselá")
        XCTAssertTrue(tracker.update([arriving]).arrivals.isEmpty)
    }

    func testRemovingThenReadmittingParticipantCelebratesOnceOnReadmission() {
        var tracker = SnapshotTracker()
        let member = participant("member", seconds: "01")
        _ = tracker.update([member])

        let removal = tracker.update([])
        let readmission = tracker.update([member])

        XCTAssertEqual(removal.count, 0)
        XCTAssertTrue(removal.arrivals.isEmpty)
        XCTAssertEqual(readmission.count, 1)
        XCTAssertEqual(readmission.arrivals.map(\.id), ["member"])
        XCTAssertTrue(tracker.update([member]).arrivals.isEmpty)
    }

    func testFirstArrivalsAfterAnEmptyBaselineAreSortedMostRecentFirst() {
        var tracker = SnapshotTracker()
        let initial = tracker.update([])
        let first = participant("first", seconds: "01")
        let second = participant("second", seconds: "02")
        let third = participant("third", seconds: "03")

        let change = tracker.update([second, first, third])

        XCTAssertEqual(initial.count, 0)
        XCTAssertTrue(initial.arrivals.isEmpty)
        XCTAssertEqual(change.count, 3)
        XCTAssertEqual(change.arrivals.map(\.id), ["third", "second", "first"])
    }

    private func participant(_ id: String, seconds: String, name: String? = nil) -> Participant {
        Participant(id: id, createdAt: "2026-12-03T18:00:\(seconds)Z", name: name)
    }
}
