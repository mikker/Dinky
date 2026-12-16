# Virtual workspace research archive

This archive documents a source-code audit of macOS window managers conducted on 16 December 2026 to guide Dinky's transition from native macOS Spaces to virtual workspaces on SIP-enabled macOS 27.3 and later.

## Scope

- All 71 window managers listed in the `window-managers` category of `https://macoswm.com`:
	- 24 virtual-workspace window managers (14 open-source, 10 closed-source).
	- 24 relevant-adjacent window managers (10 open-source, 14 closed-source).
	- 23 out-of-scope snapping or static-layout tools (recorded in the inventory with justifications).
- 6 companion open-source utilities from `macoswm.com/utilities` that implement virtual-workspace, virtual-display, capture, or off-Space enumeration techniques (`FlashSpace`, `orcv`, `WindowRanger`, `DockDoor`, `AeroOverlay`, `Open Contexts`).
- 1 additional open-source Rust virtual-workspace window manager audited separately: `anomalyco/spaceman` (commit `fe0025b`, v0.3.11).
- 31 open-source repositories were shallow-cloned and inspected directly in source code (including this repository; initial audit at `0c7bfc8`, plan synced with `origin/main` at `927ac4b`). All 24 closed-source entries in the relevant buckets were reviewed through product documentation, changelogs, and web searches, and every closed-source claim is tagged as unverified by source.
- Unreachable repository noted: `https://github.com/denissteinhorst/tileswm-app-release` returned HTTP 404 (closed-source release repo for out-of-scope `TilesWM`). All other repository URLs and all 24 closed-source product homepages were reachable.

## Documents in this directory

| Document | Type | Purpose |
| --- | --- | --- |
| [inventory.md](inventory.md) | Reference | Complete 78-entry catalog with bucket, license, language, activity, macOS 27.3 viability, and fork and shared-code lineages. |
| [techniques.md](techniques.md) | Reference and explanation | Ranked techniques across all seven virtual-workspace subproblems, exact file and symbol citations, and the macOS 27.3 private API matrix. |
| [pitfalls-and-conflicts.md](pitfalls-and-conflicts.md) | Explanation | All 18 falsified or broken tricks on macOS 27.3, cross-repo contradictions, 10 incompatible technique pairs, and 9 unsolved platform gaps. |
| [probes.md](probes.md) | How-to | Five standalone Swift verification probes and pass/fail assertions for validating uncertain macOS 27.3 behaviors directly on a SIP-enabled host. |

The implementation roadmap built from this archive lives in [VIRTUAL_PLAN.md](../../VIRTUAL_PLAN.md).

## Provenance labels

Every technical claim in this archive carries an explicit provenance tag:

- `[SOURCE-VERIFIED]`: Read directly from cloned source code in the audited commit, with file path and symbol citations.
- `[DOC/ISSUE-CLAIM]`: Taken from a GitHub issue, pull request, changelog, or repository documentation without direct runtime confirmation in this audit.
- `[UNVERIFIED-CLOSED-SOURCE]`: Derived from vendor websites or marketing copy for closed-source apps. Never treat these claims as verified implementation facts.
- `[NEEDS-27.3-RUNTIME-PROBE]`: Behavior where audited repositories disagree or rely on undocumented macOS 27.x behavior and require empirical verification via [probes.md](probes.md).