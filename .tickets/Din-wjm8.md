---
id: Din-wjm8
status: closed
deps: []
links: []
created: 2026-11-30T14:57:43Z
type: bug
priority: 1
assignee: Mikkel Malmberg
external-ref: asmvik/yabai#2853
tags: [macos-27.3, spaces]
---
# macOS 27.3 rejects bridged window moves between Spaces

On 27.3 beta 2 (26C5047e), WindowManager rejects SLSBridgedMoveWindowsToManagedSpaceOperation from clients. The call looks like it worked, but the window stays put. We use this in move.m, and Space create/destroy probably use the same bridged path. yabai works around it through its scripting addition, which needs SIP off, so that's not an option for us. Nobody has found a per-window route with SIP on yet.

- https://github.com/asmvik/yabai/issues/2853
- https://github.com/asmvik/yabai/issues/2832 (macOS 27 scripting addition)
- https://github.com/h3nock/dotfiles/commit/975a61fabe5abc6370ccc87a1bfb21005f8cf107 (yabai patch)

Todo:
- Check that the window landed after a move, and return an error if it didn't (Dispatcher, WorkspaceNumbers, Recovery).
- Detect the rejection in `dinky doctor` and explain it.
- Try SLSProcessAssignToSpace as a fallback for moving a whole app (works with SIP on, per #2853).
- Test Space create/destroy on 27.3.


## Notes

**2026-11-30T14:59:52Z**

GitHub: https://github.com/mikker/Dinky/issues/96

**2026-12-15T10:32:41Z**

Superseded by iatm2396-dcz4 for #96. Follow that ticket for current evidence and constraints; whole-app fallback was ruled out.
