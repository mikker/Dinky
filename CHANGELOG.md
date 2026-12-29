# Changelog

## Unreleased

### Menu bar

- `[menu-bar] workspaces = 'non-empty'` shows every workspace with windows, plus the focused one, as badges in the menu bar; `'all'` shows every workspace. The default `'current'` keeps the focused workspace's number. `[menu-bar.labels]` gives workspaces short labels, such as `5 = 'T'`.

### Layout

- `[master] stack-layout = 'accordion'` starts the master layout's stack as an accordion instead of tiles. `layout tiles` and `layout accordion` still switch it, and a config reload keeps that choice unless the setting itself changed.
- `[workspace.N.master]` and `[workspace.N.display.<pattern>.master]` set the master layout's `size`, `side` and `stack-layout` for one workspace, or for it on matching displays. A key left out takes the next level's value: display, then workspace, then `[master]`.

### Fixes

- Borders keep up with workspace switches. The borders of windows leaving now go before the windows are parked, and the borders of windows arriving appear where the windows land, not in the parking corner. Switching quickly no longer leaves borders around windows already parked (#146).
- A container whose tile rounds half a point short of its windows' minimum sizes keeps those minimums, instead of splitting evenly and pushing a window past the display edge (#129).
- In the scrolling layout, columns scrolled out toward an adjacent display stay behind the visible columns instead of being raised over them (#128).

## 0.35

**Upgrading to 0.35: no native Spaces on any macOS version.** macOS 27.3 broke the private APIs dinky used to switch Spaces and move windows. With virtual workspaces, you can reliably switch workspaces and move windows between workspaces and displays. **On macOS before 27.3, stay on 0.34 if you need native Spaces.**

This is unfortunate but it is the reality of the prison we choose to live in. Onwards, nerds.

- Even in the default 0.34 config, remove `follow-space-order` and the entire `[swipe]` section. Remove `workspace-changing` from `[hooks]` if present. These settings now prevent the config from loading. Use `workspace-changed` for commands that should run after a switch.
- Remove `dinky recover` from scripts. The next launch brings parked windows back after a crash.
- On macOS 27.3 or later, if you used Choose Apps, remove dinky from System & App Protection Override and add it again with Override System Protections.

### Workspaces

- All workspaces share one desktop. dinky shows one per display and parks the other windows in a bottom corner, leaving a sliver visible. Mission Control and App Exposé show them all. There's no desktop setup or Spaces slide.
- `workspace`, `move-window-to-workspace` and `move-window-to-display` reply when the switch or move is done.
- Cmd-Tab, Dock clicks and launchers switch workspaces only if all the app's windows are on hidden workspaces. On an empty workspace, the keyboard stays on the desktop.
- New windows stay on the display where the app opened them unless a rule moves them.
- `enable off` and quitting bring parked windows back but no longer restore pre-tiling positions or sizes. The Restore menu item is gone.

### Access

- On macOS 27.3 or later, dinky guides you through granting access to all apps, pauses without it and resumes without a relaunch.
- `dinky doctor` checks the running app's access instead of the terminal's and drops the Spaces checks. `debug-state` now includes access.

### Fixes

- Dragging a tiled window onto another display moves it to the workspace showing there instead of snapping back. With `[drag] split-trigger`, it can split a tile there too.
- When a window refuses a size, dinky now checks its minimum right away so it spends less time overlapping its neighbor.
- Windows in a crowded stack no longer shrink to nothing when their minimum sizes leave room only for the gaps.
- `layout` with `--window-id` changes that window's container without moving focus within its workspace.

## 0.34

### Fixes

- Directional focus and swipes no longer skip visible neighbours in `auto` layouts, including nested containers and accordions (#130).
- On macOS 26, a waiting workspace can use a free desktop to its left or one freed when another workspace changes displays. Existing workspaces stay put (#131).
- In scrolling layouts, the focused column stays in view when you change displays, gaps, accordion padding or tabs, or when a window’s minimum size changes (#132).
- Dragging a window onto another tile to swap them keeps each scrolling column’s width in place. Moving a whole column still takes its width along (#133).

Thanks to Sander Tuin (@sndrgrdn) for all four fixes in this release.

## 0.33

**Upgrading:** Valid configs are unchanged, but invalid TOML anywhere in `dinky.toml` (unquoted words, numbers or dates where a string belongs, or invalid values in previously ignored keys) now reports a config error instead of crashing or being ignored. Quote string values (such as `default-layout = 'tiles'`) or remove obsolete settings.

### Configuration

- `[[rules]]` supports `unless-on-focused-workspace = true` to skip a rule when the app already has another visible window on the focused workspace, keeping windows like Settings with a window moved elsewhere (#103, requested by @exsesx).

### Diagnostics

- `dinky doctor` checks SkyLight bridged move availability and, on macOS 27.3+, reports recent `WindowManager` rejections for `dinky`; failed window moves report where the window stayed and point to `dinky doctor` (#96).

### Performance

- Windows start gliding to their tiles up to a display frame sooner after a command (#109).

### Fixes

- **Layouts:** `move` on a lone window does nothing instead of turning an accordion workspace into tiles (#110); explicit `layout` orientations survive container merges, and returning from an auto-oriented accordion to tiles restores the previous orientation (#111, #117); `flatten-workspace-tree` and layout switches preserve window order in 2×2 dwindle layouts, stacked scrolling columns, and overflowed fixed grids, and edited fixed layouts are no longer mistaken for a smaller grid (#113, #115).
- **Scrolling and resizing:** In scrolling workspaces, the focused column stays in view when a column to its left closes or when `layout` splits it, and resizing or dragging a column when outer gaps leave no room for the strip is ignored instead of breaking column sizes and positions (#114, #123). Dragging a tile edge or using `resize` back after a neighbour hits its narrowest size responds immediately instead of sitting in a dead zone (#118).
- **Focus and Mission Control:** Quitting the focused app refocuses the workspace's next tile when macOS brings Finder's desktop forward with no Finder window open (#119, reported by @g0ben). Leaving Mission Control no longer follows spurious app activations to another workspace or stalls workspace switches while the overview closes (#121).
- **Config and CLI:** Invalid TOML values such as unquoted single-character strings (for example `default-layout = x`) report a config error instead of crashing, and `--format` accepts combining characters right after a variable such as `%{workspace}️⃣` (#112, #122).

Thanks to Sander Tuin (@sndrgrdn) for the glide-timing improvement and the layout, scrolling, resize, Mission Control, format, and config fixes in this release.

## 0.32

### Configuration

- `[borders]` now supports `active-width` for the focused window (use `width = 0` to border only the focused window), and `[[borders.rules]]` can override `width` and `active-width` per window (#102, requested by @g0ben).

### Focus

- New `move-mouse monitor-lazy-center` and `move-mouse window-lazy-center` move the cursor to the centre of the focused display or window unless it is already there, as in AeroSpace (#95, thanks @codeOfDUlbrich).
- New `focused-display-changed` hook runs when focus moves to another display, setting `DINKY_DISPLAY` and `DINKY_PREV_DISPLAY` (#95, thanks @codeOfDUlbrich). Set `focused-display-changed = 'move-mouse monitor-lazy-center'` to have the cursor follow focus between displays.

### Performance

- Hotkeys, Cmd-Tab and Dock switches respond faster, tiling and animations feel smoother, idle CPU use is lower, and unnecessary Space rearrangements are avoided (#107, thanks @exsesx).

### Fixes

- Fixed a brief Space-switch preview flash on macOS 27 (#106, thanks @exsesx).
- A Space switch that macOS never acknowledges now times out after 5 s without movement (10 s at most) instead of locking workspace switching until restart (#108, thanks @exsesx).
- Reopening a hidden or minimized app on another Space (such as Notes) now follows it to its workspace when `follow-app-activation` is enabled (#97, reported by @g0ben).

## 0.31

### Agents

- `dinky skill` prints a guide for coding agents, with a command reference generated from the installed version (#90, thanks @sndrgrdn). Copy `skills/dinky` into your agent's skills folder to have it read the guide.

### Fixes

- Config reloads follow directory moves and symlink retargets anywhere along the config path, including chained dotfiles links (#91, thanks @sndrgrdn).
- Native tab switches preserve the original tile when the previous tab hides first, keeping neighboring tiles in place (#92, thanks @ykisana).

## 0.30

**macOS 26 and earlier:** Add enough desktops in Mission Control (Control–↑) on each display for your configured workspaces. dinky still numbers, switches and tiles existing desktops, but automatic desktop creation and removal now require macOS 27 or later.

### Desktop setup

- A one-time setup window explains manual desktop management, with an Open Mission Control button. Reopen the explanation from Desktop Setup in the menu. Missing desktops are flagged in the menu and `dinky doctor` (#87).

### Configuration

- Config problems appear as read-only warnings in `dinky doctor` and the menu, with suggested replacements where useful. Your config file is never rewritten (#73, thanks @ChrisGVE).
- Renamed keys load with a warning naming the replacement and appear as deprecated in the JSON schema. For example, `[master] orientation` still loads; use `side` instead.
- Warnings cover negative gaps, accordion padding and border widths; noncanonical or duplicate workspace assignments; and workspace tables beyond `workspaces`. Accepted finite values keep their previous behavior. `inf` or `nan` border widths use the default, with a warning.

### Fixes

- Long workspace jumps no longer replay a pending switch when the Dock is slow, preventing jumps past the requested workspace (#86, thanks @crytlig).
- A display change during an arrangement preserves the original workspace identities and window homes for the next run (#87, thanks @ttilberg).
- Both windows in a joined scrolling column stay above parked columns at a display edge, even when one half is already in front (#84, thanks @sigihuber).

## 0.29

### Configuration

- Hide borders on individual windows with `[[borders.rules]]`, including by Accessibility identifier. Border-only reloads update open windows without moving or resizing them, whether floating or tiled (#78, requested by Alberto Malossi @albertomalossi).

### Fixes

- Docking and undocking keep workspace Spaces that survive on their display. A visible Space is removed only after a switch away is confirmed; display logs now include timestamps and before/after Space snapshots (#80, thanks Tim Tilberg @ttilberg).
- Windows an app hides without minimizing no longer leave empty tiles (#79, thanks @sndrgrdn).
- Rounded window borders look more even around the corners (#77, thanks @albertomalossi).
- `dinky doctor` points to System Settings to turn off slow Cmd-Tab Space switching, instead of the one-time onboarding step (#76, thanks @ChrisGVE).

## 0.28

### Fixes

- Borders use a fraction of the memory: about 1.5 MB per window instead of up to 30 MB on Retina displays
- Stop leaking memory as windows move, resize and get listed
- Use less CPU while idle
- A window next to one at its minimum size no longer gets squeezed to nothing and pushed off the display

## 0.27

### Fixes

- Only redraw the menu bar icon when it changes

## 0.26

### Key bindings

- A key binding can be a table, `{ command = 'focus left', exclude-apps = ['com.mitchellh.ghostty'] }`. While an excluded app is frontmost, dinky leaves the key to it, so terminals with their own `ctrl-hjkl` pane navigation keep it (#66, thanks @ChrisGVE).

### Fixes

- `list-windows` shows window titles with just the Accessibility permission, reading them as rules do; before, it needed Screen Recording, which dinky never asks for. A window on a Space not shown since dinky started can still list without a title (#70, thanks @codyo-o).

## 0.25

### Commands

- `--window-id <id>` targets a managed window in workspace/display moves and layout commands, without focusing it first. Workspace `prev`/`next` are relative to that window. Moves keep focus here unless `--follow` shows and focuses the destination (#68, thanks @albertomalossi).

### Fixes

- Moving a focused floating window without `--follow` focuses a tiled window left on its source workspace, when there is one (#68, thanks @albertomalossi).
- Finder folders opened from the Desktop tile once their opening animation finishes, instead of staying floating until dinky restarts (#67, thanks @albertomalossi).
- Closing or minimizing the focused window no longer leaves its Space without keyboard focus: dinky focuses the workspace's next tile, so `focus` commands work without a click. A key press, click, focus command or Space switch right after the close still wins. On macOS 15 this also takes focus back when macOS hands it to the app's window on another display; on macOS 27 dinky can't tell that from a deliberate switch and leaves it (#69, thanks @ivanmilov).
- Layout stacking no longer brings back a window you are minimizing when a slow layout pass finishes during the animation (#69).
- `debug-state` no longer crashes dinky when a window's frame is briefly unavailable during a close or minimize (#69).

## 0.24

**Upgrading scripts:** Raw socket clients must close their writing half after sending a request; a newline no longer submits it. The normal CLI and macOS `nc` already do this. The CLI now rejects replies over 1 MiB: narrow large list queries with filters or `--format`, or use a raw socket client for larger replies.

### Compatibility

- Releases now run on Apple silicon and Intel Macs with macOS 15 or later, including Homebrew installs and automatic updates (#63, thanks @ChrisGVE).
- Onboarding and `dinky doctor` explain that turning off macOS app-activation Space switching persists after quitting, and how to restore native switching for Quicksilver, Cmd-Tab and Dock clicks (#62).

### Layout

- `[master] side = 'center'` puts the master between two balanced stacks on wide displays. New windows alternate right and left; closing windows keeps the stacks even. With just one stacked window, the master stays on the left (#60).

### Configuration

- New `follow-space-order = true` follows Mission Control reordering within each display. Windows stay put; workspace settings follow the new numbers, and the menu bar and hooks refresh. Display assignments still take precedence. Off by default (#58, thanks @ykisana).
- Rules can match `window-identifier` or skip a whole rule with `exclude-window-identifier`, using case-insensitive regexes against Accessibility identifiers. Discover identifiers with `%{window-identifier}` in `list-windows` or in `debug-state` (#59, thanks @albertomalossi).

### Trackpad

- New opt-in `[swipe] enabled = true` moves focus between tiled windows with the Spaces swipe. Before macOS 27, `space-switch = 'instant'` switches Space only past the last window, once your fingers lift. On macOS 27 and later it falls back to native mode (#61).
- Native mode passes the whole swipe to macOS, so a full swipe can both move focus and switch Space. Optional `vertical = true` also moves focus up and down, always natively; Mission Control or App Exposé can open before the last window.

### Fixes

- Accordion peeks shrink in narrow containers to leave usable window content, including beside a wide centered master. Focus stays on a surviving window when centered stacks rebalance.
- Layout writes, animations and restacking pause while a macOS overview is detected. Pending visible layouts apply on exit; disabling or quitting still restores the original windows (#29).
- Multi-line commands longer than 4 KiB, such as `exec-and-forget` scripts, reach the app whole instead of being cut off and answered with `ok` (#64).
- Incomplete socket requests that time out, exceed 1 MiB or contain invalid UTF-8 are rejected without executing a partial command.
- Complete socket requests no longer intermittently fail with a receive timeout when the client closes its writing half during a receive.

## 0.23

### Configuration

- New `lone-window-width` sets a lone window's centred width separately from `fullscreen-width`, at the top level, per display, or per workspace and its display tables. Leave it unset to keep using the resolved fullscreen width (#53).

### Fixes

- Tiles reach the screen's bottom and side edges when the Dock auto-hides. Before, after Mission Control macOS could keep reporting the shown Dock's strip for a minute or more, and tiles shrank to leave it free (#55, thanks @Neubauer-Ralf).
- A tiled window its app moves or resizes on its own after dinky placed it goes back to its tile at once. Before, it stayed where the app put it until the next focus or layout change (#47, diagnosed by @albertomalossi in #54).
- An app or utility that turns Enhanced UI back on no longer makes windows animate and fight dinky's frame writes: dinky checks before every arrangement instead of once per app, and leaves the setting alone while VoiceOver or Switch Control is on. An older arrangement also no longer writes its frames after a newer one was queued (#54, thanks @albertomalossi).

## 0.22

### Layout

- New `fullscreen-width` gives a `fullscreen` window a share of the width, centred, so a terminal or editor on an ultrawide need not span it. A window alone on a workspace takes the same share. Set it at the top level, per display in `[display.<pattern>]`, or per workspace in `[workspace.<number>]` and its display tables (#50).

### Mouse

- Dropping a dragged window can split a tile instead of swapping. With `[drag] split-trigger = 'hold'`, hold the window still over the tile for `split-delay-ms` first; with `'alt'`, `'ctrl'`, `'cmd'` or `'shift'`, hold that key. The window takes the half the pointer is in, and the outline shows which. Off by default; the fixed, master and scrolling layouts only swap.

### Fixes

- `list-windows` no longer lists windows an app has hidden rather than closed, such as a settings window closed with Cmd-W that the app keeps around. Before, they stayed in the list on the workspace they were last shown on (#52).

## 0.21

**Upgrading:** `layout scrolling`, `layout master` and `layout dwindle` no longer parse, so a config binding them fails to load. Write `workspace-layout scrolling`, `master` or `dwindle` instead, and split a cycle like `layout tiles accordion scrolling` into `layout tiles accordion` and `workspace-layout dwindle scrolling`.

### Commands

- `layout` only sets the focused window's container, the stack in a master layout and the column in a scrolling one, or floats and tiles the window, as in AeroSpace. The new `workspace-layout <dwindle|master|scrolling>...` switches the workspace's layout and cycles the same way. The Layout menu follows.
- `workspace-layout dwindle` from a master workspace keeps the stack's mode instead of taking the config's.
- New `%{workspace-layout}` format variable: `dwindle`, `fixed`, `master` or `scrolling`.

## 0.20

### Tiling

- New `master` layout, after Hyprland's: one window, the master, takes `[master] size` of the display (0.6) on the `[master] side` you choose, and the others stack beside it. The first window fills the display alone, the second opens the stack, later ones join its bottom. When the master closes, the top of the stack takes its place; when the stack empties, the master fills the display again. `layout tiles accordion` toggles the stack between tiles and an accordion from any window in it.
- `layout master` switches the focused workspace to the master layout with the focused window as the master, and `layout dwindle` takes a master or scrolling workspace back to its tree. `swap-with-master` swaps the focused window with the master, or the master with the top of the stack. All three are in the Layout menu.

### Configuration

- `follow-app-activation` also takes a table, `[follow-app-activation]` with `enabled` and `exclude-apps`, a list of bundle IDs whose activation dinky never follows to another Space. Use it for a menu bar app whose popover counts as a window, such as Synology Drive Client, which otherwise pulls you to its workspace when you click its icon (#27).

### Fixes

- A browser's picture-in-picture window no longer takes dinky's focus, so `focus left` and friends work with the video playing: focus stays with the tiled window beneath (#13). Before, Chromium browsers kept it above every other window and tagged it like a document window, so dinky took it for the focused one and `focus` answered "no focused window" until it was closed.
- An app that stops responding no longer stalls dinky. Before, a hung frontmost app could stall typing everywhere, since dinky asked it for its focused window twice a second with no time limit; raising its windows blocked the next arrangement, disabling and quitting for seconds; reading a new window's fullscreen button could take six; and an arrangement that waited on it could put an older stacking order back over the latest one. Every question dinky asks an app now gives up within a second, and overlapping windows end up in the order of the latest arrangement.
- Disabled dinky leaves windows and Spaces alone. Before, while off it still ran `[[rules]]` on new windows, moved them to the focused display, and rearranged workspaces on a config reload or display change; a `dinky enable off` sent before Accessibility was granted got lost; and turning dinky back on after a display was plugged in or out while it was off sent windows back to where they were before the change.
- Disabling, quitting and `dinky recover` put windows back where they were when dinky launched. Before, the frames recorded as the originals could already be the tiled ones. A window that could not be put back, because its display was unplugged or its app did not answer, is tried again by the next disable, quit or `dinky recover`, unless you move it by hand first; one app that stops responding during the restore no longer spoils the report for the others; and dinky started disabled leaves windows alone when it quits instead of putting them back where they were when Accessibility was granted.
- Showing, hiding or moving the Dock, or turning menu bar hiding on or off, fits the tiles to the new free area. Before, they kept the old one until something else changed. Windows you moved after a display was plugged in or out also stay put now; before, a later config reload could send them back to where they had been before the display change.
- A window you are dragging stays under the pointer when the layout changes mid-drag, such as when another window opens, and dropping it back where it started leaves its size alone. Before, the layout wrote it back to its tile, and the drop could read as a resize into its new neighbour.
- Switching to an empty workspace stays there with app activation following on. Before, on a Mac where the switch took longer than 300 ms to land, such as an Intel Mac before macOS 27, Finder's activation on arrival was taken for one you asked for, and dinky followed it straight back.
- Switching workspaces on two displays in quick succession lands each display where it was sent. Before, a switch asked for while the other display's switch moved the pointer could be dropped.
- Focus borders show up on the Space you switch to when macOS sends dinky no event for the switch, as with some swipes another app posts. Before, dinky kept drawing borders for the old Space until something else redrew them (#30).
- On macOS before 27, apps that stop drawing while hidden, like Ghostty, show their content after a workspace switch. Before, the switch skipped macOS's animation, so their windows were never told they were visible again. A switch across several workspaces plays the animation once, for the last step.
- A `dinky.toml` that is a symlink is followed properly: a link to a missing file, such as one into a dotfiles checkout not cloned yet, stays a symlink instead of being replaced by the default config, and replacing the link itself, as `ln -sf` or a dotfiles tool does, reloads the config.
- Resizing with the keyboard leaves a window alone when it shares its container with ten or more others, as after `flatten-workspace-tree` with eleven windows. Before, growing it made it vanish.
- `join-with left` and `right` in the scrolling layout put a window into the neighbouring column even when it sits side by side with another inside its column. Before, it joined that other window instead.
- A CLI argument with both `'` and `"` in it, such as a `--format` of `it's "%{app-name}"`, or one starting with a combining accent, reaches dinky as typed. Before, quotes were lost, and some mixes swallowed the flags after it.
- When dinky can't listen to the keyboard, as can happen right after Accessibility is granted, it keeps trying and the menu bar shows `!` with a menu line saying the key bindings are off. Before, the bindings stayed dead until dinky restarted.
- `exec-and-forget` finds Homebrew's commands on Intel Macs, where Homebrew lives in `/usr/local`, and `dinky doctor` says dinky is developed and tested on macOS 27 instead of claiming every build was built against 27.0.

## 0.19

### Tiling

- New `[workspace.<number>.display.<pattern>]` tables give a workspace other settings while it is on one display, such as two fixed columns on an ultrawide and an accordion on the laptop screen. When you dock or undock, the workspace switches layout as it moves.
- Switching workspaces is lighter and no longer sets windows gliding. A switch reads only the workspace you arrive at and lays it out only if something changed there while you were away, so its windows are in place as it shows.
- Dragging a window is lighter, so the drag stays smooth and its border keeps up.

### Key bindings

- `hyper` and `meh` name the usual modifier combinations: `hyper-1` is `alt-ctrl-cmd-shift-1`, and `meh-1` is `alt-ctrl-shift-1`.

### Rules

- New `app-id-regex` key matches the bundle ID by regex, like `app-name` does for the app's name: `app-id-regex = '^com\.jetbrains\.'` covers every JetBrains app with one rule. `app-id` still matches exactly.

### Hooks

- New `display-changed` hook runs when a display connects or disconnects, once the workspaces have moved, with `DINKY_DISPLAYS` and `DINKY_PREV_DISPLAYS` set to how many displays there are now and were before. React to docking and undocking without Hammerspoon.
- `exec-and-forget` has `dinky` itself on `PATH`, so hook scripts can call `dinky` when the app was started from Finder.

### Fixes

- Turning dinky off takes its borders away and leaves window drags alone: no drop outlines, and no swap or resize remembered for when it comes back on.
- dinky keeps tiling a window after its app closes and reopens it, as Slack does when you close its window with Cmd-W and open it again from the Dock.
- Terminal windows shrink again. Terminal sizes its windows in whole rows and columns, so it never lands exactly on its tile; a size now counts as a minimum only when the window comes back at it for two different sizes asked, so that miss no longer passes for one. Minimum sizes saved by earlier versions are forgotten once.
- `move`, `join-with` and `resize` succeed when there is nothing to do, such as `move left` on a window already at the left edge: the CLI prints `move left: nothing to do` and exits 0, so launchers like LeaderKey show no error.
- A `layout` command keeps a `fixed` workspace's template when it leaves its shape alone, such as one that changes nothing or turns the overflow accordion vertical, so later windows still fill the grid.
- Releases say they need Apple silicon, so a dinky built from source on an Intel Mac doesn't offer to update itself to one, and `brew install` stops with a clear message.

## 0.18

### Key bindings

- New `[modifiers]` table picks which key of each modifier pair your bindings answer to: `'both'` (the default), `'left'` or `'right'`. With `alt = 'left'`, left Option runs dinky's bindings and right Option types special characters like `˙` and `≈` as usual.

## 0.17

### Menu

- Layout > Scrolling switches the focused window's workspace to the scrolling layout.

### Fixes

- Switching more than one workspace away no longer stops on the workspaces in between. Before, macOS briefly activated the app on each one it passed, which put that app into the Cmd-Tab order. Multi-step switches are faster too.
- Borders stay on while focus moves during an animation, such as scrolling the scrolling layout. Before, the borders of the window losing focus and the one gaining it blinked off until the windows arrived.
- Switching workspaces works with natural scrolling off. Before, on macOS 27 the swipe went the wrong way and bounced back to the workspace you were on, and following an app from the Dock or Cmd-Tab failed the same way.
- Switching workspaces on macOS before 27 uses the swipe those versions understand. Before, it bounced back there too.

## 0.16

### Tiling

- New `scrolling` layout, after niri and Hyprland: windows open as columns in a row that scrolls past the display edges to the focused one. Columns are 0.49 of the display wide by default, as Omarchy sets them (`[scrolling] column-width`); a lone column fills the display. Columns out of view hang off the edge with a sliver showing, an inner gap from the columns in view, or wait behind the columns in view where another display is beyond.
- `layout scrolling` switches the focused workspace to scrolling and `layout tiles` or `accordion` back, and `layout` with several names now cycles through them: `layout tiles accordion scrolling`.

## 0.15

### Tiling

- New windows open on the focused display, unless a rule moves them.

### Fixes

- An empty workspace activates Finder, even with the desktop turned off, so typing no longer goes to an app on another workspace.

## 0.14

### Install

- The Homebrew cask installs on macOS 15 or later, as the app supports. Before, it asked for a newer macOS.

### Command line

- `dinky -v` prints the version, like `dinky version` and `dinky --version`.

### Fixes

- Switching to an empty workspace keeps focus on its display. Before, macOS could hand focus to a window on another display, so typing and the next `workspace next` went there. `focus-monitor` onto an empty display also takes the keyboard off the other display's window.

## 0.13

### Tiling

- Windows that can't go full screen float on their own, like Finder's copy progress window, About This Mac and Calculator. Terminals and editors that can hide their title bar still tile. Set `float-windows-without-fullscreen = false` to tile them as before, or tile a single app with a `layout tiling` rule.

## 0.12

### Fixes

- Cmd-Tab to an app on another workspace brings that app's window to the front when you get there. Before, another app could stay in front, and for an app with windows on several workspaces dinky could go to the wrong one.

## 0.11

### Fixes

- Obsidian and other Electron apps tile again. Their windows could keep a slot in the layout while staying where they were, with other windows tiling around the empty slot.

## 0.10

### Scripting

- `dinky list-modes --current` prints the binding mode dinky is in, and `mode-changed` hooks get `$DINKY_MODE` and `$DINKY_PREV_MODE`, so a bar can show the mode.

### Menu

- Clear Saved Minimum Sizes in the menu, or `dinky clear-minimum-sizes`, forgets the minimum window sizes dinky has learned for each app, so windows can tile smaller again after an app lowers its minimum.

## 0.9

### Menu

- The menu bar menu has every command: focus, move, join, resize, layout, displays and modes as well as workspaces. Each item shows the key bound to it, and bindings no item covers are listed under Other Key Bindings.

## 0.8

### Fixes

- Sleeping and waking, or anything else that makes displays drop out and come back, no longer piles other workspaces' windows onto workspace 1. Once the displays settle, each window goes back to its workspace.
- After displays come or go, windows that apps moved around on hidden workspaces snap straight back into their tiles when you next visit, instead of gliding in from wherever the app put them.
- `workspace prev` and `workspace next` no longer get stuck on a display with nothing on it. A display focused with `focus-monitor` or `focus --boundaries all-monitors-outer-frame` stops counting as focused once dinky focuses a window or a display comes or goes, even when that window had focus before.

## 0.7

### Fixes

- Unplugging the display dinky was animating on no longer leaves windows stuck mid-glide at odd sizes. Animations continue on the display that is main now, and a glide that stalls for any other reason lands its windows within a couple of seconds.

## 0.6

### Motion

- Windows take about 150 ms to glide to their tiles by default, up from 50. Set `[animations] duration-ms` to change it.

### Fixes

- The minimum sizes dinky learns for an app are kept across quits and `enable off`; restoring windows no longer overwrites them with the ones from launch.
- A new window that reuses a closed window's id is tiled instead of being left where it opened.
- When macOS moves a display's Spaces to another display, their layouts move with them instead of starting over.
- A minimized window keeps its border, hidden, instead of getting a new one when it comes back.
- `move-window-to-display --follow` focuses the moved window as reliably as `move-window-to-workspace --follow` does, instead of sometimes leaving the layout behind on the old window.
- `dinky help` says what `enable off` does: it stops tiling and restores every window.

## 0.5

### Motion

- Windows glide to their tiles instead of jumping. Set the speed with `[animations] duration-ms` (50 by default) or turn it off with `enabled = false`. It's off while macOS's Reduce Motion is on.
- While you drag a tiled window, dinky outlines the tile it came from and the tile it will swap with. The window now swaps with the tile under the pointer, not the one under its centre. `[drag] placeholders = false` turns the outlines off.

### Layouts

- `flatten-workspace-tree` puts windows back into the workspace's configured layout: a fixed grid gets its cells back, and an accordion workspace becomes an accordion again.
- `move` past the edge of an accordion that fills the workspace takes the window out of it, into a tile beside the accordion, as in AeroSpace.

### Other

- dinky warns when another window manager is also running, with a `!` in the menu bar, a line in the menu and in `dinky doctor`. Two window managers undo each other's layouts, which looks like dinky failing to tile.
- The update window shows what changed, and every release is listed at [dinky.rodeo/changelog](https://dinky.rodeo/changelog/).

### Fixes

- Clicking between two windows of the same app moves focus and the border to the window you clicked.
- A window put into native full screen, or slow to finish a resize, no longer teaches dinky that its app can't shrink. That could leave every window of the app filling the screen.

## 0.4

**Upgrading:** workspaces are now numbered across all displays. `workspaces` is the total rather than a count per display, and `workspaces` inside `[display.<pattern>]` is now a config error. Use `[workspace-to-display]` to put a workspace on a particular display.

### Workspaces

- Workspace numbers stay put when you dock or undock. Each workspace is one Space, on the main display unless `[workspace-to-display]` places it elsewhere.
- dinky removes Spaces it no longer needs instead of letting leftovers pile up.
- Tiled windows keep their layout when their workspace moves to another display.
- `workspace N` goes to whichever display the workspace is on; `workspace prev` and `next` step through the focused display's workspaces.
- Queries, hooks and the menu bar use the new global numbers.

### Layouts

- New `fixed` layout: give a workspace a grid with `[workspace.N]` `columns` and `rows`. New windows fill empty cells without resizing the others; when the grid is full, `expand` adds a column, adds a row, or stacks windows in the last cell.
- `default-tiling = false` leaves workspaces untiled unless a `[workspace.N]` table turns tiling on.
- `dwindle` is accepted as another name for the `tiles` layout.

### Fixes

- Cmd-Tab to Helium and Safari web apps switches Spaces again.
- `workspace-back-and-forth` returns to the workspace you were on, not a Space you swiped past.
