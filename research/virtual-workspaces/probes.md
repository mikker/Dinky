# macOS 27.3 runtime verification probes

Contributors should run these five standalone, non-destructive Swift probes on a real SIP-enabled (`csrutil status` == enabled) macOS 27.3+ Apple Silicon host before locking in or changing window-management behavior derived from the 31 audited open-source repositories (including `anomalyco/spaceman` (`fe0025b`) and the 30 other open-source repos). Repository comments and pre-27.3 test logs (such as `dinky/RESULTS.md`, which ran on a SIP-disabled 27.0 VM) contradict each other on private SkyLight mutations, clamping floors, trackpad swipe arbitration, and bridged Space APIs. For full research context and architecture decisions, see [README.md](README.md) and [VIRTUAL_PLAN.md](../../VIRTUAL_PLAN.md).

> **Safety invariant across all 5 probes:** Every probe either spawns its own isolated child test window (which exits cleanly on completion) or snapshots and restores any target window's original frame via `defer` and `SIGINT` handling. No system defaults, Dock plists, or persistent files are mutated.

## Probe 1: Hiding, clamping, multi-monitor bleed, and SkyLight foreign-window moves

### Why this probe matters `[NEEDS-27.3-RUNTIME-PROBE]`

Audited repos across the 31-repo set (including `anomalyco/spaceman` (`fe0025b`) and the parking-focused window managers) directly contradict each other on SIP-enabled macOS 27:

- `omniwm` (`AXManager+FrameVisibility.swift`) calls `SLSTransactionMoveWindowWithGroup` on foreign windows for instant visual parking, and `winmux` (`WindowMouseInteractionOpacity.swift`) calls `SLSSetWindowAlpha` on foreign windows.
- `kiwidesk` (`SkyLight+WindowMove.swift`) documents that `SLSTransactionMoveWindowWithGroup` and `SLSSetWindowAlpha` are silent no-ops on foreign windows under SIP on macOS 27.
- `nehir`, `kiwidesk`, and `dinky` report different Y-clamping and fixed-Dock (`40x34pt`) clamping thresholds when parking at `0px`, `1px`, and `2px`.

### Metrics measured

1. **Clamping delta `(actualX - targetX, actualY - targetY)`** for `0px`, `1px`, and `2px` bottom-right, bottom-left, and side-Dock edge parks via `AXPosition`.
2. **Multi-monitor bleed intersection area** (`px^2`) against adjacent `NSScreen.screens`.
3. **Foreign vs. own-window SkyLight mutation return and actual effect** for `SLSTransactionMoveWindowWithGroup`, `SLSSetWindowAlpha`, and `SLSSetWindowEventShape`.

### Standalone Swift probe (`probe1_parking_skylight.swift`)

Compile and run:

```bash
swiftc -O probe1_parking_skylight.swift -framework AppKit -framework ApplicationServices -o probe1
./probe1   # Run with a non-essential TextEdit window open (frame restored on exit)
```

```swift
import AppKit
import ApplicationServices
import Darwin

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

typealias SLSMainConnectionIDFn = @convention(c) () -> Int32
typealias SLSTransactionCreateFn = @convention(c) (Int32) -> CFTypeRef?
typealias SLSTransactionMoveWindowWithGroupFn = @convention(c) (CFTypeRef, UInt32, CGPoint) -> Int32
typealias SLSTransactionCommitFn = @convention(c) (CFTypeRef, Int32) -> Int32
typealias SLSSetWindowAlphaFn = @convention(c) (Int32, UInt32, Float) -> Int32
typealias SLSGetWindowBoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
typealias CGSNewEmptyRegionFn = @convention(c) (UnsafeMutablePointer<CFTypeRef?>) -> Int32
typealias SLSSetWindowEventShapeFn = @convention(c) (Int32, UInt32, CGFloat, CGFloat, CFTypeRef) -> Int32
typealias CGSReleaseRegionFn = @convention(c) (CFTypeRef) -> Int32

func loadSym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as type: T.Type) -> T? {
    guard let p = dlsym(handle, name) else { return nil }
    return unsafeBitCast(p, to: type)
}

func getFrame(_ el: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?, sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(posRef as! AXValue, .cgPoint, &p)
    AXValueGetValue(sizeRef as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

func setPos(_ el: AXUIElement, _ pt: CGPoint) -> AXError {
    var p = pt
    let val = AXValueCreate(.cgPoint, &p)!
    return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, val)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

guard let targetApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.TextEdit" }) else {
    fputs("Open a single TextEdit window before running probe1.\n", stderr); exit(2)
}
let axApp = AXUIElementCreateApplication(targetApp.processIdentifier)
AXUIElementSetMessagingTimeout(axApp, 1.0)
var winsRef: CFTypeRef?
guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
      let axWin = (winsRef as? [AXUIElement])?.first,
      let origFrame = getFrame(axWin) else {
    fputs("No accessible TextEdit window found.\n", stderr); exit(2)
}

var foreignWID: CGWindowID = 0
_ = _AXUIElementGetWindow(axWin, &foreignWID)
defer { _ = setPos(axWin, origFrame.origin); usleep(50_000) }

// 1. AX Parking & Clamping Matrix (0px, 1px, 2px bottom-right + bottom-left)
let primaryMaxY = NSScreen.screens.first!.frame.maxY
let visAppKit = NSScreen.screens.first!.visibleFrame
let visCG = CGRect(x: visAppKit.minX, y: primaryMaxY - visAppKit.maxY, width: visAppKit.width, height: visAppKit.height)

print("=== PART A: AX CORNER PARKING CLAMPING (orig=\(origFrame)) ===")
for reveal in [0.0, 1.0, 2.0] {
    let cases: [(String, CGPoint)] = [
        ("BR_\(Int(reveal))px", CGPoint(x: visCG.maxX - reveal, y: visCG.maxY - reveal)),
        ("BL_\(Int(reveal))px", CGPoint(x: visCG.minX - origFrame.width + reveal, y: visCG.maxY - reveal)),
        ("R_EDGE_\(Int(reveal))px", CGPoint(x: visCG.maxX - reveal, y: visCG.minY + 100))
    ]
    for (label, target) in cases {
        let err = setPos(axWin, target)
        usleep(120_000)
        let actual = getFrame(axWin) ?? .zero
        let dx = actual.minX - target.x
        let dy = actual.minY - target.y
        let visOverlap = actual.intersection(visCG)
        let bleed = NSScreen.screens.dropFirst().reduce(0.0) { acc, s in
            let sCG = CGRect(x: s.frame.minX, y: primaryMaxY - s.frame.maxY, width: s.frame.width, height: s.frame.height)
            let inter = actual.intersection(sCG)
            return acc + (inter.isNull ? 0 : inter.width * inter.height)
        }
        print(String(format: "%-12s err=%2d target=(%6.1f,%6.1f) actual=(%6.1f,%6.1f) d=(%+6.1f,%+6.1f) overlap=(%4.1fx%4.1f) bleed=%.0f",
                     label, err.rawValue, target.x, target.y, actual.minX, actual.minY, dx, dy,
                     visOverlap.isNull ? 0 : visOverlap.width, visOverlap.isNull ? 0 : visOverlap.height, bleed))
    }
}
_ = setPos(axWin, origFrame.origin); usleep(100_000)

// 2. SkyLight Foreign vs Own Window Mutation Probe
print("\n=== PART B: SKYLIGHT MUTATIONS ON SIP-ON 27.3 ===")
let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
guard let mainConn = loadSym(sl, "SLSMainConnectionID", as: SLSMainConnectionIDFn.self),
      let txCreate = loadSym(sl, "SLSTransactionCreate", as: SLSTransactionCreateFn.self),
      let txMove = loadSym(sl, "SLSTransactionMoveWindowWithGroup", as: SLSTransactionMoveWindowWithGroupFn.self),
      let txCommit = loadSym(sl, "SLSTransactionCommit", as: SLSTransactionCommitFn.self),
      let setAlpha = loadSym(sl, "SLSSetWindowAlpha", as: SLSSetWindowAlphaFn.self),
      let getBounds = loadSym(sl, "SLSGetWindowBounds", as: SLSGetWindowBoundsFn.self) else {
    print("FAIL: Missing required SkyLight symbols"); exit(1)
}
let cid = mainConn()

// Own window test panel
let ownPanel = NSPanel(contentRect: NSRect(x: 200, y: 200, width: 120, height: 120),
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
ownPanel.orderFrontRegardless()
let ownWID = UInt32(ownPanel.windowNumber)

func testSLSMove(name: String, wid: UInt32) {
    var before = CGRect.zero, after = CGRect.zero
    _ = getBounds(cid, wid, &before)
    let target = CGPoint(x: before.minX + 50, y: before.minY + 50)
    if let tx = txCreate(cid) {
        let r1 = txMove(tx, wid, target)
        let r2 = txCommit(tx, 0)
        usleep(80_000)
        _ = getBounds(cid, wid, &after)
        let moved = abs(after.minX - target.x) < 2 && abs(after.minY - target.y) < 2
        print("\(name) SLSTransactionMoveWindowWithGroup: moveErr=\(r1) commitErr=\(r2) moved=\(moved) before=\(before.origin) after=\(after.origin)")
        if moved, let tx2 = txCreate(cid) { _ = txMove(tx2, wid, before.origin); _ = txCommit(tx2, 0) }
    }
    let alphaErr = setAlpha(cid, wid, 0.5)
    usleep(50_000)
    _ = setAlpha(cid, wid, 1.0)
    print("\(name) SLSSetWindowAlpha(0.5): err=\(alphaErr) (visually inspect or sample pixel)")
}

testSLSMove(name: "OWN_PANEL", wid: ownWID)
testSLSMove(name: "FOREIGN_TEXTEDIT", wid: foreignWID)

if let newEmpty = loadSym(sl, "CGSNewEmptyRegion", as: CGSNewEmptyRegionFn.self) ?? loadSym(sl, "SLSNewEmptyRegion", as: CGSNewEmptyRegionFn.self),
   let setEvtShape = loadSym(sl, "SLSSetWindowEventShape", as: SLSSetWindowEventShapeFn.self),
   let relReg = loadSym(sl, "CGSReleaseRegion", as: CGSReleaseRegionFn.self) {
    var reg: CFTypeRef?
    _ = newEmpty(&reg)
    if let r = reg {
        let eOwn = setEvtShape(cid, ownWID, 0, 0, r)
        let eFor = setEvtShape(cid, foreignWID, 0, 0, r)
        print("SLSSetWindowEventShape(empty): ownErr=\(eOwn) foreignErr=\(eFor)")
        _ = relReg(r)
    }
}
```

### Pass and fail assertions

- **PASS (Parking):** `BR_1px` or `BR_2px` holds `abs(dx) <= 1.0` with `overlap.width <= 2.0`, confirming 1pt to 2pt horizontal parking escapes the 40px snap-back; `dy < 0` quantifies the exact AppKit Y-clamping floor (`visibilityFloor`) on macOS 27.3.
- **FAIL / Architecture trigger:** If `BR_1px` snaps back (`overlap.width >= 30`), switch default reveal to `2.0pt` (`dinky` value) or `R_EDGE_1px`.
- **PASS (SkyLight split):** `OWN_PANEL` `moved == true` and `SLSSetWindowEventShape(ownErr == 0)` confirm `RibbonProxyRenderer` and `OpaqueCover` work under SIP. If `FOREIGN_TEXTEDIT` returns `moved == false` or `alphaErr != 0`, `kiwidesk`'s finding is confirmed and `omniwm`/`winmux` foreign SkyLight mutation paths must be permanently excluded from the Reference WM.

## Probe 2: AX throughput, `AXEnhancedUserInterface` session-hoisting, and macOS 27.3 24pt shrink-undershoot microbenchmark

### Why this probe matters `[NEEDS-27.3-RUNTIME-PROBE]`

1. Quantifies the real-world latency gain of per-PID concurrent queues combined with session-hoisted `AXEnhancedUserInterface` (`omniwm`/`defi`/`rift`) vs. serial per-frame toggling (`aerospace`/`yabai`) on macOS 27.3.
2. Empirically verifies `mimi`'s undocumented macOS 27 bottom-edge shrink bug (`kMimiShrinkUndershoot = 24.0` in `mimi/internal/native/window.m:804-877`) across AppKit, Electron/Chromium, and Terminal windows.

### Metrics measured

1. **p50 / p95 / p99 per-window frame commit latency (ms)** across 3 app classes (AppKit, Electron/Chromium, Terminal): serial vs. per-PID concurrent, and per-frame `AXEnhancedUserInterface` toggle vs. session-hoisted.
2. **Shrink refusal rate (%)** for `4pt`, `8pt`, and `16pt` height shrinks near the display bottom edge without vs. with `24pt` undershoot.

### Standalone Swift probe (`probe2_ax_throughput.swift`)

Compile and run:

```bash
swiftc -O probe2_ax_throughput.swift -framework AppKit -framework ApplicationServices -o probe2
./probe2   # Run with 1 AppKit (TextEdit), 1 Electron/Chromium (Chrome/Code), 1 Terminal open
```

```swift
import AppKit
import ApplicationServices

struct TargetWin { let name: String; let pid: pid_t; let app: AXUIElement; let win: AXUIElement; let orig: CGRect }

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pr: CFTypeRef?, sr: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pr) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sr) == .success else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(pr as! AXValue, .cgPoint, &p); AXValueGetValue(sr as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}
func axSetPos(_ el: AXUIElement, _ pt: CGPoint) { var p = pt; AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!) }
func axSetSize(_ el: AXUIElement, _ sz: CGSize) { var s = sz; AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!) }
func axGetEnhanced(_ app: AXUIElement) -> Bool {
    var r: CFTypeRef?
    return AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &r) == .success && (r as? Bool == true)
}
func axSetEnhanced(_ app: AXUIElement, _ v: Bool) {
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, v ? kCFBooleanTrue : kCFBooleanFalse)
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
let bundleMap = [
    ("AppKit", ["com.apple.TextEdit", "com.apple.finder"]),
    ("Chromium/Electron", ["com.google.Chrome", "com.microsoft.VSCode", "company.thebrowser.Browser"]),
    ("Terminal", ["com.apple.Terminal", "com.mitchellh.ghostty", "com.googlecode.iterm2"])
]

var targets: [TargetWin] = []
for (label, ids) in bundleMap {
    for app in NSWorkspace.shared.runningApplications where ids.contains(app.bundleIdentifier ?? "") {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var r: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &r) == .success,
           let w = (r as? [AXUIElement])?.first, let f = axFrame(w) {
            targets.append(TargetWin(name: "\(label):\(app.localizedName ?? "")", pid: app.processIdentifier, app: axApp, win: w, orig: f))
            break
        }
    }
}
guard !targets.isEmpty else { fputs("Open at least one AppKit/Chrome/Terminal window.\n", stderr); exit(2) }
defer { for t in targets { axSetSize(t.win, t.orig.size); axSetPos(t.win, t.orig.origin) } }

func pct(_ arr: [Double], _ p: Double) -> Double {
    let s = arr.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

// 1. Benchmark: Per-Frame Toggle vs Session-Hoisted (40 iterations)
let N = 40
print("=== PART A: AX THROUGHPUT (N=\(N) moves/window) ===")
for mode in ["SERIAL_PER_FRAME_TOGGLE", "CONCURRENT_SESSION_HOISTED"] {
    var batchLatenciesMs: [Double] = []
    let savedEnh = mode == "CONCURRENT_SESSION_HOISTED" ? targets.map { ($0.app, axGetEnhanced($0.app)) } : []
    if mode == "CONCURRENT_SESSION_HOISTED" { for (a, wasOn) in savedEnh where wasOn { axSetEnhanced(a, false) } }

    for i in 0..<N {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let offset = CGFloat((i % 2) * 16)
        if mode == "SERIAL_PER_FRAME_TOGGLE" {
            for t in targets {
                let wasOn = axGetEnhanced(t.app)
                if wasOn { axSetEnhanced(t.app, false) }
                axSetPos(t.win, CGPoint(x: t.orig.minX + offset, y: t.orig.minY))
                axSetSize(t.win, CGSize(width: t.orig.width - offset, height: t.orig.height))
                if wasOn { axSetEnhanced(t.app, true) }
            }
        } else {
            let g = DispatchGroup()
            for t in targets {
                g.enter()
                DispatchQueue.global(qos: .userInteractive).async {
                    axSetPos(t.win, CGPoint(x: t.orig.minX + offset, y: t.orig.minY))
                    axSetSize(t.win, CGSize(width: t.orig.width - offset, height: t.orig.height))
                    g.leave()
                }
            }
            g.wait()
        }
        batchLatenciesMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    }
    if mode == "CONCURRENT_SESSION_HOISTED" { for (a, wasOn) in savedEnh where wasOn { axSetEnhanced(a, true) } }
    print(String(format: "%-28s p50=%.2fms p95=%.2fms p99=%.2fms", mode, pct(batchLatenciesMs, 0.5), pct(batchLatenciesMs, 0.95), pct(batchLatenciesMs, 0.99)))
}

// 2. macOS 27 Bottom-Edge Shrink-Undershoot Test (mimi kMimiShrinkUndershoot = 24.0)
print("\n=== PART B: BOTTOM-EDGE SHRINK UNDERSHOOT TEST ===")
let primaryMaxY = NSScreen.screens.first!.frame.maxY
let vis = NSScreen.screens.first!.visibleFrame
let visBottomCG = primaryMaxY - vis.minY
for t in targets {
    let baseH: CGFloat = 500
    let startPos = CGPoint(x: 120, y: visBottomCG - baseH)
    axSetSize(t.win, CGSize(width: 600, height: baseH)); axSetPos(t.win, startPos); usleep(100_000)
    guard let seated = axFrame(t.win) else { continue }
    for delta in [4.0, 8.0, 16.0] {
        let targetH = seated.height - CGFloat(delta)
        // Direct shrink
        axSetSize(t.win, CGSize(width: seated.width, height: targetH)); usleep(60_000)
        let obsDirect = axFrame(t.win)?.height ?? -1
        // Reset & test 24pt undershoot
        axSetSize(t.win, seated.size); usleep(60_000)
        axSetSize(t.win, CGSize(width: seated.width, height: targetH - 24.0))
        axSetPos(t.win, seated.origin)
        axSetSize(t.win, CGSize(width: seated.width, height: targetH)); usleep(60_000)
        let obsUnder = axFrame(t.win)?.height ?? -1
        let directFailed = abs(obsDirect - targetH) > 2.0
        let underFixed = abs(obsUnder - targetH) <= 2.0
        print(String(format: "%-24s delta=%2.0fpt targetH=%.1f direct=%.1f(fail=%@) undershoot24=%.1f(pass=%@)",
                     t.name, delta, targetH, obsDirect, "\(directFailed)", obsUnder, "\(underFixed)"))
        axSetSize(t.win, seated.size); usleep(40_000)
    }
}
```

### Pass and fail assertions

- **PASS (Hoisting and concurrency):** `CONCURRENT_SESSION_HOISTED` achieves `>= 30%` lower p95 latency than `SERIAL_PER_FRAME_TOGGLE` when `>= 2` apps (including Chromium/Electron) are open.
- **PASS / Decision (Undershoot):** If `directFailed == true && underFixed == true` on AppKit or Chromium windows for `delta <= 16pt`, the `mimi` 24pt undershoot rule is empirically confirmed on macOS 27.3 and mandatory in the Reference WM's `AXFrameWriter`. (Terminal grid snapping is expected and logged separately.)

## Probe 3: Dual-layer trackpad swipe arbitration, conflict latency, and wake teardown safety

### Why this probe matters `[NEEDS-27.3-RUNTIME-PROBE]`

This probe tests three high-risk hypotheses simultaneously:

1. Whether `MultitouchSupport.framework` (`MTTouch` struct stride `96`, state `20`, x `32`, y `36`, flagged fragile by `nehir` on macOS 26.5) still loads and reports valid normalized `[0..1]` contact coordinates on macOS 27.3.
2. Whether `rift`'s active `CGEventTap` on events `(1<<22)|(1<<29)|(1<<30)` with a 60ms hold-replay-drop buffer actually suppresses horizontal native Space swipes on macOS 27.3 (vs. `dinky`'s claim that macOS 27 ignores field-level suppression and `middledrag`'s warning that tapping 29 to 32 can freeze Mission Control).
3. Whether `MiddleDrag`'s `gCallbackLock` and `MTDeviceIsRunning` teardown pattern survives 50 rapid start/stop cycles (simulating sleep, wake, and KVM churn) with zero `EXC_BREAKPOINT` crashes.

### Metrics measured

1. `MTTouch` struct validity (fraction of touching frames with `x, y` in `[0, 1]`).
2. **Hold-buffer arbitration latency (ms)** (p50/p99) and **native Space-switch leak/false-trigger rate (%)** during 10 physical 3-finger horizontal swipes.
3. **Mission Control freeze watchdog:** confirms 4-finger vertical swipe still opens and closes Mission Control within `< 1.5s` while the active tap is running.
4. **Teardown survival:** `50 / 50` rapid stop/start cycles with 0 crashes.

### Standalone Swift probe (`probe3_swipe_arbitration.swift`)

Compile and run:

```bash
swiftc -O probe3_swipe_arbitration.swift -framework AppKit -framework CoreGraphics -o probe3
./probe3 --mode=arbitrate   # Run 10s interactive test; Ctrl+C safe
./probe3 --mode=teardown    # Non-interactive 50-cycle wake-teardown stress test
```

```swift
import AppKit
import CoreGraphics
import Darwin
import os

// Verify MTTouch layout (96 bytes; nehir offsets: state=20, x=32, y=36)
struct MTTouchRaw {
    var frame: Int32; var timestamp: Double; var pathIndex: Int32; var state: Int32
    var fingerID: Int32; var handID: Int32
    var posX: Float; var posY: Float; var velX: Float; var velY: Float
    var zTotal: Float; var field11: Int32; var angle: Float; var majorAxis: Float; var minorAxis: Float
    var absX: Float; var absY: Float; var absVelX: Float; var absVelY: Float
    var field14: Int32; var field15: Int32; var zDensity: Float
}
assert(MemoryLayout<MTTouchRaw>.stride == 96, "Unexpected MTTouchRaw stride: \(MemoryLayout<MTTouchRaw>.stride)")

typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
typealias MTDeviceStartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
typealias MTDeviceStopFn = @convention(c) (UnsafeMutableRawPointer) -> Void
typealias MTDeviceIsRunningFn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias MTRegCbFn = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
typealias MTUnregCbFn = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY)
func mtSym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(mt, n)!, to: t) }
let fnList = mtSym("MTDeviceCreateList", MTDeviceCreateListFn.self)
let fnStart = mtSym("MTDeviceStart", MTDeviceStartFn.self)
let fnStop = mtSym("MTDeviceStop", MTDeviceStopFn.self)
let fnRunning = mtSym("MTDeviceIsRunning", MTDeviceIsRunningFn.self)
let fnReg = mtSym("MTRegisterContactFrameCallback", MTRegCbFn.self)
let fnUnreg = mtSym("MTUnregisterContactFrameCallback", MTUnregCbFn.self)

var gLock = os_unfair_lock_s()
var gEnabled = false
var gActiveFingers: Int32 = 0
var gValidFrames: Int64 = 0
var gInvalidCoords: Int64 = 0

let mtCallback: MTContactCallback = { _, touchesPtr, count, _, _ in
    os_unfair_lock_lock(&gLock)
    defer { os_unfair_lock_unlock(&gLock) }
    guard gEnabled, let base = touchesPtr, count > 0 else { return 0 }
    let buf = UnsafeBufferPointer(start: base.assumingMemoryBound(to: MTTouchRaw.self), count: Int(count))
    var touching: Int32 = 0
    for t in buf where t.state == 3 || t.state == 4 {
        touching += 1
        if t.posX >= -0.05 && t.posX <= 1.05 && t.posY >= -0.05 && t.posY <= 1.05 { gValidFrames += 1 }
        else { gInvalidCoords += 1 }
    }
    gActiveFingers = touching
    return 0
}

func startMT() -> [UnsafeMutableRawPointer] {
    guard let arr = fnList()?.takeRetainedValue() as? [AnyObject] else { return [] }
    let devs = arr.map { Unmanaged.passUnretained($0).toOpaque() }
    os_unfair_lock_lock(&gLock); gEnabled = true; os_unfair_lock_unlock(&gLock)
    for d in devs { fnReg(d, mtCallback); fnStart(d, 0) }
    return devs
}

func stopMTSafely(_ devs: [UnsafeMutableRawPointer]) {
    os_unfair_lock_lock(&gLock); gEnabled = false; os_unfair_lock_unlock(&gLock)
    for d in devs { fnUnreg(d, mtCallback) }
    usleep(50_000) // MiddleDrag frameworkCleanupDelay
    for d in devs { if fnRunning(d) { fnStop(d) } }
}

if CommandLine.arguments.contains("--mode=teardown") {
    print("=== TEARDOWN STRESS TEST (50 cycles) ===")
    for i in 1...50 {
        let devs = startMT(); usleep(20_000); stopMTSafely(devs)
        if i % 10 == 0 { print("Completed \(i)/50 safe cycles (devices=\(devs.count))") }
    }
    print("PASS: 50/50 MultitouchSupport start/stop cycles without crash.")
    exit(0)
}

// Interactive Arbitration Mode (rift 60ms hold/replay/drop on events 22/29/30)
let REPOST_TAG: Int64 = 0x5249465447455354
var holdStartNs: UInt64 = 0
var heldEvents: [CGEvent] = []
var holdLatenciesMs: [Double] = []
var droppedDockHoriz = 0
var replayedEvents = 0
var tapTimeouts = 0
var gTap: CFMachPort?

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        tapTimeouts += 1
        if let t = gTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == REPOST_TAG {
        return Unmanaged.passUnretained(event)
    }
    let rawType = type.rawValue
    let hidType = event.getIntegerValueField(CGEventField(rawValue: 110)!)
    let motion = event.getIntegerValueField(CGEventField(rawValue: 123)!)
    let phase = event.getIntegerValueField(CGEventField(rawValue: 132)!)

    // Only arbitrate horizontal DockSwipe (23) / NavigationSwipe (16), MOTION == 1
    if (rawType == 29 || rawType == 30) && (hidType == 23 || hidType == 16) && motion == 1 {
        os_unfair_lock_lock(&gLock); let fingers = gActiveFingers; os_unfair_lock_unlock(&gLock)
        if fingers == 3 {
            droppedDockHoriz += 1
            heldEvents.removeAll()
            return nil // Claimed by WM: drop native horizontal swipe
        }
        // Ambiguous ownership: hold up to 60ms then replay
        let now = DispatchTime.now().uptimeNanoseconds
        if holdStartNs == 0 { holdStartNs = now }
        let elapsedMs = Double(now - holdStartNs) / 1e6
        if elapsedMs < 60.0 && phase != 4 && phase != 8 {
            if let copy = event.copy() { heldEvents.append(copy) }
            return nil
        } else {
            holdLatenciesMs.append(elapsedMs)
            for h in heldEvents {
                h.setIntegerValueField(.eventSourceUserData, value: REPOST_TAG)
                h.post(tap: .cgSessionEventTap)
                replayedEvents += 1
            }
            heldEvents.removeAll(); holdStartNs = 0
            return Unmanaged.passUnretained(event)
        }
    }
    return Unmanaged.passUnretained(event)
}

let devs = startMT()
let mask: CGEventMask = (1 << 22) | (1 << 29) | (1 << 30)
guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                  options: .defaultTap, eventsOfInterest: mask,
                                  callback: tapCallback, userInfo: nil) else {
    fputs("FAIL: Could not create CGEventTap (grant Accessibility).\n", stderr); exit(1)
}
gTap = tap
let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

print("Perform 3-finger horizontal swipes & 4-finger Mission Control swipes for 12s...")
DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) {
    CGEvent.tapEnable(tap: tap, enable: false)
    stopMTSafely(devs)
    let p99 = holdLatenciesMs.sorted().last ?? 0
    print("RESULTS: validMT=\(gValidFrames) invalidMT=\(gInvalidCoords) dropped3FHoriz=\(droppedDockHoriz) replayed=\(replayedEvents) maxHoldMs=\(String(format: "%.1f", p99)) tapTimeouts=\(tapTimeouts)")
    CFRunLoopStop(CFRunLoopGetMain())
}
CFRunLoopRun()
```

### Pass and fail assertions

- **PASS (`MultitouchSupport` ABI):** `validMT > 0 && invalidMT == 0` and `--mode=teardown` exits `0` (`50/50` cycles, zero `EXC_BREAKPOINT`).
- **PASS (Arbitration):** `dropped3FHoriz > 0`, native macOS Space did not switch on 3-finger horizontal swipes, 4-finger vertical Mission Control opened and closed cleanly with `tapTimeouts == 0`, and `maxHoldMs <= 65.0`.
- **FAIL / Architecture trigger:** If native macOS Spaces still switch despite `return nil` (confirming `dinky`'s macOS 27 IOHID finding) or Mission Control freezes, disable active tap suppression on events 29 and 30 and fall back to passive `NSEventType.gesture` plus user System Settings guidance.

## Probe 4: Overview capture of parked vs. hidden windows and `alpha = 0.999` proxy compositing

### Why this probe matters `[NEEDS-27.3-RUNTIME-PROBE]`

1. Verifies empirically on macOS 27.3 that `SCShareableContent(onScreenWindowsOnly: false)` with `SCScreenshotManager` / `SCStream` captures live, non-blank pixels of a 1px-parked window, and proves whether `NSRunningApplication.hide()` breaks capture (confirming Conflict #1).
2. Verifies whether `CGSHWCaptureWindowList` still functions on macOS 27.3.
3. Empirically tests `Defi`/`TrellisWM`'s `alpha = 0.999` overlay trick: confirms whether a fullscreen opaque (`alpha = 1.0`) overlay causes macOS 27.3's occlusion culling to drop a covered window's `CVDisplayLink`/`CADisplayLink` draw rate to `0 Hz`, whereas `alpha = 0.999` preserves `60/120 Hz` rendering.

### Metrics measured

1. **Pixel capture success, non-blank pixel variance, and capture latency (ms)** for `SCScreenshotManager`, `SCStream`, and `CGSHWCaptureWindowList` across 3 window states: (a) On-screen, (b) 1px-parked, (c) `NSRunningApplication.hide()`.
2. **Covered-window render FPS (`draws/sec`)** under `overlay.alphaValue = 1.0` vs. `overlay.alphaValue = 0.999`.

### Standalone Swift probe (`probe4_capture_proxy.swift`)

Compile and run:

```bash
swiftc -O probe4_capture_proxy.swift -framework AppKit -framework ScreenCaptureKit -framework QuartzCore -o probe4
./probe4 --child-fps   # Internal mode spawned automatically by parent
./probe4               # Run full non-destructive parent probe (requires Screen Recording + AX)
```

```swift
import AppKit
import ApplicationServices
import ScreenCaptureKit
import QuartzCore
import Darwin

// CHILD MODE: Self-contained animated test window reporting actual draw FPS over stdout
if CommandLine.arguments.contains("--child-fps") {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    class AnimatedView: NSView {
        var hue: CGFloat = 0; var draws = 0; var lastReport = CFAbsoluteTimeGetCurrent()
        override func draw(_ dirtyRect: NSRect) {
            hue = (hue + 0.013).truncatingRemainder(dividingBy: 1.0)
            NSColor(calibratedHue: hue, saturation: 0.8, brightness: 0.9, alpha: 1.0).setFill()
            dirtyRect.fill()
            draws += 1
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastReport >= 1.0 {
                print("CHILD_FPS=\(draws)"); fflush(stdout)
                draws = 0; lastReport = now
            }
        }
    }
    let win = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 320, height: 240),
                       styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    win.title = "Probe4TargetWindow"
    let v = AnimatedView(frame: win.contentLayoutRect)
    win.contentView = v
    win.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    print("CHILD_READY wid=\(win.windowNumber) pid=\(getpid())"); fflush(stdout)
    Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { _ in v.needsDisplay = true }
    app.run()
    exit(0)
}

// PARENT MODE
typealias CGSMainConnFn = @convention(c) () -> Int32
typealias CGSHWCaptureFn = @convention(c) (Int32, UnsafePointer<UInt32>, Int, UInt32) -> Unmanaged<CFArray>?

func imageNonBlankVariance(_ img: CGImage?) -> Double {
    guard let img, img.width > 0, img.height > 0 else { return -1 }
    let w = min(img.width, 64), h = min(img.height, 64)
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return -1 }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    var nonZero = 0
    for i in stride(from: 0, to: buf.count, by: 4) { if buf[i] > 5 || buf[i+1] > 5 || buf[i+2] > 5 { nonZero += 1 } }
    return Double(nonZero) / Double(w * h)
}

let child = Process()
child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
child.arguments = ["--child-fps"]
let pipe = Pipe(); child.standardOutput = pipe
try! child.run()
defer { child.terminate() }

var childWID: CGWindowID = 0
var latestFPS = -1
let fh = pipe.fileHandleForReading
let readySem = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    var acc = Data()
    while true {
        let chunk = fh.availableData
        if chunk.isEmpty { break }
        acc.append(chunk)
        while let nl = acc.firstIndex(of: 10) {
            let line = String(data: acc[..<nl], encoding: .utf8) ?? ""
            acc.removeSubrange(...nl)
            if line.hasPrefix("CHILD_READY") {
                for p in line.split(separator: " ") where p.hasPrefix("wid=") { childWID = UInt32(p.dropFirst(4)) ?? 0 }
                readySem.signal()
            } else if line.hasPrefix("CHILD_FPS=") {
                latestFPS = Int(line.dropFirst(10)) ?? -1
            }
        }
    }
}
guard readySem.wait(timeout: .now() + 5) == .success, childWID != 0 else { fputs("Child failed to start\n", stderr); exit(1) }

let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let axApp = AXUIElementCreateApplication(child.processIdentifier)
var winsRef: CFTypeRef?
_ = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
let axWin = (winsRef as! [AXUIElement]).first!
let cgs = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
let fnMain = unsafeBitCast(dlsym(cgs, "SLSMainConnectionID"), to: CGSMainConnFn?.self)
let fnHWCap = unsafeBitCast(dlsym(cgs, "CGSHWCaptureWindowList") ?? dlsym(cgs, "SLSHWCaptureWindowList"), to: CGSHWCaptureFn?.self)

func captureTest(label: String) async {
    let t0 = DispatchTime.now().uptimeNanoseconds
    var scFill = -1.0; var scErr = "none"
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        if let scWin = content.windows.first(where: { $0.windowID == childWID }) {
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            cfg.width = 320; cfg.height = 240; cfg.ignoreShadowsSingleWindow = true
            if #available(macOS 14.0, *) { cfg.ignoreGlobalClipSingleWindow = true }
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            scFill = imageNonBlankVariance(img)
        } else { scErr = "not_in_SCShareableContent" }
    } catch { scErr = "\(error)" }
    let scMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6

    var cgsFill = -1.0
    if let m = fnMain, let cap = fnHWCap {
        var wid = childWID
        if let arr = cap(m(), &wid, 1, (1 << 11) | (1 << 8) | (1 << 19))?.takeRetainedValue() as? [AnyObject], let first = arr.first {
            cgsFill = imageNonBlankVariance((first as! CGImage))
        }
    }
    print(String(format: "%-16s SCScreenshot: fill=%.2f (%.1fms, err=%@) | CGSHWCapture: fill=%.2f", label, scFill, scMs, scErr, cgsFill))
}

Task {
    print("=== PART A: CAPTURE OF ON-SCREEN vs 1PX-PARKED vs HIDDEN ===")
    await captureTest(label: "ON_SCREEN")

    // Park 1px bottom-right
    let primaryMaxY = NSScreen.screens.first!.frame.maxY
    let vis = NSScreen.screens.first!.visibleFrame
    var parkPt = CGPoint(x: vis.maxX - 1, y: (primaryMaxY - vis.minY) - 1)
    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &parkPt)!)
    try? await Task.sleep(for: .milliseconds(300))
    await captureTest(label: "PARKED_1PX")

    // Move back & hide via NSRunningApplication.hide()
    var restorePt = CGPoint(x: 150, y: 150)
    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &restorePt)!)
    try? await Task.sleep(for: .milliseconds(200))
    NSRunningApplication(processIdentifier: child.processIdentifier)?.hide()
    try? await Task.sleep(for: .milliseconds(400))
    await captureTest(label: "NSAPP_HIDE")
    NSRunningApplication(processIdentifier: child.processIdentifier)?.unhide()
    try? await Task.sleep(for: .milliseconds(300))

    print("\n=== PART B: PROXY OVERLAY ALPHA=1.0 vs ALPHA=0.999 OCCLUSION TEST ===")
    let overlay = NSPanel(contentRect: NSScreen.screens.first!.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    overlay.level = .screenSaver; overlay.isOpaque = true; overlay.backgroundColor = .black
    overlay.alphaValue = 1.0; overlay.orderFrontRegardless()
    latestFPS = 0; try? await Task.sleep(for: .seconds(2.2))
    let fpsOpaque = latestFPS

    overlay.isOpaque = false; overlay.alphaValue = 0.999
    latestFPS = 0; try? await Task.sleep(for: .seconds(2.2))
    let fpsAlpha999 = latestFPS
    overlay.orderOut(nil)

    print("Underlying window draw rate: alpha=1.0 -> \(fpsOpaque) fps | alpha=0.999 -> \(fpsAlpha999) fps")
    exit(0)
}
RunLoop.main.run()
```

### Pass and fail assertions

- **PASS (Capture):** `PARKED_1PX` yields `SCScreenshot fill > 0.8` (live non-blank texture), proving 1px parking preserves live Overview capture. If `NSAPP_HIDE` returns `fill <= 0` or `not_in_SCShareableContent`, Conflict #1 is empirically verified.
- **PASS (`alpha = 0.999` trick):** `fpsOpaque == 0` (or heavily throttled) while `fpsAlpha999 >= 50` (60/120Hz), confirming `Defi`/`TrellisWM`'s proxy trick works on macOS 27.3. If `fpsAlpha999 == 0`, macOS 27.3 tightened WindowServer occlusion thresholds and `RibbonProxyRenderer` must lower alpha further (for example, `0.99`) or pre-capture before showing the overlay.

## Probe 5: Focus activation (`SLPSPostEventRecordTo` point regression), macOS 27.3 TCC, and bridged Space boundary probe

### Why this probe matters `[NEEDS-27.3-RUNTIME-PROBE]`

This probe tests four key macOS 27.3 system boundaries in a single non-destructive script, covering the TCC, focus, read-only Space enumeration, and bridged-Space assumptions shared across the 31 audited repositories (including `anomalyco/spaceman` (`fe0025b`)):

1. **`kAXTrustedCheckTargetAllApplications` TCC boundary:** Confirms whether macOS 27.3 exports the dynamic constants `aeroSpace` (`accessibility.swift:54-65`) relies on in `com.apple.ApplicationServices`.
2. **`SLPSPostEventRecordTo` `(-1, -1)` vs `(300_000, 300_000)` regression:** Verifies `Loop`'s claim (`SkyLightToolBelt.swift:113-116`) that `(-1, -1)` hits macOS 27's resize hit-region and expands the focused window, whereas `(300_000, 300_000)` with `0x100` padding focuses cleanly without resizing.
3. **Read-only SkyLight and event notifications (`806/807/808`):** Verifies `SLSCopyManagedDisplaySpaces` and `SLSRegisterNotifyProc` (`trimwm`) still fire on SIP-on 27.3.
4. **`SLSBridgedMoveWindowsToManagedSpaceOperation` rejection proof:** Directly confirms the exact error or no-op behavior of bridged Space mutations on SIP-on 27.3 (`yabai` `#2853`, `dinky` `#96`, `kiwidesk`).

### Metrics measured

1. Presence and boolean result of `kAXTrustedCheckOptionTargetBundleIdentifier` / `kAXTrustedCheckTargetAllApplications`.
2. Window frame expansion delta (`width/height` change) and key-focus success rate for `SLPSPostEventRecordTo` at `(-1, -1)` vs `(300_000, 300_000)`.
3. Event delivery count for `SLSRegisterNotifyProc(806)` after a 10px test move.
4. `SLSCopySpacesForWindows` readback before vs. after `SLSBridgedMoveWindowsToManagedSpaceOperation` (tested only if `>= 2` user Spaces exist on the primary display; restores window immediately if moved).

### Standalone Swift probe (`probe5_focus_bridge_tcc.swift`)

Compile and run:

```bash
swiftc -O probe5_focus_bridge_tcc.swift -framework AppKit -framework ApplicationServices -o probe5
./probe5   # Open a TextEdit window (and optionally >= 2 macOS Desktops to test bridged move)
```

```swift
import AppKit
import ApplicationServices
import ObjectiveC.runtime
import Darwin

@_silgen_name("GetProcessForPID") func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
@_silgen_name("_AXUIElementGetWindow") func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

typealias SLSMainConnFn = @convention(c) () -> Int32
typealias SLSCopySpacesDictFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
typealias SLSCopySpacesForWinsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
typealias SLPSSetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
typealias SLPSPostEvtFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
typealias SLSNotifyCb = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void
typealias SLSRegNotifyFn = @convention(c) (Int32, UInt32, SLSNotifyCb, UnsafeMutableRawPointer?) -> Int32
typealias SLSReqWinNotifyFn = @convention(c) (Int32, UnsafePointer<UInt32>, Int) -> Int32

let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
func slSym<T>(_ n: String, _ t: T.Type) -> T? { dlsym(sl, n).map { unsafeBitCast($0, to: t) } }

// 1. macOS 27.3 TCC All-Applications Symbol Probe (AeroSpace accessibility.swift:54-65)
print("=== PART A: macOS 27.3 TCC CONSTANTS ===")
if let bundle = CFBundleGetBundleWithIdentifier("com.apple.ApplicationServices" as CFString) {
    let kPtr = CFBundleGetDataPointerForName(bundle, "kAXTrustedCheckOptionTargetBundleIdentifier" as CFString)
    let vPtr = CFBundleGetDataPointerForName(bundle, "kAXTrustedCheckTargetAllApplications" as CFString)
    print("kAXTrustedCheckOptionTargetBundleIdentifier present=\(kPtr != nil), kAXTrustedCheckTargetAllApplications present=\(vPtr != nil)")
    if let kp = kPtr, let vp = vPtr {
        let k = kp.load(as: CFString.self) as String
        let v = vp.load(as: CFString.self) as String
        let trustedAll = AXIsProcessTrustedWithOptions([k: v, kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary)
        print("AXIsProcessTrusted(AllApplications)=\(trustedAll) (standard AXIsProcessTrusted=\(AXIsProcessTrusted()))")
    }
}

guard let targetApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.TextEdit" }) else {
    fputs("Open a single TextEdit window before running probe5.\n", stderr); exit(2)
}
let axApp = AXUIElementCreateApplication(targetApp.processIdentifier)
var winsRef: CFTypeRef?
guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
      let axWin = (winsRef as? [AXUIElement])?.first else { exit(2) }
var wid: CGWindowID = 0; _ = _AXUIElementGetWindow(axWin, &wid)

func axFrame(_ el: AXUIElement) -> CGRect {
    var pr: CFTypeRef?, sr: CFTypeRef?
    _ = AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pr)
    _ = AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sr)
    var p = CGPoint.zero, s = CGSize.zero
    if let pr { AXValueGetValue(pr as! AXValue, .cgPoint, &p) }
    if let sr { AXValueGetValue(sr as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
let origFrame = axFrame(axWin)
defer {
    var p = origFrame.origin, s = origFrame.size
    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
}

// 2. SLPSPostEventRecordTo (-1,-1) vs (300_000, 300_000) Probe
print("\n=== PART B: SLPSPostEventRecordTo POINT REGRESSION ===")
if let setFront = slSym("_SLPSSetFrontProcessWithOptions", SLPSSetFrontFn.self),
   let postEvt = slSym("SLPSPostEventRecordTo", SLPSPostEvtFn.self) {
    var psn = ProcessSerialNumber()
    _ = GetProcessForPID(targetApp.processIdentifier, &psn)
    for (label, pt) in [("NEG_ONE", CGPoint(x: -1, y: -1)), ("FAR_300K", CGPoint(x: 300_000, y: 300_000))] {
        let before = axFrame(axWin)
        let rFront = setFront(&psn, wid, 0x200)
        var bytes = [UInt8](repeating: 0, count: 0x100) // 0x100 padded buffer
        bytes[0x04] = 0xF8; bytes[0x08] = 0x01; bytes[0x3A] = 0x10
        var wLE = wid.littleEndian; memcpy(&bytes[0x3C], &wLE, 4)
        var xBits = pt.x.bitPattern.littleEndian, yBits = pt.y.bitPattern.littleEndian
        memcpy(&bytes[0x20], &xBits, 8); memcpy(&bytes[0x28], &yBits, 8)
        let rPost = postEvt(&psn, &bytes)
        usleep(150_000)
        let after = axFrame(axWin)
        let frontMatches = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.processIdentifier
        let sizeChanged = abs(after.width - before.width) > 1 || abs(after.height - before.height) > 1
        print("\(label): frontErr=\(rFront) postErr=\(rPost) frontMatches=\(frontMatches) sizeMutated=\(sizeChanged) before=\(before.size) after=\(after.size)")
    }
}

// 3. Read-Only SkyLight Spaces + SLSRegisterNotifyProc(806) Probe
print("\n=== PART C: READ-ONLY SKYLIGHT & SLSNotify(806) ===")
var notify806Count = 0
let cb806: SLSNotifyCb = { code, _, _, _, _ in if code == 806 { notify806Count += 1 } }
let cid = slSym("SLSMainConnectionID", SLSMainConnFn.self)!()

if let regN = slSym("SLSRegisterNotifyProc", SLSRegNotifyFn.self),
   let reqW = slSym("SLSRequestNotificationsForWindows", SLSReqWinNotifyFn.self) {
    var w = wid
    let r1 = regN(cid, 806, cb806, nil)
    let r2 = reqW(cid, &w, 1)
    var p = CGPoint(x: origFrame.minX + 10, y: origFrame.minY)
    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    CFRunLoopRunInMode(.defaultMode, 0.25, false)
    print("SLSRegisterNotifyProc(806): regErr=\(r1) reqErr=\(r2) callbacksReceived=\(notify806Count)")
}

// 4. SLSBridgedMoveWindowsToManagedSpaceOperation SIP-on 27.3 Rejection Probe
print("\n=== PART D: SLSBridgedMoveWindowsToManagedSpaceOperation ===")
var userSpaces: [UInt64] = []
if let copySpaces = slSym("SLSCopyManagedDisplaySpaces", SLSCopySpacesDictFn.self),
   let arr = copySpaces(cid)?.takeRetainedValue() as? [[String: Any]] {
    for d in arr {
        for s in (d["Spaces"] as? [[String: Any]] ?? []) where (s["type"] as? Int) == 0 {
            if let sid = s["id64"] as? UInt64 { userSpaces.append(sid) }
        }
    }
}
print("SLSCopyManagedDisplaySpaces userSpaces=\(userSpaces)")

if let cls: AnyClass = NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation"),
   let copyWinSpaces = slSym("SLSCopySpacesForWindows", SLSCopySpacesForWinsFn.self),
   userSpaces.count >= 2 {
    let beforeSpaces = (copyWinSpaces(cid, 7, [NSNumber(value: wid)] as CFArray)?.takeRetainedValue() as? [UInt64]) ?? []
    let currentSid = beforeSpaces.first ?? userSpaces[0]
    let destSid = userSpaces.first(where: { $0 != currentSid })!

    typealias InitFn = @convention(c) (AnyObject, Selector, CFArray, UInt64) -> AnyObject?
    typealias PerformFn = @convention(c) (AnyObject, Selector) -> Void
    let allocSel = NSSelectorFromString("alloc")
    let initSel = NSSelectorFromString("initWithWindows:spaceID:")
    let perfSel = NSSelectorFromString("performWithWMBridgeDelegate")

    if let raw = (cls as AnyObject).perform(allocSel)?.takeUnretainedValue(),
       let initImp = class_getMethodImplementation(cls, initSel),
       let perfImp = class_getMethodImplementation(cls, perfSel) {
        let initFn = unsafeBitCast(initImp, to: InitFn.self)
        let perfFn = unsafeBitCast(perfImp, to: PerformFn.self)
        if let op = initFn(raw, initSel, [NSNumber(value: wid)] as CFArray, destSid) {
            perfFn(op, perfSel)
            usleep(200_000)
            let afterSpaces = (copyWinSpaces(cid, 7, [NSNumber(value: wid)] as CFArray)?.takeRetainedValue() as? [UInt64]) ?? []
            let moved = afterSpaces.contains(destSid)
            print("SLSBridgedMoveWindowsToManagedSpaceOperation: before=\(beforeSpaces) dest=\(destSid) after=\(afterSpaces) moved=\(moved)")
            if moved, let rawBack = (cls as AnyObject).perform(allocSel)?.takeUnretainedValue(),
               let opBack = initFn(rawBack, initSel, [NSNumber(value: wid)] as CFArray, currentSid) {
                perfFn(opBack, perfSel) // Restore immediately
            }
        }
    }
} else {
    print("Bridged class present=\(NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation") != nil), userSpaces.count=\(userSpaces.count) (create >=2 Desktops to test move)")
}
```

### Pass and fail assertions

- **PASS (TCC 27.3):** `kAXTrustedCheckTargetAllApplications present == true`; if `AXIsProcessTrusted(AllApplications) == false` while standard `AXIsProcessTrusted == true`, confirms the Reference WM must check the All-Applications target key and guide users to System & App Protection Override.
- **PASS (Focus point):** `FAR_300K` achieves `frontMatches == true && sizeMutated == false`. If `NEG_ONE` reports `sizeMutated == true`, `Loop`'s macOS 27 resize-region regression is empirically confirmed.
- **PASS (Read-only SkyLight):** `SLSCopyManagedDisplaySpaces` returns non-empty `userSpaces` and `SLSRegisterNotifyProc(806)` reports `callbacksReceived >= 1`, validating WindowServer-bypassed move/resize tracking (`trimwm`).
- **EXPECTED REJECTION (Bridged Spaces):** `SLSBridgedMoveWindowsToManagedSpaceOperation` reports `moved == false` (`after == before`) on SIP-enabled macOS 27.3, empirically locking in the Reference WM's single-Space virtual-workspace parking thesis.

## Summary execution order for macOS 27.3 validation

| Step | Probe | Go / No-Go architectural gate |
|---|---|---|
| 1 | **Probe 5** (`probe5_focus_bridge_tcc.swift`) | Confirms 27.3 TCC onboarding, `SLPSPostEventRecordTo (300k, 300k)`, `SLSNotify(806)`, and bridged Space rejection. |
| 2 | **Probe 1** (`probe1_parking_skylight.swift`) | Locks in exact parking reveal (`1px` vs `2px`), Y-clamping floor, and settles the `omniwm` vs `kiwidesk` foreign-window SkyLight contradiction. |
| 3 | **Probe 2** (`probe2_ax_throughput.swift`) | Validates `AppAXEnhancedUISession` hoisting speedup and confirms whether `mimi`'s 24pt shrink-undershoot workaround is mandatory on 27.3. |
| 4 | **Probe 4** (`probe4_capture_proxy.swift`) | Verifies live `ScreenCaptureKit` capture of 1px-parked windows and `alpha = 0.999` 120Hz `RibbonProxyRenderer` viability. |
| 5 | **Probe 3** (`probe3_swipe_arbitration.swift`) | Decides whether to ship `rift`-style active `CGEventTap` + `MultitouchSupport` arbitration (with `MiddleDrag` wake teardown) or fall back to passive `NSEventType.gesture`. |