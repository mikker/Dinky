import AppKit
import DinkyLayout

// The display that had focus when a new window first showed: the one whose workspace `[[rules]]` with
// `unless-on-focused-workspace` look at.

extension Coordinator {
    /// Records the display that had focus as a new window's, the first time it shows: the focused display, or the
    /// one focused before the window if it already took focus. Not for windows open before dinky started, or that
    /// opened while it was disabled.
    func noteFirstShowing(_ window: Window) {
        guard window.identity.firstSeen > max(model.seededAt, enabledSince) else { return }
        adoptTargets[window.id] = lastFocused == window.id ? displayBeforeFocus : displays.focusedDisplay(window: lastFocused)?.uuid
    }
}
