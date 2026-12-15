import CoreGraphics

/// Event counts guard pending work; relative event order identifies a completed drag without a timeout.
/// Key-up is deliberately absent, since releasing Cmd-W must not cancel the close it requested.
struct RefocusInput: Equatable {
    let counts: [UInt32]
    var dragged = false

    /// A session event type's counter and the seconds since its last event.
    typealias Reading = (count: UInt32, seconds: Double)

    static let watched: [CGEventType] = [.keyDown, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                         .otherMouseDown, .otherMouseUp, .leftMouseDragged]

    static var current: Self {
        Self { type in
            (CGEventSource.counterForEventType(.combinedSessionState, eventType: type),
             CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type))
        }
    }
}

extension RefocusInput {
    init(reading read: (CGEventType) -> Reading) {
        let readings = Dictionary(uniqueKeysWithValues: Self.watched.map { ($0, read($0)) })
        // A type that never occurred reports the time since boot rather than an event, so it orders nothing.
        func last(_ type: CGEventType) -> Double? {
            readings[type].flatMap { $0.count > 0 ? $0.seconds : nil }
        }
        let dragged = last(.leftMouseDragged).map { drag in
            [last(.keyDown), last(.leftMouseDown)].allSatisfy { $0.map { drag < $0 } ?? true }
        } ?? false
        self.init(counts: Self.watched.map { readings[$0]!.count }, dragged: dragged)
    }
}

/// The keyboard window's provenance, read live rather than inferred from the frontmost document's stacking.
struct RefocusWindow: Equatable {
    let id: UInt32
    let pid: Int32
    let space: UInt64
    let display: String?
    var parked: Bool = false
}

/// A removal can redirect the app's key window to its other display or to a parked virtual workspace on the
/// same display. Only that automatic continuation may be replaced: another app, another window here, unknown
/// AX focus, or newer input belongs to macOS/the user.
struct FocusRepair: Equatable {
    let leaving: RefocusWindow
    let removed: Bool
    let input: RefocusInput

    func allows(keyboard: RefocusWindow?, input current: RefocusInput) -> Bool {
        guard input == current, !input.dragged, let keyboard else { return false }
        if keyboard.id == 0 || keyboard.id == leaving.id { return true }
        if keyboard.parked { return true }
        // A late minimize notification cannot distinguish an automatic redirect from the user's click.
        return removed && leaving.pid > 0 && keyboard.pid == leaving.pid && keyboard.space != 0 && keyboard.space != leaving.space
            && keyboard.display != nil && leaving.display != nil && keyboard.display != leaving.display
    }
}

/// Departure provenance, not successor policy. WindowServer may report focus loss before removal.
/// Keep that observation only while its input is unchanged; otherwise use the actual departure notification.
struct FocusDeparture {
    private var loss: (id: UInt32, input: RefocusInput)?
    private var ignored: (id: UInt32, input: RefocusInput)?

    mutating func changed(from: UInt32, to: UInt32, input: RefocusInput, departed: Bool = false) {
        if from != 0 {
            loss = !isIgnored(from, input: input) && (to == 0 || departed) ? (from, input) : nil
        } else if loss?.input != input {
            loss = nil
        }
    }

    /// Focus read on a window once no command's focus is still landing, changed or not. Whatever the last command
    /// claimed has played out: one whose focus never landed claims nothing, so its window's later close is a
    /// departure like any other.
    mutating func settled(on id: UInt32) {
        if id != 0 { ignored = nil }
    }

    /// A command supersedes a loss already observed. One that moves focus off `leaving` also owns that window's
    /// departure on this input, even one already under way. A command that leaves focus where it is owns nothing:
    /// its window's later close or minimize, with no input between, still left focus behind.
    mutating func cancel(leaving: UInt32 = 0, input: RefocusInput) {
        loss = nil
        if leaving != 0 { ignored = (leaving, input) }
    }

    mutating func forget(_ id: UInt32) {
        if loss?.id == id { loss = nil }
    }

    func hadFocus(_ id: UInt32, focused: UInt32, input: RefocusInput) -> Bool {
        !input.dragged && !isIgnored(id, input: input)
            && (id == focused || (loss?.id == id && loss?.input == input))
    }

    private func isIgnored(_ id: UInt32, input: RefocusInput) -> Bool {
        ignored?.id == id && ignored?.input == input
    }
}
