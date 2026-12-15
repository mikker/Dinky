# Manual Verification Runbook: Issue #96 (macOS 27.3+ Bridged Space Ops)

Reproducible SIP-on manual check for the three SkyLight bridged operations tracked in #96:
1. Per-window move: `SLSBridgedMoveWindowsToManagedSpaceOperation` (`Sources/DinkyPrivate/move.m`)
2. Space creation: `SLSBridgedSpaceCreateOperation` (`Sources/DinkyPrivate/spaces.m`)
3. Space removal: `SLSBridgedSpaceDestroyOperation` via `-performWithWMBridgeDelegate` (`Sources/DinkyPrivate/spaces.m`)

Run each check **separately** and note timestamps so `WindowManager` rejections stay unambiguous.

## Safety & Caveats

- **Disposable single-display guest only — never on your host.** Run all checks inside a disposable macOS 27.3+ guest with a single display, a known clean test config (`workspaces = 2`), and 2 existing numbered user Spaces on that display.
- **Keep SIP on** (`csrutil status` → `enabled`). Never disable SIP or install scripting additions.
- **Do not use the repo VM scripts:**
  - `scripts/vm-install.sh` hardcodes `tart ip dinky` and kills/replaces the app in the existing `dinky` VM — do not use it.
  - `scripts/vm-setup.sh` deletes and re-clones the `dinky` VM (and hardcodes `/Users/mikker/dev/dinky/.build/debug/dinky`).
  - `scripts/vm-fuzz.sh` kills `dinky`, `TextEdit`, and `Safari`.
  Copy the built app/binary into your disposable guest manually instead.
- **Single config backup/restore:** back up `~/.config/dinky/dinky.toml` once before editing and restore it once in Cleanup.
- **`ConfigWatcher`** (`Sources/dinky/AppState.swift`) may auto-reload `~/.config/dinky/dinky.toml` on save before `dinky reload-config`.
- **Privacy:** omit window titles and unrelated log lines when posting evidence.

## 0. Baseline (Inside Disposable Guest)

```bash
sw_vers && uname -m && csrutil status && dinky version
```

Start `dinky` in the guest with captured stdout/stderr (foreground `./build/dinky.app/Contents/MacOS/dinky app 2>&1 | tee /tmp/dinky-96.log`, or launched bundle logging to `~/Library/Logs/dinky.log`). Then confirm the single-display, 2-Space baseline:

```bash
dinky doctor
dinky list-workspaces --all --format '%{workspace} | m=%{monitor-id} | vis=%{workspace-is-visible}'
```

Confirm `mru-spaces` is off (per `dinky doctor`) and exactly 2 numbered workspaces exist on the single display.

## 1. Per-Window Move (SIP-On + Same-App Sibling)

1. Switch to Workspace 1 (`dinky workspace 1`) and open **two windows of the same app** (e.g. two TextEdit docs: target + sibling).
2. List IDs without titles and export `WID_TARGET` / `WID_SIBLING`:
   ```bash
   dinky list-windows --all --format '%{window-id} | ws=%{workspace} | %{app-bundle-id}'
   export WID_TARGET=101 WID_SIBLING=102  # replace with IDs from above
   ```
3. Run the targeted move and record exit code + output:
   ```bash
   date -u && dinky move-window-to-workspace 2 --window-id "$WID_TARGET"; echo "exit=$?"
   ```
   *(Optional: focus `WID_TARGET` and also test `dinky move-window-to-workspace 2 --follow`.)*
4. Compare CLI vs coordinator model (`space`) vs live WindowServer (`live-space`) vs independent `debug windows`:
   ```bash
   dinky list-windows --all --format '%{window-id} | ws=%{workspace} | %{app-bundle-id}' | grep -E "^(${WID_TARGET}|${WID_SIBLING}) "
   dinky debug-state | python3 -c 'import json,os,sys; d=json.load(sys.stdin); ids={int(os.environ["WID_TARGET"]),int(os.environ["WID_SIBLING"])}; print("workspaces:", d["workspaces"]); [print(w["id"], w["bundle-id"], "model=", w["space"], "live=", w["live-space"]) for w in d["windows"] if w["id"] in ids]'
   dinky debug windows | grep -E "^wid=(${WID_TARGET}|${WID_SIBLING}) "
   ```
5. Visual check: `dinky workspace 2` (target present, sibling absent?), then `dinky workspace 1` (sibling stayed?).
6. Capture diagnostics within 10 minutes (`Doctor.swift` scans `--last 10m` on macOS 27.3+):
   ```bash
   dinky doctor
   /usr/bin/log show --last 10m --style compact \
     --predicate 'process == "WindowManager" AND eventMessage CONTAINS[c] "Rejecting bridged window management operation"'
   ```
   If the move failed with no narrow match, broaden once:
   ```bash
   /usr/bin/log show --last 10m --style compact \
     --predicate 'process == "WindowManager" AND eventMessage CONTAINS[c] "SLSBridged"'
   ```

**Pass:** exit 0, `WID_TARGET` on ws 2 across CLI/`live-space`/`debug windows`/visual, `WID_SIBLING` still on ws 1, no rejection. **Fail:** exit 1 (or any `cli`/`model` vs `live-space`/`debug windows` mismatch) or `WID_SIBLING` also moved (whole-app side effect).

## 2. Isolated Space Creation (`SLSBridgedSpaceCreateOperation`)

1. Back up the guest test config **once** and inspect the starting user Space count (`K`, expected `2`):
   ```bash
   cp ~/.config/dinky/dinky.toml /tmp/dinky.toml.bak-96
   dinky debug-state | python3 -c 'import json,sys; d=json.load(sys.stdin); print("workspaces:", d["workspaces"]); [print(x["uuid"], "user-spaces:", x["user-spaces"]) for x in d["displays"]]'
   ```
2. Note `date -u`. Edit `~/.config/dinky/dinky.toml` to set `workspaces = 3` (`K + 1`), then run `dinky reload-config` (if `ConfigWatcher` didn't already reload).
3. Verify new Space in `debug-state` (`user-spaces`), `dinky list-workspaces --all`, Mission Control (`Control-↑`), `dinky doctor`, `log show --last 5m` (predicate above), and filtered app log:
   ```bash
   grep -E 'workspaces:|displays:|spaces:' /tmp/dinky-96.log | tail -n 20
   ```
   Look for `workspaces: created Space <id>` vs `workspaces: could not create a Space` / `spaces: create returned ...`.

## 3. Isolated Space Removal (`SLSBridgedSpaceDestroyOperation`)

**Precondition:** one extra **empty** user Space beyond `K` (from Check 2, or added manually in Mission Control `Control-↑` → `+` if Check 2 failed). `WorkspacePlan` only removes unbound empty Spaces (no normal/minimized windows).

1. Note `date -u`. Edit `~/.config/dinky/dinky.toml` back to `workspaces = 2` (`K`) and run `dinky reload-config`.
2. Verify Space disappeared from `debug-state` (`user-spaces`), `dinky list-workspaces --all`, and Mission Control; run `dinky doctor`, `log show --last 5m`, and:
   ```bash
   grep -E 'workspaces:|displays:|spaces:' /tmp/dinky-96.log | tail -n 20
   ```
   Look for `workspaces: removed Space <id>` vs `workspaces: could not safely remove Space <id>` / `displays: removal stopped:`.

## 4. Cleanup

Restore the single backup **once** and reload:

```bash
mv /tmp/dinky.toml.bak-96 ~/.config/dinky/dinky.toml
dinky reload-config
```

Remove any leftover empty test Space in Mission Control (`Control-↑`), close the two test windows, and delete `/tmp/dinky-96.log` after saving evidence.

## 5. Evidence Format (for Issue #96)

```markdown
- **Env:** Disposable single-display guest (`arm64`/`x86_64`), macOS `<ver> (<build>)`, SIP `<enabled>`, `dinky <ver>` (`<sha>`)
- **Check 1 (move + sibling):** PASS/FAIL — exit `<code>`, target model/live/debug=`<ids>`, sibling=`<ids>`, visual=`<ok/fail>`
- **Check 2 (create):** PASS/FAIL — `user-spaces` `<before>` → `<after>`
- **Check 3 (remove):** PASS/FAIL — empty unbound Space `<id>` removed? `<yes/no>`
- **`dinky doctor`:** `<bridged status line + errors/warnings count>`
- **`WindowManager` rejections:** `<filtered Rejecting bridged ... lines or none>`
- **App log (`workspaces:`/`spaces:`):** `<filtered lines only>`
```

## 6. Standalone Space-Drag Experiment CLI (`just drag-space`)

Experimental standalone helper for #96 — **not integrated into the Dinky app**. It tests moving a single window to an adjacent Space by holding `leftMouseDown` on a blank title bar area under the user's cursor (no cursor warp, no drag nudge), triggering `System Events` `Control+Left`/`Control+Right` (`key code 123`/`124 using control down`), releasing `leftMouseUp` after the switch, and verifying the target window's live Space changed.

### Usage

Compiles on demand into `build/drag-space` from a fresh pull:

```bash
just drag-space right
just drag-space left
just drag-space right --dry-run
just drag-space --help
```

During the fixed 3-second countdown, aim your cursor at a **known blank draggable area of the intended window's title bar** (at least `80pt` from the left edge to clear traffic lights, within `4..36pt` from the top edge, and not on tabs or controls) and release all mouse buttons and modifier keys.

Options:
- `--dry-run`: runs permission preflight, countdown, and target validation without posting any mouse or keyboard events.
- `-h`, `--help`: prints usage and exits.

### Required Permissions

Grant both permissions to the terminal running `just drag-space`:
1. **Accessibility** (`System Settings → Privacy & Security → Accessibility`) — required to validate UI elements and post `leftMouseDown`/`leftMouseUp`.
2. **Automation → System Events** (`System Settings → Privacy & Security → Automation`) — preflighted with a read-only query *before* countdown and mouse down.

Also ensure macOS Mission Control keyboard shortcuts **Move left a space** (`⌃←`) and **Move right a space** (`⌃→`) are enabled in `System Settings → Keyboard → Keyboard Shortcuts → Mission Control`.

### Safety Guards & Multi-Monitor Behavior

- **No cursor warp:** operates strictly at the pointer's current global coordinates (works on primary or secondary displays).
- **Fail-closed hit-test & AX validation:** uses WindowServer hit-testing (`SLSFindWindowAndOwner`, no window-list fallback), rejects non-normal overlays (`layer != 0`), system UI (`Dock`, `WindowServer`, `Control Center`, `Notification Center`), small windows, and points outside the narrow blank titlebar band (`x >= 80pt`, `y` in `4..36pt`). Accessibility lookup must succeed, match the target window's PID, and report a safe titlebar role (`AXWindow`, `AXToolbar`, `AXGroup`, or `AXStaticText`).
- **Pre-down recheck & input idle guard:** aborts if any mouse button or modifier (`Shift`, `Control`, `Option`, `Command`) is held, and rechecks cursor stability, idle inputs, and the same hit window ID immediately before `leftMouseDown` after AX lookup.
- **Single guaranteed mouse-up & signal safety:** precreates both `leftMouseDown` and `leftMouseUp` events before pressing, prints nothing while the button is held, ignores `SIGPIPE`, and catches `SIGINT`/`SIGTERM`/`SIGHUP`/`SIGTSTP` (`Ctrl-Z`) to kill `osascript` and release the mouse cleanly. No blind retries.
- **Strict live Space verification:** rejects unknown or multi-Space targets (e.g. windows assigned to All Desktops) and exits `0` only after confirming the target display's active Space changed and the target window arrived solely on that new Space.

### Limitations

- **Adjacent Space only:** moves one Space left or right on the target window's display; fails if already at the edge Space or if `⌃←`/`⌃→` shortcuts are disabled/remapped.
- **Title bar variability:** apps with custom/chromeless toolbars, dense tab bars, or non-standard AX hierarchies may fail validation or ignore `leftMouseDown` unless aimed at a genuinely draggable blank area.
- **Standalone experiment only:** does not update Dinky's internal workspace model or integrate with `dinky move-window-to-workspace`.

