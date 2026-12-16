#!/usr/bin/env python3
"""Fuzzes a running dinky app with random window, app and workspace actions and checks layout invariants.

Runs inside the VM guest (see `just fuzz`), next to a running `dinky app`. Each step runs one random action, waits
for dinky's animations to finish (at least 0.8 s) and reads `dinky debug-state`, waits 1.5 s more and reads it again.
An animation still running after 3 s is a violation. Invariants are checked on the second
state, and anything that moved between the two, with nothing happening, is a "spontaneous shift". A run stops on
the first failed settled transition; its first steps exercise switch, `open -a` activation, real Cmd-Tab and Dock
clicks to TextEdit with its windows all parked and then shown, move, disable and re-enable (Fuzzer.PREFIX).
A direct switch (Cmd-Tab, Dock click) must stay on a workspace showing a TextEdit window, else land on its most
recent window's, focus that window, and pass through no other workspace. Runs of 50+ steps exit 2 if
directional focus or layout went untested. Cmd-Tab and Dock clicks need the guest's Accessibility grant for ssh.

    python3 fuzz.py --seed 1 --steps 150 --dinky ~/dinky-fuzz   # single display, default rules and follow-app-activation

Two changes from the first post-command poll through idle count as a loop. With --quick-launch, first switch to
an empty workspace and launch TextEdit within 300 ms, before the normal seeded steps.
"""
from collections import Counter
from dataclasses import dataclass, field
import argparse, json, os, random, subprocess, sys, tempfile, time

APPS = {"com.apple.TextEdit", "com.apple.finder", "com.apple.Safari"}
MIN_WINDOWS, MAX_WINDOWS = 3, 8
DOCS = "/tmp/dinky-fuzz"
MOUSE = os.path.expanduser("~/dinky-fuzz-mouse")
# mouse <x> <y> [steps]: mouseMoved events ending at x,y, for focus-follows-mouse. No arguments: print the position.
MOUSE_SOURCE = """
import CoreGraphics
import Foundation
if CommandLine.arguments.count < 3 {
    let p = CGEvent(source: nil)!.location
    print(Int(p.x), Int(p.y))
    exit(0)
}
let x = Double(CommandLine.arguments[1])!, y = Double(CommandLine.arguments[2])!
let steps = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3])! : 1
let from = CGEvent(source: nil)!.location
for i in 1...steps {
    let t = Double(i) / Double(steps)
    let p = CGPoint(x: from.x + (x - from.x) * t, y: from.y + (y - from.y) * t)
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
    usleep(10_000)
}
"""
# Direct app switches, as a hand makes them. `front` prints the frontmost app's bundle id.
# `cmdtab <bundle-id>`: Cmd down (a flagsChanged event, which dinky's tap watches for the commit), Tab until the
# app is selected in the switcher (its place read from the Dock's AXProcessSwitcherList; one Tab, the last app
# used, when that list is not exposed), Cmd up. `dock <bundle-id>`: a left click at the centre of the app's Dock
# tile (Dock AXList > AXDockItem by title). Both wait up to 2 s for macOS to make the app frontmost, exit 1 if not.
SWITCH = os.path.expanduser("~/dinky-fuzz-switch")
SWITCH_SOURCE = """
import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\\n").data(using: .utf8)!)
    exit(1)
}
func front() -> String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }
func app(_ id: String) -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func children(_ e: AXUIElement) -> [AXUIElement] { attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func dockLists() -> [AXUIElement] {
    guard AXIsProcessTrusted() else { fail("not trusted for Accessibility") }
    guard let dock = app("com.apple.dock") else { fail("the Dock is not running") }
    return children(AXUIElementCreateApplication(dock.processIdentifier)).filter {
        attribute($0, kAXRoleAttribute) as? String == "AXList"
    }
}
func tab() {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)!
        e.flags = .maskCommand
        e.post(tap: .cghidEventTap)
        usleep(40_000)
    }
}
func command(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: down)!
    e.type = .flagsChanged
    e.flags = down ? .maskCommand : []
    e.post(tap: .cghidEventTap)
    usleep(60_000)
}
func landed(_ id: String) {
    // frontmostApplication only updates as the run loop delivers NSWorkspace's notifications.
    for _ in 0..<40 where front() != id { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
    if front() != id { fail("\\(id) did not become frontmost (frontmost: \\(front()))") }
}

func selectedTitle(_ list: AXUIElement) -> String? {
    if let sel = attribute(list, kAXSelectedChildrenAttribute) as? [AXUIElement], let first = sel.first {
        return attribute(first, kAXTitleAttribute) as? String
    }
    return nil
}
let args = CommandLine.arguments
if args.count < 2 || args[1] == "front" { print(front()); exit(0) }
let target = args[2]
guard let name = app(target)?.localizedName else { fail("\\(target) is not running") }
if args[1] == "cmdtab" {
    if front() == target { fail("\\(target) is already frontmost") }
    let currentName = app(front())?.localizedName
    command(true)
    tab()
    usleep(300_000)
    var tabs = 1
    if let list = dockLists().first(where: { attribute($0, kAXSubroleAttribute) as? String == "AXProcessSwitcherList" }) {
        let titles = children(list).map { attribute($0, kAXTitleAttribute) as? String ?? "" }
        guard let i = titles.firstIndex(of: name) else { command(false); fail("\\(name) not in switcher \\(titles)") }
        if var selected = selectedTitle(list) {
            while selected != name && tabs < titles.count {
                tab()
                usleep(60_000)
                tabs += 1
                selected = selectedTitle(list) ?? ""
            }
            if selected != name { command(false); fail("could not select \\(name) in switcher \\(titles) (selected: \\(selected))") }
        } else {
            let start = currentName.flatMap { titles.firstIndex(of: $0) } ?? 0
            let extra = (i - start - 1 + titles.count) % titles.count
            for _ in 0..<extra { tab(); tabs += 1 }
        }
        print("switcher \\(titles)")
    } else {
        print("no switcher list exposed: one Tab")
    }
    usleep(150_000)
    command(false)
    landed(target)
    print("Cmd-Tab x\\(tabs) to \\(name)")
} else if args[1] == "dock" {
    let items = dockLists().filter { attribute($0, kAXSubroleAttribute) as? String != "AXProcessSwitcherList" }
        .flatMap(children)
    guard let item = items.first(where: {
        attribute($0, kAXSubroleAttribute) as? String == "AXApplicationDockItem" && attribute($0, kAXTitleAttribute) as? String == name
    }) ?? items.first(where: { attribute($0, kAXTitleAttribute) as? String == name }) else { fail("no Dock tile for \\(name)") }
    let screen = CGDisplayBounds(CGMainDisplayID())
    func tileCentre(_ item: AXUIElement) -> CGPoint? {
        guard let p = attribute(item, kAXPositionAttribute), let s = attribute(item, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    }
    guard var centre = tileCentre(item) else { fail("no Dock tile frame for \\(name)") }
    if centre.y >= screen.maxY - 6 || centre.x <= screen.minX + 6 || centre.x >= screen.maxX - 6 {
        let away = CGPoint(x: min(max(centre.x, screen.minX + 20), screen.maxX - 20), y: screen.maxY - 40)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: away, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(60_000)
        let edge = CGPoint(
            x: min(max(centre.x, screen.minX + 20), screen.maxX - 20),
            y: min(max(centre.y, screen.minY + 20), screen.maxY - 1)
        )
        var prev: CGPoint? = nil
        for _ in 0..<30 {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: edge, mouseButton: .left)!.post(tap: .cghidEventTap)
            usleep(60_000)
            if let updated = tileCentre(item),
               updated.y < screen.maxY - 20 && updated.x > screen.minX + 10 && updated.x < screen.maxX - 10 {
                if let p = prev, abs(p.x - updated.x) < 1 && abs(p.y - updated.y) < 1 {
                    centre = updated
                    break
                }
                prev = updated
                centre = updated
            }
        }
        usleep(120_000)
        if let updated = tileCentre(item) { centre = updated }
    }
    let click: [(CGEventType, useconds_t)] = [(.mouseMoved, 150_000), (.leftMouseDown, 80_000), (.leftMouseUp, 0)]
    for (type, pause) in click {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: centre, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(pause)
    }
    landed(target)
    print("Dock click on \\(name) at \\(Int(centre.x)),\\(Int(centre.y))")
} else {
    fail("usage: switch front | cmdtab <bundle-id> | dock <bundle-id>")
}
"""
TEXTEDIT = "com.apple.TextEdit"
HELPER_APP = os.path.expanduser("~/Applications/DinkyFuzzHelper.app")
HELPER_IDENTITY = os.environ.get("DINKY_HELPER_IDENTITY", "Apple Development: Mikkel Malmberg (VAW8MWER4W)")
HELPER_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>DinkyFuzzHelper</string>
  <key>CFBundleIdentifier</key><string>com.brnbw.dinky.fuzzhelper</string>
  <key>CFBundleName</key><string>DinkyFuzzHelper</string>
  <key>CFBundleDisplayName</key><string>DinkyFuzzHelper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
"""
HELPER_SOURCE = """
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

var outPath: String? = nil
var statusPath: String? = nil
var outLines: [String] = []

func log(_ message: String) {
    outLines.append(message)
    print(message)
}

func finish(_ code: Int32) -> Never {
    let text = outLines.joined(separator: "\\n") + (outLines.isEmpty ? "" : "\\n")
    if let p = outPath { try? text.write(toFile: p, atomically: true, encoding: .utf8) }
    if let p = statusPath { try? "\\(code)\\n".write(toFile: p, atomically: true, encoding: .utf8) }
    exit(code)
}

func fail(_ message: String) -> Never {
    outLines.append(message)
    FileHandle.standardError.write((message + "\\n").data(using: .utf8)!)
    finish(1)
}

func front() -> String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }
func app(_ id: String) -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func children(_ e: AXUIElement) -> [AXUIElement] { attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func dockLists() -> [AXUIElement] {
    guard AXIsProcessTrusted() else { fail("not trusted for Accessibility") }
    guard let dock = app("com.apple.dock") else { fail("the Dock is not running") }
    return children(AXUIElementCreateApplication(dock.processIdentifier)).filter {
        attribute($0, kAXRoleAttribute) as? String == "AXList"
    }
}
func tab() {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)!
        e.flags = .maskCommand
        e.post(tap: .cghidEventTap)
        usleep(40_000)
    }
}
func command(_ down: Bool) {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: down)!
    e.type = .flagsChanged
    e.flags = down ? .maskCommand : []
    e.post(tap: .cghidEventTap)
    usleep(60_000)
}
@_silgen_name("_AXUIElementGetWindow")
func axGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

func axWindow(pid: pid_t, id: CGWindowID) -> AXUIElement? {
    let appEl = AXUIElementCreateApplication(pid)
    guard let windows = attribute(appEl, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    for win in windows {
        var wid: CGWindowID = 0
        if axGetWindow(win, &wid) == .success && wid == id { return win }
    }
    return nil
}
func selectedTitle(_ list: AXUIElement) -> String? {
    if let sel = attribute(list, kAXSelectedChildrenAttribute) as? [AXUIElement], let first = sel.first {
        return attribute(first, kAXTitleAttribute) as? String
    }
    return nil
}
func landed(_ id: String) {
    for _ in 0..<40 where front() != id { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
    if front() != id { fail("\\(id) did not become frontmost (frontmost: \\(front()))") }
}

var args = Array(CommandLine.arguments.dropFirst())
while args.count >= 2 && (args[0] == "--out" || args[0] == "--status") {
    if args[0] == "--out" { outPath = args[1] } else { statusPath = args[1] }
    args.removeFirst(2)
}
if args.isEmpty { finish(0) }
let cmd = args[0]

if cmd == "probe" {
    let prompt = args.contains("--prompt")
    if prompt {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        _ = CGRequestPostEventAccess()
    }
    let ax = AXIsProcessTrusted()
    let post = CGPreflightPostEventAccess()
    log("AX=\\(ax) Post=\\(post)")
    finish((ax && post) ? 0 : 2)
} else if cmd == "front" {
    log(front())
    finish(0)
} else if cmd == "cmdtab" {
    guard args.count >= 2 else { fail("usage: cmdtab <bundle-id>") }
    let target = args[1]
    guard let name = app(target)?.localizedName else { fail("\\(target) is not running") }
    if front() == target { fail("\\(target) is already frontmost") }
    let currentName = app(front())?.localizedName
    command(true)
    tab()
    usleep(300_000)
    var tabs = 1
    if let list = dockLists().first(where: { attribute($0, kAXSubroleAttribute) as? String == "AXProcessSwitcherList" }) {
        let titles = children(list).map { attribute($0, kAXTitleAttribute) as? String ?? "" }
        guard let i = titles.firstIndex(of: name) else { command(false); fail("\\(name) not in switcher \\(titles)") }
        if var selected = selectedTitle(list) {
            while selected != name && tabs < titles.count {
                tab()
                usleep(60_000)
                tabs += 1
                selected = selectedTitle(list) ?? ""
            }
            if selected != name { command(false); fail("could not select \\(name) in switcher \\(titles) (selected: \\(selected))") }
        } else {
            let start = currentName.flatMap { titles.firstIndex(of: $0) } ?? 0
            let extra = (i - start - 1 + titles.count) % titles.count
            for _ in 0..<extra { tab(); tabs += 1 }
        }
        log("switcher \\(titles)")
    } else {
        log("no switcher list exposed: one Tab")
    }
    usleep(150_000)
    command(false)
    landed(target)
    log("Cmd-Tab x\\(tabs) to \\(name)")
    finish(0)
} else if cmd == "dock" {
    guard args.count >= 2 else { fail("usage: dock <bundle-id>") }
    let target = args[1]
    guard let name = app(target)?.localizedName else { fail("\\(target) is not running") }
    let items = dockLists().filter { attribute($0, kAXSubroleAttribute) as? String != "AXProcessSwitcherList" }
        .flatMap(children)
    guard let item = items.first(where: {
        attribute($0, kAXSubroleAttribute) as? String == "AXApplicationDockItem" && attribute($0, kAXTitleAttribute) as? String == name
    }) ?? items.first(where: { attribute($0, kAXTitleAttribute) as? String == name }) else { fail("no Dock tile for \\(name)") }
    let screen = CGDisplayBounds(CGMainDisplayID())
    func tileCentre(_ item: AXUIElement) -> CGPoint? {
        guard let p = attribute(item, kAXPositionAttribute), let s = attribute(item, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    }
    guard var centre = tileCentre(item) else { fail("no Dock tile frame for \\(name)") }
    if centre.y >= screen.maxY - 6 || centre.x <= screen.minX + 6 || centre.x >= screen.maxX - 6 {
        let away = CGPoint(x: min(max(centre.x, screen.minX + 20), screen.maxX - 20), y: screen.maxY - 40)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: away, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(60_000)
        let edge = CGPoint(
            x: min(max(centre.x, screen.minX + 20), screen.maxX - 20),
            y: min(max(centre.y, screen.minY + 20), screen.maxY - 1)
        )
        var prev: CGPoint? = nil
        for _ in 0..<30 {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: edge, mouseButton: .left)!.post(tap: .cghidEventTap)
            usleep(60_000)
            if let updated = tileCentre(item),
               updated.y < screen.maxY - 20 && updated.x > screen.minX + 10 && updated.x < screen.maxX - 10 {
                if let p = prev, abs(p.x - updated.x) < 1 && abs(p.y - updated.y) < 1 {
                    centre = updated
                    break
                }
                prev = updated
                centre = updated
            }
        }
        usleep(120_000)
        if let updated = tileCentre(item) { centre = updated }
    }
    let click: [(CGEventType, useconds_t)] = [(.mouseMoved, 150_000), (.leftMouseDown, 80_000), (.leftMouseUp, 0)]
    for (type, pause) in click {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: centre, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(pause)
    }
    landed(target)
    log("Dock click on \\(name) at \\(Int(centre.x)),\\(Int(centre.y))")
    finish(0)
} else if cmd == "mouse" {
    if args.count < 3 {
        let p = CGEvent(source: nil)!.location
        log("\\(Int(p.x)) \\(Int(p.y))")
        finish(0)
    }
    let x = Double(args[1])!, y = Double(args[2])!
    let steps = args.count > 3 ? Int(args[3])! : 1
    let from = CGEvent(source: nil)!.location
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let p = CGPoint(x: from.x + (x - from.x) * t, y: from.y + (y - from.y) * t)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
        usleep(10_000)
    }
    finish(0)
} else if cmd == "drag" {
    guard args.count >= 5 else { fail("usage: drag x1 y1 x2 y2") }
    let a = args.dropFirst().compactMap { Double($0) }
    let (from, to) = (CGPoint(x: a[0], y: a[1]), CGPoint(x: a[2], y: a[3]))
    func post(_ type: CGEventType, _ p: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
    }
    post(.mouseMoved, from); usleep(100_000)
    post(.leftMouseDown, from); usleep(100_000)
    for i in 1...20 {
        let t = Double(i) / 20
        post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)); usleep(16_000)
    }
    usleep(200_000)
    post(.leftMouseUp, to)
    finish(0)
} else if cmd == "keys" {
    guard args.count >= 2 else { fail("usage: keys left|right [count]") }
    let key: CGKeyCode = args[1] == "left" ? 123 : 124
    let count = args.count > 2 ? (Int(args[2]) ?? 1) : 1
    for _ in 0..<count {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
            event.flags = [.maskControl, .maskSecondaryFn]
            event.post(tap: .cghidEventTap)
            usleep(50_000)
        }
    }
    finish(0)
} else if cmd == "ax-close" || cmd == "ax-minimize" || cmd == "ax-unminimize" {
    guard args.count >= 3, let pid = pid_t(args[1]), let wid = CGWindowID(args[2]) else {
        fail("usage: \\(cmd) <pid> <window-id>")
    }
    guard let win = axWindow(pid: pid, id: wid) else { fail("\\(cmd): window \\(wid) not found for pid \\(pid)") }
    if cmd == "ax-close" {
        guard let btn = attribute(win, kAXCloseButtonAttribute) else { fail("ax-close: no close button for \\(wid)") }
        guard AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString) == .success else {
            fail("ax-close: press failed for \\(wid)")
        }
    } else {
        let value: CFBoolean = (cmd == "ax-minimize") ? kCFBooleanTrue : kCFBooleanFalse
        guard AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, value) == .success else {
            fail("\\(cmd): set minimized failed for \\(wid)")
        }
    }
    finish(0)
} else {
    fail("unknown command: \\(cmd)")
}
"""


def build_helper_app(app_path=HELPER_APP, identity=HELPER_IDENTITY):
    """Builds and signs DinkyFuzzHelper.app so LaunchServices attributes TCC prompts to its own bundle ID."""
    binary = os.path.join(app_path, "Contents", "MacOS", "DinkyFuzzHelper")
    src = os.path.join(app_path, "Contents", "Resources", "source.swift")
    plist = os.path.join(app_path, "Contents", "Info.plist")
    if os.path.exists(binary) and os.path.exists(src) and open(src).read() == HELPER_SOURCE:
        return app_path
    os.makedirs(os.path.dirname(binary), exist_ok=True)
    os.makedirs(os.path.dirname(src), exist_ok=True)
    with open(plist, "w") as f: f.write(HELPER_PLIST)
    with open(src, "w") as f: f.write(HELPER_SOURCE)
    subprocess.run(["swiftc", "-O", src, "-o", binary], check=True)
    sign = subprocess.run(["codesign", "--force", "--sign", identity, app_path], capture_output=True, text=True)
    if sign.returncode != 0:
        subprocess.run(["codesign", "--force", "--sign", "-", app_path], check=True)
    return app_path


def run_helper_app(args, app_path=HELPER_APP, timeout=20):
    """Runs DinkyFuzzHelper.app via `open -W -n -a`, returning (exit_code, output)."""
    build_helper_app(app_path)
    with tempfile.TemporaryDirectory(prefix="dinky-helper-") as tmp:
        out_path, status_path = os.path.join(tmp, "out.txt"), os.path.join(tmp, "status.txt")
        cmd = ["open", "-W", "-n", "-a", app_path, "--args", "--out", out_path, "--status", status_path,
               *(str(a) for a in args)]
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, "(helper timed out)"
        if os.path.exists(out_path):
            with open(out_path) as f: output = f.read().strip()
        else:
            output = res.stderr.strip()
        if os.path.exists(status_path):
            with open(status_path) as f: raw = f.read().strip()
            code = int(raw) if raw.lstrip("-").isdigit() else 1
        else:
            code = 1
        return code, output


def current_keys(s):
    return s["virtual-workspaces"]["visible"]


def active(s):
    return s["virtual-workspaces"]["active"].get(s["displays"][0]["uuid"])


def intersection(a, b):
    """CGRect.intersection for [x, y, w, h]: None when the rects do not overlap with positive area."""
    left, top = max(a[0], b[0]), max(a[1], b[1])
    right, bottom = min(a[0] + a[2], b[0] + b[2]), min(a[1] + a[3], b[1] + b[3])
    return [left, top, right - left, bottom - top] if right > left and bottom > top else None


def parked(frame, plan, area, others=()):
    """VirtualParking.accepts: the plan is checked against the current snapshot, not re-planned, so a work
    area that moved since parking (the Dock resizing) keeps a parked window whose corner is still exact.
    X exact at any size (parking only moves the window); Y may only clamp upwards, staying within the area; exactly 2pt of width and at least
    2pt of height visible; nothing on another display. The debug state exports no display frames, so `area`
    stands for visibleArea ∩ frame and `others` for the other displays' frames."""
    corner = 2
    if not plan or len(plan) != 4 or len(frame) != 4 or len(area) != 4: return False
    x, y, w, h = frame
    if not (w > 0 and h > 0 and area[2] >= corner and area[3] >= corner): return False
    if x != plan[0] or not area[1] <= y <= plan[1]: return False
    corner_hit = intersection(frame, area)
    if not corner_hit or corner_hit[2] != corner or corner_hit[3] < corner: return False
    return not any(intersection(frame, other) for other in others)


def available(w):
    return w["normal"] and not w["minimized"] and not w["hidden"]


def activation_expectation(s, pid, recent):
    """Where a direct switch to app `pid` (Cmd-Tab, Dock click) should land, as (workspaces, window): with a window
    of the app shown on the current workspace, stay there, on its most recent window if that is one of them, else
    on any of them; with all its windows parked, go to the workspace of its most recent window and focus that, or,
    with no most recent window known, to any workspace it has a window on. `recent` maps a pid to the window last
    seen focused, macOS's main window for the app. None when the app has no window to activate."""
    here = active(s)
    mine = {w["id"]: w["virtual-workspace"] for w in s["windows"]
            if w["pid"] == pid and available(w) and w["virtual-workspace"]}
    if not mine: return None
    last = recent.get(pid) if recent.get(pid) in mine else None
    if here in mine.values():
        return frozenset({here}), last if last and mine[last] == here else None
    if last: return frozenset({mine[last]}), last
    return frozenset(mine.values()), None


def check_virtual(s, coverage=None):
    v = {}
    d, spaces = s["displays"][0], s["virtual-workspaces"]
    here, area = active(s), d["visible-area"]
    homes = spaces["homes"]
    if spaces["visible"] != [here] or homes.get(str(here)) != d["uuid"]:
        v["visibility", 0] = f"inconsistent virtual workspaces: {spaces}"
    windows = {w["id"]: w for w in s["windows"]}
    placements = {p["id"]: p for p in s["placements"]}
    if len(windows) != len(s["windows"]) or len(placements) != len(s["placements"]):
        v["duplicate", 0] = "duplicate window or placement"
    owners = {}
    for t in s["trees"]:
        tiles = {}
        for i in t["windows"]:
            if i in owners: v["duplicate", i] = f"duplicate tile {i} on {owners[i]} and {t['space']}"
            owners[i] = t["space"]
            w = windows.get(i)
            if not w or i not in placements or w["virtual-workspace"] != t["space"] or not w["live-frame"]:
                v["tree", i] = f"missing or misplaced tile {i} on {t['space']}"
                continue
            if not s["enabled"] or t["space"] != here or not available(w): continue
            expected, live = t["expected"].get(str(i)), w["live-frame"]
            if not expected:
                v["layout", i] = f"no layout for tile {i}"
                continue
            # FrameScheduler.reachable grows dimensions independently, never the origin.
            minimum = s["minimum-sizes"].get(str(i))
            if minimum:
                expected = expected[:2] + [max(a, b) for a, b in zip(expected[2:], minimum)]
            if w["bundle-id"] in APPS:
                if coverage is not None:
                    coverage["frames"] += 1
                    if minimum: coverage["minimum"] += 1
                if not close(live, expected):
                    v["layout", i] = f"tile {i} at {live}, expected {expected}"
            for j, (other, target) in tiles.items():
                if overlap(live, other) and not overlap(expected, target):
                    v["overlap", i] = f"tiles {i} and {j} unexpectedly overlap"
            tiles[i] = live, expected
    for i, p in placements.items():
        # Minimized tiles can retain their classification without a tree slot.
        if i not in windows or (p["space"] or None) != owners.get(i) or (p["floating"] and i in owners):
            v["placement", i] = f"orphan or inconsistent placement {p}, tree {owners.get(i)}"
    for i, w in windows.items():
        key, p = w["virtual-workspace"], placements.get(i)
        plan, live = w.get("parking-plan"), w["live-frame"]
        if i in (s["focused"], s["raw-focused"]) and (plan or (s["enabled"] and key and key != here)):
            v["focus", i] = f"focus on parked window {i} (workspace {key})"
        if not available(w): continue
        if not p and key is None and w["bundle-id"] not in APPS: continue
        tiled = p and not p["floating"]
        if (not p or homes.get(str(key)) != d["uuid"] or bool(tiled) != (i in owners)
                or tiled and (owners.get(i) != key or p["space"] != key)):
            v["membership", i] = f"window {i}: workspace {key}, placement {p}, tree {owners.get(i)}"
        if not s["enabled"] or key == here:
            if plan or not live or not overlap(live, area) or w["live-space"] != d["current-space"]:
                v["offscreen", i] = f"window {i} not restored: {live}, plan {plan}, native Space {w['live-space']}"
        elif not parked(live, plan, area, [o["visible-area"] for o in s["displays"][1:]]):
            v["leak", i] = f"window {i} on hidden workspace {key}: live {live}, plan {plan}, area {area}"
    return v


@dataclass
class Intent:
    here: int = None
    move: tuple = None
    focus: int = None
    closed: int = None
    minimized: tuple = None
    opened: bool = False
    enabled: bool = True
    activate: int = None
    layout: tuple = None
    among: frozenset = None  # a direct switch: the workspaces it may land on
    target: int = None  # and the window it should focus, when known
    direct: str = None  # "cmdtab" or "dock"
    start: dict = field(default=None, repr=False)  # the state just before the switch, when the action read one

    def check_trace(self, origin, spaces):
        """A direct switch lands once: it stays, or leaves `origin` for its final workspace and stays there."""
        if not self.direct or not spaces or spaces in ([spaces[-1]], [origin, spaces[-1]]): return {}
        return {("bounce", self.direct): f"{self.direct} from workspace {origin} went {' -> '.join(map(str, spaces))}"}

    def check(self, before, after, coverage=None):
        v = check_virtual(after, coverage)
        old, new = before["displays"][0], after["displays"][0]
        if old["current-space"] != new["current-space"]:
            v["native", 0] = "native Space changed"
        if self.enabled != after["enabled"]:
            v["enabled", 0] = f"expected enabled={self.enabled}"
        if self.here is not None and active(after) != self.here:
            v["switch", 0] = f"expected workspace {self.here}, got {active(after)}"
        windows = {w["id"]: w for w in after["windows"]}
        focused = after["focused"]
        visible = {i for i, w in windows.items() if available(w) and w["virtual-workspace"] == active(after)}
        if self.focus:
            if not self.move and coverage is not None: coverage["focus"] += 1
            if focused != self.focus or focused not in visible:
                v["follow", self.focus] = f"expected visible focus {self.focus}, got {focused}"
        elif self.here and self.here != active(before) and visible and focused not in visible:
            v["switch-focus", self.here] = f"expected focus in {visible}, got {focused}"
        if not before["enabled"] and after["enabled"] and visible:
            # Resume owes a handoff only if parking displaced the focused window.
            prior = before["raw-focused"]
            if windows.get(prior, {}).get("parking-plan"):
                if coverage is not None: coverage["resume-successor"] += 1
                if focused not in visible:
                    v["resume-focus", prior] = f"reparked {prior}: expected focus in {visible}, got {focused}"
        if self.layout:
            if coverage is not None: coverage["layout"] += 1
            i, mode = self.layout
            actual = active_tree(after).get("layout-modes", {}).get(str(i))
            if actual != mode:
                v["mode", i] = f"tile {i}: expected {mode}, got {actual}"
        if self.move and not self.focus and self.move[0] == before["focused"]:
            remaining = {w["id"] for w in before["windows"] if available(w)
                         and w["virtual-workspace"] == active(before) and w["id"] != self.move[0]}
            if remaining:
                if coverage is not None: coverage["successor"] += 1
                if focused not in remaining or focused not in visible:
                    v["successor", self.move[0]] = f"expected focus in {remaining}, got {focused}"
        if self.activate and (focused not in visible or windows[focused]["pid"] != self.activate):
            v["activation", self.activate] = f"activation did not focus app pid {self.activate}"
        if self.direct and coverage is not None:
            coverage[f"{self.direct}-{'shown' if self.among and active(before) in self.among else 'parked'}"] += 1
        if self.among and active(after) not in self.among:
            v["switch", 0] = f"expected workspace in {sorted(self.among)}, got {active(after)}"
        if self.target and focused != self.target:
            v["activation-target", self.target] = f"expected focus on most recent window {self.target}, got {focused}"
        old_classes = {p["id"]: p["floating"] for p in before["placements"]}
        classes = {p["id"]: p["floating"] for p in after["placements"]}
        for w in before["windows"]:
            i, key = w["id"], w["virtual-workspace"]
            if key is None or w["bundle-id"] not in APPS: continue
            now = windows.get(i)
            if i == self.closed:
                if now and now["live-frame"]: v["close", i] = f"window {i} still exists"
                continue
            if not now or now["pid"] != w["pid"]:
                v["lost", i] = f"lost window {i} from {key}"
                continue
            if old_classes.get(i) != classes.get(i):
                v["classification", i] = f"window {i}: floating changed from {old_classes.get(i)} to {classes.get(i)}"
            if self.move and self.move[0] == i: key = self.move[1]
            if now["virtual-workspace"] != key:
                v["assignment", i] = f"window {i}: expected {key}, got {now['virtual-workspace']}"
            if self.minimized and self.minimized[0] == i:
                if now["minimized"] != self.minimized[1] or not self.minimized[1] and not available(now):
                    v["minimize", i] = f"expected minimized={self.minimized}"
            elif available(w) and not available(now):
                v["lost", i] = f"window {i} stopped being a normal window"
        if self.opened:
            prior = {w["id"] for w in before["windows"]}
            if not any(i not in prior and classes.get(i) is False and available(w) and w["bundle-id"] == "com.apple.TextEdit"
                       and w["virtual-workspace"] == self.here for i, w in windows.items()):
                v["open", 0] = f"no new tiled document on {self.here}"
        return v


def active_tree(s):
    return next((t for t in s["trees"] if t["space"] == active(s)), {})


class Fuzzer:
    """Fail fast: once a transition fails we no longer know which windows to act on."""
    # Steps 1-11; 12 and 13 then focus and lay out when they can. Every switch here goes from workspace 1, with
    # all documents on it, to an empty one, so the first Cmd-Tab and Dock click find TextEdit's windows all parked,
    # and the second of each finds them shown.
    PREFIX = ["switch", "activate", "switch", "cmdtab", "switch", "dock", "cmdtab", "dock", "move", "recover", "resume"]

    def __init__(self, seed, dinky, host_safe=False):
        self.rng, self.seed, self.dinky = random.Random(seed), seed, dinky
        self.history, self.docs = [], 0
        self.seen, self.found = set(), {}  # violations reported last step; count per class
        self.animated = 0  # steps during which dinky was seen animating
        self.host_safe = host_safe
        self.owned = set()  # TextEdit window IDs opened under DOCS in host-safe mode
        self.recent = {}  # pid -> the window last seen focused

    def run(self, *cmd):
        self.history.append(" ".join(str(c) for c in cmd))
        try:
            return subprocess.run([str(c) for c in cmd], capture_output=True, text=True, timeout=20).returncode == 0
        except subprocess.TimeoutExpired:
            self.history.append("(no answer within 20 s)")
            return False

    def cli(self, *args):
        return self.run(self.dinky, *args)

    def ask(self, *args):
        """`dinky args` for its output, unrecorded; None when it gives no answer within 10 s."""
        try:
            return subprocess.run([self.dinky, *args], capture_output=True, text=True, timeout=10)
        except subprocess.TimeoutExpired:
            return None

    def state(self):
        """`dinky debug-state`, with the display's workspace numbers listed on it. The VM has one display. None when
        the app is gone or hung."""
        out = self.ask("debug-state")
        if out is None or out.returncode != 0: return None
        s = json.loads(out.stdout)
        if s.get("tiling") is False: return None  # waiting for Accessibility
        if len(s["displays"]) != 1:
            raise ValueError("fuzz requires one display")
        d = s["displays"][0]
        d["workspaces"] = sorted(int(k) for k in s["virtual-workspaces"]["homes"])
        if d["workspaces"] != list(range(1, len(d["workspaces"]) + 1)) or len(d["workspaces"]) < 2:
            raise ValueError("fuzz requires at least two numbered workspaces")
        return s

    def windows(self, s, where=lambda w: True):
        if not self.host_safe: return [w for w in s["windows"] if w["bundle-id"] in APPS and where(w)]
        return [w for w in s["windows"] if w["bundle-id"] == TEXTEDIT and w["id"] in self.owned and where(w)]

    def count(self, s):
        return len(self.windows(s, lambda w: w["normal"] or w["minimized"] or w["hidden"]))

    def visible(self, s):
        return self.windows(s, lambda w: available(w) and w["virtual-workspace"] == active(s))

    def adopt_docs(self, before, after):
        prior = {w["id"] for w in before["windows"] if w["bundle-id"] == TEXTEDIT}
        self.owned.update(w["id"] for w in after["windows"] if w["bundle-id"] == TEXTEDIT and w["id"] not in prior)

    def setup(self):
        if not self.host_safe: return self.setup_vm()
        if self.state() is None: return False  # guard mode before any actions
        subprocess.run(["rm", "-rf", DOCS], check=False)
        os.makedirs(DOCS, exist_ok=True)
        self.owned.clear()
        self.cli("workspace", 1)
        time.sleep(1)
        for _ in range(MIN_WINDOWS):
            if (before := self.state()) is None: return False
            self.open_doc(before)
            time.sleep(1.5)
            if (after := self.state()) is None: return False
            self.adopt_docs(before, after)
        time.sleep(1)
        return True

    def setup_vm(self):
        """No TextEdit windows (nothing restored), no Finder or Safari windows on any workspace, on workspace 1.
        False when the app is gone."""
        if self.state() is None: return False  # guard mode before any actions
        subprocess.run(["pkill", "-x", "TextEdit"])
        subprocess.run(["defaults", "write", "com.apple.TextEdit", "NSQuitAlwaysKeepsWindows", "-bool", "false"])
        subprocess.run(["defaults", "write", "com.apple.TextEdit", "ApplePersistenceIgnoreState", "-bool", "true"])
        subprocess.run(["rm", "-rf", DOCS])
        os.makedirs(DOCS)
        s = self.state()
        if s is None: return False
        for n in range(1, len(s["displays"][0]["workspaces"]) + 1):
            self.cli("workspace", n)
            time.sleep(0.5)
            if (s := self.state()) is None: return False
            for w in self.visible(s): self.cli("debug", "ax-close", w["id"])
        self.cli("workspace", 1)
        time.sleep(1)
        for _ in range(MIN_WINDOWS):
            if (s := self.state()) is None: return False
            self.open_doc(s)
            time.sleep(1.5)
        time.sleep(1)
        return True

    def ax_window(self, action, w):
        if self.host_safe:
            return self.helper(action, w["pid"], w["id"])[0]
        return self.cli("debug", action, w["id"])

    def cleanup_owned(self):
        if not self.owned: return
        s = self.state()
        if s is not None:
            by_ws = {}
            for w in s["windows"]:
                if w["id"] in self.owned and w["bundle-id"] == TEXTEDIT:
                    by_ws.setdefault(w["virtual-workspace"], []).append(w)
            for ws, ws_wins in sorted(by_ws.items(), key=lambda item: (item[0] is None, item[0] or 0)):
                if ws is not None and ws != active(s):
                    self.cli("workspace", ws)
                    time.sleep(0.5)
                for w in ws_wins:
                    self.ax_window("ax-close", w)
                    time.sleep(0.2)
            self.cli("workspace", 1)
            time.sleep(0.5)
        self.owned.clear()
        subprocess.run(["rm", "-rf", DOCS], check=False)

    def note_focus(self, s):
        w = next((w for w in s["windows"] if w["id"] == s["focused"]), None)
        if w: self.recent[w["pid"]] = w["id"]

    def helper(self, *args, record=True):
        if record:
            self.history.append("DinkyFuzzHelper " + " ".join(str(a) for a in args))
        code, output = run_helper_app(args)
        if code != 0 and record and output:
            self.history.append(f"(helper exit {code}: {output})")
        return code == 0, output

    def front(self):
        """The frontmost app's bundle id, unrecorded."""
        if self.host_safe:
            _, out = self.helper("front", record=False)
            return out.strip()
        try:
            return subprocess.run([self.tool(SWITCH, SWITCH_SOURCE), "front"], capture_output=True, text=True,
                                  timeout=10).stdout.strip()
        except subprocess.TimeoutExpired:
            return ""

    def open_doc(self, s):
        if self.count(s) >= MAX_WINDOWS: return False
        self.docs += 1
        with open(f"{DOCS}/doc-{self.docs}.txt", "w") as f: f.write(f"document {self.docs}\n")
        return self.run("open", "-a", "TextEdit", f"{DOCS}/doc-{self.docs}.txt")

    def tool(self, path, source):
        if not os.path.exists(path) or open(path + ".swift").read() != source:
            with open(path + ".swift", "w") as f: f.write(source)
            subprocess.run(["swiftc", "-O", path + ".swift", "-o", path], check=True)
        return path

    def mouse(self, s):
        if not self.host_safe: return self.mouse_vm(s)
        ws = [w for w in self.visible(s) if w["live-frame"]]
        if ws and self.rng.random() < 0.5:
            f = self.rng.choice(ws)["live-frame"]
            x, y = int(f[0] + f[2] * self.rng.uniform(0.2, 0.8)), int(f[1] + f[3] * self.rng.uniform(0.2, 0.8))
            return self.helper("mouse", x, y, self.rng.choice([1, 5, 20]))[0]
        _, out = self.helper("mouse", record=False)
        parts = out.split()
        x, y = (int(parts[0]), int(parts[1])) if len(parts) == 2 else (500, 400)
        return self.helper("mouse", x + self.rng.randint(-4, 4), y + self.rng.randint(-4, 4))[0]

    def mouse_vm(self, s):
        """Moves the pointer onto a visible window, or a few points within the current one, as a hand on a mouse does."""
        self.tool(MOUSE, MOUSE_SOURCE)
        ws = [w for w in self.visible(s) if w["live-frame"]]
        if ws and self.rng.random() < 0.5:
            f = self.rng.choice(ws)["live-frame"]
            x, y = int(f[0] + f[2] * self.rng.uniform(0.2, 0.8)), int(f[1] + f[3] * self.rng.uniform(0.2, 0.8))
            return self.run(MOUSE, x, y, self.rng.choice([1, 5, 20]))
        out = subprocess.run([MOUSE], capture_output=True, text=True).stdout.split()
        x, y = (int(out[0]), int(out[1])) if len(out) == 2 else (500, 400)
        return self.run(MOUSE, x + self.rng.randint(-4, 4), y + self.rng.randint(-4, 4))

    def direct(self, s, how, pid, at_front):
        """Activates TextEdit as a hand does, by Cmd-Tab or a Dock click. macOS only activates an app that is not
        frontmost, so when TextEdit is, Cmd-Tab to Finder first (it has no windows in fuzz runs, so nothing
        follows) and read the state again; with `at_front`, a Dock click goes to the frontmost TextEdit as is."""
        if not self.host_safe: self.tool(SWITCH, SWITCH_SOURCE)
        switch_run = (lambda *a: self.helper(*a)[0]) if self.host_safe else (lambda *a: self.run(SWITCH, *a))
        intent = Intent(here=None, activate=pid, direct=how, start=s)
        if self.front() == TEXTEDIT and not (how == "dock" and at_front):
            if not switch_run("cmdtab", "com.apple.finder"): return intent, False
            time.sleep(0.8)
            away = self.state()
            if away is None: return intent, False
            if active(away) != active(s):
                self.history.append(f"Cmd-Tab to windowless Finder moved workspace {active(s)} -> {active(away)}")
                return intent, False
            intent.start = s = away
        expected = activation_expectation(s, pid, self.recent)
        if not expected:
            self.history.append(f"{how}: no TextEdit window to activate")
            return intent, False
        intent.among, intent.target = expected
        self.history.append(f"{how} from workspace {active(s)}: expect workspace {'/'.join(map(str, sorted(intent.among)))}, "
                            f"focus {intent.target or 'any shown TextEdit window'}")
        return intent, switch_run(how, TEXTEDIT)

    def action(self, s, step, last=False):
        # Always exercise parking, activation from an empty workspace, move and disable/rescue.
        here = active(s)
        others = [n for n in s["displays"][0]["workspaces"] if n != here]
        visible = self.visible(s)
        docs = self.windows(s, lambda w: available(w) and w["bundle-id"] == "com.apple.TextEdit")
        minimized = self.windows(s, lambda w: w["minimized"] and w["virtual-workspace"])
        choices = ["switch"] * 5 + ["rapid", "rapid"]
        if not last: choices.append("recover")
        tree = active_tree(s)
        ids = {w["id"] for w in visible}
        layouts = [(int(i), mode) for i, mode in tree.get("layout-modes", {}).items() if int(i) in ids]
        targets = [(direction, i) for direction, i in tree.get("focus-targets", {}).items()
                   if tree["focused"] == s["focused"] and i in ids and i != s["focused"]]
        if visible: choices += ["move"] * 5 + ["mouse", "minimize"]
        if layouts: choices.append("layout")
        if targets: choices.append("focus")
        if minimized: choices += ["restore"] * 3
        if docs: choices += ["activate"] * 3 + ["cmdtab"] * 3 + ["dock"] * 2
        if self.count(s) < MAX_WINDOWS: choices += ["open"] * 3
        if visible and self.count(s) > MIN_WINDOWS: choices += ["close"] * 2
        prefix = self.PREFIX
        name = prefix[step - 1] if step <= len(prefix) else self.rng.choice(choices)
        if last and name == "recover": name = "switch"  # never end disabled
        if step == len(prefix) + 1 and targets: name = "focus"
        if step == len(prefix) + 2 and layouts: name = "layout"
        if not s["enabled"]: name = "resume"
        intent = Intent(here=here)
        if name in ("switch", "rapid"):
            visited = []
            for _ in range(3 if name == "rapid" else 1):
                target = self.rng.choice([n for n in [here] + others if n != intent.here])
                intent.here = target
                visited.append(target)
                if not self.cli("workspace", target): return intent, False
            # Intermediate workspaces in a rapid switch can briefly focus an app's window and change macOS's
            # main window for it before the final workspace settles (especially if the final one is empty).
            if len(visited) > 1:
                passed = set(visited[:-1])
                for w in s["windows"]:
                    if available(w) and w["virtual-workspace"] in passed: self.recent.pop(w["pid"], None)
            return intent, True
        if name == "activate":
            keys = {w["virtual-workspace"] for w in docs}
            intent.here = next(iter(keys)) if len(keys) == 1 else None
            intent.activate = docs[0]["pid"]
            return intent, self.run("open", "-a", "TextEdit")
        if name in ("cmdtab", "dock"):
            at_front = self.rng.random() < 0.25 and step > len(prefix)
            return self.direct(s, name, docs[0]["pid"], at_front)
        if name == "move":
            handoff = step == prefix.index("move") + 1 and s["focused"] in ids
            i = s["focused"] if handoff else self.rng.choice(visible)["id"]
            target = self.rng.choice(others)
            intent.move = i, target
            if not handoff and self.rng.random() < 0.5:
                intent.focus, intent.here = i, target
            return intent, self.cli("move-window-to-workspace", target, "--window-id", i, *(["--follow"] if intent.focus else []))
        if name in ("recover", "resume"):
            intent.enabled = name == "resume"
            return intent, self.cli("enable", "on" if intent.enabled else "off")
        if name == "open":
            intent.opened = True
            return intent, self.open_doc(s)
        if name == "close":
            chosen = self.rng.choice(visible)
            intent.closed = chosen["id"]
            return intent, self.ax_window("ax-close", chosen)
        if name in ("minimize", "restore"):
            down = name == "minimize"
            chosen = self.rng.choice(visible if down else minimized)
            i = chosen["id"]
            intent.minimized = i, down
            if not down:
                intent.here = None  # activation may follow a restored document
                # Unminimizing a window promotes it in macOS's window order even when another app stays frontmost.
                self.recent.pop(chosen["pid"], None)
            return intent, self.ax_window("ax-minimize" if down else "ax-unminimize", chosen)
        if name == "mouse": return intent, self.mouse(s)
        if name == "focus":
            direction, intent.focus = self.rng.choice(targets)
            return intent, self.cli("focus", direction, "--wrap-around")
        i, current = self.rng.choice(layouts)
        mode = "accordion" if current == "tiles" else "tiles"
        intent.layout = i, mode
        return intent, self.cli("layout", mode, "--window-id", i)

    def quick_launch(self, s):
        """Time both commands, conservatively bounding the switch-to-launch interval."""
        doc = next(w for w in self.visible(s) if w["bundle-id"] == "com.apple.TextEdit")
        intent = Intent(here=active(s), activate=doc["pid"])
        occupied = {w["virtual-workspace"] for w in s["windows"]}
        target = next((n for n in s["displays"][0]["workspaces"] if n not in occupied), None)
        if target is None:
            self.history.append("quick launch: no empty workspace")
            return intent, False
        start = time.monotonic_ns()
        if not self.cli("workspace", target): return intent, False
        switched = self.state()
        if not switched or active(switched) != target or self.visible(switched):
            self.history.append(f"quick launch: did not reach empty workspace {target}")
            return intent, False
        ok = self.run("open", "-a", "TextEdit")
        elapsed = time.monotonic_ns() - start
        missed = elapsed > 300_000_000
        self.history.append(f"switch through open: {elapsed / 1e6:.3f} ms" + (" (missed 300 ms)" if missed else ""))
        return intent, ok and not missed

    def shifts(self, a, b):
        """What changed between two states with nothing happening in between. A window shown or hidden late explains
        any change, and a tile still settling towards its expected frame is not a shift."""
        shown = lambda s: {w["id"] for w in s["windows"] if w["normal"] and not w["minimized"]}
        if shown(a) != shown(b): return {}
        v, sa, sb = {}, summary(a), summary(b)
        if sa["current"] != sb["current"]:
            v[("shift-space", 0)] = f"the current Space changed while idle: {sa['current']} -> {sb['current']}"
        if sa["trees"] != sb["trees"]:
            v[("shift-tree", 0)] = "a tree changed while idle"
        for id in sa["frames"].keys() & sb["frames"].keys():
            if close(sa["frames"][id], sa["expected"][id]) and not close(sa["frames"][id], sb["frames"][id]):
                v[("shift-frame", id)] = f"tiled window {id} moved while idle: {sa['frames'][id]} -> {sb['frames'][id]}"
        return v

    def report(self, step, violations, before, after):
        new = {k: m for k, m in violations.items() if k not in self.seen}
        self.seen = set(violations)
        for kind, _ in new: self.found[kind] = self.found.get(kind, 0) + 1
        if not new: return
        print(f"\n=== VIOLATION seed {self.seed} step {step}")
        for message in new.values(): print("  " + message)
        print("  last actions:\n    " + "\n    ".join(self.history[-10:]))
        print("  diff:\n    " + "\n    ".join(diff(before, after) or ["(none)"]))

    def settle(self):
        """Track one continuous trace, starting after the command, not at the prior workspace."""
        spaces = []

        def poll():
            s = self.state()
            if s is not None:
                space = active(s)
                if not spaces or spaces[-1] != space: spaces.append(space)
            return s

        stuck = self.wait_for_animations(poll)
        early = poll()
        for _ in range(6):
            time.sleep(0.25)
            idle = poll()
            if idle is None: break
        return stuck, early, idle, spaces

    def died(self, step):
        self.found["app-died"] = 1
        print(f"\n=== VIOLATION seed {self.seed} step {step}: the app is gone or not answering (debug-state failed)")
        print("  last actions:\n    " + "\n    ".join(self.history[-10:]))

    def wait_for_animations(self, poll):
        """Waits at least 0.8 s, and until dinky animates nothing, polling. The windows still animating after 3 s."""
        start, seen = time.time(), False
        while time.time() - start < 3:
            s = poll()
            animating = s["animating"] if s else []
            seen = seen or bool(animating)
            if not animating and time.time() - start >= 0.8:
                self.animated += seen
                return []
            time.sleep(0.05)
        self.animated += 1
        return animating

    def fuzz(self, steps, quick_launch=False):
        if steps < 5: raise ValueError("fuzz needs at least 5 steps")
        print(f"seed {self.seed}, {steps} steps" + (" (host-safe)" if self.host_safe else ""))
        s = self.state() if self.setup() else None
        if not s:
            if self.host_safe: self.cleanup_owned()
            self.died(0)
            return 1
        try:
            coverage = Counter(frames=0, minimum=0, focus=0, layout=0, successor=0)
            initial = check_virtual(s, coverage)
            docs = [w for w in self.visible(s) if w["bundle-id"] == "com.apple.TextEdit"]
            tree = active_tree(s)
            if "layout-modes" not in tree or "focus-targets" not in tree:
                initial["debug", 0] = "need debug-state with layout-modes and focus-targets"
            if sum(w["id"] in tree.get("windows", []) for w in docs) < MIN_WINDOWS:
                initial["layout", 0] = f"need {MIN_WINDOWS} tiled TextEdit documents"
            if not s["enabled"] or active(s) != 1:
                initial["setup", 0] = f"need {MIN_WINDOWS} visible TextEdit documents on workspace 1"
            self.report(0, initial, s, s)
            if initial: return 1
            self.note_focus(s)
            for step in range(0 if quick_launch else 1, steps + 1):
                start = len(self.history)
                intent, ok = self.quick_launch(s) if step == 0 else self.action(s, step, last=step == steps)
                print(f"{step:4} " + "; ".join(self.history[start:]), flush=True)
                stuck, early, idle, spaces = self.settle()
                if not early or not idle:
                    self.died(step)
                    return 1
                before = intent.start or s
                if self.host_safe:
                    if intent.opened: self.adopt_docs(before, idle)
                    if intent.closed: self.owned.discard(intent.closed)
                checked = intent.check(before, idle, coverage)
                checked.update(intent.check_trace(active(before), spaces))
                if not ok: checked["command", 0] = "quick launch probe failed" if step == 0 else "command failed"
                if stuck or idle["animating"]: checked["animation", 0] = "animation stuck"
                if len(spaces) >= 3: checked["loop", 0] = f"workspace loop {spaces}"
                if idle["enabled"]: checked.update(self.shifts(early, idle))
                self.report(step, checked, before, idle)
                if checked: return 1
                s = idle
                self.note_focus(s)
            return self.finish(steps, coverage)
        finally:
            if self.host_safe: self.cleanup_owned()

    def finish(self, steps, coverage):
        print("checks:", dict(coverage))
        missing = [name for name in ("focus", "layout") if not coverage[name]]
        if missing:
            print(f"seed {self.seed}: {steps} steps, missing coverage: {', '.join(missing)}")
            return 2 if steps >= 50 else 0
        print(f"seed {self.seed}: {steps} steps, no violations")
        return 0


def close(a, b, within=2):
    return len(a) == len(b) == 4 and all(abs(x - y) <= within for x, y in zip([a[0], a[1], a[0] + a[2], a[1] + a[3]], [b[0], b[1], b[0] + b[2], b[1] + b[3]]))


def overlap(a, b, by=2):
    return min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]) > by and min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]) > by


def summary(s):
    """The current Spaces, focus, trees by Space, and the live and expected frames of tiled windows on screen."""
    current = set(current_keys(s))
    live = {w["id"]: w["live-frame"] for w in s["windows"]}
    shown = [t for t in s["trees"] if t["space"] in current]
    return {"current": current_keys(s), "focused": s["focused"],
            "trees": {t["space"]: (t["mode"], t["windows"], t["fullscreen"]) for t in s["trees"] if t["windows"]},
            "frames": {i: live[i] for t in shown for i in t["windows"] if live.get(i)},
            "expected": {i: t["expected"].get(str(i), []) for t in shown for i in t["windows"]}}


def diff(a, b):
    sa, sb = summary(a), summary(b)
    lines = [f"{k}: {sa[k]} -> {sb[k]}" for k in ("current", "focused") if sa[k] != sb[k]]
    for space in sorted(sa["trees"].keys() | sb["trees"].keys()):
        if sa["trees"].get(space) != sb["trees"].get(space):
            lines.append(f"tree {space}: {sa['trees'].get(space)} -> {sb['trees'].get(space)}")
    for id in sorted(sa["frames"].keys() | sb["frames"].keys()):
        fa, fb = sa["frames"].get(id), sb["frames"].get(id)
        if fa is None or fb is None or not close(fa, fb): lines.append(f"frame {id}: {fa} -> {fb}")
    return lines


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--steps", type=int, default=150)
    parser.add_argument("--dinky", default=os.path.expanduser("~/dinky-fuzz"))
    parser.add_argument("--quick-launch", action="store_true", help="probe TextEdit activation within 300 ms")
    parser.add_argument("--host-safe", action="store_true", help="only open and close harness TextEdit docs under /tmp/dinky-fuzz")
    parser.add_argument("--probe-helper", action="store_true", help="build/launch DinkyFuzzHelper.app to check Accessibility and PostEvent access")
    parser.add_argument("--prompt", action="store_true", help="with --probe-helper, trigger macOS permission prompts")
    args = parser.parse_args()
    if args.probe_helper:
        code, out = run_helper_app(["probe", *(["--prompt"] if args.prompt else [])])
        if out: print(out)
        sys.exit(code)
    if args.steps < 1: parser.error("steps must be positive")
    sys.exit(Fuzzer(args.seed, args.dinky, host_safe=args.host_safe).fuzz(args.steps, args.quick_launch))
