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
| `workspace <n\|prev\|next>` | Show a workspace and focus its display. `prev`/`next` step through the focused display's and don't wrap. |
| `workspace-back-and-forth` | Switch to the previous workspace. |
| `move-window-to-workspace <n\|prev\|next> [--follow] [--window-id <id>]` | Move the focused window or the window with the given ID. With `--follow`, switch to the destination. |
| `move-window-to-display <next\|prev> [--follow] [--window-id <id>]` | Move the focused or selected window to another display's workspace. |
| `focus <left\|down\|up\|right> [--boundaries <b>] [--boundaries-action <a>]` | Focus the nearest window. `--boundaries` is `workspace` (default) or `all-monitors-outer-frame`, which continues onto the next display. `--boundaries-action` is `stop` (default), `fail`, `wrap-around-the-workspace` (`--wrap-around`) or `wrap-around-all-monitors`, which needs `all-monitors-outer-frame`. |
| `focus-monitor <left\|down\|up\|right\|next\|prev\|n>` | Focus a display. |
| `move-mouse <monitor-lazy-center\|window-lazy-center>` | Move the cursor to the centre of the focused display or window, unless it is already there. |
| `move <left\|down\|up\|right>` | Move the focused window in the tree. |
| `join-with <left\|down\|up\|right>` | Put the focused window and its neighbour in a new container. |
| `resize <smart\|width\|height> <+n\|-n>` | Resize by n points. |
| `layout <tiles\|accordion\|horizontal\|vertical\|auto\|h_tiles\|v_tiles\|h_accordion\|v_accordion\|floating\|tiling>... [--window-id <id>]` | Set the layout of the focused or selected window's container, or float/tile the window. In a [master layout](configuration.md#master) the container is the stack, in a [scrolling layout](configuration.md#scrolling) the window's column. Given several, applies the one after the current one, so `layout floating tiling` and `layout tiles accordion` toggle. Tiles the window first if it floats, so it does nothing on an empty workspace without an ID. |
| `workspace-layout <dwindle\|master\|scrolling>... [--window-id <id>]` | Switch the focused or selected window's workspace to its tree (`dwindle`, as its config gives it), to [master](configuration.md#master) with that window as the master, or to [scrolling](configuration.md#scrolling). The switch holds until the next. Given several, applies the one after the current one, so `workspace-layout dwindle master` toggles and `workspace-layout dwindle master scrolling` cycles. |
| `fullscreen` | Toggle filling the workspace (not macOS full screen). [`fullscreen-width`](configuration.md#top-level) narrows and centres it. |
| `flatten-workspace-tree` | Put every window back into the workspace's layout, in order, undoing tree edits. A scrolling workspace keeps its column widths. |
| `balance-sizes` | Give every window an equal share. |
| `swap-with-master` | In a [master layout](configuration.md#master), swap the focused window with the master, or the master with the top of the stack. |
| `retile` | Re-read windows and re-apply every layout. |
| `clear-minimum-sizes` | Forget the minimum window sizes learned for every app and re-apply every layout. |
| `mode <name>` | Switch binding mode. |
| `reload-config` | Reload the config. |
| `enable <on\|off\|toggle>` | Turn dinky on or off. Off restores windows, takes their borders away and turns key bindings off too, so turn it back on from the menu or with `dinky enable on`. While off, dinky leaves new windows, `[[rules]]`, Spaces and workspaces alone; turning it on tiles what opened meanwhile, where it is. |
| `list-workspaces`, `list-windows`, `list-monitors`, `list-displays`, `list-modes` | See [Scripting](#scripting). `list-displays` = `list-monitors`. |
| `debug-state` | Tiling state and dinky's Accessibility access as JSON, for bug reports. |
| `exec-and-forget <shell command>` | Run with `/bin/sh -c` without waiting. Output goes to the log. |

</div>

Workspaces are numbered across displays; see
[`[workspace-to-display]`](configuration.md#workspace-to-display). A full-screen
app's Space has no number, nor does the Space of a display without workspaces.

### If a workspace switch stalls

Switches wait for macOS to report the posted destination before sending more
input. If the log says `waiting for pending Space`, the request has timed out
(2 s) while native movement may still be in flight; newer workspace commands
queue behind it. If that display sees no Space change for 5 s (capped at 10 s
after posting even if other Spaces change), dinky abandons the stalled switch
(`abandoned stalled Space`) and drops any queued request rather than replaying
it, so commands sent afterward and desktop arrangements resume on their own. If
switches keep failing because the Dock is out of sync, restart the Dock
(`killall Dock`).

### Targeting a window

`move-window-to-workspace`, `move-window-to-display`, `layout` and
`workspace-layout` accept `--window-id <id>` before or after their other arguments.
Without it, they act on the focused window (or the new window in a rule).
Find IDs with `dinky list-windows --all`. Only managed windows on numbered
workspaces can be targeted: tiled and floating windows, not minimized, hidden,
native full-screen, system or border windows. A stale or ineligible ID is an error.
Layout commands change the selected window's container or workspace without
switching Spaces or focusing it.

With an explicit ID, `move-window-to-workspace prev` and `next` step from the
window's workspace, on its display, without wrapping. Without an ID, they step
from the focused display's current or pending workspace, as `workspace` does.
Display moves always step from the window's display.

Moving without `--follow` keeps focus where you are. Bringing a window to the
current workspace does not focus it. Use `--follow` to show its destination and
focus it, including when it is already there:

```sh
dinky move-window-to-workspace 3 --window-id 12345 --follow
```

### Moving to an adjacent desktop on macOS 27.3 or later

Before macOS 27.3, `move-window-to-workspace` uses the native move operation.
On macOS 27.3 or later, bindings and the CLI drag the window by its title bar
and press Control-Left or Control-Right through System Events instead.
Release the shortcut keys and leave the mouse still. Allow Accessibility and
Automation → System Events for dinky, and enable both **Move left/right a
space** shortcuts in Keyboard → Keyboard Shortcuts → Mission Control.

This works only with dinky enabled, its input tap running, and a visible,
focused, managed window on the current desktop alone. The destination must be
immediately adjacent on that display in Mission Control, with no full-screen
Space in between. A covered or custom title bar may have no safe drag point.
If the window or destination doesn’t qualify, the command returns an error
without trying the native move. A window already on the destination needs no
drag, even with `--follow`. Rules and hooks still use the native operation.

You'll see the desktop change. With `--follow`, dinky focuses the moved window;
otherwise it switches back and refocuses the original desktop. Wait for the move
to finish before switching or moving again. Disabling dinky cancels the drag,
but an interrupted move may already have changed desktops or moved the window.
Check `dinky list-windows --all` before retrying. `dinky doctor` checks for
recent rejections of the normal move operation.

## Command line

The app binary is the CLI. `dinky <command>` sends a command to the running app
and exits 1 on errors or when it isn't running. A command with nothing to do
succeeds: `move left` on a window already at the left edge prints
`move left: nothing to do` and exits 0, as `workspace 1` does on workspace 1.
CLI-only commands:

| Command | |
|---|---|
| `app` | Run the app in the foreground, logging to the terminal. |
| `doctor [--config <path>]` | Check the config, macOS settings, SkyLight bridged move availability (and recent `WindowManager` rejections on macOS 27.3+), and that no other tiling window manager is running. |
| `recover` | Ask the running app to restore windows a crashed session left tiled. |
| `debug events\|windows` | Print window events or windows, without the app. |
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

dinky journals each window's original frame and Space before tiling it. `enable
off`, quitting, `kill` and logging out put them all back. A window that can't
be put back (display gone, app not answering) stays journaled and is tried again
by the next disable, quit or `dinky recover`, unless you move it first. After a
crash, the menu offers to restore them (or `dinky recover`); dinky stays off
until `dinky enable on`.

While Mission Control or App Exposé is detected, automatic layout writes,
animations and restacking pause. Visible workspaces apply their pending layout
when the overview closes; hidden workspaces wait until shown. Disabling or
quitting still restores the original windows during overview. While the overview
is active and briefly as it closes, `follow-app-activation` ignores spurious app
activations and workspace switches wait to post (cancelling if you switch Space
in the overview, or giving up after 2 s if it stays open).

## Scripting

The queries follow [AeroSpace](https://nikitabobko.github.io/AeroSpace/commands)'s
names, flags and output, so most AeroSpace bar scripts work by swapping the
command name.

<div class="wide-table" markdown="1">

| Query | Flags | Default format |
|---|---|---|
| `list-workspaces` | `--all`, `--focused`, `--monitor <focused\|all\|n>...`, `--visible [no]`, `--empty [no]`, `--format` | `%{workspace}` |
| `list-windows` | `--all`, `--focused`, `--monitor <focused\|all\|n>...`, `--workspace <focused\|visible\|n>...`, `--app-bundle-id <id>` (or `--app-id`), `--format` | `%{window-id}%{right-padding} \| %{app-name}%{right-padding} \| %{window-title}` |
| `list-monitors` | `--focused [no]`, `--format` | `%{monitor-id}%{right-padding} \| %{monitor-name}` |
| `list-modes` | `--current` | Mode names, `main` first |

</div>

Without a display flag, `list-workspaces` and `list-windows` cover the focused
display; `list-monitors` lists every display. `list-windows` leaves out windows
an app has hidden rather than closed, such as a settings window closed with
Cmd-W that the app keeps around. Format variables:

- `%{right-padding}`, `%{newline}`, `%{tab}`
- Workspaces: `workspace`, `workspace-is-focused`, `workspace-is-visible`,
  `workspace-layout` (`dwindle`, `fixed`, `master` or `scrolling`, empty on a
  full-screen Space), `monitor-id`, `monitor-name`, `monitor-is-main`
- Windows: `window-id`, `window-title`, `window-identifier`, `window-layout`,
  `window-parent-container-layout`, `window-is-floating`,
  `window-is-fullscreen`, `app-name`, `app-bundle-id`, `app-pid`, and the
  workspace variables

`%{window-title}` is read through Accessibility, as rules read it. A window
whose app doesn't answer, or one on a Space not shown since dinky started, lists
with an empty title.

`%{monitor-is-main}` tells a bar which workspaces are on the side display.

### SketchyBar

Drive a bar from the config's [hooks](configuration.md#hooks):

```toml
[hooks]
startup = ['exec-and-forget brew services restart sketchybar']
workspace-changing = ['exec-and-forget sketchybar --trigger workspace_changing DINKY_DISPLAY=$DINKY_DISPLAY DINKY_WORKSPACE=$DINKY_WORKSPACE']
workspace-changed = ['exec-and-forget sketchybar --trigger workspace_change WORKSPACE=$DINKY_WORKSPACE']
focus-changed = ['exec-and-forget sketchybar --trigger focus_changed']
mode-changed = ['exec-and-forget sketchybar --trigger mode_changed MODE=$DINKY_MODE']
```

The workspace hooks set `DINKY_WORKSPACE` (empty on a full-screen Space),
`DINKY_PREV_WORKSPACE` and `DINKY_DISPLAY` (1-based). `workspace-changing`
fires only for dinky's own switches, so draw the target there and the real
state on `workspace-changed`, which always follows. `mode-changed` sets
`DINKY_MODE` and `DINKY_PREV_MODE`; `dinky list-modes --current` prints the
mode at any time. `exec-and-forget` has `dinky` and Homebrew on `PATH`.

With `follow-space-order`, renumbering can send `workspace-changed` with equal
`DINKY_WORKSPACE` and `DINKY_PREV_WORKSPACE`: the workspace contents changed even
though the visible number did not. Bars should still refresh on that notification.
See [hooks](configuration.md#hooks) for switch settlement and renumbering behavior.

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
