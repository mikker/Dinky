import CoreGraphics

/// Pure geometry in global CG points. Parking uses full display bounds, including the Dock;
/// restoration uses the work area instead. Keep the original frame and source UUID separately.
struct VirtualParking: Equatable {
    let displayUUID: String
    let frame: CGRect

    private static let corner: CGFloat = 2

    private init(displayUUID: String, frame: CGRect) {
        self.displayUUID = displayUUID
        self.frame = frame
    }

    static func plan(_ window: CGRect, source: String, displays: [Display]) -> VirtualParking? {
        guard valid(window), window.width > corner, window.height > corner,
              Set(displays.map(\.uuid)).count == displays.count,
              displays.allSatisfy({ valid($0.frame) }) else { return nil }

        for display in preferred(displays, source: source) {
            let bounds = display.frame
            guard bounds.width >= corner, bounds.height >= corner else { continue }
            for x in [bounds.maxX - corner, bounds.minX + corner - window.width] {
                let origin = CGPoint(x: x, y: bounds.maxY - corner)
                let target = CGRect(origin: origin, size: window.size)
                guard valid(target), target.intersection(bounds).size == CGSize(width: corner, height: corner) else {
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

    /// Exact readback only. Replan on the current snapshot so a newly attached screen can't
    /// silently expose a previously safe target.
    func accepts(_ actual: CGRect, displays: [Display]) -> Bool {
        actual == frame && Self.plan(actual, source: displayUUID, displays: displays) == self
    }

    /// Preserve the saved size when possible. Only restoration may shrink an oversized window.
    static func restore(_ saved: CGRect, source: String, displays: [Display]) -> CGRect? {
        guard valid(saved) else { return nil }
        for display in preferred(displays, source: source) {
            guard valid(display.frame), valid(display.visibleArea) else { continue }
            let area = display.visibleArea.intersection(display.frame)
            guard valid(area) else { continue }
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

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.size.width > 0 && rect.size.height > 0 &&
            rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
    }
}
