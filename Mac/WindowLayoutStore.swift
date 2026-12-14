import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

struct WindowSnapshot: Codable, Equatable {
    let pid: Int32
    let bundleIdentifier: String?
    let windowNumber: UInt32?
    let title: String?
    let subrole: String?
    let appWindowIndex: Int
    let relativeOriginX: Double
    let relativeOriginY: Double
    let width: Double
    let height: Double
    let sourceDisplayWidth: Double
    let sourceDisplayHeight: Double
}

struct DisplayWindowSnapshot: Codable, Equatable {
    let capturedAt: Date
    let displayWidth: Double
    let displayHeight: Double
    let windows: [WindowSnapshot]
}

struct WindowCandidate: Equatable {
    let pid: Int32
    let bundleIdentifier: String?
    let windowNumber: UInt32?
    let title: String?
    let subrole: String?
    let appWindowIndex: Int
}

enum WindowLayoutGeometry {
    static let minimumWindowDimension: CGFloat = 50

    static func belongsToDisplay(_ windowFrame: CGRect, displayBounds: CGRect) -> Bool {
        guard !displayBounds.isEmpty,
              windowFrame.width >= minimumWindowDimension,
              windowFrame.height >= minimumWindowDimension else {
            return false
        }
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        if displayBounds.contains(center) {
            return true
        }
        let interWidth = min(windowFrame.maxX, displayBounds.maxX) - max(windowFrame.minX, displayBounds.minX)
        let interHeight = min(windowFrame.maxY, displayBounds.maxY) - max(windowFrame.minY, displayBounds.minY)
        guard interWidth > 0, interHeight > 0 else { return false }
        let windowArea = windowFrame.width * windowFrame.height
        return (interWidth * interHeight) >= 0.5 * windowArea
    }

    static func targetFrame(for snapshot: WindowSnapshot, in targetDisplay: CGRect) -> CGRect {
        guard !targetDisplay.isEmpty else {
            return CGRect(x: snapshot.relativeOriginX, y: snapshot.relativeOriginY,
                          width: snapshot.width, height: snapshot.height)
        }
        let w = min(max(CGFloat(snapshot.width), minimumWindowDimension), targetDisplay.width)
        let h = min(max(CGFloat(snapshot.height), minimumWindowDimension), targetDisplay.height)

        let rawX: CGFloat
        let rawY: CGFloat
        if abs(snapshot.sourceDisplayWidth - Double(targetDisplay.width)) < 1,
           abs(snapshot.sourceDisplayHeight - Double(targetDisplay.height)) < 1 {
            rawX = targetDisplay.minX + CGFloat(snapshot.relativeOriginX)
            rawY = targetDisplay.minY + CGFloat(snapshot.relativeOriginY)
        } else {
            let rx = snapshot.sourceDisplayWidth > 0
                ? CGFloat(snapshot.relativeOriginX / snapshot.sourceDisplayWidth) : 0
            let ry = snapshot.sourceDisplayHeight > 0
                ? CGFloat(snapshot.relativeOriginY / snapshot.sourceDisplayHeight) : 0
            rawX = targetDisplay.minX + rx * targetDisplay.width
            rawY = targetDisplay.minY + ry * targetDisplay.height
        }

        let maxX = max(targetDisplay.minX, targetDisplay.maxX - w)
        let maxY = max(targetDisplay.minY, targetDisplay.maxY - h)
        let x = min(max(rawX, targetDisplay.minX), maxX)
        let y = min(max(rawY, targetDisplay.minY), maxY)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

enum WindowLayoutMatcher {
    static func match(snapshots: [WindowSnapshot],
                      candidates: [WindowCandidate]) -> [(snapshotIndex: Int, candidateIndex: Int)] {
        var usedSnapshots = Set<Int>()
        var usedCandidates = Set<Int>()
        var matches: [(snapshotIndex: Int, candidateIndex: Int)] = []

        // Pass 1: exact CGWindowID + PID match.
        for (sIdx, snap) in snapshots.enumerated() {
            guard !usedSnapshots.contains(sIdx), let wid = snap.windowNumber else { continue }
            if let cIdx = candidates.indices.first(where: {
                !usedCandidates.contains($0)
                    && candidates[$0].pid == snap.pid
                    && candidates[$0].windowNumber == wid
            }) {
                usedSnapshots.insert(sIdx)
                usedCandidates.insert(cIdx)
                matches.append((sIdx, cIdx))
            }
        }

        // Pass 2: same app (PID or bundleIdentifier) + non-empty title match.
        for (sIdx, snap) in snapshots.enumerated() {
            guard !usedSnapshots.contains(sIdx),
                  let title = snap.title, !title.isEmpty else { continue }
            if let cIdx = candidates.indices.first(where: {
                guard !usedCandidates.contains($0) else { return false }
                let cand = candidates[$0]
                let sameApp = cand.pid == snap.pid
                    || (snap.bundleIdentifier != nil && cand.bundleIdentifier == snap.bundleIdentifier)
                return sameApp && cand.title == title
            }) {
                usedSnapshots.insert(sIdx)
                usedCandidates.insert(cIdx)
                matches.append((sIdx, cIdx))
            }
        }

        // Pass 3: same PID + same AX window index fallback.
        for (sIdx, snap) in snapshots.enumerated() {
            guard !usedSnapshots.contains(sIdx) else { continue }
            if let cIdx = candidates.indices.first(where: {
                !usedCandidates.contains($0)
                    && candidates[$0].pid == snap.pid
                    && candidates[$0].appWindowIndex == snap.appWindowIndex
            }) {
                usedSnapshots.insert(sIdx)
                usedCandidates.insert(cIdx)
                matches.append((sIdx, cIdx))
            }
        }

        return matches.sorted { $0.snapshotIndex < $1.snapshotIndex }
    }
}

enum WindowLayoutStore {
    static let defaultMaxAge: TimeInterval = 24 * 3600

    static func save(_ snapshot: DisplayWindowSnapshot, for sessionID: String,
                     defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: key(sessionID))
        }
    }

    static func clear(for sessionID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(sessionID))
    }

    static func load(for sessionID: String, now: Date = Date(),
                     maxAge: TimeInterval = defaultMaxAge,
                     defaults: UserDefaults = .standard) -> DisplayWindowSnapshot? {
        guard let data = defaults.data(forKey: key(sessionID)),
              let snapshot = try? JSONDecoder().decode(DisplayWindowSnapshot.self, from: data) else {
            defaults.removeObject(forKey: key(sessionID))
            return nil
        }
        let age = now.timeIntervalSince(snapshot.capturedAt)
        if age < -60 || age > maxAge {
            defaults.removeObject(forKey: key(sessionID))
            return nil
        }
        return snapshot
    }

    static func takeValidSnapshot(for sessionID: String, now: Date = Date(),
                                  maxAge: TimeInterval = defaultMaxAge,
                                  defaults: UserDefaults = .standard) -> DisplayWindowSnapshot? {
        let snapshot = load(for: sessionID, now: now, maxAge: maxAge, defaults: defaults)
        defaults.removeObject(forKey: key(sessionID))
        return snapshot
    }

    private static func key(_ sessionID: String) -> String {
        "windowLayoutSnapshot.\(sessionID)"
    }
}

enum WindowLayoutManager {
    enum CaptureOutcome {
        case untrusted
        case displayUnavailable
        case captured(DisplayWindowSnapshot)
    }

    struct RestoreReport {
        let total: Int
        let matched: Int
        let applied: Int
    }

    private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let axGetWindowFn: AXGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXGetWindowFn.self)
    }()

    private static let excludedOwners: Set<String> = [
        "WindowManager", "Dock", "Control Center", "Window Server"
    ]

    static func capture(displayID: CGDirectDisplayID, now: Date = Date()) -> CaptureOutcome {
        guard AXIsProcessTrusted() else { return .untrusted }
        let displayBounds = CGDisplayBounds(displayID)
        guard !displayBounds.isEmpty else { return .displayUnavailable }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return .captured(DisplayWindowSnapshot(
                capturedAt: now,
                displayWidth: Double(displayBounds.width),
                displayHeight: Double(displayBounds.height),
                windows: []
            ))
        }

        var candidatePIDs: [pid_t] = []
        var seenPIDs = Set<pid_t>()
        var zOrderByWindowID: [CGWindowID: Int] = [:]

        for (zIndex, entry) in rawList.enumerated() {
            guard (entry[kCGWindowLayer as String] as? Int ?? -1) == 0,
                  let pidInt = entry[kCGWindowOwnerPID as String] as? Int else { continue }
            let pid = pid_t(pidInt)
            guard pid != selfPID else { continue }
            if let owner = entry[kCGWindowOwnerName as String] as? String,
               excludedOwners.contains(owner) {
                continue
            }
            if let wid = entry[kCGWindowNumber as String] as? UInt32 {
                zOrderByWindowID[wid] = zIndex
            }
            if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               WindowLayoutGeometry.belongsToDisplay(rect, displayBounds: displayBounds) {
                if seenPIDs.insert(pid).inserted {
                    candidatePIDs.append(pid)
                }
            }
        }

        var snapshots: [WindowSnapshot] = []
        for pid in candidatePIDs {
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            let appElement = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(appElement, 0.3)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
                  let axWindows = value as? [AXUIElement] else {
                continue
            }

            for (idx, axWin) in axWindows.enumerated() {
                if let minimized = copyBoolAttribute(axWin, attribute: kAXMinimizedAttribute as CFString),
                   minimized {
                    continue
                }
                if let role = copyStringAttribute(axWin, attribute: kAXRoleAttribute as CFString),
                   role != (kAXWindowRole as String) {
                    continue
                }
                let subrole = copyStringAttribute(axWin, attribute: kAXSubroleAttribute as CFString)
                if let subrole,
                   subrole != (kAXStandardWindowSubrole as String),
                   subrole != (kAXDialogSubrole as String) {
                    continue
                }
                guard let frame = copyFrame(axWin),
                      WindowLayoutGeometry.belongsToDisplay(frame, displayBounds: displayBounds) else {
                    continue
                }
                let title = copyStringAttribute(axWin, attribute: kAXTitleAttribute as CFString)
                let wid = copyWindowNumber(axWin)
                snapshots.append(WindowSnapshot(
                    pid: pid,
                    bundleIdentifier: bundleID,
                    windowNumber: wid,
                    title: title,
                    subrole: subrole,
                    appWindowIndex: idx,
                    relativeOriginX: Double(frame.origin.x - displayBounds.minX),
                    relativeOriginY: Double(frame.origin.y - displayBounds.minY),
                    width: Double(frame.width),
                    height: Double(frame.height),
                    sourceDisplayWidth: Double(displayBounds.width),
                    sourceDisplayHeight: Double(displayBounds.height)
                ))
            }
        }

        // Order back-to-front so restoration preserves Z-order naturally.
        snapshots.sort { lhs, rhs in
            let lz = lhs.windowNumber.flatMap { zOrderByWindowID[$0] } ?? Int.max
            let rz = rhs.windowNumber.flatMap { zOrderByWindowID[$0] } ?? Int.max
            return lz > rz
        }

        return .captured(DisplayWindowSnapshot(
            capturedAt: now,
            displayWidth: Double(displayBounds.width),
            displayHeight: Double(displayBounds.height),
            windows: snapshots
        ))
    }

    static func restore(_ snapshot: DisplayWindowSnapshot, onto displayID: CGDirectDisplayID) -> RestoreReport {
        guard AXIsProcessTrusted(), !snapshot.windows.isEmpty else {
            return RestoreReport(total: snapshot.windows.count, matched: 0, applied: 0)
        }
        let displayBounds = CGDisplayBounds(displayID)
        guard !displayBounds.isEmpty else {
            return RestoreReport(total: snapshot.windows.count, matched: 0, applied: 0)
        }

        let targetPIDs = Set(snapshot.windows.map(\.pid))
        let targetBundleIDs = Set(snapshot.windows.compactMap(\.bundleIdentifier))
        var candidateElements: [(candidate: WindowCandidate, element: AXUIElement)] = []

        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            let pidMatched = targetPIDs.contains(pid)
            let bundleMatched = bundleID.map { targetBundleIDs.contains($0) } ?? false
            guard pidMatched || bundleMatched else { continue }

            let appElement = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(appElement, 0.3)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
                  let axWindows = value as? [AXUIElement] else {
                continue
            }

            for (idx, axWin) in axWindows.enumerated() {
                if let minimized = copyBoolAttribute(axWin, attribute: kAXMinimizedAttribute as CFString),
                   minimized {
                    continue
                }
                if let role = copyStringAttribute(axWin, attribute: kAXRoleAttribute as CFString),
                   role != (kAXWindowRole as String) {
                    continue
                }
                let subrole = copyStringAttribute(axWin, attribute: kAXSubroleAttribute as CFString)
                if let subrole,
                   subrole != (kAXStandardWindowSubrole as String),
                   subrole != (kAXDialogSubrole as String) {
                    continue
                }
                let candidate = WindowCandidate(
                    pid: pid,
                    bundleIdentifier: bundleID,
                    windowNumber: copyWindowNumber(axWin),
                    title: copyStringAttribute(axWin, attribute: kAXTitleAttribute as CFString),
                    subrole: subrole,
                    appWindowIndex: idx
                )
                candidateElements.append((candidate, axWin))
            }
        }

        let matches = WindowLayoutMatcher.match(
            snapshots: snapshot.windows,
            candidates: candidateElements.map(\.candidate)
        )
        var applied = 0
        for (sIdx, cIdx) in matches {
            let target = WindowLayoutGeometry.targetFrame(for: snapshot.windows[sIdx], in: displayBounds)
            let element = candidateElements[cIdx].element
            if applyFrame(target, to: element) {
                applied += 1
            }
        }
        return RestoreReport(total: snapshot.windows.count, matched: matches.count, applied: applied)
    }

    private static func applyFrame(_ frame: CGRect, to element: AXUIElement) -> Bool {
        var pos = frame.origin
        var size = frame.size
        let posErr1 = AXValueCreate(.cgPoint, &pos).map {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, $0)
        } ?? .failure
        let sizeErr = AXValueCreate(.cgSize, &size).map {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, $0)
        } ?? .failure
        // Re-assert position after size adjustment in case macOS clamped the
        // first move against the old window dimensions.
        var posRetry = frame.origin
        let posErr2 = AXValueCreate(.cgPoint, &posRetry).map {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, $0)
        } ?? .failure
        return posErr1 == .success || posErr2 == .success || sizeErr == .success
    }

    private static func copyWindowNumber(_ element: AXUIElement) -> UInt32? {
        guard let fn = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        guard fn(element, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    private static func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func copyBoolAttribute(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? Bool
    }

    private static func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posAX = posVal, let sizeAX = sizeVal else {
            return nil
        }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeAX as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }
}
