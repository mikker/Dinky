#!/usr/bin/env python3
"""Fuzzes a running dinky app with random window, app and workspace actions and checks layout invariants.

Runs inside the VM guest (see `just fuzz`), next to a running `dinky app`. Each step runs one random action, waits
for dinky's animations to finish (at least 0.8 s) and reads `dinky debug-state`, waits 1.5 s more and reads it again.
An animation still running after 3 s is a violation. Invariants are checked on the second
state (what was only late is noted as "settled late"), and anything that moved between the two, with nothing
happening, is a "spontaneous shift". Native runs continue after violations. Virtual runs stop on the first
failed settled transition; the first five steps exercise switch, activation, move, disable and re-enable.
Virtual runs of 50+ steps exit 2 if directional focus or layout went untested.

    python3 fuzz.py --seed 1 --steps 150 --dinky ~/dinky-fuzz
    python3 fuzz.py --seed 1 --steps 150 --virtual     # single display, default rules and follow-app-activation
    python3 fuzz.py --seed 1 --steps 150 --switching   # quits, closes, activations and Space switches dominate

Two changes from the first post-command poll through idle count as a loop. With --virtual --quick-launch,
first switch to an empty workspace and launch TextEdit within 300 ms, before the normal seeded steps.
"""
from collections import Counter
from dataclasses import dataclass
import argparse, json, os, random, subprocess, sys, time

APPS = {"com.apple.TextEdit", "com.apple.finder", "com.apple.Safari"}
MIN_WINDOWS, MAX_WINDOWS = 3, 8
DOCS = "/tmp/dinky-fuzz"
KEYS = os.path.expanduser("~/dinky-fuzz-keys")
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
# drag <x1> <y1> <x2> <y2>: press, drag in steps and release, as a hand moving a window by its title bar.
DRAG = os.path.expanduser("~/dinky-fuzz-drag")
DRAG_SOURCE = """
import CoreGraphics
import Foundation
let a = CommandLine.arguments.dropFirst().compactMap { Double($0) }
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
"""
# Control-Arrow with the secondary-fn flag, as Mission Control expects, <count> times. The fuzzer posts it in
# dinky's `service` mode, which does not bind ctrl-left/right, so the switch is the native one.
KEYS_SOURCE = """
import CoreGraphics
import Foundation
let key: CGKeyCode = CommandLine.arguments[1] == "left" ? 123 : 124
for _ in 0..<(Int(CommandLine.arguments[2]) ?? 1) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
        event.flags = [.maskControl, .maskSecondaryFn]
        event.post(tap: .cghidEventTap)
        usleep(50_000)
    }
}
"""


class Fuzzer:
    virtual = False

    def __init__(self, seed, dinky, switching=False):
        self.rng, self.seed, self.dinky = random.Random(seed), seed, dinky
        self.switching = switching
        self.history, self.docs = [], 0
        self.seen, self.found = set(), {}  # violations reported last step; count per class
        self.landing, self.landings = None, []  # a step's trip to an empty workspace; all of them
        self.animated = 0  # steps during which dinky was seen animating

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
        """`dinky debug-state`, with each display's workspaces (their Spaces, by number) listed on it. The VM has one
        display, so a workspace's place in that list plus one is its number. None when the app is gone or hung."""
        out = self.ask("debug-state")
        if out is None or out.returncode != 0: return None
        s = json.loads(out.stdout)
        if bool(s.get("virtual-mode")) != self.virtual:
            raise ValueError(f"seed {self.seed}: expected virtual-mode={self.virtual}; refusing to run")
        if self.virtual:
            if len(s["displays"]) != 1:
                raise ValueError("virtual fuzz requires one display")
            d = s["displays"][0]
            d["workspaces"] = sorted(int(k) for k in s["virtual-workspaces"]["homes"])
            if d["workspaces"] != list(range(1, len(d["workspaces"]) + 1)) or len(d["workspaces"]) < 2:
                raise ValueError("virtual fuzz requires at least two numbered workspaces")
            return s
        numbered = sorted(s["workspaces"].items(), key=lambda item: int(item[0]))
        for d in s["displays"]: d["workspaces"] = [space for _, space in numbered if space in d["spaces"]]
        return s

    def windows(self, s, where=lambda w: True):
        return [w for w in s["windows"] if w["bundle-id"] in APPS and where(w)]

    def count(self, s):
        return len(self.windows(s, lambda w: w["normal"] or w["minimized"] or w["hidden"]))

    def visible(self, s):
        return self.windows(s, lambda w: w["normal"] and w["live-space"] == s["displays"][0]["current-space"])

    # Actions. Each returns False when it does not apply now, and another is drawn.

    def open_doc(self, s):
        if self.count(s) >= MAX_WINDOWS: return False
        self.docs += 1
        with open(f"{DOCS}/doc-{self.docs}.txt", "w") as f: f.write(f"document {self.docs}\n")
        return self.run("open", "-a", "TextEdit", f"{DOCS}/doc-{self.docs}.txt")

    def reopen_doc(self, s):  # brings an open document forward, or opens a closed one again
        if not self.docs or self.count(s) >= MAX_WINDOWS: return False
        return self.run("open", "-a", "TextEdit", f"{DOCS}/doc-{self.rng.randint(1, self.docs)}.txt")

    def open_finder(self, s):
        if self.count(s) >= MAX_WINDOWS: return False
        return self.run("open", os.path.expanduser(self.rng.choice(["~", "~/Documents", "~/Downloads", "/Applications"])))

    def open_safari(self, s):
        return self.count(s) < MAX_WINDOWS and self.run("open", "-a", "Safari")

    def close(self, s):
        ws = self.visible(s)
        return self.count(s) > MIN_WINDOWS and bool(ws) and self.cli("debug", "ax-close", self.rng.choice(ws)["id"])

    def quit(self, s):  # TextEdit or Safari, as Cmd-Q would
        apps = sorted({w["app"] for w in self.windows(s) if w["app"] != "Finder"})
        return bool(apps) and self.run("pkill", "-x", self.rng.choice(apps))

    def minimize(self, s):
        ws = self.visible(s)
        return bool(ws) and self.cli("debug", "ax-minimize", self.rng.choice(ws)["id"])

    def unminimize(self, s):
        ws = self.windows(s, lambda w: w["minimized"])
        return bool(ws) and self.cli("debug", "ax-unminimize", self.rng.choice(ws)["id"])

    def hide(self, s):
        pids = sorted({w["pid"] for w in self.visible(s) if not w["hidden"]})
        if not pids: return False
        return self.cli("debug", "hide-app", self.rng.choice(pids))

    def unhide(self, s):
        pids = sorted({w["pid"] for w in self.windows(s, lambda w: w["hidden"])})
        if not pids: return False
        return self.cli("debug", "unhide-app", self.rng.choice(pids))

    def activate(self, s):  # the Cmd-Tab path: activate an app that has windows somewhere
        apps = sorted({w["app"] for w in self.windows(s, lambda w: w["normal"] or w["hidden"])})
        if not apps: return False
        return self.run("open", "-a", self.rng.choice(apps))

    def workspace(self, s):
        n = len(s["displays"][0]["workspaces"])
        return self.cli(*self.rng.choice([["workspace", self.rng.randint(1, n)], ["workspace", "next"],
                                          ["workspace", "prev"], ["workspace-back-and-forth"]]))

    def move_to_workspace(self, s):
        n = len(s["displays"][0]["workspaces"])
        return self.cli("move-window-to-workspace", self.rng.randint(1, n), *(["--follow"] if self.rng.random() < 0.4 else []))

    def native_switch(self, s, direction=None, times=1):
        self.tool(KEYS, KEYS_SOURCE)
        self.cli("mode", "service")
        ok = self.run(KEYS, direction or self.rng.choice(["left", "right"]), times)
        time.sleep(0.6 * times)  # each keystroke plays the slide
        self.cli("mode", "main")
        return ok

    def tool(self, path, source):
        if not os.path.exists(path) or open(path + ".swift").read() != source:
            with open(path + ".swift", "w") as f: f.write(source)
            subprocess.run(["swiftc", "-O", path + ".swift", "-o", path], check=True)
        return path

    def mouse(self, s):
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

    def native_fullscreen(self, s):
        """Toggles native full screen on a visible window with ctrl-cmd-f, giving it its own Space, or back."""
        ws = self.visible(s)
        if not ws: return False
        w = self.rng.choice(ws)
        self.run("open", "-a", w["app"])
        time.sleep(0.5)
        self.history.append(f"ctrl-cmd-f on {w['id']} ({w['app']})")
        ok = subprocess.run(["osascript", "-e", 'tell application "System Events" to keystroke "f" using {control down, command down}'],
                            capture_output=True, text=True).returncode == 0
        time.sleep(1.5)  # the full-screen slide
        return ok

    def go_empty(self, s):
        """To an empty workspace, by dinky or by the native keystroke, sometimes then activating an app from there."""
        d = s["displays"][0]
        occupied = {w["live-space"] for w in s["windows"] if w["normal"] and not w["minimized"]}
        empty = [i for i, sp in enumerate(d["workspaces"]) if sp not in occupied and sp != d["current-space"]]
        if not empty or d["current-space"] not in d["workspaces"]: return False
        i, here = self.rng.choice(empty), d["workspaces"].index(d["current-space"])
        how = self.rng.choice(["dinky", "native"])
        if how == "dinky": self.cli("workspace", i + 1)
        else: self.native_switch(s, "right" if i > here else "left", abs(i - here))
        if self.rng.random() < 0.4:  # 0.5 or 1.5 s later: past the arrival activation, so this one is followed
            delay = self.rng.choice([0.5, 1.5])
            time.sleep(delay)
            how += f" + activate after {delay} s"
            self.activate(s)
        self.landing = (how, i + 1, d["workspaces"][i])
        return True

    def twin(self, s):
        """A window shown at exactly the frame of another tile of its app, as Ghostty opens every new window."""
        pairs = [(a, b) for a in self.visible(s) for b in self.visible(s) if a["id"] != b["id"] and a["pid"] == b["pid"]]
        if not pairs: return False
        tile, twin = self.rng.choice(pairs)
        self.cli("debug", "ax-minimize", twin["id"])
        time.sleep(1)
        now = self.state()
        if now is None: return True  # the step goes on, and the state after it reports the app gone
        frame = next((w["live-frame"] for w in now["windows"] if w["id"] == tile["id"]), None)
        if frame: self.cli("debug", "ax-frame", twin["id"], *[int(v) for v in frame])
        return self.cli("debug", "ax-unminimize", twin["id"])

    def command(self, s):
        d = self.rng.choice(["left", "right", "up", "down"])
        return self.cli(*self.rng.choice([
            ["focus", d], ["focus", d, "--wrap-around"], ["move", d], ["join-with", d], ["layout", "accordion"],
            ["layout", "tiles"], ["layout", "floating", "tiling"], ["fullscreen"], ["balance-sizes"],
            ["resize", "smart", self.rng.choice(["+50", "-50", "+120", "-120"])], ["flatten-workspace-tree"], ["retile"],
        ]))

    def burst(self, s):
        """Several commands back to back, each landing while the last one's animation is still under way,
        as when flipping between windows: animations retarget, and final writes race steps."""
        cmds = [["focus", "left"], ["focus", "right"], ["layout", "accordion"], ["layout", "tiles"], ["move", "left"],
                ["move", "right"], ["resize", "smart", "+80"], ["resize", "smart", "-80"]]
        for _ in range(self.rng.randint(3, 8)):
            self.cli(*self.rng.choice(cmds))
            time.sleep(self.rng.choice([0, 0.02, 0.05]))
        return True

    def drag(self, s):
        """Drags a TextEdit window by its title bar onto another tile, or a little way and back to its own."""
        self.tool(DRAG, DRAG_SOURCE)
        ws = [w for w in self.visible(s) if w["live-frame"] and w["app"] == "TextEdit"]
        others = [w for w in self.visible(s) if w["live-frame"]]
        if not ws or len(others) < 2: return False
        f = self.rng.choice(ws)["live-frame"]
        x, y = f[0] + f[2] / 2, f[1] + 12
        if self.rng.random() < 0.7:
            t = self.rng.choice([w for w in others if w["live-frame"] != f])["live-frame"]
            tx, ty = t[0] + t[2] / 2, t[1] + t[3] / 2
        else:
            tx, ty = x + self.rng.randint(-60, 60), y + self.rng.randint(20, 80)
        return self.run(DRAG, int(x), int(y), int(tx), int(ty))

    def idle(self, s):
        self.history.append("idle 2s")
        time.sleep(2)
        return True

    ACTIONS = [  # (weight, action); TextEdit documents and moves dominate, so one app often spans two Spaces
        (6, open_doc), (4, reopen_doc), (2, open_finder), (1, open_safari), (4, close), (1, quit), (2, minimize),
        (2, unminimize), (1, hide), (2, unhide), (4, activate), (5, workspace), (7, move_to_workspace),
        (2, native_switch), (5, go_empty), (3, twin), (10, command), (2, idle), (5, burst), (3, drag),
    ]
    SWITCHING_ACTIONS = [  # apps come and go and focus falls back, on and across Spaces, with a hand on the mouse
        (5, open_doc), (3, reopen_doc), (2, open_finder), (3, open_safari), (8, close), (5, quit), (2, minimize),
        (2, unminimize), (3, hide), (3, unhide), (8, activate), (5, workspace), (6, move_to_workspace),
        (3, native_switch), (5, go_empty), (2, command), (1, idle), (8, mouse), (2, native_fullscreen), (2, burst),
    ]
    # Actions after which the display should still be on the same Space.
    STAYS = {close, quit, minimize, unminimize, hide, twin, command, idle, burst, drag}

    # Invariants

    def check(self, s):
        """Violations in one state, as {(class, subject): message}. Frames are checked for the fuzzed apps only:
        Terminal, left open in the VM, snaps to its character grid below the requested size."""
        v, owner = {}, {}
        current = {d["current-space"] for d in s["displays"]}
        numbered = {sp for d in s["displays"] for sp in d["workspaces"]}
        windows = {w["id"]: w for w in s["windows"]}
        placements = {p["id"]: p for p in s["placements"]}
        minimums = {int(k) for k in s["minimum-sizes"]}
        for t in s["trees"]:
            for id in t["windows"]:
                if id in owner: v[("c-two-trees", id)] = f"window {id} is in the trees of Spaces {owner[id]} and {t['space']}"
                owner[id], w, expected = t["space"], windows.get(id), t["expected"][str(id)]
                if not w or not w["live-frame"]:
                    v[("c-gone", id)] = f"window {id} is in the tree of Space {t['space']} but does not exist"
                elif w["live-space"] != t["space"]:
                    v[("c-wrong-space", id)] = f"window {id} ({w['app']}) is in the tree of Space {t['space']} but on {w['live-space']}"
                elif t["space"] in current and id not in minimums and w["bundle-id"] in APPS and not close(w["live-frame"], expected):
                    v[("a-frame", id)] = f"window {id} ({w['app']}) is at {w['live-frame']}, expected {expected}"
            if t["space"] not in current: continue
            ids = [i for i in t["windows"] if windows.get(i, {}).get("live-frame") and i not in minimums]
            for i, a in enumerate(ids):
                for b in ids[i + 1:]:
                    if not overlap(t["expected"][str(a)], t["expected"][str(b)]) and overlap(windows[a]["live-frame"], windows[b]["live-frame"]):
                        v[("b-overlap", (a, b))] = f"tiles {a} and {b} overlap on Space {t['space']}"
        for w in s["windows"]:
            p = placements.get(w["id"])
            if w["normal"] and not w["minimized"] and w["live-space"] in current & numbered and \
                    (not p or not p["floating"] and p["space"] != w["live-space"]):
                v[("d-untracked", w["id"])] = f"window {w['id']} ({w['app']}) is shown on Space {w['live-space']} but placed {p}"
        p = placements.get(s["focused"])
        if p and not p["floating"] and p["space"] and p["space"] not in current:
            v[("e-focus-hidden", s["focused"])] = f"focused window {s['focused']} is tiled on hidden Space {p['space']}"
        area = s["displays"][0]["visible-area"]
        for id, size in s["minimum-sizes"].items():
            # A window that cannot shrink below nearly the whole display is a lagging readback, not a minimum.
            if size[0] > 0.85 * area[2] or size[1] > 0.85 * area[3]:
                v[("j-minimum", int(id))] = f"window {id} has minimum size {size}, nearly the display ({area[2]}x{area[3]})"
        if s["dragging"]:
            v[("k-dragging", s["dragging"])] = f"dinky still thinks window {s['dragging']} is being dragged"
        out = self.ask("list-workspaces", "--focused")
        out = out.stdout.strip() if out else ""  # hung: the next state() reports the app gone
        d = s["displays"][0]
        if out.isdigit() and d["workspaces"][int(out) - 1] != d["current-space"]:
            v[("f-focused-workspace", 0)] = f"list-workspaces --focused says {out}, the display is on Space {d['current-space']}"
        return v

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

    # The run

    def report(self, step, violations, before, after):
        new = {k: m for k, m in violations.items() if k not in self.seen}
        self.seen = set(violations)
        for kind, _ in new: self.found[kind] = self.found.get(kind, 0) + 1
        if not new: return
        print(f"\n=== VIOLATION seed {self.seed} step {step}")
        for message in new.values(): print("  " + message)
        print("  last actions:\n    " + "\n    ".join(self.history[-10:]))
        print("  diff:\n    " + "\n    ".join(diff(before, after) or ["(none)"]))

    def setup(self):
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

    def settle(self):
        """Track one continuous trace, starting after the command, not at the prior workspace."""
        spaces = []

        def poll():
            s = self.state()
            if s is not None:
                space = active(s) if self.virtual else s["displays"][0]["current-space"]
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

    def fuzz(self, steps):
        s = self.state() if self.setup() else None
        if s is None:
            self.died(0)
            return 1
        weights, actions = zip(*(self.SWITCHING_ACTIONS if self.switching else self.ACTIONS))
        for step in range(1, steps + 1):
            start = len(self.history)
            action = self.rng.choices(actions, weights)[0]
            while not action(self, s):
                start, action = len(self.history), self.rng.choices(actions, weights)[0]
            print(f"{step:4} " + "; ".join(self.history[start:]), flush=True)
            stuck, after, idle, spaces = self.settle()
            if after is None or idle is None:
                self.died(step)
                break
            checked = self.check(idle)
            late = self.check(after).keys() - checked.keys()
            if late: print("       settled late: " + ", ".join(f"{k} {i}" for k, i in sorted(late, key=str)))
            checked.update(self.shifts(after, idle))
            if stuck: checked[("i-animating", 0)] = f"windows {stuck} were still animating 3 s after the action"
            if len(spaces) >= 3:
                checked[("h-loop", 0)] = f"the display kept changing Space after the action: {' -> '.join(map(str, spaces))}"
            if action in self.STAYS and after["displays"][0]["current-space"] != s["displays"][0]["current-space"]:
                checked[("g-bounce", action.__name__)] = f"{action.__name__} moved the display to Space {after['displays'][0]['current-space']}"
            if self.landing: self.note_landing(idle)
            self.report(step, checked, s, idle)
            s = idle
        for how in sorted({l[0] for l in self.landings}):
            ls = [l for l in self.landings if l[0] == how]
            print(f"empty workspace by {how}: {len(ls)}, stayed {sum(w == f'workspace {n}' for _, n, w in ls)}")
        print(f"animations seen in {self.animated} of {step} steps")
        print(f"\nseed {self.seed}: {step} steps, " + (", ".join(f"{k} x{n}" for k, n in sorted(self.found.items())) or "no violations"))
        return 1 if self.found else 0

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

    def note_landing(self, s):
        how, n, space = self.landing
        d, self.landing = s["displays"][0], None
        where = f"workspace {d['workspaces'].index(d['current-space']) + 1}" if d["current-space"] in d["workspaces"] else "a full-screen Space"
        self.landings.append((how, n, where))
        print(f"       empty workspace {n} by {how}: " + ("stayed" if d["current-space"] == space else f"now on {where}"))


def current_keys(s):
    if s.get("virtual-mode"): return s["virtual-workspaces"]["visible"]
    return [d["current-space"] for d in s["displays"]]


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


class VirtualFuzzer(Fuzzer):
    """Fail fast: once a transition fails we no longer know which windows to act on."""
    virtual = True

    def visible(self, s):
        return self.windows(s, lambda w: available(w) and w["virtual-workspace"] == active(s))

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
        if docs: choices += ["activate"] * 3
        if self.count(s) < MAX_WINDOWS: choices += ["open"] * 3
        if visible and self.count(s) > MIN_WINDOWS: choices += ["close"] * 2
        prefix = ["switch", "activate", "move", "recover", "resume"]
        name = prefix[step - 1] if step <= len(prefix) else self.rng.choice(choices)
        if step == 6 and targets: name = "focus"
        if step == 7 and layouts: name = "layout"
        if not s["enabled"]: name = "resume"
        intent = Intent(here=here)
        if name in ("switch", "rapid"):
            for _ in range(3 if name == "rapid" else 1):
                target = self.rng.choice([n for n in [here] + others if n != intent.here])
                intent.here = target
                if not self.cli("workspace", target): return intent, False
            return intent, True
        if name == "activate":
            keys = {w["virtual-workspace"] for w in docs}
            intent.here = next(iter(keys)) if len(keys) == 1 else None
            intent.activate = docs[0]["pid"]
            return intent, self.run("open", "-a", "TextEdit")
        if name == "move":
            handoff = step == 3 and s["focused"] in ids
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
            intent.closed = self.rng.choice(visible)["id"]
            return intent, self.cli("debug", "ax-close", intent.closed)
        if name in ("minimize", "restore"):
            down = name == "minimize"
            i = self.rng.choice(visible if down else minimized)["id"]
            intent.minimized = i, down
            if not down: intent.here = None  # activation may follow a restored document
            return intent, self.cli("debug", "ax-minimize" if down else "ax-unminimize", i)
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

    def fuzz(self, steps, quick_launch=False):
        if steps < 5: raise ValueError("virtual fuzz needs at least 5 steps")
        print(f"virtual seed {self.seed}, {steps} steps")
        s = self.state() if self.setup() else None
        if not s:
            self.died(0)
            return 1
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
        for step in range(0 if quick_launch else 1, steps + 1):
            start = len(self.history)
            intent, ok = self.quick_launch(s) if step == 0 else self.action(s, step, last=step == steps)
            print(f"{step:4} " + "; ".join(self.history[start:]), flush=True)
            stuck, early, idle, spaces = self.settle()
            if not early or not idle:
                self.died(step)
                return 1
            checked = intent.check(s, idle, coverage)
            if not ok: checked["command", 0] = "quick launch probe failed" if step == 0 else "command failed"
            if stuck or idle["animating"]: checked["animation", 0] = "animation stuck"
            if len(spaces) >= 3: checked["loop", 0] = f"workspace loop {spaces}"
            if idle["enabled"]: checked.update(self.shifts(early, idle))
            self.report(step, checked, s, idle)
            if checked: return 1
            s = idle
        return self.finish(steps, coverage)

    def finish(self, steps, coverage):
        print("checks:", dict(coverage))
        missing = [name for name in ("focus", "layout") if not coverage[name]]
        if missing:
            print(f"virtual seed {self.seed}: {steps} steps, missing coverage: {', '.join(missing)}")
            return 2 if steps >= 50 else 0
        print(f"virtual seed {self.seed}: {steps} steps, no violations")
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
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--virtual", action="store_true")
    modes.add_argument("--switching", action="store_true", help="quits, closes, activations and Space switches dominate")
    parser.add_argument("--quick-launch", action="store_true", help="probe TextEdit activation within 300 ms (--virtual only)")
    args = parser.parse_args()
    if args.quick_launch and not args.virtual: parser.error("--quick-launch requires --virtual")
    if args.steps < 1: parser.error("steps must be positive")
    if args.virtual: sys.exit(VirtualFuzzer(args.seed, args.dinky).fuzz(args.steps, args.quick_launch))
    sys.exit(Fuzzer(args.seed, args.dinky, args.switching).fuzz(args.steps))
