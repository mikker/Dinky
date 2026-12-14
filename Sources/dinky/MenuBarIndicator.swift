import AppKit
import DinkyConfig

/// Workspace membership outlives on-screen visibility. As in windowList, ignore ordered-out
/// windows (apps can retain closed windows), but include ordinary floating and nonstandard windows.
/// Use the model's cached Space IDs so a refresh never needs a WindowServer enumeration.
func menuBarOccupancy(windows: some Sequence<Window>, binding: [Int: UInt64]) -> Set<Int> {
    var spaces: Set<UInt64> = []
    for window in windows where window.spaceID != 0 && window.level == 0 && window.isOrderedIn && !window.isMinimized {
        guard window.isDocument || (window.frame.width > 40 && window.frame.height > 40) else { continue }
        guard window.appName != "Dock", window.appName != "WindowServer" else { continue }
        spaces.insert(window.spaceID)
    }
    return Set(binding.compactMap { spaces.contains($0.value) ? $0.key : nil })
}

struct MenuBarBadgeItem: Equatable {
    let number: Int
    let label: String
    let isFocused: Bool
    let isVisible: Bool
    let isOccupied: Bool

    var opacity: CGFloat {
        isFocused ? 1.0 : (isVisible ? 0.9 : (isOccupied ? 0.55 : 0.28))
    }
}

struct MenuBarSnapshot: Equatable {
    let mode: MenuBarWorkspaces
    let focusedLabel: String?
    let items: [MenuBarBadgeItem]
    let trouble: Bool
    let disabled: Bool
}

/// Computes the workspaces to render as badges in the menu bar for the given mode.
func menuBarItems(
    mode: MenuBarWorkspaces,
    count: Int,
    focused: Int?,
    visible: Set<Int>,
    occupied: Set<Int>,
    menuBar: MenuBar
) -> [MenuBarBadgeItem] {
    guard mode != .current, count > 0 else { return [] }
    var result: [MenuBarBadgeItem] = []
    for n in 1...count {
        let isFocused = n == focused
        let isVisible = visible.contains(n)
        let isOccupied = occupied.contains(n)
        if mode == .nonEmpty && !isOccupied && !isFocused {
            continue
        }
        result.append(MenuBarBadgeItem(
            number: n,
            label: menuBar.label(for: n),
            isFocused: isFocused,
            isVisible: isVisible,
            isOccupied: isOccupied
        ))
    }
    return result
}

/// Returns the matching SF Symbol name for a single ASCII letter/digit or a 0–50 workspace number,
/// e.g. `1.square.fill`, `t.square`, `10.square`.
func workspaceSymbolName(for label: String, isFocused: Bool) -> String? {
    let lower = label.lowercased()
    let supported: Bool
    if lower.count == 1, let scalar = lower.unicodeScalars.first, scalar.isASCII,
       CharacterSet.alphanumerics.contains(scalar) {
        supported = true
    } else if let n = Int(lower), String(n) == lower, (0...50).contains(n) {
        supported = true
    } else {
        supported = false
    }
    guard supported else { return nil }
    return isFocused ? "\(lower).square.fill" : "\(lower).square"
}

/// Draws workspace badges as a template image so macOS adapts them to light and dark menu bars.
/// Uses native SF Symbols (`1.square.fill`, `t.square`, …) when available and falls back to crisp
/// rounded squares with matching geometry.
func renderMenuBarBadges(items: [MenuBarBadgeItem], trouble: Bool) -> NSImage {
    let itemSize: CGFloat = 20
    let spacing: CGFloat = 3
    let borderWidth: CGFloat = 1.5
    let cornerRadius: CGFloat = 3
    let edgePadding: CGFloat = 3
    let imageHeight: CGFloat = 22
    let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
    let symbolConfig = NSImage.SymbolConfiguration(pointSize: 21, weight: .medium)
    let warningConfig = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)

    let symbols: [NSImage?] = items.map { item in
        guard let name = workspaceSymbolName(for: item.label, isFocused: item.isFocused),
              let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        return base.withSymbolConfiguration(symbolConfig) ?? base
    }

    let widths: [CGFloat] = zip(items, symbols).map { item, symbol in
        if symbol != nil { return itemSize }
        let textWidth = (item.label as NSString).size(withAttributes: [.font: font]).width
        return max(itemSize, ceil(textWidth) + borderWidth * 4)
    }

    let warningSymbol = trouble
        ? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            .map { $0.withSymbolConfiguration(warningConfig) ?? $0 }
        : nil
    let troubleExtra: CGFloat = trouble ? (items.isEmpty ? itemSize : spacing + itemSize) : 0
    let badgesWidth = widths.reduce(0, +) + spacing * CGFloat(max(0, items.count - 1))
    let totalWidth = max(1, badgesWidth + troubleExtra + edgePadding * 2)

    let image = NSImage(size: NSSize(width: totalWidth, height: imageHeight), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        var x: CGFloat = edgePadding
        let y: CGFloat = floor((imageHeight - itemSize) / 2)

        for (index, item) in items.enumerated() {
            let width = widths[index]
            let rect = NSRect(x: x, y: y, width: width, height: itemSize)
            let alpha = item.opacity

            if let symbol = symbols[index] {
                let drawRect = centeredRect(for: symbol.size, in: rect)
                symbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: alpha)
            } else {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.black.withAlphaComponent(alpha),
                ]
                let textSize = (item.label as NSString).size(withAttributes: attrs)
                let textOrigin = NSPoint(
                    x: rect.minX + (rect.width - textSize.width) / 2,
                    y: rect.minY + (rect.height - textSize.height) / 2 + 0.5
                )

                if item.isFocused {
                    NSColor.black.withAlphaComponent(alpha).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()

                    ctx.saveGState()
                    ctx.setBlendMode(.clear)
                    (item.label as NSString).draw(at: textOrigin, withAttributes: attrs)
                    ctx.restoreGState()
                } else {
                    NSColor.black.withAlphaComponent(alpha).setStroke()
                    let strokeRect = rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
                    let path = NSBezierPath(roundedRect: strokeRect, xRadius: cornerRadius, yRadius: cornerRadius)
                    path.lineWidth = borderWidth
                    path.stroke()

                    (item.label as NSString).draw(at: textOrigin, withAttributes: attrs)
                }
            }

            x += width + spacing
        }

        if trouble {
            let rect = NSRect(x: x, y: y, width: itemSize, height: itemSize)
            if let warningSymbol {
                let drawRect = centeredRect(for: warningSymbol.size, in: rect)
                warningSymbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
                let size = ("!" as NSString).size(withAttributes: attrs)
                ("!" as NSString).draw(
                    at: NSPoint(x: rect.minX + (rect.width - size.width) / 2, y: rect.minY + (rect.height - size.height) / 2 + 0.5),
                    withAttributes: attrs
                )
            }
        }

        return true
    }

    image.isTemplate = true
    return image
}

func centeredRect(for contentSize: NSSize, in bounds: NSRect) -> NSRect {
    guard contentSize.width > 0, contentSize.height > 0 else { return bounds }
    return NSRect(
        x: bounds.midX - contentSize.width / 2,
        y: bounds.midY - contentSize.height / 2,
        width: contentSize.width,
        height: contentSize.height
    )
}
