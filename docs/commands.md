---
layout: default
title: Commands
description: dinky commands, the command line and socket, and scripting a bar.
permalink: /commands/
---

# Commands

Key bindings, `dinky <command>` and the menu share one vocabulary. `dinky help`
prints it.

<div class="wide-table" markdown="1">

| Command | |
|---|---|
| <code>workspace &lt;n&#124;prev&#124;next&gt;</code> | Show a workspace and focus its display. `prev`/`next` step through the focused display's and don't wrap. |
| `workspace-back-and-forth` | Switch to the previous workspace. |
| <code>move-window-to-workspace &lt;n&#124;prev&#124;next&gt; [--follow] [--window-id &lt;id&gt;]</code> | Move the focused window or the window with the given ID. With `--follow`, switch to the destination. |
| <code>move-window-to-display &lt;next&#124;prev&gt; [--follow] [--window-id &lt;id&gt;]</code> | Move the focused or selected window to another display's workspace. |
| <code>focus &lt;left&#124;down&#124;up&#124;right&gt; [--boundaries &lt;b&gt;] [--boundaries-action &lt;a&gt;]</code> | Focus the nearest window. `--boundaries` is `workspace` (default) or `all-monitors-outer-frame`, which continues onto the next display. `--boundaries-action` is `stop` (default), `fail`, `wrap-around-the-workspace` (`--wrap-around`) or `wrap-around-all-monitors`, which needs `all-monitors-outer-frame`. |
| <code>focus-monitor &lt;left&#124;down&#124;up&#124;right&#124;next&#124;prev&#124;n&gt;</code> | Focus a display. |
| <code>move-mouse &lt;monitor-lazy-center&#124;window-lazy-center&gt;</code> | Move the cursor to the centre of the focused display or window, unless it is already there. |
| <code>move &lt;left&#124;down&#124;up&#124;right&gt;</code> | Move the focused window in the tree. |
| <code>join-with &lt;left&#124;down&#124;up&#124;right&gt;</code> | Put the focused window and its neighbour in a new container. |
| <code>resize &lt;smart&#124;width&#124;height&gt; &lt;+n&#124;-n&gt;</code> | Resize by n points. |
| <code>layout &lt;tiles&#124;accordion&#124;horizontal&#124;vertical&#124;auto&#124;h_tiles&#124;v_tiles&#124;h_accordion&#124;v_accordion&#124;floating&#124;tiling&gt;... [--window-id &lt;id&gt;]</code> | Set the layout of the focused or selected window's container, or float/tile the window. In a [master layout](configuration.md#master) the container is the stack, in a [scrolling layout](configuration.md#scrolling) the window's column. Given several, applies the one after the current one, so `layout floating tiling` and `layout tiles accordion` toggle. Tiles the window first if it floats, so it does nothing on an empty workspace without an ID. |
| <code>workspace-layout &lt;dwindle&#124;master&#124;scrolling&gt;... [--window-id &lt;id&gt;]</code> | Switch the focused or selected window's workspace to its tree (`dwindle`, as its config gives it), to [master](configuration.md#master) with that window as the master, or to [scrolling](configuration.md#scrolling). The switch holds until the next. Given several, applies the one after the current one, so `workspace-layout dwindle master` toggles and `workspace-layout dwindle master scrolling` cycles. |
| `fullscreen` | Toggle filling the workspace (not macOS full screen). [`fullscreen-width`](configuration.md#top-level) narrows and centres it. |
| `flatten-workspace-tree` | Put every window back into the workspace's layout, in order, undoing tree edits. A scrolling workspace keeps its column widths. |
| `balance-sizes` | Give every window an equal share. |
| `swap-with-master` | In a [master layout](configuration.md#master), swap the focused window with the master, or the master with the top of the stack. |
| `retile` | Re-read windows and re-apply every layout. |
| `clear-minimum-sizes` | Forget the minimum window sizes learned for every app and re-apply every layout. |
| `mode <name>` | Switch binding mode. |
| `reload-config` | Reload the config. |
| <code>enable &lt;on&#124;off&#124;toggle&gt;</code> | Turn dinky on or off. Off brings the windows of hidden workspaces back on screen, takes their borders away and turns key bindings off too, so turn it back on from the menu or with `dinky enable on`. While off, dinky leaves new windows, `[[rules]]` and workspaces alone; turning it on tiles what opened meanwhile, where it is. |
| `list-workspaces`, `list-windows`, `list-monitors`, `list-displays`, `list-modes` | See [Scripting](#scripting). `list-displays` = `list-monitors`. |
| `debug-state` | Tiling state and dinky's Accessibility access as JSON, for bug reports. |
| `exec-and-forget <shell command>` | Run with `/bin/sh -c` without waiting. Output goes to the log. |

</div>

Workspaces are numbered across displays; see
[`[workspace-to-display]`](configuration.md#workspace-to-display). They are
dinky's own, not macOS Spaces: a switch hides the windows of the workspace
leaving and shows those of the one arriving at once.
dinky hides a window by parking it in a bottom corner of its display, with a
sliver of it left on screen. A native full-screen app's Space is no workspace.

Switches and moves reply when done. Stepping past the first or last workspace
on a display is an error, not a no-op. If dinky reports `could not present
virtual workspace`, it rolls back the workspace change.

### Targeting a window

`move-window-to-workspace`, `move-window-to-display`, `layout` and
`workspace-layout` accept `--window-id <id>` before or after their other arguments.
Without it, they act on the focused window (or the new window in a rule).
Find IDs with `dinky list-windows --all`. Only managed windows on numbered
workspaces can be targeted: tiled and floating windows, not minimized, hidden,
native full-screen, system or border windows. A stale or ineligible ID is an error.
Layout commands change the selected window's container or workspace without
switching workspaces or focusing it.

With an explicit ID, `move-window-to-workspace prev` and `next` step from the
window's workspace, on its display, without wrapping. Without an ID, they step
from the focused display's current workspace, as `workspace` does.
Display moves always step from the window's display.

Moving without `--follow` keeps focus where you are. Bringing a window to the
current workspace does not focus it. Use `--follow` to show its destination and
focus it, including when it is already there:

```sh
dinky move-window-to-workspace 3 --window-id 12345 --follow
```

## Command line

The app binary is the CLI. `dinky <command>` sends a command to the running app
and exits 1 on errors or when it isn't running. A command with nothing to do
succeeds: `move left` on a window already at the left edge prints
`move left: nothing to do` and exits 0, as `workspace 1` does on workspace 1.
CLI-only commands:

| Command | |
|---|---|
| `app` | Run the app in the foreground, logging to the terminal. |
| `doctor [--config <path>]` | Check the config, the running app's Accessibility access, which workspaces live on each display, and that no other tiling window manager is running. |
| <code>debug events&#124;windows</code> | Print window events or windows, without the app. |
| `skill` | Print the guide for coding agents. See [Agents](#agents). |
| `version`, `-v`, `--version` | Print the version and build number. |

The log is `~/Library/Logs/dinky.log`; attach it to bug reports.

`debug-state` reports frames as `[x, y, width, height]`. An unavailable frame,
including a transient frame during a close or minimize, is `[]`.

Scripts can skip the CLI and talk to the socket: one command per connection,
answered with `ok` or `error` and the reply.

```sh
printf 'workspace 2\n' | nc -U "$TMPDIR/dinky.sock"
```

Requests are UTF-8, up to 1 MiB, and may contain newlines. After writing the
request, close the connection's writing half (`shutdown(SHUT_WR)`) and read the
reply until EOF. The CLI and macOS `nc` do this automatically. A newline alone
does not finish a request. The app rejects an incomplete request after two seconds
without incoming data, or an oversized or invalid UTF-8 request, without running it.

**Upgrading raw clients from 0.23:** sending a newline and waiting is no longer
enough; half-close the writing side to submit the command. The normal CLI and
macOS `nc` already do this.

The CLI also rejects replies over 1 MiB (including the status header), invalid
UTF-8 replies and transport failures rather than printing partial output. The
command may already have run when receiving its reply fails. Narrow large list
queries with filters or `--format`, or use a raw socket client for larger replies.

## Agents

`dinky skill` prints a guide for coding agents, including the commands of the
installed version. To give an agent a skill that reads it, copy
[`skills/dinky`](https://github.com/mikker/Dinky/tree/main/skills/dinky) into
its skills folder, such as `~/.claude/skills/dinky` for Claude Code. The skill
only points the agent to `dinky skill`, so it stays current as dinky updates.

## Recovery

The windows of hidden workspaces are parked in a corner of their display, and
dinky journals where each was before. `enable off`, quitting, `kill` and logging
out bring them all back. After a crash, the next launch puts them back before
tiling anything. Remove `dinky recover` from scripts. Neither automatic recovery
nor quitting restores the window sizes and positions from before tiling.

While Mission Control or App Exposé is detected, automatic layout writes,
animations and restacking pause. Visible workspaces apply their pending layout
when the overview closes; hidden workspaces wait until shown. Disabling or
quitting still brings parked windows back during overview. While the overview
is active, `follow-app-activation` ignores app activations.

## Scripting

The queries follow [AeroSpace](https://nikitabobko.github.io/AeroSpace/commands)'s
names, flags and output, so most AeroSpace bar scripts work by swapping the
command name.

<div class="wide-table" markdown="1">

| Query | Flags | Default format |
|---|---|---|
| `list-workspaces` | `--all`, `--focused`, <code>--monitor &lt;focused&#124;all&#124;n&gt;...</code>, `--visible [no]`, `--empty [no]`, `--format` | `%{workspace}` |
| `list-windows` | `--all`, `--focused`, <code>--monitor &lt;focused&#124;all&#124;n&gt;...</code>, <code>--workspace &lt;focused&#124;visible&#124;n&gt;...</code>, `--app-bundle-id <id>` (or `--app-id`), `--format` | <code>%{window-id}%{right-padding} &#124; %{app-name}%{right-padding} &#124; %{window-title}</code> |
| `list-monitors` | `--focused [no]`, `--format` | <code>%{monitor-id}%{right-padding} &#124; %{monitor-name}</code> |
| `list-modes` | `--current` | Mode names, `main` first |

</div>

Without a display flag, `list-workspaces` and `list-windows` cover the focused
display; `list-monitors` lists every display. `list-windows` leaves out windows
an app has hidden rather than closed, such as a settings window closed with
Cmd-W that the app keeps around. Format variables:

- `%{right-padding}`, `%{newline}`, `%{tab}`
- Workspaces: `workspace`, `workspace-is-focused`, `workspace-is-visible`,
  `workspace-layout` (`dwindle`, `fixed`, `master` or `scrolling`, empty for a
  workspace that doesn't tile), `monitor-id`, `monitor-name`, `monitor-is-main`
- Windows: `window-id`, `window-title`, `window-identifier`, `window-layout`,
  `window-parent-container-layout`, `window-is-floating`,
  `window-is-fullscreen`, `app-name`, `app-bundle-id`, `app-pid`, and the
  workspace variables

`%{window-title}` is read through Accessibility, as rules read it. A window
whose app doesn't answer, or one on a native full-screen Space, lists with an
empty title.

`%{monitor-is-main}` tells a bar which workspaces are on the side display.

### SketchyBar

Drive a bar from the config's [hooks](configuration.md#hooks):

```toml
[hooks]
startup = ['exec-and-forget brew services restart sketchybar']
workspace-changed = ['exec-and-forget sketchybar --trigger workspace_change WORKSPACE=$DINKY_WORKSPACE']
focus-changed = ['exec-and-forget sketchybar --trigger focus_changed']
mode-changed = ['exec-and-forget sketchybar --trigger mode_changed MODE=$DINKY_MODE']
```

The workspace hooks set `DINKY_WORKSPACE` (empty on a display without
workspaces), `DINKY_PREV_WORKSPACE` and `DINKY_DISPLAY` (1-based). `mode-changed` sets
`DINKY_MODE` and `DINKY_PREV_MODE`; `dinky list-modes --current` prints the
mode at any time. `exec-and-forget` has `dinky` and Homebrew on `PATH`.

### Docking

For a workspace's layout per display, use
[`[workspace.<number>.display.<pattern>]`](configuration.md#workspacenumberdisplaypattern).
For anything else, `display-changed` runs once the workspaces have moved after
a display connects or disconnects. It sets `DINKY_DISPLAYS` and
`DINKY_PREV_DISPLAYS`, the number of displays now and before;
`dinky list-monitors` names them.

```toml
[hooks]
display-changed = ['exec-and-forget [ "$DINKY_DISPLAYS" = 1 ] && ~/bin/laptop-mode.sh || ~/bin/desk-mode.sh']
```
