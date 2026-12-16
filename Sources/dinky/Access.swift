import ApplicationServices
import Foundation

// How much of the Accessibility API dinky may use. From macOS 27.3, apps without the assistive-technology
// entitlement are granted under System & App Protection Override, either for chosen apps ("Choose Apps") or
// for all of them ("Override System Protections"). Plain AXIsProcessTrusted() is true after either, but
// only the override lets dinky's session event taps and posted events work: with chosen apps only,
// taps are refused, hotkeys do nothing and windows aren't tiled, all silently.
enum AccessLevel: String, Equatable {
    case none
    /// Trusted for chosen apps only, on macOS 27.3 or later. Not enough to run.
    case perApp = "per-app"
    /// Trusted for every app; before macOS 27.3, simply trusted.
    case allApps = "all-apps"
}

/// The trust checks as read from the system.
struct AccessReadings: Equatable {
    /// `AXIsProcessTrusted`: true after any grant, even for one app.
    var trusted: Bool
    /// `AXIsProcessTrustedWithOptions` targeting all applications; nil where the option does not exist.
    var trustedForAllApps: Bool?
}

enum Access {
    /// From macOS 27.3, a grant can cover chosen apps only.
    static func grantsPerApp(_ os: OperatingSystemVersion) -> Bool {
        (os.majorVersion, os.minorVersion) >= (27, 3)
    }

    static func level(_ readings: AccessReadings, os: OperatingSystemVersion) -> AccessLevel {
        if readings.trustedForAllApps == true { return .allApps }
        guard readings.trusted else { return .none }
        return grantsPerApp(os) ? .perApp : .allApps
    }

    /// The access dinky has now. Calling this is also what lists dinky under "Recently Requested" in
    /// System & App Protection Override, since macOS 27.3 shows no prompt.
    static func current(os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> AccessLevel {
        level(read(os: os), os: os)
    }

    private static func read(os: OperatingSystemVersion) -> AccessReadings {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([prompt: false] as CFDictionary)
        guard grantsPerApp(os), let target = allAppsTarget else { return AccessReadings(trusted: trusted) }
        let all = AXIsProcessTrustedWithOptions([prompt: false, target.key: target.value] as CFDictionary)
        return AccessReadings(trusted: trusted, trustedForAllApps: all)
    }

    /// `kAXTrustedCheckOptionTargetBundleIdentifier` and `kAXTrustedCheckTargetAllApplications`, new in the
    /// macOS 27.3 SDK. Looked up at run time so older SDKs (CI's) still build; nil on systems without them.
    private static let allAppsTarget: (key: String, value: CFString)? = {
        func constant(_ name: String) -> CFString? {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil } // RTLD_DEFAULT
            return symbol.assumingMemoryBound(to: CFString?.self).pointee
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let value = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return (key as String, value)
    }()

    /// The status menu's item while dinky is paused for access.
    static func pausedTitle(_ os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        grantsPerApp(os) ? "Paused: dinky needs access to all apps…" : "Paused: dinky needs Accessibility…"
    }

    /// `dinky doctor`'s line for the access the running app reported, nil if it reported none (an older app).
    static func doctorStatus(_ reported: String?, os: OperatingSystemVersion) -> (error: Bool, message: String)? {
        guard let reported, let level = AccessLevel(rawValue: reported) else { return nil }
        let setting = settingName(os)
        switch level {
        case .allApps:
            return (false, grantsPerApp(os) ? "app has \(setting) for all apps" : "app has Accessibility")
        case .perApp:
            return (true, "app has \(setting) for chosen apps only, so it can't tile or use key bindings; "
                + "remove dinky there and add it again with Override System Protections, not Choose Apps")
        case .none:
            return (true, "app has no \(setting) grant; allow dinky in System Settings > Privacy & Security > \(setting)")
        }
    }

    /// The System Settings list dinky is allowed in.
    static func settingName(_ os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        grantsPerApp(os) ? "System & App Protection Override" : "Accessibility"
    }
}

/// Watches a running app's access. Two short readings in a row pause it, so one stray answer does not stop
/// tiling; the first full reading while paused resumes it.
struct AccessWatch: Equatable {
    enum Change: Equatable {
        case pause(AccessLevel)
        case resume
    }

    private(set) var paused = false
    private var shortReadings = 0

    mutating func note(_ level: AccessLevel) -> Change? {
        if level == .allApps {
            shortReadings = 0
            guard paused else { return nil }
            paused = false
            return .resume
        }
        guard !paused else { return nil }
        shortReadings += 1
        guard shortReadings >= 2 else { return nil }
        paused = true
        return .pause(level)
    }
}

/// The access step of onboarding, for the access dinky has and the macOS it runs on.
struct AccessStep: Equatable {
    let title: String
    let text: String
    let button: String

    static func `for`(_ level: AccessLevel, os: OperatingSystemVersion) -> AccessStep {
        guard Access.grantsPerApp(os) else {
            return AccessStep(title: "dinky needs Accessibility",
                              text: "dinky moves and tiles windows through the Accessibility API. Turn dinky on under "
                                  + "Privacy & Security, Accessibility. This window moves on by itself once it is allowed.",
                              button: "Open Accessibility Settings")
        }
        let override = """
            Click +, then pick dinky under Recently Requested, or click Choose App… and select dinky.
            Choose Override System Protections, not Choose Apps.
            Click OK on each warning, then Allow System & App Protection Override, and enter your password.
            """
        let movesOn = "This window moves on by itself once dinky is allowed."
        if level == .perApp {
            return AccessStep(title: "dinky needs access to all apps",
                              text: "Choose Apps isn't enough: dinky can't tile windows or use key bindings with it. "
                                  + "In System & App Protection Override, select dinky and click −, then add it again:\n\n"
                                  + numbered(override) + "\n\n" + movesOn,
                              button: "Open System Settings")
        }
        return AccessStep(title: "dinky needs System & App Protection Override",
                          text: "dinky moves and tiles windows through the Accessibility API. "
                              + "In System Settings, under System & App Protection Override:\n\n" + numbered(override)
                              + "\n\n" + movesOn,
                          button: "Open System Settings")
    }

    private static func numbered(_ lines: String) -> String {
        lines.split(separator: "\n").enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }
}
