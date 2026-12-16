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

    // Where the workspaces go with the displays connected now.
    let connected = dinky_displays()
    let displays = connected.map { d in
        PlanDisplay(uuid: d.uuid, monitor: Monitor(name: screen(of: d.displayID)?.localizedName ?? "",
                                                   isMain: CGDisplayIsMain(d.displayID) != 0, count: connected.count),
                    spaces: [], current: 0)
    }
    let homes = WorkspacePlan(config).homes(displays)
    for (i, display) in displays.enumerated() {
        let label = display.monitor.name.isEmpty ? "display \(i + 1)" : "display \(i + 1) (\(display.monitor.name))"
        ok(workspacesStatus(label: label, workspaces: homes.filter { $0.value == display.uuid }.keys.sorted()))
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

/// Which workspaces live on a display.
func workspacesStatus(label: String, workspaces: [Int]) -> String {
    switch workspaces.count {
    case 0: "\(label) has no workspaces"
    case 1: "\(label) has workspace \(workspaces[0])"
    default: "\(label) has workspaces \(workspaces.map(String.init).joined(separator: ", "))"
    }
}
