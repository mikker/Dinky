import AppKit
import DinkyCommands
import DinkyConfig
import DinkyPrivate

// `dinky doctor [--config <path>]`: checks the config and the environment without needing the app. Exit 1 on errors.
func runDoctor(_ args: [String]) -> Int32 {
    var errors = 0, warnings = 0
    func ok(_ text: String) { print("  ok: \(text)") }
    func warn(_ text: String) { warnings += 1; print("  warning: \(text)") }
    func fail(_ text: String) { errors += 1; print("  error: \(text)") }

    let os = ProcessInfo.processInfo.operatingSystemVersion
    print("dinky doctor")
    print("  macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion); dinky is developed and tested on macOS 27")

    var url = Config.userConfigURL
    if let i = args.firstIndex(of: "--config"), i + 1 < args.count { url = URL(fileURLWithPath: args[i + 1]) }
    print("  config: \(url.path)")
    print("  log: \(logURL.path)")
    var config = Config.default
    if !FileManager.default.fileExists(atPath: url.path) {
        warn("no config file yet; the app writes the default one on first run")
    } else {
        do {
            config = try Config.load(from: url)
            ok("parses: \(config.workspaces) workspaces, \(config.modes.count) modes, \(config.rules.count) window rules")
        } catch {
            fail("\(error)")
        }
    }
    for finding in checkConfig(config) {
        finding.level == .error ? fail(finding.message) : warn(finding.message)
    }

    // Dock settings the design depends on. Both default to on when unset.
    if dockSetting("mru-spaces") ?? true {
        warn("\"Automatically rearrange Spaces based on most recent use\" is on; workspace numbers will move around. Turn it off in System Settings > Desktop & Dock")
    } else {
        ok("Spaces are not auto-rearranged")
    }
    if let status = spaceSwitchingStatus(autoSwoosh: dockSetting("workspaces-auto-swoosh") ?? true,
                                         followsActivation: config.followAppActivation.enabled) {
        status.warning ? warn(status.message) : ok(status.message)
    }

    let managesSpaces = dinky_can_manage_spaces()
    if !managesSpaces {
        warn("automatic desktop creation and removal require macOS 27 or later; manage desktops in Mission Control (Control–↑)")
    }

    let logCheck: BridgedLogCheck = WorkspaceMove.requiresDrag(on: os) ? recentBridgedRejections() : .skipped
    let bridged = bridgedOperationStatus(moveAPIAvailable: dinky_can_move_windows(), logCheck: logCheck)
    bridged.error ? fail(bridged.message) : ok(bridged.message)

    // Where the workspaces go with the displays connected now.
    let connected = dinky_displays()
    let displays = connected.map { d in
        PlanDisplay(uuid: d.uuid, monitor: Monitor(name: screen(of: d.displayID)?.localizedName ?? "",
                                                   isMain: CGDisplayIsMain(d.displayID) != 0, count: connected.count),
                    spaces: d.spaces.filter(\.isUser).map(\.spaceID), current: d.currentSpaceID)
    }
    let homes = WorkspacePlan(config).homes(displays)
    for (i, display) in displays.enumerated() {
        let label = display.monitor.name.isEmpty ? "display \(i + 1)" : "display \(i + 1) (\(display.monitor.name))"
        let here = homes.filter { $0.value == display.uuid }.keys.sorted()
        let status = desktopCapacityStatus(label: label, spaces: display.spaces.count, workspaces: here, managesSpaces: managesSpaces)
        status.error ? fail(status.message) : ok(status.message)
    }

    let tilers = runningOtherTilers()
    tilers.isEmpty ? ok("no other tiling window manager is running") : warn(otherTilersWarning(tilers))

    if let reply = sendToApp("list-monitors --focused --format '%{monitor-name}'"), reply.ok {
        ok("app is running, focused display: \(reply.text)")
        // The app's own grant, not this terminal's: on macOS 27.3 only the app can tell chosen apps from all.
        let state = sendToApp("debug-state").flatMap { $0.ok ? $0.text.data(using: .utf8) : nil }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let status = Access.doctorStatus(state?["accessibility"] as? String, os: os) {
            status.error ? fail(status.message) : ok(status.message)
        }
    } else {
        warn("app is not running (\(socketPath))")
    }

    print("\(errors) errors, \(warnings) warnings")
    return errors == 0 ? 0 : 1
}

/// Missing desktops need user action only when the app cannot create them.
func desktopCapacityStatus(label: String, spaces: Int, workspaces: [Int], managesSpaces: Bool) -> (error: Bool, message: String) {
    let available = "\(spaces) Space\(spaces == 1 ? "" : "s")"
    let required = "workspace\(workspaces.count == 1 ? "" : "s") \(workspaces.map(String.init).joined(separator: ", "))"
    if !managesSpaces, spaces < workspaces.count {
        return (true, "\(label) has \(available), but needs \(workspaces.count) for \(required); add desktops in Mission Control")
    }
    return (false, workspaces.isEmpty ? "\(label) has \(available) and no workspaces" : "\(label) has \(available) for \(required)")
}

/// Describes the persistent macOS preference, not whether the app is running. Never changes it.
func spaceSwitchingStatus(autoSwoosh: Bool, followsActivation: Bool) -> (warning: Bool, message: String)? {
    if autoSwoosh {
        return followsActivation
            ? (true, "\"When switching to an application, switch to a Space with open windows\" is on; Cmd-Tab will use macOS's slow switch instead of dinky's; turn it off in System Settings > Desktop & Dock > Mission Control")
            : nil
    }
    let recovery = "To restore macOS switching, turn on \"When switching to an application, switch to a Space with open windows\" in System Settings > Desktop & Dock > Mission Control."
    return followsActivation
        ? (false, "macOS Space switching is off; dinky follows app activation only while running and enabled. \(recovery)")
        : (true, "macOS Space switching and follow-app-activation are both off; activating an app on another Space may show only its menu bar. \(recovery)")
}

/// A boolean Dock setting, nil when unset.
func dockSetting(_ key: String) -> Bool? {
    CFPreferencesCopyAppValue(key as CFString, "com.apple.dock" as CFString) as? Bool
}

/// Result of optionally checking WindowManager unified logs for bridged operation rejections.
enum BridgedLogCheck: Equatable {
    case skipped
    case checked([String])
    case failed
}

/// Evaluates SkyLight bridged move availability and any recent WindowManager rejections observed for dinky.
/// Reports only observed rejected operations and never implies logs were scanned when skipped.
func bridgedOperationStatus(moveAPIAvailable: Bool, logCheck: BridgedLogCheck) -> (error: Bool, message: String) {
    if !moveAPIAvailable {
        return (true, "bridged window move API is unavailable in SkyLight; moving windows between Spaces will not work")
    }
    switch logCheck {
    case .checked(let rejected) where !rejected.isEmpty:
        let list = rejected.joined(separator: ", ")
        let plural = rejected.count == 1 ? "operation" : "operations"
        return (true, "WindowManager recently rejected dinky's bridged \(plural) (\(list))")
    case .checked:
        return (false, "bridged window move API is available (no recent WindowManager rejections)")
    case .skipped:
        return (false, "bridged window move API is available")
    case .failed:
        return (false, "bridged window move API is available (could not inspect recent WindowManager logs)")
    }
}

/// Extracts unique bridged operation names that WindowManager logged as rejected for `processName`.
/// Matches lines such as:
/// `[com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedMoveWindowsToManagedSpaceOperation from (1234) dinky`
func bridgedRejections(in logOutput: String, processName: String = "dinky") -> [String] {
    let marker = "Rejecting bridged window management operation "
    var seen = Set<String>()
    var operations: [String] = []
    for line in logOutput.split(whereSeparator: \.isNewline) {
        guard let markerRange = line.range(of: marker, options: .caseInsensitive) else { continue }
        let rest = line[markerRange.upperBound...]
        guard let fromRange = rest.range(of: " from ") else { continue }
        let operation = rest[..<fromRange.lowerBound].trimmingCharacters(in: .whitespaces)
        guard !operation.isEmpty else { continue }
        var caller = rest[fromRange.upperBound...].trimmingCharacters(in: .whitespaces)
        if caller.hasPrefix("("), let close = caller.firstIndex(of: ")") {
            caller = caller[caller.index(after: close)...].trimmingCharacters(in: .whitespaces)
        }
        let callerName = caller.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard callerName == processName else { continue }
        if seen.insert(operation).inserted {
            operations.append(operation)
        }
    }
    return operations
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) { lock.withLock { storage = data } }
    func get() -> Data { lock.withLock { storage } }
}

/// Reads recent WindowManager unified logs for bridged operation rejections of dinky, bounding both
/// process exit and pipe reads so `dinky doctor` never hangs.
private func recentBridgedRejections(window: String = "10m", timeout: TimeInterval = 5) -> BridgedLogCheck {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    process.arguments = [
        "show", "--last", window, "--style", "compact",
        "--predicate", "process == \"WindowManager\" AND eventMessage CONTAINS[c] \"Rejecting bridged window management operation\"",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    do {
        try process.run()
    } catch {
        return .failed
    }
    let readDone = DispatchSemaphore(value: 0)
    let box = DataBox()
    let handle = output.fileHandleForReading
    DispatchQueue.global(qos: .utility).async {
        box.set(handle.readDataToEndOfFile())
        readDone.signal()
    }
    let deadline = DispatchTime.now() + timeout
    if exited.wait(timeout: deadline) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 0.5)
        return .failed
    }
    guard readDone.wait(timeout: deadline) == .success,
          process.terminationStatus == 0,
          let text = String(data: box.get(), encoding: .utf8) else {
        return .failed
    }
    return .checked(bridgedRejections(in: text))
}
