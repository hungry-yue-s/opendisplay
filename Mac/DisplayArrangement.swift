import ColorSync
import CoreGraphics
import Foundation

/// Remembers where the user placed each device's virtual display (#116).
///
/// macOS does persist display arrangement, but keys it on the monitor
/// identity (vendor/product/serial) — and ours legitimately changes: the
/// serial derives from the session id, so USB and WiFi produce different
/// identities for the same iPad, and a display that has to be rebuilt comes
/// back as a fresh monitor. Every such change makes macOS treat the display
/// as brand new and park it at the default position. Keying saved origins on
/// the device's install id and active monitor topology makes the arrangement
/// follow both the physical device and the desk setup.
enum DisplayArrangement {

    static let openDisplayVendorID: UInt32 = 0x5043

    /// Stable fingerprint of the active non-OpenDisplay monitor topology.
    static func topologyID(excluding displayID: CGDirectDisplayID? = nil) -> String {
        let descriptors = activeDisplayBounds()
            .filter { $0.id != displayID && CGDisplayVendorNumber($0.id) != openDisplayVendorID }
            .map { entry -> String in
                let id = entry.id
                let identity: String
                if let unmanaged = CGDisplayCreateUUIDFromDisplayID(id) {
                    identity = CFUUIDCreateString(nil, unmanaged.takeRetainedValue()) as String
                } else {
                    identity = String(format: "%08x-%08x-%08x",
                                      CGDisplayVendorNumber(id),
                                      CGDisplayModelNumber(id),
                                      CGDisplaySerialNumber(id))
                }
                let role = CGDisplayIsMain(id) != 0 ? "main" : "ext"
                return "\(identity):\(role)"
            }
        return topologyID(for: descriptors)
    }

    /// Pure seam for topology hashing tests.
    static func topologyID(for displayDescriptors: [String]) -> String {
        let sorted = displayDescriptors.sorted()
        guard !sorted.isEmpty else { return "empty" }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for descriptor in sorted {
            for byte in descriptor.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xFF
            hash &*= 1_099_511_628_211
        }
        return String(format: "topo-%016llx", hash)
    }

    static func peerOrigins(excluding displayID: CGDirectDisplayID? = nil) -> [CGDirectDisplayID: CGPoint] {
        var origins: [CGDirectDisplayID: CGPoint] = [:]
        for entry in activeDisplayBounds() where entry.id != displayID && CGDisplayIsMain(entry.id) == 0 {
            origins[entry.id] = entry.bounds.origin
        }
        return origins
    }

    /// Returns shifted peer display moves to include atomically when placing
    /// a virtual display at `targetRect`. Returns empty if `targetRect` does
    /// not fit among the restored peer layout or if any restored peers overlap.
    static func peerMovesToRestore(
        placing targetRect: CGRect,
        livePeers: [(id: CGDirectDisplayID, bounds: CGRect)],
        savedPeerOrigins: [CGDirectDisplayID: CGPoint]
    ) -> [(id: CGDirectDisplayID, origin: CGPoint)] {
        guard !savedPeerOrigins.isEmpty else { return [] }
        let restoredBounds: [CGRect] = livePeers.map { entry in
            if let saved = savedPeerOrigins[entry.id] {
                return CGRect(origin: saved, size: entry.bounds.size)
            }
            return entry.bounds
        }
        guard fits(targetRect, among: restoredBounds) else { return [] }
        for i in 0..<restoredBounds.count {
            for j in (i + 1)..<restoredBounds.count {
                if strictlyOverlapsAny(restoredBounds[i], displays: [restoredBounds[j]]) {
                    return []
                }
            }
        }
        return livePeers.compactMap { entry in
            guard let saved = savedPeerOrigins[entry.id], entry.bounds.origin != saved else { return nil }
            return (entry.id, saved)
        }
    }

    static func peerMovesToRestore(
        placing targetRect: CGRect,
        for displayID: CGDirectDisplayID,
        savedPeerOrigins: [CGDirectDisplayID: CGPoint]
    ) -> [(id: CGDirectDisplayID, origin: CGPoint)] {
        guard !savedPeerOrigins.isEmpty else { return [] }
        let livePeers = activeDisplayBounds().filter { $0.id != displayID }
        return peerMovesToRestore(placing: targetRect, livePeers: livePeers, savedPeerOrigins: savedPeerOrigins)
    }

    /// Record the origin (global desktop points) the display settled at.
    /// One record per (device, topology) — the latest arrangement wins
    /// regardless of orientation, so the display follows wherever the user
    /// last put it (#128).
    static func save(origin: CGPoint, size: CGSize, device: String,
                     excludingDisplayID: CGDirectDisplayID? = nil,
                     defaults: UserDefaults = .standard) {
        let topology = topologyID(excluding: excludingDisplayID)
        let main = CGDisplayBounds(CGMainDisplayID())
        save(origin: origin, size: size, device: device, topology: topology,
             main: main, defaults: defaults)
    }

    /// Testable seam for topology-scoped saving.
    static func save(origin: CGPoint, size: CGSize, device: String,
                     topology: String, main: CGRect,
                     defaults: UserDefaults = .standard) {
        let rect = CGRect(origin: origin, size: size)
        let previousSide = load(key: topologyKey(device, topology: topology),
                                defaults: defaults)?.side
        let side = side(of: rect, relativeTo: main, preferring: previousSide)
        var record = [Int(origin.x), Int(origin.y), Int(size.width), Int(size.height)]
        if let side { record.append(side.rawValue) }
        defaults.set(record, forKey: topologyKey(device, topology: topology))
    }

    /// Where a new display of `size` points should go under the current desk
    /// topology: the saved spot verbatim when the size matches and doesn't
    /// overlap another display. On rotation, keep the device on the same valid
    /// side of the built-in display or attached neighbour.
    ///
    /// Pass `resizing` when the display already exists and only changes
    /// mode (a fold, a rotation): it is then left out of the layout the
    /// placement is checked against, and where it sits now is the fallback
    /// when the saved spot does not fit today's layout.
    ///
    /// Nil on first contact — let macOS choose.
    static func origin(for size: CGSize, device: String,
                       resizing displayID: CGDirectDisplayID? = nil,
                       peerOrigins: [CGDirectDisplayID: CGPoint] = [:],
                       defaults: UserDefaults = .standard) -> CGPoint? {
        let topology = topologyID(excluding: displayID)
        let main = CGDisplayBounds(CGMainDisplayID())
        let others = activeDisplayBounds()
            .filter { $0.id != displayID }
            .map { entry -> CGRect in
                if let saved = peerOrigins[entry.id] {
                    return CGRect(origin: saved, size: entry.bounds.size)
                }
                return entry.bounds
            }
        let current = displayID.map(CGDisplayBounds)
        return origin(for: size, device: device, topology: topology,
                      main: main, otherDisplays: others,
                      current: current, defaults: defaults)
    }

    /// Testable seam for topology-scoped lookup and legacy migration.
    static func origin(for size: CGSize, device: String, topology: String,
                       main: CGRect, otherDisplays: [CGRect],
                       current: CGRect? = nil,
                       defaults: UserDefaults = .standard) -> CGPoint? {
        let placement: Placement?
        if let scoped = load(key: topologyKey(device, topology: topology), defaults: defaults) {
            placement = scoped
        } else if let legacy = load(key: legacyKey(device), defaults: defaults),
                  !strictlyOverlapsAny(legacy.rect, displays: otherDisplays) {
            placement = legacy
        } else {
            placement = nil
        }
        guard let placement else { return nil }

        if current == nil, placement.rect.size == size,
           strictlyOverlapsAny(placement.rect, displays: otherDisplays) {
            return nil
        }
        return origin(for: size, saved: placement.rect, side: placement.side,
                      main: main, others: otherDisplays, current: current)
    }

    /// Pure policy seam. `others` are the displays already on the desktop,
    /// never the one being placed; `current` is where that one sits now
    /// during a live resize.
    static func origin(for size: CGSize, saved: CGRect, side: Side?, main: CGRect,
                       others: [CGRect], current: CGRect?) -> CGPoint {
        let candidate: CGPoint
        if saved.size == size {
            candidate = saved.origin
        } else if let side = self.side(of: saved, relativeTo: main, preferring: side) {
            // Validate that a saved side still corresponds to a connected
            // shared edge with `main` before applying a main-relative remap.
            candidate = origin(for: size, from: saved, side: side, relativeTo: main)
        } else {
            candidate = remappedOrigin(from: saved, to: size, against: others)
        }
        // A record written under another layout (a monitor that is gone, a
        // neighbour that moved) asks for a spot WindowServer must snap. On a
        // live display that snap is a second display reconfiguration on
        // every fold or rotation, ~0.5 s of stale picture each, and the
        // record never heals because snaps are not saved (#203). The display
        // already sits somewhere valid: keep it on its side from there.
        guard let current, !fits(CGRect(origin: candidate, size: size), among: others) else {
            return candidate
        }
        let fromCurrent = remappedOrigin(from: current, to: size, against: others)
        return fits(CGRect(origin: fromCurrent, size: size), among: others) ? fromCurrent : candidate
    }

    /// Whether WindowServer would take `rect` as asked: it overlaps no
    /// other display and touches at least one (a shared corner counts).
    static func fits(_ rect: CGRect, among displays: [CGRect]) -> Bool {
        var touches = displays.isEmpty
        for display in displays {
            let wide = min(rect.maxX, display.maxX) - max(rect.minX, display.minX)
            let high = min(rect.maxY, display.maxY) - max(rect.minY, display.minY)
            if wide > 0, high > 0 { return false }
            if wide >= 0, high >= 0 { touches = true }
        }
        return touches
    }

    /// The user-visible slot a virtual display occupies relative to the main
    /// desktop. This survives the virtual display being destroyed and rebuilt
    /// on every device rotation.
    enum Side: Int {
        case left, right, above, below

        var priority: Int {
            switch self {
            case .left, .right: return 1
            case .above, .below: return 0
            }
        }
    }

    /// Pure geometry seam for side-preserving arrangement tests.
    static func origin(for size: CGSize, from saved: CGRect, side: Side, relativeTo main: CGRect) -> CGPoint {
        switch side {
        case .left, .right:
            let y = crossAxisPosition(
                saved: saved.minY, length: size.height,
                against: main.minY...main.maxY,
                keeping: sharedLength(of: saved.minY...saved.maxY, and: main.minY...main.maxY))
            return CGPoint(x: side == .left ? main.minX - size.width : main.maxX, y: y)
        case .above, .below:
            let x = crossAxisPosition(
                saved: saved.minX, length: size.width,
                against: main.minX...main.maxX,
                keeping: sharedLength(of: saved.minX...saved.maxX, and: main.minX...main.maxX))
            return CGPoint(x: x, y: side == .above ? main.minY - size.height : main.maxY)
        }
    }

    /// Pure geometry seam for arrangement regression tests. `displays` are
    /// the displays already on the desktop; the rebuilt virtual display is
    /// deliberately not present yet.
    static func remappedOrigin(from saved: CGRect, to size: CGSize,
                               against displays: [CGRect]) -> CGPoint {
        guard saved.size != size else { return saved.origin }

        if let attachment = attachment(of: saved, to: displays) {
            let neighbour = attachment.display
            switch attachment.side {
            case .left, .right:
                let y = crossAxisPosition(saved: saved.minY, length: size.height,
                                          against: neighbour.minY...neighbour.maxY,
                                          keeping: attachment.overlap)
                return CGPoint(x: attachment.side == .left ? neighbour.minX - size.width : neighbour.maxX,
                               y: y)
            case .above, .below:
                let x = crossAxisPosition(saved: saved.minX, length: size.width,
                                          against: neighbour.minX...neighbour.maxX,
                                          keeping: attachment.overlap)
                return CGPoint(x: x,
                               y: attachment.side == .above ? neighbour.minY - size.height : neighbour.maxY)
            }
        }

        // A record written by an older version, or a layout whose neighbour
        // disappeared, has no reliable attachment to preserve. Keep the old
        // behaviour as a compatibility fallback rather than guessing a side.
        return CGPoint(x: saved.midX - size.width / 2,
                       y: saved.midY - size.height / 2)
    }

    private struct Placement {
        let rect: CGRect
        let side: Side?
    }

    private static func load(key: String, defaults: UserDefaults) -> Placement? {
        guard let record = defaults.array(forKey: key) as? [Int],
              record.count == 4 || record.count == 5 else { return nil }
        let rect = CGRect(x: CGFloat(record[0]), y: CGFloat(record[1]),
                          width: CGFloat(record[2]), height: CGFloat(record[3]))
        return Placement(rect: rect, side: record.count == 5 ? Side(rawValue: record[4]) : nil)
    }

    private static func side(of rect: CGRect, relativeTo main: CGRect,
                             preferring preferred: Side?) -> Side? {
        var candidates: [Side] = []
        if rect.maxX == main.minX,
           overlap(of: rect.minY...rect.maxY, and: main.minY...main.maxY) != nil {
            candidates.append(.left)
        }
        if rect.minX == main.maxX,
           overlap(of: rect.minY...rect.maxY, and: main.minY...main.maxY) != nil {
            candidates.append(.right)
        }
        if rect.maxY == main.minY,
           overlap(of: rect.minX...rect.maxX, and: main.minX...main.maxX) != nil {
            candidates.append(.above)
        }
        if rect.minY == main.maxY,
           overlap(of: rect.minX...rect.maxX, and: main.minX...main.maxX) != nil {
            candidates.append(.below)
        }
        if let preferred, candidates.contains(preferred) { return preferred }
        return candidates.max { $0.priority < $1.priority }
    }

    static func inferredMainDisplaySide(of rect: CGRect, relativeTo main: CGRect) -> Side? {
        side(of: rect, relativeTo: main, preferring: nil)
    }

    static func strictlyOverlapsAny(_ rect: CGRect, displays: [CGRect]) -> Bool {
        displays.contains { other in
            rect.minX < other.maxX && rect.maxX > other.minX
                && rect.minY < other.maxY && rect.maxY > other.minY
        }
    }

    /// Where the rotated display sits along the edge it shares with its
    /// neighbour: as close to `saved` as it can while still overlapping that
    /// edge by as much as it did before. Carrying the old offset over verbatim
    /// is what put a shorter rotated display past the end of the shared edge —
    /// a disconnected arrangement WindowServer snaps, and the snap is what
    /// gets saved (#203). `overlap` may legitimately be 0: a corner
    /// attachment stays a corner attachment.
    private static func crossAxisPosition(saved: CGFloat, length: CGFloat,
                                          against neighbour: ClosedRange<CGFloat>,
                                          keeping overlap: CGFloat) -> CGFloat {
        let neighbourLength = neighbour.upperBound - neighbour.lowerBound
        let required = min(overlap, min(length, neighbourLength))
        let lowest = neighbour.lowerBound - length + required
        let highest = neighbour.upperBound - required
        guard lowest <= highest else { return saved }
        return min(max(saved, lowest), highest)
    }

    private struct Attachment {
        let side: Side
        let display: CGRect
        let overlap: CGFloat
    }

    private static func attachment(of saved: CGRect, to displays: [CGRect]) -> Attachment? {
        let candidates = displays.flatMap { display -> [Attachment] in
            var attachments: [Attachment] = []
            if saved.maxX == display.minX,
               let overlap = overlap(of: saved.minY...saved.maxY, and: display.minY...display.maxY) {
                attachments.append(Attachment(side: .left, display: display, overlap: overlap))
            }
            if saved.minX == display.maxX,
               let overlap = overlap(of: saved.minY...saved.maxY, and: display.minY...display.maxY) {
                attachments.append(Attachment(side: .right, display: display, overlap: overlap))
            }
            if saved.maxY == display.minY,
               let overlap = overlap(of: saved.minX...saved.maxX, and: display.minX...display.maxX) {
                attachments.append(Attachment(side: .above, display: display, overlap: overlap))
            }
            if saved.minY == display.maxY,
               let overlap = overlap(of: saved.minX...saved.maxX, and: display.minX...display.maxX) {
                attachments.append(Attachment(side: .below, display: display, overlap: overlap))
            }
            return attachments
        }
        return candidates.max {
            if $0.overlap != $1.overlap { return $0.overlap < $1.overlap }
            // At a corner, both a horizontal and vertical attachment are
            // geometrically valid. Prefer the horizontal side: it preserves
            // the display's relationship to the Mac's left/right desktop
            // region and maximises continuity through a phone rotation.
            return $0.side.priority < $1.side.priority
        }
    }

    private static func overlap(of first: ClosedRange<CGFloat>, and second: ClosedRange<CGFloat>) -> CGFloat? {
        let amount = min(first.upperBound, second.upperBound) - max(first.lowerBound, second.lowerBound)
        // WindowServer permits a desktop to be connected at a single corner.
        // That still gives us a valid attachment side to preserve on rotation.
        return amount >= 0 ? amount : nil
    }

    private static func sharedLength(of first: ClosedRange<CGFloat>, and second: ClosedRange<CGFloat>) -> CGFloat {
        overlap(of: first, and: second) ?? 0
    }

    private static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    }

    private static func legacyKey(_ device: String) -> String { "displayOrigin.\(device)" }
    private static func topologyKey(_ device: String, topology: String) -> String {
        "displayOrigin.\(device).\(topology)"
    }
}
