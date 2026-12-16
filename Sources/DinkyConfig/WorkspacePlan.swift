// Which display each workspace lives on: the display `[workspace-to-display]` names, else the main display.
// Pure: no AppKit, no WindowServer. The app supplies the displays.

/// A display as the plan sees it.
public struct PlanDisplay: Equatable {
    public var uuid: String
    public var monitor: Monitor

    public init(uuid: String, monitor: Monitor) {
        self.uuid = uuid
        self.monitor = monitor
    }
}

public struct WorkspacePlan {
    public let count: Int
    public let assignments: [Int: [MonitorPattern]]

    public init(count: Int, assignments: [Int: [MonitorPattern]]) {
        self.count = count
        self.assignments = assignments
    }

    public init(_ config: Config) {
        self.init(count: config.workspaces, assignments: config.workspaceDisplays)
    }

    /// Workspace numbers, 1 through `count`; none when `count` is 0.
    private var numbers: StrideThrough<Int> { stride(from: 1, through: count, by: 1) }

    /// The display each workspace lives on: the display its first matching pattern names, else the main one.
    public func homes(_ displays: [PlanDisplay]) -> [Int: String] {
        guard let main = displays.first(where: \.monitor.isMain) ?? displays.first else { return [:] }
        var homes: [Int: String] = [:]
        for n in numbers {
            let assigned = assignments[n]?.lazy.compactMap { pattern in displays.first { pattern.matches($0.monitor) } }.first
            homes[n] = (assigned ?? main).uuid
        }
        return homes
    }
}
