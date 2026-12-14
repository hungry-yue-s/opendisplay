import CoreGraphics
import XCTest

final class OriginRestoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    private let saved = CGPoint(x: -2_242, y: 1_155)
    private let macDefault = CGPoint(x: 1_512, y: 0)

    func testDelayedFirstTickStartsWindowOnFirstTick() {
        var restore = OriginRestore(target: saved)

        // A 10s WindowServer stall must not expire the 6s restore window before
        // the first tick ever runs (#392).
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 10), .apply(saved))
        restore.settled(at: saved)
        XCTAssertEqual(restore.tick(origin: saved, now: t0 + 14), .none)
        XCTAssertEqual(restore.tick(origin: saved, now: t0 + 20), .none)
    }

    func testMacOSRestoreInsideWindowIsOverridden() {
        var restore = OriginRestore(target: saved)
        XCTAssertEqual(restore.tick(origin: saved, now: t0), .none)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 3), .apply(saved))
    }

    func testDragAfterWindowIsReported() {
        var restore = OriginRestore(target: saved)
        XCTAssertEqual(restore.tick(origin: saved, now: t0), .none)

        let dragged = CGPoint(x: 1_512, y: 0)
        XCTAssertEqual(restore.tick(origin: dragged, now: t0 + 7), .report(dragged))
        XCTAssertEqual(restore.tick(origin: dragged, now: t0 + 9), .none)
    }

    func testFirstContactReportsInitialSpot() {
        var restore = OriginRestore(target: nil)

        XCTAssertEqual(restore.tick(origin: macDefault, now: t0), .report(macDefault))
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 2), .none)
    }

    func testRearmAfterResizeRestartsWindowOnNextTick() {
        var restore = OriginRestore(target: saved)
        XCTAssertEqual(restore.tick(origin: saved, now: t0), .none)

        let resized = CGPoint(x: -198, y: -1_152)
        restore.rearm(at: resized)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 30), .apply(resized))
        restore.settled(at: resized)
        XCTAssertEqual(restore.tick(origin: resized, now: t0 + 40), .none)
    }

    func testFailedApplyWindowExpiryDoesNotReportMacDefault() {
        var restore = OriginRestore(target: saved)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0), .apply(saved))
        // Never settled; once 6s pass, the OS spot becomes baseline without
        // emitting .report.
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 7), .none)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 9), .none)
    }

    func testResetTargetAfterTopologyChangeEnforcesWithoutReportingOnExpiry() {
        var restore = OriginRestore(target: nil)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0), .report(macDefault))

        let fourDisplaySpot = CGPoint(x: -2_242, y: 1_155)
        restore.resetTarget(fourDisplaySpot)
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 1), .apply(fourDisplaySpot))
        // Even if enforcement didn't settle before window expiry, it won't report macDefault.
        XCTAssertEqual(restore.tick(origin: macDefault, now: t0 + 8), .none)
    }

    func testObserveUpdatesBaselineWithoutReporting() {
        var restore = OriginRestore(target: saved)
        XCTAssertEqual(restore.tick(origin: saved, now: t0), .none)

        let oneDisplaySpot = CGPoint(x: -1_600, y: 982)
        restore.observe(oneDisplaySpot)
        XCTAssertEqual(restore.tick(origin: oneDisplaySpot, now: t0 + 1), .none)
    }
}
