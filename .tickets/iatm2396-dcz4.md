---
id: iatm2396-dcz4
status: in_progress
deps: []
links: []
created: 2026-12-14T12:33:46Z
type: bug
priority: 1
assignee: Mikkel Malmberg
external-ref: gh-96
tags: [spaces, macos-27.3, investigation]
---
# Investigate and track macOS 27.3 bridged Space rejections

Track evidence, confirmed vs unknown behavior, and isolated verification for macOS 27.3 WindowManager rejections of SkyLight bridged Space operations with SIP enabled (GitHub #96).

## Policy Constraints
- SIP stays fully enabled (no Dock scripting addition / `csrutil enable --without debug`).
- No whole-app `SLSProcessAssignToSpace` fallback for per-window moves (moves all windows of the app and pins future windows until exit; decided in gh-96 comment `IC_kwDOUtaoQ88AAAABysI2TA`).
- `main` already includes arrival verification in `Sources/dinky/Dispatcher.swift` and WindowManager rejection log scanning (gated to 27.3+) in `Sources/dinky/Doctor.swift` (commits `05d4cc0`, `1239946`).

## Evidence by Build & Source (checked 2026-12-14)
- **macOS 27.3 beta 2 (`26C5047e`, SIP enabled)**:
  - `mikker/Dinky#96` (https://github.com/mikker/Dinky/issues/96): tracks bridged move rejection; comment `IC_kwDOUtaoQ88AAAABysI2TA` documents diagnostics in `05d4cc0`/`1239946` and rejects whole-app fallback.
  - `asmvik/yabai#2853` (https://github.com/asmvik/yabai/issues/2853): `SLSBridgedMoveWindowsToManagedSpaceOperation` silently fails (exits 0, window stays on original Space); WindowManager logs `[com.apple.windowmanagement:xpcconnection] Rejecting bridged window management operation SLSBridgedMoveWindowsToManagedSpaceOperation from (<pid>) yabai`. Older `SLSMoveWindowsToManagedSpace` returns error 3 from a normal client (only works from Dock via SA with partial SIP disable). `SLSProcessAssignToSpace` works with SIP on for whole-app routing only (`afowic`).
  - `asmvik/yabai#2832` (https://github.com/asmvik/yabai/issues/2832#issuecomment-7178416434): static inspection of `26C5047e` WindowManager binary reports `-[AppKitApplicationConnection performAsynchronousBridgedWindowManagementOperation:]` and its synchronous variant log rejection and return unconditionally without checking caller, TCC, code signing, or SIP.
  - `karinushka/paneru#511` (https://github.com/karinushka/paneru/issues/511): live SIP-enabled WindowManager logs confirm rejections of `SLSBridgedMoveWindowsToManagedSpaceOperation` (22x), `SLSBridgedSpaceCreateOperation` (1x, returning `nil`), plus `SLSBridgedShowSpacesOperation`, `SLSBridgedHideSpacesOperation`, and `SLSBridgedManagedDisplaySetCurrentSpaceOperation`. Notes WindowManager strings referencing private Apple entitlements (`com.apple.private.windowmanager.stubs`, `com.apple.private.windowmanager.desktopwindowowner`, unconfirmed).
- **macOS 27.3 build `26C5056a` (retested 2026-12-01, SIP enabled)**:
  - `asmvik/yabai#2853` (`dseehof`, https://github.com/asmvik/yabai/issues/2853#issuecomment-7304488988): `SLSBridgedMoveWindowsToManagedSpaceOperation` still rejected with identical WindowManager log; window remains on original Space.
- **Later macOS 27.3 developer beta (reported 2026-12-04, build/SIP/operation-specific details unspecified)**:
  - `karinushka/paneru#511` (`mmueller41`, https://github.com/karinushka/paneru/issues/511#issuecomment-7425661558): reports only that "the commands still don't work in the latest beta" (no build number, SIP state, or move-specific confirmation; treated as unspecified, not confirmed).
- **Upstream status (2026-12-14)**:
  - `asmvik/yabai` `master` through `b96339d` (2026-12-03) has no SIP-enabled fix (`#2853`, `#2832` open). `asmvik/yabai#2826` (`retX0` standalone loader) still requires `csrutil enable --without debug` + root + `debugserver` (not SIP-enabled).
  - No public SIP-enabled per-window move or Space create/destroy workaround found in yabai, paneru, or bobrwm.

## Confirmed vs Unknown Matrix (SIP Enabled)
- **Move (`Sources/DinkyPrivate/move.m`, `SLSBridgedMoveWindowsToManagedSpaceOperation`)**: **Confirmed rejected** on `26C5047e` and `26C5056a`; later 2026-12-04 beta status is **unspecified** (no build/SIP/move-specific evidence). Not yet live-verified with `dinky` itself on 27.3.
- **Create (`Sources/DinkyPrivate/spaces.m`, `SLSBridgedSpaceCreateOperation`)**: **Confirmed rejected** on `26C5047e` (`paneru#511`, returns `nil`; consistent with `yabai#2832` sync dispatcher analysis). **Unknown** on `26C5056a`/later builds and **untested** in `dinky` (`dinky_create_space` returns `0` on `nil`, while `dinky_can_manage_spaces()` still returns `true` for `@available(macOS 27.0, *)`).
- **Destroy (`Sources/DinkyPrivate/spaces.m`, `SLSBridgedSpaceDestroyOperation` via `-performWithWMBridgeDelegate`)**: **Unknown / untested directly** on any 27.3 build; strongly expected to fail because `-performWithWMBridgeDelegate` routes through the same rejected WindowManager bridge. Note `dinky_destroy_space()` currently returns `true` unconditionally without verifying removal.
- **Switch (`Sources/DinkyPrivate/switch.m`)**: Does not call `SLSBridged*` operations (source-verified); needs a sanity check on 27.3.

## Current Blocker (2026-12-14, read-only check)
- Host is macOS `27.2.1` (`26B131`), SIP enabled.
- Local Tart inventory (`tart list`) has no macOS 27.3 VM or 27.3 cached base image (only 27.2 / 27.2.1 and earlier templates).
- `cirruslabs/macos-image-templates` latest published release is `27.2` (2026-10-31); no `27.3` Tart base image was found in checked sources (`tart list`, `cirruslabs/macos-image-templates` releases).
- No local 27.3 VM is available for live verification.

## Design

## Safe Isolated Test Plan (once a 27.3 VM is available)
1. Provision a dedicated disposable Tart VM (e.g. `dinky-96-27.3`) on macOS 27.3 with SIP fully enabled. Do not touch the host, `dinky`, or `dinky-88-27.2.1` (used by other lanes such as #119).
2. Build `build/dinky.app` locally and copy it into the disposable 27.3 guest manually per `scripts/verify-96-runbook.md` (do not use `scripts/vm-install.sh`, which hardcodes `tart ip dinky` and kills/replaces the existing VM app), granting Accessibility only inside the guest.
3. Record exact guest `sw_vers`, `csrutil status`, and dinky commit SHA.
4. Exercise each operation in isolation with disposable windows/Spaces inside the VM:
   - **Move**: run `dinky move-window-to-workspace <N>` on a test window; verify `Dispatcher.swift` reports arrival failure, window stays on source Space, and `dinky doctor` within 10m reports `SLSBridgedMoveWindowsToManagedSpaceOperation`.
   - **Create**: trigger `dinky_create_space` (startup/reload with fewer Spaces than configured workspaces); verify whether it returns `0`, whether WindowManager logs `SLSBridgedSpaceCreateOperation` rejection, and whether `dinky doctor` surfaces it.
   - **Destroy**: trigger `dinky_destroy_space` on a disposable Space; verify whether the Space remains and whether WindowManager logs `SLSBridgedSpaceDestroyOperation` rejection despite `dinky_destroy_space()` returning `true`.
   - **Switch**: run `dinky workspace <N>` across existing Mission Control Spaces to confirm `switch.m` still works on 27.3.
5. Delete or stop the disposable 27.3 VM after capturing logs.

## Next Actions
1. Watch for a `27.3` Tart base image (`cirruslabs/macos-image-templates`) or explicit approval to provision an isolated 27.3 test VM.
2. Watch `asmvik/yabai#2853` and `karinushka/paneru#511` for later 27.3 beta/RC/release behavior or any new SIP-enabled API discovery.
3. After live 27.3 verification, decide whether to update `dinky_can_manage_spaces()`, `dinky_destroy_space()` verification, and `Doctor.swift` desktop capacity guidance to fall back cleanly to manual Mission Control desktop management on 27.3+.

## Acceptance Criteria

- Live verification completed in an isolated disposable macOS 27.3 VM with SIP enabled, recording exact `ProductVersion`, `BuildVersion`, and `csrutil status`.
- Confirmed-vs-unknown matrix updated with live `dinky` results for: (1) `SLSBridgedMoveWindowsToManagedSpaceOperation`, (2) `SLSBridgedSpaceCreateOperation`, (3) `SLSBridgedSpaceDestroyOperation`, (4) `switch.m` Space switching, and (5) `dinky doctor` rejection detection.
- Explicit follow-up decision recorded (and implementation tickets filed if needed) for graceful 27.3+ degradation of Space create/destroy (`dinky_can_manage_spaces`, `dinky_destroy_space`, `Doctor.swift` capacity checks) and per-window move messaging, while keeping SIP enabled and rejecting whole-app fallback.
- GitHub issue #96 updated with live 27.3 findings in a separate authorized step.

## Notes

**2026-12-15T07:50:30Z**

macOS 27.3 (26C62), direct user report: window moves fail. dinky doctor (CLI dev (0), app running) observed WindowManager rejecting both SLSBridgedMoveWindowsToManagedSpaceOperation and SLSBridgedSpaceDestroyOperation for dinky. This supersedes the earlier unknown destroy status for this build. No create rejection in this sample: creation and switching still unverified on 26C62. SIP state and running app revision not established. 4 desktops for 4 workspaces on one display, 2 for 1 on the other; surplus is consistent with a removal attempt. MRU ordering warning is separate. Prioritize manual-desktop mode and avoiding repeated waits for rejected moves.

**2026-12-15T09:06:56Z**

2026-12-15 disposable VM macOS 27.3 26C62 arm64, csrutil enabled, Dinky 0.34 (590), single display. Supersedes earlier unknowns. Normal Dinky switching worked both ways. WindowManager explicitly rejected all three bridged operations: target move left both windows in place, create left 2 Spaces for 3 workspaces (doctor incorrectly says capacity OK), destroy left extra empty desktop after 2s wait. Doctor detected all three rejections. Dinky Dock swipe failed with mouse held. Simulated TextEdit titlebar hold + System Events Ctrl+Left/Right + release: 6/6 adjacent moves across two desktops, including no nudge; sibling stayed put, live/model/debug agreed, automatic retiling worked. Plain HID CGEvent control flag alone failed. Next: manual desktop management on affected OS, prototype native hotkey transport for explicit moves only; verify permissions, custom titlebars, multiple hops, interruptions and displays before integration. No public update yet. Test guest deleted.
