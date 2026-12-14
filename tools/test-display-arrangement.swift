import CoreGraphics
import Foundation

@main
struct DisplayArrangementChecks {
    static func main() {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            count += 1
            print("PASS \(message)")
        }

        let main = CGRect(x: 0, y: 0, width: 1_512, height: 982)
        let ext4K = CGRect(x: -3_008, y: -537, width: 3_008, height: 1_692)
        let extVert = CGRect(x: -4_448, y: -1_030, width: 1_440, height: 2_560)
        let tabletSize = CGSize(width: 1_600, height: 1_068)
        let bootstrapSize = CGSize(width: 1_348, height: 900)

        // 1. Cross-axis overlap check on side(of:relativeTo:)
        check(
            DisplayArrangement.inferredMainDisplaySide(
                of: CGRect(x: -1_600, y: 1_155, width: 1_600, height: 1_068),
                relativeTo: main
            ) == nil,
            "disjoint Y range at x=0 is not misclassified as .left"
        )
        check(
            DisplayArrangement.inferredMainDisplaySide(
                of: CGRect(x: 1_512, y: -588, width: 1_278, height: 588),
                relativeTo: main
            ) == .right,
            "corner attachment at (1512, -588) remains .right"
        )

        // 2. Topology ID determinism
        let t1 = DisplayArrangement.topologyID(for: ["MAIN:main"])
        let t4a = DisplayArrangement.topologyID(for: ["MAIN:main", "EXT1:ext", "EXT2:ext"])
        let t4b = DisplayArrangement.topologyID(for: ["EXT2:ext", "MAIN:main", "EXT1:ext"])
        check(t4a == t4b && t1 != t4a, "topologyID is order-independent and distinguishes monitor sets")

        // 3. Topology-scoped save/origin + bootstrap preservation
        let suiteName = "DisplayArrangementChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DisplayArrangement.save(origin: CGPoint(x: -2_242, y: 1_155),
                                size: tabletSize, device: "pad7",
                                topology: t4a, main: main, defaults: defaults)
        DisplayArrangement.save(origin: CGPoint(x: -1_600, y: 982),
                                size: tabletSize, device: "pad7",
                                topology: t1, main: main, defaults: defaults)

        check(
            DisplayArrangement.origin(for: tabletSize, device: "pad7", topology: t4a,
                                      main: main, otherDisplays: [main, ext4K, extVert], defaults: defaults)
                == CGPoint(x: -2_242, y: 1_155),
            "4-display topology returns (-2242, 1155)"
        )
        check(
            DisplayArrangement.origin(for: tabletSize, device: "pad7", topology: t1,
                                      main: main, otherDisplays: [main], defaults: defaults)
                == CGPoint(x: -1_600, y: 982),
            "1-display topology keeps its own (-1600, 982)"
        )
        let bootOrigin = DisplayArrangement.origin(
            for: bootstrapSize, device: "pad7", topology: t4a,
            main: main, otherDisplays: [main, ext4K, extVert], defaults: defaults
        )
        check(bootOrigin?.y == 1_155, "bootstrap 1348x900 under 4-display topology stays attached at y=1155")

        // 4. Legacy migration and overlap guard
        defaults.set([-2_242, 1_155, 1_600, 1_068], forKey: "displayOrigin.legacyOK")
        check(
            DisplayArrangement.origin(for: tabletSize, device: "legacyOK", topology: "topo-fresh",
                                      main: main, otherDisplays: [main, ext4K], defaults: defaults)
                == CGPoint(x: -2_242, y: 1_155),
            "non-overlapping legacy placement migrates cleanly"
        )
        defaults.set([-1_600, 982, 1_600, 1_068, 0], forKey: "displayOrigin.legacyPoisoned")
        check(
            DisplayArrangement.origin(for: tabletSize, device: "legacyPoisoned", topology: "topo-fresh",
                                      main: main, otherDisplays: [main, ext4K], defaults: defaults) == nil,
            "overlapping legacy placement is rejected"
        )

        // 5. OriginRestore checks
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        let savedSpot = CGPoint(x: -2_242, y: 1_155)
        let macDefault = CGPoint(x: 1_512, y: 0)

        var r1 = OriginRestore(target: savedSpot)
        check(r1.tick(origin: macDefault, now: t0 + 10) == .apply(savedSpot), "first tick starts 6s window")
        r1.settled(at: savedSpot)
        check(r1.tick(origin: savedSpot, now: t0 + 14) == .none, "settled spot inside window emits none")
        check(r1.tick(origin: CGPoint(x: -2_000, y: 1_155), now: t0 + 20) == .report(CGPoint(x: -2_000, y: 1_155)),
              "user drag after window emits report")

        var r2 = OriginRestore(target: nil)
        check(r2.tick(origin: macDefault, now: t0) == .report(macDefault), "first contact reports initial spot")
        r2.resetTarget(savedSpot)
        check(r2.tick(origin: macDefault, now: t0 + 1) == .apply(savedSpot), "resetTarget enforces new topology origin")
        check(r2.tick(origin: macDefault, now: t0 + 8) == .none, "failed resetTarget expiry does not report OS spot")
        r2.observe(CGPoint(x: -1_600, y: 982))
        check(r2.tick(origin: CGPoint(x: -1_600, y: 982), now: t0 + 9) == .none, "observe sets baseline without reporting")

        print("\(count) display arrangement & origin restore checks passed")
    }
}
