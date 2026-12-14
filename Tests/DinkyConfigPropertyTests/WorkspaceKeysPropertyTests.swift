import Foundation
import PropertyBased
import Testing
@testable import DinkyConfig

private struct Assignments: Sendable, CustomStringConvertible {
    var workspaces: Int
    var keys: [String]

    var toml: String {
        (["workspaces = \(workspaces)", "[workspace-to-display]"] + keys.enumerated().map { "'\($1)' = 'display \($0)'" })
            .joined(separator: "\n") + "\n"
    }

    var description: String { toml }
}

private func withoutRepeats(_ keys: [String]) -> [String] {
    keys.enumerated().filter { !keys[..<$0.offset].contains($0.element) }.map(\.element)
}

private func assignments() -> Generator<Assignments, some SendableSequenceType> {
    let written = Gen.frequency(
        (8, zip(Gen.int(in: 1...4), oneOf(["", "", "", "0", "00", "+", "+0"])).map { "\($1)\($0)" }),
        (1, oneOf(["0", "5", "-1", "1.0", " 1", "1 ", "１", "one", "", "0x1", "1_0", "+", "9223372036854775808"]))
    )
    return zip(Gen.int(in: 3...4), written.array(of: 0...6)).map { Assignments(workspaces: $0, keys: withoutRepeats($1)) }
}

private func workspace(_ key: String, of workspaces: Int) -> Int? {
    let digits = key.hasPrefix("+") ? key.dropFirst() : Substring(key)
    guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits),
          (1...workspaces).contains(number) else { return nil }
    return number
}

private let workspaceKeys = ["1", "2", "12", "9223372036854775807", "0", "01", "+1", "-1", "1.0", " 1", "１", "one", "",
                             "9223372036854775808", "1_0", "0x1"]

struct WorkspaceKeysPropertyTests {
    @Test func `Workspace-to-display keys name workspaces as the manual says, the last key for a workspace winning`() async {
        await propertyCheck(count: 500, input: assignments()) { assignments in
            let keys = assignments.keys
            let numbers = keys.map { workspace($0, of: assignments.workspaces) }
            do throws(ConfigError) {
                let config = try Config.parse(assignments.toml)
                guard !numbers.contains(nil) else {
                    Issue.record("Loaded")
                    return
                }
                var displays: [Int: [MonitorPattern]] = [:]
                var warnings: [ConfigWarning] = []
                for (index, key) in keys.enumerated() {
                    let number = numbers[index]!
                    let winner = keys[numbers.lastIndex(of: number)!]
                    if winner != key {
                        warnings.append(ConfigWarning(path: "workspace-to-display.\(key)",
                                                      "ignored: workspace \(number) is set again by '\(winner)'"))
                    } else {
                        displays[number] = [.name("display \(index)")]
                        if key != String(number) {
                            let alone = numbers.filter { $0 == number }.count == 1
                            warnings.append(ConfigWarning(path: "workspace-to-display.\(key)", "'\(key)' is workspace \(number); write it as '\(number)'",
                                                          fix: alone ? ConfigFix(replace: key, with: String(number)) : nil))
                        }
                    }
                }
                #expect(config.workspaceDisplays == displays)
                #expect(config.warnings.map { ConfigWarning(path: $0.path, $0.message, fix: $0.fix) } == warnings)
            } catch {
                let invalid = zip(keys, numbers).first { $1 == nil }?.0
                #expect(error.path == invalid.map { "workspace-to-display.\($0)" })
                #expect(error.message.contains("is not a workspace number from 1 to \(assignments.workspaces)"))
            }
        }
    }

    @Test func `A workspace table loads exactly when its key is a plain positive number`() async {
        await propertyCheck(count: 200, input: oneOf(workspaceKeys)) { key in
            let plain = key.allSatisfy { $0.isASCII && $0.isNumber } && !key.hasPrefix("0") && Int(key) != nil
            do throws(ConfigError) {
                let config = try Config.parse("[workspace.'\(key)']\ntiling = false\n")
                #expect(plain)
                #expect(config.workspaceLayouts.keys.map(String.init) == [key])
            } catch {
                #expect(!plain)
                #expect(error.path == "workspace.\(key)")
                #expect(error.message == "expected a positive workspace number")
            }
        }
    }
}
