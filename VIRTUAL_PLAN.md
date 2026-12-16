# Dinky virtual workspaces: migration plan

Dinky moves from native macOS Spaces to virtual workspaces backed by off-screen window parking, while keeping System Integrity Protection (SIP) enabled on macOS 27.3 and later.

On macOS 27.3 (build 26C5047e and later), `WindowManager` rejects `SLSBridgedMoveWindowsToManagedSpaceOperation`, `SLSBridgedSpaceCreateOperation`, and `SLSBridgedSpaceDestroyOperation` from unentitled client processes. Native Space switching still works through synthetic Dock swipes, but moving windows across Spaces without SIP disabled falls back to slow synthetic Mission Control drags (`Sources/dinky/SpaceDragGesture.swift`, PR #96). Virtual workspaces remove native Space mutation from the product.

This document is the build plan for contributors. The evidence base from auditing 72 macOS window managers and 6 companion utilities lives in [research/virtual-workspaces/README.md](research/virtual-workspaces/README.md). Every technique below cites its upstream repository, commit, file path, and symbol so you can implement any phase without repeating the survey.

## Prerequisites

### Host and toolchain requirements

- macOS 27.3 or later with SIP enabled (verified on macOS 27.3 build 26C62).
- Swift toolchain matching `Package.swift`.
- Accessibility permission granted to all apps. `Sources/dinky/Access.swift` and `Sources/dinky/Onboarding.swift` (`963d2a1`) already handle the macOS 27.3 **System & App Protection Override** grant flow (see [research/virtual-workspaces/techniques.md](research/virtual-workspaces/techniques.md#7-edge-cases-and-sip-on-macos-273-viability)).
- Optional **Screen Recording** permission is required only for Phase 6 Tier 2 (live window thumbnails in Overview) and optional Phase 5c (120 Hz proxy swipe transitions). Core virtual workspaces, tiling, borders, parking covers, swipes, and the Tier 1 Workspace HUD run without Screen Recording permission.
- Dinky assumes one active user Space per physical display and suspends tiling on native fullscreen Spaces.
- Disable other tiling window managers before running Dinky so two processes do not fight over `AXPosition` and `AXSize`.

### Existing virtual-workspace work on `main`

Commits `b2b8c57` through `927ac4b` already built an opt-in virtual workspace path gated behind `DINKY_VIRTUAL_WORKSPACES=1`. Read these files before starting Phase 1:

- `Sources/dinky/VirtualWorkspaces.swift`: Logical workspace state per display, window membership, and snapshot rollback.
- `Sources/dinky/VirtualCommand.swift`: Synchronous command routing without native Space IDs.
- `Sources/dinky/VirtualParking.swift`: Corner parking geometry using `display.visibleArea` with a 2 pt overlap and upward Y-clamping tolerance.
- `Sources/dinky/VirtualParkingJournal.swift`: Pre-park frame journal, retry within the rescue deadline, and parallel rescue on quit or relaunch.
- `Sources/dinky/ActivationFollower.swift`: `VirtualActivationGate` and `followVirtualActivation` for Cmd-Tab, Dock clicks, and launcher activations (`cc54c60`, `e50baca`, `2c1afa8`).
- `Sources/dinky/Access.swift` and `Sources/dinky/Onboarding.swift`: macOS 27.3 all-apps Accessibility check and **System & App Protection Override** onboarding (`963d2a1`).
- `Sources/dinky/Coordinator.swift`: Virtual workspace layout flushing, focus repair, rules, startup unlock deferral (`eee6585`), and parking hooks.
- `Sources/dinky/Queries.swift`, `Sources/dinky/DebugState.swift`, `Sources/dinky/WorkspaceHooks.swift`, `Sources/dinky/WorkspaceHookState.swift`: CLI queries, debug JSON, and workspace hooks in virtual mode.
- `Sources/DinkyLayout/FrameScheduler.swift` and `Sources/dinky/FrameApplier.swift`: Per-PID serial queues, position-only moves, 1.0 s AX timeout, follow-up refused-size probing (`f79ef3b`), and persisted `appMinimums`.
- `Sources/DinkyPrivate/events.m`, `Sources/DinkyPrivate/query.m`, `Sources/DinkyPrivate/borders.m`: Read-only WindowServer notifications (`SLSRegisterNotifyProc`), read-only Space and display queries, and own-window SkyLight surfaces (`SLSNewWindow`).
- `Sources/dinky/MissionControl.swift`: macOS 27 `WindowManager` layer-19 overview detection.

### Research archive links

- [research/virtual-workspaces/README.md](research/virtual-workspaces/README.md): Scope, provenance labels, and how to read the archive.
- [research/virtual-workspaces/inventory.md](research/virtual-workspaces/inventory.md): Complete 78-entry catalog (all 71 `macoswm.com` window managers, 6 companion utilities, and `anomalyco/spaceman`) plus fork and shared-code lineages.
- [research/virtual-workspaces/techniques.md](research/virtual-workspaces/techniques.md): Ranked techniques across all seven subproblems with upstream file paths, symbols, constants, and the macOS 27.3 private API matrix.
- [research/virtual-workspaces/pitfalls-and-conflicts.md](research/virtual-workspaces/pitfalls-and-conflicts.md): All 18 falsified or broken tricks on macOS 27.3, cross-repo contradictions, 10 incompatible technique conflicts, and 9 unsolved platform gaps.
- [research/virtual-workspaces/probes.md](research/virtual-workspaces/probes.md): Five standalone macOS 27.3 verification probes to test uncertain OS behaviors directly on a SIP-enabled host.

## Decisions

| Area | Decision | Primary reference |
| --- | --- | --- |
| Workspace model | Virtual workspaces on a single user Space per display. Native fullscreen Spaces are read-only; tiling suspends on that display while fullscreen is active. | `Yashiki`, `AeroSpace`, `Spaceman` |
| Hiding mechanism | Per-window 1 to 2 pt corner or edge `AXPosition` parking. Do not use `NSRunningApplication.hide()` for workspace hiding because it breaks multi-window apps and live `ScreenCaptureKit` previews. | `Spaceman`, `Rift`, `Parket`, `Dinky` |
| Bleed prevention | Swept-rectangle clearance check across all displays plus overlap-area scoring. Keep `Defi` diagonal display staircase out of default mode. | `Spaceman` (`src/geometry.rs:293`), `Parket`, `KiwiDesk` |
| Corner sliver masking | Non-activating, click-through desktop-painted overlay over the parked corner (3 px wide, 64 px tall for Y-clamping) plus a 30 by 30 px focus-follows-mouse corner dead zone. | `Rift` (`parking_occluders.rs`), `Paneru` |
| Crash and `SIGKILL` recovery | Pre-park write-ahead atomic journal scoped by `kern.bootsessionuuid`, WindowServer `optionAll` restore confirmation, and an out-of-process stdin-pipe recovery helper. | `TrimWM`, `Spaceman`, `Rift` (`window_recovery.rs`) |
| Off-screen modal rescue | Detect off-screen dialogs on WindowServer layers 0, 3, and 8 owned by parked apps, verify with live AX, and center on the active display. | `Spaceman` (`modal_rescue.rs`) |
| AX execution | Per-PID serial queues with slow-app isolation, 0.25 to 1.0 s timeout, 350 ms fast-fail retaining cached handles, burst-hoisted `AXEnhancedUserInterface` (250 ms restore cooldown), and show-before-hide ordering. | `Spaceman`, `Defi`, `OmniWM`, `Rift`, `DockDoor` |
| Programmatic focus | Public `NSRunningApplication.activate` plus `AXRaise`. Where private focus is used, call `SLPSPostEventRecordTo` with a `0x100` buffer and point `(300_000, 300_000)` behind a 3-failure circuit breaker. | `Loop` (`SkyLightToolBelt.swift`), `Spaceman`, `komorebi-for-mac` |
| Trackpad swipes | Ship pure public dual-`CGEventTap` swipes first (listen-only Gesture tap plus ScrollWheel-only suppressor). Gate `MultitouchSupport` plus 60 ms hold-replay-drop arbitration behind an opt-in setting with wake-safe teardown. | `Spaceman` (`swipes.rs`), `Rift` (`gesture.rs`), `MiddleDrag` |
| Overview | Tier 1 default: zero-Screen-Recording Workspace HUD panel. Tier 2 opt-in: `ScreenCaptureKit` cached thumbnail upgraded to throttled `SCStream` live cards. | `Spaceman`, `Paneru`, `Rift`, `OmniWM` |

## Target architecture

```text
dinky.app (menu bar, accessory)              dinky CLI -- unix socket --+
  Config (TOML, watched) -> Hotkeys (event tap, modes) -> Commands <----+
  WindowServer events (SLSRegisterNotifyProc) -> WindowModel, DisplayModel
  VirtualWorkspaces (logical state per display, read-only fullscreen awareness)
  Coordinator (serialized main-thread owner)
    -> Layout engine (DinkyLayout, pure trees per virtual workspace)
    -> VirtualParking (swept-rect clearance, overlap scoring, ParkTable truce)
    -> VirtualParkingJournal (atomic bootsessionuuid file) + child rescue helper
    -> FrameApplier (per-PID queues, burst AXEnhancedUI, EWMA slow-lane, 24 pt undershoot)
    -> ParkingCover + Borders (own-window SkyLight surfaces via DinkyPrivate/borders.m)
    -> ActivationFollower (Cmd-Tab, Dock, AXDesktop guard, SLPSGetKeyFocusProcess)
    -> SwipeFocus (dual-CGEventTap virtual switch, optional MultitouchSupport arbitration)
    -> Overview (Tier 1 Workspace HUD, optional Tier 2 ScreenCaptureKit live grid)
```

### Files to keep, update, add, and delete

- Keep in `Sources/DinkyPrivate/`: `events.m`, `query.m`, `borders.m`, `skylight.m`, `border_path.h`, and their headers. Remove `#import "switch.h"`, `#import "move.h"`, and `#import "spaces.h"` from `Sources/DinkyPrivate/include/DinkyPrivate.h`.
- Delete from `Sources/DinkyPrivate/` after Phase 1 cutover: `spaces.m`, `move.m`, `switch.m`, and their headers (`include/spaces.h`, `include/move.h`, `include/switch.h`).
- Delete from `Sources/dinky/` after Phase 1 cutover: `SpaceSwitching.swift`, `SpaceDragGesture.swift`, `SpaceDragTarget.swift`, `SpaceRemoval.swift`, `WorkspaceMove.swift`, `WorkspaceNumbering.swift`, `WorkspaceNumbers.swift`.
- Update for virtual-only operation: `Sources/dinky/Recovery.swift`, `Sources/dinky/Doctor.swift`, `Sources/dinky/HotkeyEngine.swift`, `Sources/dinky/Hooks.swift`, `Sources/dinky/WorkspaceHooks.swift`, `Sources/dinky/Borders.swift`, `Sources/dinky/Drag.swift`, `Sources/dinky/Onboarding.swift`, `Sources/DinkyConfig/Config.swift`, `Sources/DinkyConfig/WorkspacePlan.swift`, `Sources/DinkyConfig/DisplacedWindows.swift`, `Sources/DinkyPrivate/query.m`, `README.md`, and `docs/{concepts,commands,configuration}.md`.
- Add in `Sources/dinky/`: `ParkingCover.swift` (Phase 2), `ModalRescue.swift` (Phase 2), `RecoveryHelper.swift` (Phase 2), `SleepWakeBarrier.swift` (Phase 4), `WorkspaceHUD.swift` and `OverviewPanel.swift` (Phase 6).

## Implementation phases

### Phase 1: Make virtual workspaces default and remove native Space mutation

Goal: Run every user on virtual workspaces by default and remove the broken native Space bridge code.

Prerequisites: `main` at `927ac4b` with passing `Virtual*` test suites.

Tasks:

1. Remove the `DINKY_VIRTUAL_WORKSPACES` opt-in gate in `Sources/dinky/AppState.swift` and `Sources/dinky/Coordinator.swift` so `VirtualWorkspaces` is always initialized.
2. Audit and remove native Space routing across `Sources/dinky/`:
	- Remove `SpaceSwitcher`, `WorkspaceNumbering`, `SpaceDragGesture`, `dinky_move_window`, `dinky_create_space`, and `dinky_switch_space` call sites in `App.swift`, `AppState.swift`, `Dispatcher.swift`, `Hooks.swift`, `WorkspaceHooks.swift`, `HotkeyEngine.swift` (remove `SpaceDragGesture.Gate`, `spaceDragTag`, and `spaceDragHeld`), and `FocusFollowsMouse.swift`.
	- Unify `Sources/dinky/Recovery.swift` with `Sources/dinky/VirtualParkingJournal.swift`: drop native `spaceID` Space restoration from `Recovery.Entry`, and guarantee that `dinky enable off` and `quit` unpark parked windows first and then restore pre-tiling frames.
3. Keep read-only `DinkySpaceTypeFullscreen` detection in `Sources/dinky/DisplayModel.swift` and `Sources/dinky/Coordinator.swift` so tiling and parking suspend on any display showing a native fullscreen Space (reference: `Yashiki` `src/platform.rs`).
4. Audit `Sources/DinkyPrivate/query.m` lines 191 through 201 (`dinky_spaces_window_ids`): `Loop` (`SkyLightSymbolLoader.swift:79`) confirmed `SLSWindowIteratorGetAttributes` returns 0 starting on macOS 26.3. Verify `dinky_is_visible` and `dinky_is_minimized` do not misclassify windows when `attributes == 0`, and prefer `SLSWindowIsOrderedIn` plus AX `kAXMinimizedAttribute` where needed.
5. Delete `Sources/DinkyPrivate/spaces.m`, `Sources/DinkyPrivate/move.m`, `Sources/DinkyPrivate/switch.m`, their headers (`include/spaces.h`, `include/move.h`, `include/switch.h`), and their `#import` lines in `Sources/DinkyPrivate/include/DinkyPrivate.h`. Delete `Sources/dinky/SpaceSwitching.swift`, `SpaceDragGesture.swift`, `SpaceDragTarget.swift`, `SpaceRemoval.swift`, `WorkspaceMove.swift`, `WorkspaceNumbering.swift`, and `WorkspaceNumbers.swift`.
6. Retire or replace the 9 native-Space test suites in `Tests/DinkyAppTests/`: `SpaceSwitcherTests.swift`, `SpaceSwitchingTests.swift`, `SpaceDragGestureTests.swift`, `SpaceDragHotkeyTests.swift`, `SpaceDragTargetTests.swift`, `SpaceRemovalTests.swift`, `BridgedDiagnosticsTests.swift`, `WorkspaceMoveTests.swift`, and `WorkspaceNumberingTests.swift`.
7. Keep config backward compatibility in `Sources/DinkyConfig/Config.swift`, `Sources/DinkyConfig/WorkspacePlan.swift`, and `Sources/DinkyConfig/DisplacedWindows.swift`: keep parsing `follow-space-order` and `displaced-windows` with deprecation warnings so existing `dinky.toml` files continue to load, while removing native Space-creation and Space-removal steps from `WorkspacePlan.swift`.
8. Update `Sources/dinky/Doctor.swift` and `Sources/dinky/Onboarding.swift`:
	- In `Doctor.swift`, remove SkyLight bridged-move and native Mission Control shortcut checks. Keep the all-apps Accessibility check (`Access.swift`) and add checks for `VirtualParkingJournal` writability and conflicting tilers.
	- In `Onboarding.swift`, keep the macOS 27.3 **System & App Protection Override** flow (`963d2a1`) and remove the obsolete auto-swoosh and manual-desktop steps.
9. Update user-facing docs (`README.md`, `docs/concepts.md`, `docs/commands.md`, `docs/configuration.md`) to describe virtual workspaces instead of native Spaces and Mission Control desktop setup, keeping `Tests/DinkyCommandsTests/DocsTests.swift` green.

Exit criteria:

- `swift test` passes (including `DocsTests`) with zero references to `SLSBridged*Operation` or `DINKY_VIRTUAL_WORKSPACES`.
- `dinky doctor` passes on SIP-enabled macOS 27.3 and flags missing all-apps Accessibility permission accurately.
- Switching workspaces, moving windows across workspaces and displays, `dinky enable off`, `quit`, and entering or leaving native macOS fullscreen work on a SIP-enabled macOS 27.3 host.

### Phase 2: Harden parking geometry, corner masking, modal rescue, and crash recovery

Goal: Eliminate visible corner slivers, multi-monitor parking bleed, stranded dialogs, and stranded windows after crashes or `SIGKILL`.

Prerequisites: Phase 1 complete.

Tasks:

1. Add swept-rectangle bleed prevention in `Sources/dinky/VirtualParking.swift`:
	- Replace point-only corner validation with swept-rectangle validation across all physical `Display.frame` bounds from bottom-aligned `heldY = display.maxY - window.height` down to the parked target origin (reference: `Spaceman` `parked_frame_clear_of` in `src/geometry.rs:293`).
	- Score candidate corners across displays by total intersection area with neighboring `visibleArea` rectangles and pick the minimum overlap (reference: `Parket` `OffscreenWindowPlacement`, `KiwiDesk` `TilingEngine+Stash.swift`).
	- Preserve fixed-Dock edge avoidance by parking inside `visibleArea` on Dock edges so WindowServer does not trigger the 34 to 40 pt snap-back floor (reference: `Nehir` `docs/offscreen-clamp-fix.md`).
2. Add a corner sliver occluder in `Sources/dinky/ParkingCover.swift` and `Sources/DinkyPrivate/borders.m`:
	- Create a non-activating, click-through SkyLight cover (3 px wide, 64 px tall to absorb AppKit Y-clamping, level `kCGUtilityWindowLevel - 1`) over every corner that holds at least one parked window (reference: `Rift` `src/actor/reactor/parking_occluders.rs`).
	- Paint the cover using the local desktop backdrop strip (or solid fallback when capture is unavailable). Exclude cover windows and parked windows from `Sources/dinky/WindowModel.swift`, `Sources/dinky/Borders.swift`, `Sources/dinky/Queries.swift` (`windowList`), and `Sources/dinky/Drag.swift` hit-testing.
	- Add a 30 by 30 px hover dead zone over each active parking corner in `Sources/dinky/FocusFollowsMouse.swift` (reference: `Paneru` `CORNER_DEAD_ZONE_PX`).
3. Harden recovery in `Sources/dinky/VirtualParkingJournal.swift`, `Sources/dinky/RecoveryHelper.swift`, and `Sources/dinky/Cli.swift`:
	- Store `kern.bootsessionuuid` in `virtual-parking.json` so stale journals from before a reboot are ignored (reference: `TrimWM` `CrashJournal.swift`).
	- Add partial corrupt-JSON salvage that recovers valid entries and quarantines broken records to `virtual-parking.corrupt.json` (reference: `Spaceman` `src/app/parking/salvage.rs`).
	- Verify restore arrival against `CGWindowListCopyWindowInfo(.optionAll)` with 64 pt tolerance instead of trusting AX readback alone (reference: `Spaceman` `src/app/parking/restore.rs:149`).
	- Spawn a detached child process (`dinky --recover-parked`, own process group via `setpgid(0, 0)`) reading a close-on-exec stdin pipe from the parent. When the parent crashes or receives `SIGKILL`, stdin EOF triggers immediate parallel restoration of every entry in `virtual-parking.json` (reference: `Rift` `src/sys/window_recovery.rs`).
4. Add an anti-fight truce and off-screen modal dialog rescue in `Sources/dinky/Coordinator.swift` and `Sources/dinky/ModalRescue.swift`:
	- Track per-window re-park count and timestamps: ignore 2 s post-park settle noise and 5 s `Cmd-H` bulk unhides. After 3 consecutive undone re-parks, re-home the window onto the visible workspace. If that repeats within 5 minutes, mark the window exempt from parking for the session (reference: `Spaceman` `src/app/parking/table.rs`).
	- Scan WindowServer layers `0`, `3` (JetBrains `JDialog`), and `8` (AppKit `NSAlert` and `NSModalPanel`) for off-screen windows owned by parked apps, validate via fresh AX lookup, and center rescuable modals on the active display (reference: `Spaceman` `src/app/parking/modal_rescue.rs:609`).

Exit criteria:

- Unit tests cover swept-rect multi-monitor layouts (horizontal, vertical, staggered, fixed-Dock), corrupt journal salvage, and 3-strike exemption.
- Manual test on macOS 27.3: kill Dinky with `kill -9`, and confirm every parked window returns on-screen within 3 seconds.
- Manual test: trigger a save or quit confirmation dialog in a parked app, and confirm the modal centers on-screen.

### Phase 3: Wire activation following, focus hardening, and native tab handoff

Goal: Make Cmd-Tab, Dock clicks, Spotlight, wallpaper clicks, and native macOS tabs work without fighting virtual workspaces.

Prerequisites: Phase 1 complete (can run in parallel with Phase 2).

Tasks:

1. Harden `Sources/dinky/ActivationFollower.swift` (building on `VirtualActivationGate` from `cc54c60` and `2c1afa8`):
	- Remove the legacy native-Space activation follower path once Phase 1 removes `SpaceSwitcher`.
	- Ignore Finder activations whose focused element has subrole `AXDesktop` so clicking the desktop wallpaper never jumps to Finder's workspace (reference: `FlashSpace` `FocusedWindowTracker.swift`).
	- Check `SLPSGetKeyFocusProcess` to detect non-activating panels such as Spotlight or Raycast so they never trigger workspace switches (reference: `Glide` `src/sys/window_server.rs`).
	- Validate `VirtualActivationGate` suppression windows against cross-display bounces (reference: `Yashiki` `FocusIntent` 200 ms same-display and 1000 ms cross-display, `WindowRanger` post-park stale-focus filter).
2. Harden programmatic focus in `Sources/dinky/Focus.swift` and `Sources/DinkyPrivate/`:
	- Where Dinky needs background-process window key focus beyond `NSRunningApplication.activate` plus `AXRaise`, call `SLPSPostEventRecordTo` with a `0x100`-byte zeroed buffer and click coordinates `(300_000, 300_000)`, guarded by a 3-consecutive-failure circuit breaker (reference: `Loop` `SkyLightToolBelt.swift:110`, `Spaceman` `single_window.rs`, `komorebi-for-mac` `skylight.rs`). Never pass `0xFF` padding or `(-1, -1)`.
3. Upgrade native tab replacement in `Sources/dinky/Tabs.swift`:
	- Cross-check arriving windows against WindowServer `optionAll` history to distinguish native tab switches from freshly opened standalone windows, add a 1 s tab handoff hold before rules or default-float claim the window, and add 3-cycle settle for Ghostty (reference: `Spaceman` `src/reconcile.rs:211`, `tab_handoff.rs`).

Exit criteria:

- Cmd-Tab and Dock clicks switch cleanly to parked apps across displays. Clicking empty wallpaper does not switch to Finder. Opening Spotlight does not switch workspaces.
- Switching native tabs in Ghostty, Safari, Finder, and Terminal preserves tile position and split ratio without creating duplicate tiles.

### Phase 4: AX throughput, macOS 27 shrink fixes, and sleep, wake, and hotplug safety

Goal: Keep workspace switching fast when Chromium, Electron, or IDE processes stall, and prevent layout corruption across sleep, screen lock, and display unplug or replug.

Prerequisites: Phases 1 through 3 complete.

Tasks:

1. Upgrade AX throughput and stall isolation in `Sources/dinky/FrameApplier.swift` and `Sources/DinkyLayout/FrameScheduler.swift`:
	- Hoist `AXEnhancedUserInterface = false` once per switch or layout burst with a 250 ms idle restore cooldown, cache apps returning `attributeUnsupported`, and skip toggling when the target frame already matches within tolerance (reference: `OmniWM` `AppAXEnhancedUIWriteScope.swift`, `Rift` `enhanced_ui.rs`, `Spaceman` `apply.rs:523`, `WinMux` `MacAppFrameSetting.swift`).
	- Enforce show-before-hide ordering during every workspace switch so incoming windows appear before outgoing windows park (reference: `AeroSpace`, `Tatami`).
	- Add per-PID EWMA latency tracking and a 0.5 s hang / 5 s backoff circuit breaker so one stalled app cannot degrade sibling PIDs (reference: `Defi` `AXFrameCoordinatorWrites.swift`, `DockDoor` `AXUIElement.swift`).
	- Add `Spaceman`'s 350 ms `Unanswered` fast-fail classification that preserves cached `AXUIElement` handles so rollback park writes still queue when the app resumes (`src/macos/apply.rs:241, 607`).
	- Run Probe 2 from [research/virtual-workspaces/probes.md](research/virtual-workspaces/probes.md) on macOS 27.3. If the bottom-edge shrink refusal reproduces, add `mimi`'s 24 pt shrink undershoot (`internal/native/window.m:809`) to `FrameApplier.swift`.
2. Add sleep, screen lock, and display hotplug protection in `Sources/dinky/SleepWakeBarrier.swift`, `Sources/dinky/DisplayModel.swift`, and `Sources/dinky/Coordinator.swift`:
	- Add a ref-counted suspension barrier covering `willSleep`, `didWake`, screen lock (`loginwindow` active or `sessionDidResignActive`), and session switches (reference: `Tatami` `layoutSuspensionReasons`, `AeroSpace` `closedWindowsCache`).
	- Pause inaccessible-window retirement while asleep or locked (30 s grace timer, reference: `Spaceman` `inaccessible.rs`).
	- On wake, require stable display topology observed twice plus a passing AX canary before re-enabling layout writes, then trigger high-priority hidden-window reassertion to fix macOS wake drift (reference: `WindowRanger` `WakeReconciliationPolicy`, `DockDoor` wake canary, `WinMux` `mergeRefreshEvents`).
	- Record `orphanedFromDisplayUUID` per workspace and window so unplugging and replugging an external display restores workspaces to their original monitor (reference: `Yashiki` `orphaned_from`).
	- Add a 30 s departure-burst guard against logout termination storms so quitting macOS does not corrupt saved workspace state (reference: `KiwiDesk` `LogoutRollback`).

Exit criteria:

- Switching between a 4-window workspace containing Chrome or VS Code and a terminal workspace completes without stutter and never blocks sibling apps when one PID is paused with `SIGSTOP`.
- Locking the screen, sleeping the Mac, and unplugging and replugging an external display preserve all virtual workspace assignments and keep parked windows parked.

### Phase 5: Trackpad swipes and optional smooth transitions

Goal: Enable 3-finger or 4-finger trackpad workspace switching without breaking native Mission Control.

Prerequisites: Phase 1 and Phase 4 complete.

Tasks:

1. Phase 5a (Pure public dual-`CGEventTap` swipes in `Sources/dinky/Swipe.swift`):
	- Replace Dock-swipe tracking with `Spaceman`'s dual-tap engine (`src/macos/swipes.rs`, `src/swipe/suppress.rs`): a `.listenOnly` `NSEventType.gesture` tap reading `NSTouch` deltas paired with an O(1) fail-open `.defaultTap` on `CGEventType.scrollWheel` alone (150 ms peel-off window, 600 ms momentum deadline, 2.0 horizontal dominance ratio, three-finger-drag immunity).
	- Route recognized horizontal swipes directly to `VirtualCommand.run` (`workspace prev` or `workspace next`) on the display under the pointer.
	- Document in onboarding and settings that users should assign macOS's native "Swipe between full-screen applications" to the other finger count or turn it off.
2. Phase 5b (Optional native gesture suppression via `MultitouchSupport`):
	- Gate behind an opt-in config flag. Run Probe 3 from [research/virtual-workspaces/probes.md](research/virtual-workspaces/probes.md) on macOS 27.3 before shipping.
	- Combine `Rift` and `Loop`'s `MultitouchSupport` plus 60 ms hold-replay-drop `CGEventTap` arbitration with `MiddleDrag`'s wake-safe teardown (`os_unfair_lock` callback gate, unregister before `MTDeviceStop`, `MTDeviceIsRunning` guard, 1.0 s wake delay).
3. Phase 5c (Optional smooth transition feedback):
	- Default to instant show-before-hide AX swaps paired with the Phase 6 Tier 1 Workspace HUD (zero Screen Recording permission).
	- If smooth 120 Hz sliding is requested later, implement `Defi`'s `RibbonProxyRenderer` (fullscreen `CALayer` proxy overlay at `alpha = 0.999` with empty `SLSSetWindowEventShape`, committing real AX positions once on settle) after verifying Probe 4.

Exit criteria:

- Horizontal 3-finger or 4-finger swipes switch virtual workspaces reliably without scrolling the underlying window.
- Vertical 4-finger Mission Control gestures remain responsive with zero tap freezes across 10 sleep and wake cycles.

### Phase 6: Workspace HUD and Mission Control overview replacement

Goal: Give users full visibility into all virtual workspaces without relying on native Mission Control per Space.

Prerequisites: Phases 1 through 4 complete.

Tasks:

1. Tier 1 default (zero Screen Recording permission) in `Sources/dinky/WorkspaceHUD.swift`:
	- Prewarm a non-activating floating `NSPanel` (`.canJoinAllSpaces`, `.fullScreenAuxiliary`, `.transient`) displaying each display's virtual workspaces, tile layout wireframes, and app icons (reference: `Spaceman` `agent/src/hud.rs`, `AeroOverlay`).
	- Show on workspace switches and interactive swipe scrubs; support keyboard and pointer jump to any workspace or window.
2. Tier 2 opt-in (Screen Recording permission) in `Sources/dinky/OverviewPanel.swift`:
	- Use public `ScreenCaptureKit` (`SCContentFilter(desktopIndependentWindow:)`, `onScreenWindowsOnly: false`, `ignoreGlobalClipSingleWindow: true`) to capture parked windows directly without unparking them (verify via Probe 4).
	- Display cached thumbnails on frame 1 so the overview opens with zero blank delay, then upgrade visible workspace cards to throttled 5 to 15 fps `IOSurface` to `CALayer` `SCStream` feeds inside a 96 to 128 MB LRU cache (reference: `Paneru` `overview/`, `OmniWM` `OverviewPreviewStream.swift`, `WindowRanger` `WorkspacePreview.swift`).
	- Support keyboard navigation and drag-and-drop window reassignment across workspaces and displays in a Core Animation grid (reference: `Rift` `mission_control.rs`).

Exit criteria:

- Tier 1 HUD opens in under 16 ms without requesting Screen Recording permission.
- Tier 2 Overview displays live thumbnails of parked virtual workspaces, falls back cleanly to Tier 1 if Screen Recording is revoked, and stays under the configured memory cap.

## Guardrails: patterns to reject in code review

Reviewers should reject pull requests that introduce any of these proven macOS 27.3 failure modes (full analysis in [research/virtual-workspaces/pitfalls-and-conflicts.md](research/virtual-workspaces/pitfalls-and-conflicts.md)):

- Calling `SLSBridged*Operation` or Dock injection for Space mutation under SIP.
- Using `NSRunningApplication.hide()` as the workspace hiding method.
- Wrapping foreign-app AX writes in `SLSDisableUpdate` and `SLSReenableUpdate`.
- Toggling `AXEnhancedUserInterface` per frame or per single write instead of per burst.
- Calling `SLPSPostEventRecordTo` with a `0xF8` buffer, `0xFF` fill bytes, or point `(-1, -1)`.
- Tapping `CGEvent` gesture types 29 through 32 actively without bounded 60 ms hold-replay-drop arbitration.
- Stopping `MultitouchSupport` devices without unregistering callbacks first and checking `MTDeviceIsRunning`.
- Calling `MainActor.assumeIsolated` inside a high-frequency `CGEventTap` callback.
- Relying on `SLSWindowIteratorGetAttributes` (returns 0 since macOS 26.3) or `SIGKILL` signal handlers in the main process.