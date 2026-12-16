import CoreGraphics

/// Pure geometry in global CG points. Parking uses the visible work area (avoiding left/right
/// Dock snap-back) and tolerates AppKit's upward Y-clamping for titled windows; restoration uses
/// the work area as well. Keep the original frame and source UUID separately.
struct VirtualParking: Equatable {
    let displayUUID: String
    let frame: CGRect

    private static let corner: CGFloat = 2

    private init(displayUUID: String, frame: CGRect) {
        self.displayUUID = displayUUID
        self.frame = frame
    }

    static func plan(_ window: CGRect, source: String, displays: [Display]) -> VirtualParking? {
        guard valid(window), window.width > corner, window.height > corner, consistent(displays) else { return nil }

        for display in preferred(displays, source: source) {
            guard let area = workArea(of: display), area.width >= corner, area.height >= corner else { continue }
            for x in [area.maxX - corner, area.minX + corner - window.width] {
                let origin = CGPoint(x: x, y: area.maxY - corner)
                let target = CGRect(origin: origin, size: window.size)
                guard valid(target), target.intersection(area).size == CGSize(width: corner, height: corner) else {
                    continue
                }
                // Check the whole window, not just the corner: it can span a gap to a distant screen.
                let leaks = displays.contains { other in
                    other.uuid != display.uuid && !target.intersection(other.frame).isEmpty
                }
                if !leaks { return VirtualParking(displayUUID: display.uuid, frame: target) }
            }
        }
        return nil
    }

    /// Exact X readback, allowing AppKit's upward Y-clamping for titled windows, at any size: parking only moves
    /// the window, and its app, or a resize still landing, may change its size meanwhile. What must hold is
    /// what shows, so corner overlap and multi-display leaks are checked against `actual` on the current snapshot.
    func accepts(_ actual: CGRect, displays: [Display]) -> Bool {
        guard Self.valid(actual), actual.minX == frame.minX, Self.consistent(displays),
              let display = displays.first(where: { $0.uuid == displayUUID }),
              let area = Self.workArea(of: display), area.width >= Self.corner, area.height >= Self.corner,
              actual.minY <= frame.minY, actual.minY >= area.minY else { return false }
        let overlap = actual.intersection(area)
        guard overlap.width == Self.corner, overlap.height >= Self.corner else { return false }
        return !displays.contains { other in
            other.uuid != displayUUID && !actual.intersection(other.frame).isEmpty
        }
    }

    /// The same spot, at the size the window was found parked at.
    func resized(to size: CGSize) -> VirtualParking {
        VirtualParking(displayUUID: displayUUID, frame: CGRect(origin: frame.origin, size: size))
    }

    static func isMeaningfullyOnScreen(_ frame: CGRect, displays: [Display]) -> Bool {
        !frame.isEmpty && displays.contains { display in
            let hit = display.frame.intersection(frame)
            return hit.width > corner && hit.height > corner
        }
    }

    /// Preserve the saved size when possible. Only restoration may shrink an oversized window.
    static func restore(_ saved: CGRect, source: String, displays: [Display]) -> CGRect? {
        guard valid(saved) else { return nil }
        for display in preferred(displays, source: source) {
            guard let area = workArea(of: display) else { continue }
            let width = min(saved.width, area.width)
            let height = min(saved.height, area.height)
            return CGRect(x: min(max(saved.minX, area.minX), area.maxX - width),
                          y: min(max(saved.minY, area.minY), area.maxY - height),
                          width: width, height: height)
        }
        return nil
    }

    private static func preferred(_ displays: [Display], source: String) -> [Display] {
        displays.sorted { a, b in
            if (a.uuid == source) != (b.uuid == source) { return a.uuid == source }
            if a.isMain != b.isMain { return a.isMain }
            return a.uuid < b.uuid
        }
    }

    /// The display's visible area, clipped to the display. Nil when either is unusable.
    private static func workArea(of display: Display) -> CGRect? {
        guard valid(display.frame), valid(display.visibleArea) else { return nil }
        let area = display.visibleArea.intersection(display.frame)
        return valid(area) ? area : nil
    }

    /// Displays with distinct UUIDs and usable frames, the snapshot parking can trust.
    private static func consistent(_ displays: [Display]) -> Bool {
        Set(displays.map(\.uuid)).count == displays.count && displays.allSatisfy { valid($0.frame) }
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.size.width > 0 && rect.size.height > 0 &&
            rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
    }
}
