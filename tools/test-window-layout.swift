import CoreGraphics
import Foundation

@main
struct WindowLayoutChecks {
    static func main() {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            count += 1
            print("PASS \(message)")
        }

        let tabletBounds = CGRect(x: -2_242, y: 1_155, width: 1_600, height: 1_068)
        let siblingBounds = CGRect(x: -3_008, y: -537, width: 3_008, height: 1_692)

        // 1. Display ownership geometry
        check(
            WindowLayoutGeometry.belongsToDisplay(
                CGRect(x: -2_087, y: 1_260, width: 1_397, height: 884),
                displayBounds: tabletBounds
            ),
            "window inside tablet belongs to tablet"
        )
        let mostlySibling = CGRect(x: -2_000, y: 800, width: 800, height: 500)
        check(
            !WindowLayoutGeometry.belongsToDisplay(mostlySibling, displayBounds: tabletBounds)
                && WindowLayoutGeometry.belongsToDisplay(mostlySibling, displayBounds: siblingBounds),
            "window mostly on sibling display is excluded from tablet"
        )
        check(
            !WindowLayoutGeometry.belongsToDisplay(
                CGRect(x: -2_000, y: 1_200, width: 30, height: 30),
                displayBounds: tabletBounds
            ),
            "tiny window under 50pt is ignored"
        )

        // 2. Target frame calculation & clamping
        let snap = WindowSnapshot(
            pid: 100, bundleIdentifier: "com.example.app", windowNumber: 42,
            title: "Doc", subrole: "AXStandardWindow", appWindowIndex: 0,
            relativeOriginX: 100, relativeOriginY: 80, width: 1_200, height: 800,
            sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068
        )
        check(
            WindowLayoutGeometry.targetFrame(for: snap, in: CGRect(x: -1_600, y: 982, width: 1_600, height: 1_068))
                == CGRect(x: -1_500, y: 1_062, width: 1_200, height: 800),
            "same-size display preserves relative origin"
        )
        let rotatedTarget = CGRect(x: -1_068, y: 0, width: 1_068, height: 1_600)
        let rotatedFrame = WindowLayoutGeometry.targetFrame(for: snap, in: rotatedTarget)
        check(
            rotatedFrame.width == 1_068 && rotatedTarget.contains(rotatedFrame),
            "rotated display clamps width and keeps frame inside bounds"
        )

        // 3. Matching precedence
        let snaps = [
            WindowSnapshot(pid: 10, bundleIdentifier: "com.a", windowNumber: 101,
                           title: "Old", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 0, relativeOriginY: 0, width: 800, height: 600,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 20, bundleIdentifier: "com.b", windowNumber: 202,
                           title: "Notes", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 10, relativeOriginY: 10, width: 700, height: 500,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 30, bundleIdentifier: "com.c", windowNumber: nil,
                           title: "Before", subrole: "AXStandardWindow", appWindowIndex: 1,
                           relativeOriginX: 20, relativeOriginY: 20, width: 600, height: 400,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068),
            WindowSnapshot(pid: 40, bundleIdentifier: "com.closed", windowNumber: 404,
                           title: "Gone", subrole: "AXStandardWindow", appWindowIndex: 0,
                           relativeOriginX: 0, relativeOriginY: 0, width: 600, height: 400,
                           sourceDisplayWidth: 1_600, sourceDisplayHeight: 1_068)
        ]
        let candidates = [
            WindowCandidate(pid: 10, bundleIdentifier: "com.a", windowNumber: 101,
                            title: "Renamed", subrole: "AXStandardWindow", appWindowIndex: 1),
            WindowCandidate(pid: 99, bundleIdentifier: "com.b", windowNumber: 999,
                            title: "Notes", subrole: "AXStandardWindow", appWindowIndex: 0),
            WindowCandidate(pid: 30, bundleIdentifier: "com.c", windowNumber: 309,
                            title: "After", subrole: "AXStandardWindow", appWindowIndex: 1)
        ]
        let matches = WindowLayoutMatcher.match(snapshots: snaps, candidates: candidates)
        check(
            matches.count == 3
                && matches[0] == (0, 0)
                && matches[1] == (1, 1)
                && matches[2] == (2, 2),
            "matcher resolves windowNumber, bundle+title, and PID+index in priority order"
        )

        // 4. Persistence + expiration + takeValidSnapshot
        let suiteName = "WindowLayoutChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t0 = Date(timeIntervalSinceReferenceDate: 10_000)
        let saved = DisplayWindowSnapshot(
            capturedAt: t0, displayWidth: 1_600, displayHeight: 1_068,
            windows: [snaps[0]]
        )
        WindowLayoutStore.save(saved, for: "android:pad7", defaults: defaults)
        check(
            WindowLayoutStore.load(for: "android:pad7", now: t0 + 60, defaults: defaults) == saved,
            "store loads valid snapshot"
        )
        check(
            WindowLayoutStore.load(for: "android:pad7", now: t0 + 25 * 3600, defaults: defaults) == nil,
            "store expires snapshots older than 24h"
        )
        WindowLayoutStore.save(saved, for: "android:pad7", defaults: defaults)
        check(
            WindowLayoutStore.takeValidSnapshot(for: "android:pad7", now: t0 + 10, defaults: defaults) == saved
                && WindowLayoutStore.load(for: "android:pad7", now: t0 + 10, defaults: defaults) == nil,
            "takeValidSnapshot consumes and removes stored snapshot"
        )

        print("\(count) window layout checks passed")
    }
}
