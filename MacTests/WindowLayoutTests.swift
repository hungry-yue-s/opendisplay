import CoreGraphics
import Foundation
import XCTest

final class WindowLayoutTests: XCTestCase {
    private let tabletBounds = CGRect(x: -2_242, y: 1_155, width: 1_600, height: 1_068)
    private let siblingBounds = CGRect(x: -3_008, y: -537, width: 3_008, height: 1_692)

    func testBelongsToDisplayChecksCenterAndOverlapAndMinimumSize() {
        let inside = CGRect(x: -2_087, y: 1_260, width: 1_397, height: 884)
        XCTAssertTrue(WindowLayoutGeometry.belongsToDisplay(inside, displayBounds: tabletBounds))

        // Mostly on sibling monitor above, only slightly dipping onto tablet.
        let mostlySibling = CGRect(x: -2_000, y: 800, width: 800, height: 500)
        XCTAssertFalse(WindowLayoutGeometry.belongsToDisplay(mostlySibling, displayBounds: tabletBounds))
        XCTAssertTrue(WindowLayoutGeometry.belongsToDisplay(mostlySibling, displayBounds: siblingBounds))

        // Tiny helper/chrome window under 50pt is ignored.
        let tiny = CGRect(x: -2_000, y: 1_200, width: 30, height: 30)
        XCTAssertFalse(WindowLayoutGeometry.belongsToDisplay(tiny, displayBounds: tabletBounds))
    }

    func testTargetFramePreservesSameSizeAndClampsRotatedSize() {
        let snap = WindowSnapshot(
            pid: 100,
            bundleIdentifier: "com.example.app",
            windowNumber: 42,
            title: "Doc",
            subrole: "AXStandardWindow",
            appWindowIndex: 0,
            relativeOriginX: 100,
            relativeOriginY: 80,
            width: 1_200,
            height: 800,
            sourceDisplayWidth: 1_600,
            sourceDisplayHeight: 1_068
        )

        let movedTarget = CGRect(x: -1_600, y: 982, width: 1_600, height: 1_068)
        XCTAssertEqual(
            WindowLayoutGeometry.targetFrame(for: snap, in: movedTarget),
            CGRect(x: -1_500, y: 1_062, width: 1_200, height: 800)
        )

        // Rotated portrait display (1068x1600): width clamped to 1068, frame stays inside display.
        let rotatedTarget = CGRect(x: -1_068, y: 0, width: 1_068, height: 1_600)
        let rotatedFrame = WindowLayoutGeometry.targetFrame(for: snap, in: rotatedTarget)
        XCTAssertEqual(rotatedFrame.width, 1_068)
        XCTAssertEqual(rotatedFrame.height, 800)
        XCTAssertTrue(rotatedTarget.contains(rotatedFrame))
    }

    func testMatcherPrioritizesWindowIDThenBundleTitleThenIndex() {
        let snaps = [
            WindowSnapshot(pid: 10, bundleIdentifier: "com.a", windowNumber: 101,
                           title: "Old Title", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 0, relativeOriginY: 0, width: 800, height: 600,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 20, bundleIdentifier: "com.b", windowNumber: 202,
                           title: "Notes", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 100, relativeOriginY: 100, width: 700, height: 500,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 30, bundleIdentifier: "com.c", windowNumber: nil,
                           title: "Before", subrole: "AXStandardWindow", appWindowIndex: 1,
                           relativeOriginX: 200, relativeOriginY: 100, width: 600, height: 400,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 40, bundleIdentifier: "com.closed", windowNumber: 404,
                           title: "Closed", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 0, relativeOriginY: 0, width: 600, height: 400,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068)
        ]

        let candidates = [
            // Same PID + windowNumber 101 even though title changed and index shifted.
            WindowCandidate(pid: 10, bundleIdentifier: "com.a", windowNumber: 101,
                            title: "New Title", subrole: "AXStandardWindow", appWindowIndex: 1),
            // Restarted app (new PID 99, new windowNumber 999), matched via bundleIdentifier + title.
            WindowCandidate(pid: 99, bundleIdentifier: "com.b", windowNumber: 999,
                            title: "Notes", subrole: "AXStandardWindow", appWindowIndex: 0),
            // Same PID 30, different title, no windowNumber -> matched by appWindowIndex 1.
            WindowCandidate(pid: 30, bundleIdentifier: "com.c", windowNumber: 309,
                            title: "After", subrole: "AXStandardWindow", appWindowIndex: 1),
            WindowCandidate(pid: 30, bundleIdentifier: "com.c", windowNumber: 308,
                            title: "Other", subrole: "AXStandardWindow", appWindowIndex: 0)
        ]

        let matches = WindowLayoutMatcher.match(snapshots: snaps, candidates: candidates)
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(matches[0].snapshotIndex, 0)
        XCTAssertEqual(matches[0].candidateIndex, 0)
        XCTAssertEqual(matches[1].snapshotIndex, 1)
        XCTAssertEqual(matches[1].candidateIndex, 1)
        XCTAssertEqual(matches[2].snapshotIndex, 2)
        XCTAssertEqual(matches[2].candidateIndex, 2)
    }

    func testStoreSaveTakeAndExpiration() {
        let suiteName = "WindowLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t0 = Date(timeIntervalSinceReferenceDate: 10_000)
        let snap = DisplayWindowSnapshot(
            capturedAt: t0,
            displayWidth: 1_600,
            displayHeight: 1_068,
            windows: [
                WindowSnapshot(pid: 10, bundleIdentifier: "com.a", windowNumber: 1,
                               title: "A", subrole: "AXStandardWindow", appWindowIndex: 0,
                               relativeOriginX: 10, relativeOriginY: 20, width: 800, height: 600,
                               sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068)
            ]
        )

        WindowLayoutStore.save(snap, for: "android:pad7", defaults: defaults)
        XCTAssertEqual(WindowLayoutStore.load(for: "android:pad7", now: t0 + 60, defaults: defaults), snap)

        // Expired snapshot (>24h) is discarded.
        XCTAssertNil(WindowLayoutStore.load(for: "android:pad7", now: t0 + 25 * 3600, defaults: defaults))

        // takeValidSnapshot consumes and removes the entry.
        WindowLayoutStore.save(snap, for: "android:pad7", defaults: defaults)
        XCTAssertEqual(WindowLayoutStore.takeValidSnapshot(for: "android:pad7", now: t0 + 10, defaults: defaults), snap)
        XCTAssertNil(WindowLayoutStore.load(for: "android:pad7", now: t0 + 10, defaults: defaults))
    }
}
