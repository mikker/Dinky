import ApplicationServices
import DinkyPrivate
import Foundation

@_silgen_name("SLSFindWindowAndOwner")
private func findWindow(_ connection: Int32, _ zero: Int32, _ one: Int32, _ flags: Int32,
                        _ point: UnsafeMutablePointer<CGPoint>, _ local: UnsafeMutablePointer<CGPoint>,
                        _ id: UnsafeMutablePointer<CGWindowID>, _ owner: UnsafeMutablePointer<Int32>) -> CGError

@_silgen_name("_AXUIElementGetWindow")
private func windowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Read-only, global display coordinates. Recheck immediately before pressing: neither
/// WindowServer hit testing nor accessibility can reserve a point for the next event.
enum SpaceDragTarget {
    static func point(for window: CGWindowID) -> CGPoint? {
        search(window, at: nil)
    }

    static func isSafe(_ point: CGPoint, for window: CGWindowID) -> Bool {
        search(window, at: point) != nil
    }

    static func eligible(_ info: DinkyWindowInfo) -> Bool {
        info.exists && info.windowID != 0 && info.pid > 0 && info.level == 0 && info.isDocument &&
            info.isOrderedIn && info.isVisible && !info.isMinimized &&
            info.frame.size.width >= 160 && info.frame.size.height >= 60
    }

    static func inBand(_ point: CGPoint, frame: CGRect) -> Bool {
        point.x >= frame.minX + 80 && point.x <= frame.maxX - 16 &&
            point.y >= frame.minY + 8 && point.y <= frame.minY + 18
    }

    static func candidates(_ frame: CGRect) -> [CGPoint] {
        let left = frame.minX + 88, right = frame.maxX - 24
        return [CGFloat(12), 9].flatMap { y in
            [CGFloat(1), 0, 0.75, 0.25, 0.9, 0.1, 0.5].map { fraction in
                CGPoint(x: (left + (right - left) * fraction).rounded(), y: (frame.minY + y).rounded())
            }
        }
    }

    private static func search(_ window: CGWindowID, at point: CGPoint?) -> CGPoint? {
        guard window != 0 else { return nil }
        let info = dinky_window_info(window)
        guard eligible(info) else { return nil }
        // Setting the timeout on a system-wide AX element would change it for the entire process.
        let probe = Probe(pid: info.pid)
        let app = AXUIElementCreateApplication(info.pid)
        guard probe.prepare(app) else { return nil }
        for p in point.map({ [$0] }) ?? candidates(info.frame) {
            guard !probe.expired else { break }
            guard inBand(p, frame: info.frame), topmost(window, at: p),
                  probe.blank(app, at: p, target: info) else { continue }
            let current = dinky_window_info(window)
            guard eligible(current), current.pid == info.pid, current.frame == info.frame,
                  topmost(window, at: p), !probe.expired else { return nil }
            return p
        }
        return nil
    }

    // Same WindowServer mouse hit test as dinky_point_hits_dock, not a bounding-box
    // approximation (notably, click-through borders can sit above the entire window).
    private static func topmost(_ window: CGWindowID, at point: CGPoint) -> Bool {
        var display: CGDirectDisplayID = 0, count: UInt32 = 0
        var global = point, local = CGPoint.zero
        var hit: CGWindowID = 0, owner: Int32 = 0
        return CGGetDisplaysWithPoint(point, 1, &display, &count) == .success && count == 1 &&
            findWindow(dinky_connection(), 0, 1, 0, &global, &local, &hit, &owner) == .success &&
            owner != 0 && hit == window
    }

    // A generic AXGroup can just as easily be a tab, web view or undifferentiated content.
    static func titleSurface(role: String, marker: String?, frame: CGRect, window: CGRect,
                             point: CGPoint, actions: [String]) -> Bool {
        guard actions.isEmpty, role == "AXToolbar" || (role == "AXGroup" && marker == "AXTitleBar") else {
            return false
        }
        return abs(frame.minY - window.minY) <= 4 && frame.width >= window.width / 2 &&
            (18...80).contains(frame.height) && frame.contains(point)
    }

    private struct Probe {
        let pid: pid_t
        let deadline = ContinuousClock.now + .milliseconds(180)
        var expired: Bool { ContinuousClock.now >= deadline }

        func prepare(_ element: AXUIElement) -> Bool {
            var owner: pid_t = 0
            return !expired && AXUIElementSetMessagingTimeout(element, 0.04) == .success &&
                AXUIElementGetPid(element, &owner) == .success && owner == pid
        }

        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard !expired, AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }

        func related(_ element: AXUIElement, _ name: String) -> AXUIElement? {
            guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let other = value as! AXUIElement
            return prepare(other) ? other : nil
        }

        func frame(of element: AXUIElement) -> CGRect? {
            var rect = CGRect.zero
            guard let value = attribute(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty else { return nil }
            return rect
        }

        func blank(_ app: AXUIElement, at point: CGPoint, target: DinkyWindowInfo) -> Bool {
            var result: AXUIElement?
            guard !expired, AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &result) == .success,
                  let hit = result, prepare(hit), let role = attribute(hit, kAXRoleAttribute) as? String else { return false }
            let window: AXUIElement
            if role == kAXWindowRole {
                // Require some evidence of native window chrome, not just a featureless AXWindow.
                guard let close = related(hit, kAXCloseButtonAttribute), let button = frame(of: close),
                      target.frame.contains(button), button.maxX <= target.frame.minX + 80,
                      button.midY <= target.frame.minY + 36 else { return false }
                window = hit
            } else {
                guard role == "AXToolbar" || role == "AXGroup" else { return false }
                let marker = attribute(hit, kAXSubroleAttribute) as? String
                var actions: CFArray?
                guard let frame = frame(of: hit), !expired,
                      AXUIElementCopyActionNames(hit, &actions) == .success, let names = actions as? [String],
                      SpaceDragTarget.titleSurface(role: role, marker: marker, frame: frame, window: target.frame,
                                                  point: point, actions: names),
                      let owner = related(hit, kAXWindowAttribute), let parent = related(hit, kAXParentAttribute),
                      CFEqual(owner, parent) else { return false }
                window = owner
            }
            var id: CGWindowID = 0
            return !expired && windowID(window, &id) == .success && id == target.windowID &&
                attribute(window, kAXRoleAttribute) as? String == kAXWindowRole &&
                attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole &&
                attribute(window, kAXMinimizedAttribute) as? Bool == false
        }
    }
}
