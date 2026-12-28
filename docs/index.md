---
layout: default
title: Documentation
description: A tiling window manager for macOS that leaves System Integrity Protection on.
permalink: /
---

<img class="app-icon" src="{{ '/assets/icon.png' | relative_url }}" alt="dinky's icon: a sketched face, laughing" width="128" height="128">

# Tiling workspaces, SIP left on.

<p class="tagline">oh wow. you moved a rectangle.</p>

<pre><code>$ dinky workspace 3
$ dinky list-windows --workspace 3
4211 | Ghostty | ~
4388 | Safari  | dinky
$ dinky layout accordion <span class="cursor">█</span></code></pre>

Latest release: **{{ site.version }}**

dinky tiles windows into numbered workspaces and switches between them at once,
without the slide of macOS Spaces. It has an accordion mode, a scrolling layout
after niri and Hyprland, a master layout after Hyprland's, focus borders, a TOML
config and a `dinky` command line for scripts and bars. Nothing is injected into
the Dock.

It is not a compositor: macOS still draws every window. Windows glide to their
tiles by being moved there, frame by frame, and a column scrolled out of view
hangs off the display edge, since nothing can clip it.

Status: early, in daily use by its author on macOS 27. Expect rough edges.

## Upgrading to 0.35

**dinky no longer uses native Spaces on any macOS version.** macOS 27.3 broke
the private APIs dinky used to switch Spaces and move windows between them.
With virtual workspaces, you can reliably switch workspaces and move windows
between workspaces and displays, even on 27.3. **If you rely on native Spaces
and run an earlier macOS, stay on 0.34.**

All workspaces share one desktop. dinky shows one per display and parks the
other windows in a bottom corner, leaving a sliver visible. Mission Control
and App Exposé show windows from all workspaces.

- [Remove obsolete settings](configuration.md#upgrading-to-035) even if you
  use the unmodified 0.34 config. Otherwise it won't load.
- On macOS 27.3 or later, if you used Choose Apps, remove dinky from System &
  App Protection Override and add it again with Override System Protections.

## Requirements

- macOS 15 or later on Apple silicon or Intel. Intel Macs support macOS through 26.
  Developed and used daily on macOS 27.
- Accessibility permission. On macOS 27.3 or later, that is System & App Protection
  Override with Override System Protections; the first run shows the steps.

## Install

```sh
brew install --cask mikker/tap/dinky
open -a dinky
```

Or [download the app](https://github.com/mikker/Dinky/releases/latest/download/dinky.app.zip)
and drag it to Applications, then put the command line on your `PATH`:

```sh
ln -s /Applications/dinky.app/Contents/MacOS/dinky /usr/local/bin/dinky
```

dinky lives in the menu bar and updates itself.

### From source

Needs Swift 6.1 or later to build from source (Swift 6.2 or later to run tests) and [`just`](https://github.com/casey/just).

```sh
git clone https://github.com/mikker/Dinky.git && cd Dinky
IDENTITY="Apple Development: Your Name (TEAMID)" just install
open build/dinky.app
```

`just install` builds and signs `build/dinky.app` and links the CLI into
`~/.local/bin`. Sign with a stable identity
(`security find-identity -p codesigning`): macOS ties the Accessibility grant
to the signature, so ad-hoc builds lose it on every rebuild.

## First run

dinky writes `~/.config/dinky/dinky.toml` and asks for Accessibility. There are
no desktops to set up: the workspaces are dinky's own. On macOS 27.3 or later,
Choose Apps is not enough: without access to all apps dinky can't tile or use
key bindings. If dinky loses its access, it pauses, says so in the menu and
shows the steps again, then carries on once access is back, without a relaunch.

The menu bar shows the current workspace, or with
[`[menu-bar]`](configuration.md#menu-bar) every workspace in use. Its menu has
the everyday commands (workspaces, focus, move, join, resize, layout, displays
and modes), each with the key bound to it in the current mode, and lists the
bindings it doesn't cover under Other Key Bindings. `dinky doctor` checks the
config and the access dinky depends on.

Run one tiling window manager at a time. With AeroSpace, Amethyst, yabai or
KiwiDesk also running, each undoes the other's layouts; dinky shows a `!` (a
warning sign with badges) in the menu bar and says which one to quit.

### Magnet and Rectangle

To snap a window with Magnet or Rectangle, first float it with
`dinky layout floating`, or disable dinky with `dinky enable off` before snapping.
dinky keeps tiled windows in their layout, including after another app moves or
resizes them; a snapping command does not automatically float a window. Snapping
tools are not included in the warning about other tiling window managers.
Use `dinky layout tiling` to tile the window again, or `dinky enable on` to resume
tiling after disabling dinky. For a workspace-filling window managed by dinky,
use [`dinky fullscreen`](commands.md) instead.

## Uninstall

Quit dinky, delete the app, `~/.config/dinky`,
`~/Library/Application Support/dinky` and `~/Library/Logs/dinky.log`, run
`defaults delete com.brnbw.dinky`, and remove it from Accessibility (System & App Protection
Override on macOS 27.3 or later) and Login Items.

## Known limits

- Multi-display docking is tested with virtual displays; physical docking
  coverage is limited.
- dinky still uses private SkyLight calls to read windows and draw borders.
  A macOS update can break them.
- A native full-screen app gets a Space of its own, which dinky leaves alone.
- Apps refuse some sizes (Safari's minimum width, Terminal's grid). dinky lays
  out around them, but tiles can overlap or leave gaps. A window has a minimum
  size once it comes back at the same size for two different sizes asked: after
  a first refusal, dinky asks a smaller size a moment later, so the first window
  of an app may overlap its neighbor briefly. dinky remembers each app's minimum size; Clear Saved Minimum Sizes in
  the menu forgets them.

## Credits

- [yabai](https://github.com/asmvik/yabai) (MIT): SkyLight signatures, window
  filtering, focus and event handling. SIP-on paths only.
- [AeroSpace](https://github.com/nikitabobko/AeroSpace) (MIT): key syntax,
  commands and the accordion.
- [JankyBorders](https://github.com/FelixKratz/JankyBorders) (GPL-3.0): borders,
  studied only.

MIT licensed.
