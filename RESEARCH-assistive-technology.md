# macOS 27.3, `com.apple.developer.assistive-technology`, and what it means for Dinky

Researched 16 Dec 2026, on macOS 27.3 (26C62) with Xcode 27.3 / the macOS 27.3 SDK. macOS 27.3 (26C62) shipped
14 Dec 2026 ([Apple software releases](https://developer.apple.com/news/releases/)); the change described here first
appeared in 27.3 beta 2 (26C5047e) on 16 Nov 2026.

Each item is labelled **Confirmed** (Apple primary source, SDK header or system binary), **Reported** (credible
third-party first-hand testing) or **Inference** (my reading, not stated anywhere).

---

## TL;DR

- **The entitlement isn't documented and can't be requested yet.** `com.apple.developer.assistive-technology`
  appears only inside macOS (tccd and universalAccessAuthWarn). Apple has no documentation page for it, Xcode 27.3
  has no capability for it, and there's no request form. Apple says "additional entitlement details will be
  available soon". Apple DTS calls it a *managed capability* and says apps that use the Accessibility API for
  things other than assistive technology won't be eligible.
- **What changed in 27.3:** the Accessibility permission (renamed "Device Control and Data Access" in 27.0) is now
  split in two:
  - **Accessibility**: only for apps with an "Accessibility designation", meaning the entitlement. This list has no
    **+** button.
  - **System & App Protection Override** ("SAPO"): every other app. Here the user picks either specific apps
    ("Choose Apps", stored as `kTCCService*PerTarget`) or **Override System Protections**, which means confirming
    five warnings first.
- **Apps can't trigger a prompt any more.** `AXIsProcessTrustedWithOptions(prompt)` and
  `CGRequestPostEventAccess`/`CGRequestListenEventAccess` don't show a dialog and don't add the app to the list. The
  request only lands in a "Recently Requested" section of SAPO's **+** picker.
- **Existing grants carry over.** Apple: "All app permissions previously granted by users will remain in effect",
  and "known apps" keep the old experience without the entitlement. Apple hasn't published how an app counts as
  "known".
- **What every other window manager does:** AeroSpace, Amethyst, Rectangle, Loop, swm, BetterTouchTool, Keyboard
  Maestro and Raycast all walk the user through SAPO → **+** → the app → **Override System Protections**. None of
  them has the entitlement. AeroSpace also checks for access to every app with the new 27.3 option
  `kAXTrustedCheckOptionTargetBundleIdentifier = kAXTrustedCheckTargetAllApplications`.
- **For Dinky:** no entitlement or provisioning profile is possible today. Rewrite onboarding for SAPO and the full
  override. Check "trusted for all apps", not plain `AXIsProcessTrusted()`, which now returns true after a single
  per-app grant. Keep the stable signing identity for dev builds, and sign test helpers as `.app` bundles with a
  stable identity, not ad hoc.

---

## 1. What `com.apple.developer.assistive-technology` is

| Question | Answer | Status |
|---|---|---|
| Is it real? | Yes. The string is in `/System/Library/PrivateFrameworks/TCC.framework/Support/tccd` and in `universalAccessAuthWarn.app` (next to `_hasAssistiveTechnologyEntitlement`, `_codeAtPathHasAssistiveTechnologyEntitlement:`, `sourceHasAssistiveTechnologyEntitlement` and `setAssistiveTechnologyEntitlementOverrideForTesting:`), on 27.3 (26C62). | **Confirmed** (strings in the local system binaries) |
| Is it documented? | No. The Bundle Resources → Entitlements index ([JSON](https://developer.apple.com/tutorials/data/documentation/bundleresources/entitlements.json)) has no entry, and `…/entitlements/com.apple.developer.assistive-technology` returns 404. Xcode 27.3's capability and entitlement definitions don't contain the string. Apple's own docs never name the key: Apple refers only to "entitlements" for "apps that … provide assistive technologies". The key name is known only from the system binaries. | **Confirmed** (checked 16 Dec 2026) |
| What does Apple say about it? | Developer News, **16 Nov 2026**, ["Updates to Device Control and Data Access, and Full Disk Access in macOS"](https://developer.apple.com/news/?id=oqng0zjk): *"Developers of apps that use … the new Accessibility settings to provide assistive technologies, can request entitlements to deliver the same experience for new installations that they offered before macOS 27.3. Currently, known apps aren't affected and will keep the same experience without an entitlement. Additional entitlement details will be available soon."* The same text is in the [macOS 27.3 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes) (Privacy & Security, 192585326). | **Confirmed** |
| Is it a managed capability? Who is eligible? | Apple DTS (Quinn), [forum thread 858570](https://developer.apple.com/forums/thread/858570), late Nov 2026: products that use the Accessibility APIs to provide assistive technologies *"will be able to apply for a managed capability that returns them to the Accessibility area"*; products that use them for other purposes *"will not be eligible for that managed capability and thus will land in System & App Protection Override"*; *"the process for requesting that managed capability is not currently available. When that becomes available, I'd expect that it will include eligibility criteria."* | **Confirmed** (DTS, flagged by DTS as their understanding during the beta) |
| Request form? | None found. It isn't among the managed capabilities in the account help ([Provisioning with capabilities](https://developer.apple.com/help/account/reference/provisioning-with-managed-capabilities/)). Asked how an app counts as "known" or how to get added, DTS said *"No."* (nothing published) and *"There's no specific procedure"* beyond filing a bug ([thread 862005](https://developer.apple.com/forums/thread/862005), 5–7 Dec 2026). | **Confirmed** (absent as of 16 Dec 2026) |
| Provisioning profile? | Not stated for this entitlement. On macOS, any *restricted* entitlement has to be authorized by a provisioning profile embedded at `MyApp.app/Contents/embedded.provisionprofile`, and some entitlements aren't supported by Developer ID profiles ([TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)). A `com.apple.developer.*` managed capability would almost certainly be restricted. | General rule **Confirmed**; that it applies here is **Inference** |
| Available for Developer ID outside the App Store? | Unknown, because Apple hasn't published anything. Apple's wording ("deliver the same experience for new installations that they offered before") and the fact that the warnings are aimed at non-App Store utilities suggest Developer ID will be covered, but that isn't stated. | **Not found / Inference** |
| Platforms | macOS only. The TCC split is macOS-specific, and iOS has its own unrelated `UIAccessibility` APIs. | **Inference** (Apple's notice is macOS-only) |
| Would a tiling window manager qualify? | Unknown. DTS's line ("other purposes … not eligible") and the Accessibility pane's wording ("screen readers and voice control tools") point to no. A motor-accessibility argument is possible, but the criteria aren't published. | **Inference** |

A separate entitlement that keeps coming up is a red herring. `com.apple.security.accessibility` is not a real
entitlement: a developer in [thread 860570](https://developer.apple.com/forums/thread/860570) tried it and then
pointed to DTS's ["commonly hallucinated entitlements"](https://developer.apple.com/forums/thread/799000) list.

---

## 2. What changed in macOS 27.x

### Timeline (Confirmed)

| Version | Change | Source |
|---|---|---|
| 26 and earlier | "Accessibility" list. Apps prompted with `kAXTrustedCheckOptionPrompt`, could be added with **+** or by drag and drop, and PostEvent was folded into Accessibility. | DTS in [857997](https://developer.apple.com/forums/thread/857997); [Wojciech Kulik](https://wojciechkulik.pl/blog/macos-27-3-new-accessibility-permission-warning-is-beyond-ridiculous) |
| 27.0 (fall 2026) | Renamed "Device Control and Data Access". Apps can no longer access the local TCC database directly (90775556). The PPPC "Accessibility" key is deprecated: users get a one-time notification and can switch MDM grants off. | [27 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes); [What's new for enterprise in macOS 27](https://support.apple.com/en-us/148830) |
| 27.3 beta 2 (16 Nov 2026) | Split into **Accessibility** (only apps with the entitlement) and **System & App Protection Override**; a single method for granting (pick the app from a list); per-app or per-folder scoping; "ask every time" option; live activity indicator; old grants stay. | [Developer News](https://developer.apple.com/news/?id=oqng0zjk); [Apple Support 149699](https://support.apple.com/en-us/149699) (16 Nov 2026) |
| 27.3 beta 3, RC (26C60, 7 Dec) | Changes "in this space", "specifically related to apps not showing up in System Settings" (DTS). A per-app **Live Activities** switch was added at RC. Developers testing beta 3 and RC report that the prompt still doesn't appear. | DTS in [860570](https://developer.apple.com/forums/thread/860570); [Daring Fireball, 8 Dec](https://daringfireball.net/2026/12/macos_27-3_live_activity_protection_override) |
| 27.3 (26C62, 14 Dec 2026) | Release. Still no prompt. Under Enterprise: "Accessibility access is renamed System & App Protection Override in System Settings for apps that do not have an entitlement to provide assistive technologies"; PPPC-granted Accessibility is locked in System Settings; the Live Activity also shows for MDM-granted apps. | [Enterprise notes](https://support.apple.com/en-us/148830) (14 Dec 2026); [ghostty#15453](https://github.com/ghostty-org/ghostty/issues/15453) (no prompt on 26C60) |
| 27.4 beta (26D5036g, 15 Dec) | No changes in this area in the beta release notes. | [27.4 beta notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_4-release-notes) |

### Per-app ("per-target") access

- **Confirmed (SDK).** The 27.3 SDK's `HIServices/AXUIElement.h` adds `kAXTrustedCheckOptionTargetBundleIdentifier`
  and `kAXTrustedCheckTargetAllApplications`, both `API_AVAILABLE(macos(27.3))`:
  - With a bundle ID (or an array of them), `AXIsProcessTrustedWithOptions` answers whether the process may make
    AX requests to *every listed app*.
  - With `kAXTrustedCheckTargetAllApplications`, it answers whether the process is trusted for all apps.
  - Combined with the prompt option, "the user is asked about access to the listed applications that are not yet
    allowed".
  - `AXIsProcessTrusted()` now *"returns TRUE if the current process is trusted for all applications, or if the user
    may have allowed it to access at least one application."*
  - The result is advisory: each target app's requests fail with `kAXErrorAPIDisabled` (−25211) if they aren't
    allowed.
- **Confirmed (SDK).** `CGPreflight/RequestPostEventAccess` and `…ListenEventAccess` in `CGEvent.h` are unchanged
  in the 27.3 SDK. There is no per-target variant.
- **Confirmed (system binaries).** universalAccessAuthWarn and tccd know `kTCCServiceAccessibilityPerTarget`,
  `kTCCServicePostEventPerTarget` and `kTCCServiceListenEventPerTarget`. Its user-facing strings include:
  - "Allow “%1$@” to temporarily control “%2$@”?" with **Not Now / Allow Until Tomorrow**.
  - "Choose “%1$@” for each app you want “%2$@” to control. It will be able to see everything in those apps and use
    them as you would for the next hour."
  - "…send keystrokes and clicks to those apps…" for events, and "…receive the keys you press in those apps…" for
    listen events.
- **Reported (measured on 27.3, 26C62).** From [KiwiDesk#3930](https://github.com/KiwiCanopy/KiwiDesk/issues/3930)
  (15 Dec), with "every app" meaning `AXIsProcessTrustedWithOptions` targeting all apps:

  | Grant | `AXIsProcessTrusted()` | every app |
  |---|---|---|
  | none | false | false |
  | some apps | **true** | false |
  | full | true | true |

- **Reported.** A per-app grant doesn't allow a global `CGEventTap`:
  - `tapCreate` succeeds but delivers no events, while `tapCreateForPid` with an allowed app's PID works (XMI in
    [863041](https://developer.apple.com/forums/thread/863041), 27.3 RC1, FB25923374).
  - A consuming (`.defaultTap`) tap works only with **Override System Protections**
    ([860768](https://developer.apple.com/forums/thread/860768);
    [VoiceInk#1089](https://github.com/Beingpax/VoiceInk/issues/1089);
    [Scroll Reverser#224](https://github.com/pilotmoon/Scroll-Reverser/issues/224), where the developer says
    "choosing individual apps will not work").
- **Reported.** `CGPreflightPostEventAccess()` stays false under a per-app grant even when posted ⌘V lands, because
  WindowServer checks `kTCCServicePostEvent` and then `kTCCServicePostEventPerTarget`
  ([TypeWhisper#2054](https://github.com/TypeWhisper/typewhisper-mac/issues/2054), beta 2).
- **Reported.** In "Ask First" mode, the first AX call to the target brings up the "temporarily control" alert. A
  posted event alone does not and is dropped (same issue). While an app controls another, a blue indicator / Live
  Activity is shown in the menu bar.

### Prompting rules and "recently denied"

- **Confirmed (Apple).** "A single method for granting permissions by selecting the requesting app from a list."
- **Reported, consistently on beta 2 through 26C62.**
  - `AXIsProcessTrustedWithOptions(prompt: true)`, with or without the new target keys, shows no alert and doesn't
    add the app to SAPO ([860570](https://developer.apple.com/forums/thread/860570), FB25788262;
    [857997](https://developer.apple.com/forums/thread/857997); [ghostty#15453](https://github.com/ghostty-org/ghostty/issues/15453);
    [Amethyst#1930](https://github.com/ianyh/Amethyst/pull/1930)).
  - `CGRequestListenEventAccess()` shows no alert on 27.3 (it does on 26.6.2) (857997).
  - The app appears under **Recently Requested** in SAPO's **+** picker ([AeroSpace discussion #2403, nikitabobko,
    8 Dec](https://github.com/nikitabobko/AeroSpace/discussions/2403); 860570). nikitabobko compares it to how
    quarantined apps are handled: no prompt, and the user has to go to System Settings themselves.
  - From [TypeWhisper#2054](https://github.com/TypeWhisper/typewhisper-mac/issues/2054) (beta 2): the log shows
    `phase=notEntitled svc=accessibility` (subsystem `com.apple.accessibility.per-app-access`), and no prompt is shown.
- **Inference, from the binary's symbols and your log.** `phase=notEntitled` is universalAccessAuthWarn deciding not
  to show its alert because the requester lacks `com.apple.developer.assistive-technology`. `phase=recentlyDenied
  via=bundle` is the request being written to `AXARecentlyDeniedApplicationStore` (`axAuthWarnRecentlyDeniedApplications`,
  `_recordRecentlyDeniedWithBundle:bundleIdentifier:url:`), which feeds "Recently Requested". Nothing Apple has
  published describes these log phases.
- **Reported.** Bugs during the betas:
  - 27.3b2 had a PostEvent bug where lost consent couldn't be granted again (FB25626409, cited in
    [Hammerspoon2#553](https://github.com/Hammerspoon/Hammerspoon2/issues/553) and DTS in
    [857997](https://developer.apple.com/forums/thread/857997) → thread 858535).
  - SAPO doesn't always refresh after choosing a target app, possibly for unsigned or Intel apps
    ([863042](https://developer.apple.com/forums/thread/863042), FB25922745).
  - Removing the last target app removes the parent from the list ([863047](https://developer.apple.com/forums/thread/863047),
    FB25922834).

### Grandfathering

- **Confirmed (Apple).** "Users will see these updates when approving new app permission requests. All app
  permissions previously granted by users will remain in effect." Also: "Currently, known apps aren't affected and
  will keep the same experience without an entitlement" ([News](https://developer.apple.com/news/?id=oqng0zjk);
  [27.3 notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes)).
- **Confirmed (DTS).** Nothing is published on how an app counts as "known", and there's no procedure for getting
  added ([862005](https://developer.apple.com/forums/thread/862005)).
- **Reported.** Keyboard Maestro's developer: existing permissions "are inherited into 27.3 without issue"
  ([KM forum, 15–16 Dec](https://forum.keyboardmaestro.com/t/mac-os-27-3-privacy-security-changes/52144)). TidBITS
  agrees.
- **Inference.** This explains why the old grant on your other 27.3 Mac still works. TCC grants are tied to the code
  requirement, so a grant made under a stable Developer ID or Apple Development identity should keep surviving
  updates. An ad-hoc build (whose identity is its cdhash) gets a fresh request with each rebuild, and therefore the
  new flow.

### System Settings UI

- **Confirmed (Apple Support 149699).**
  - SAPO has **+** and **−** buttons and an **(i)** per app for the target list.
  - The user chooses **Choose Apps** or **Bypass System Protections**, with **Ask First** or **At Any Time** per
    target app.
  - The full override means confirming each of five categories: Read, Change, Delete, and Export All Your Data;
    View Hidden and Recently Deleted Photos; Browse As You on Websites; Control Your Mac, Apps, and Settings;
    Monitor Everything You Do. Then the user authenticates.
- **Reported.**
  - The **Accessibility** list has no **+**, and dragging an app onto it does nothing. It reads "Only apps with an
    Accessibility designation, such as screen readers and voice control tools, appear here"
    ([FluidVoice#1393](https://github.com/altic-dev/FluidVoice/issues/1393);
    [Scroll Reverser#224](https://github.com/pilotmoon/Scroll-Reverser/issues/224);
    [TidBITS, 8 Dec](https://tidbits.com/2026/12/08/macos-27-3-makes-powerful-app-permissions-scarier-and-more-confusing/)).
  - Drag and drop no longer works for Full Disk Access (TidBITS).
  - **Not found:** an explicit test of drag and drop onto SAPO itself.
  - SAPO's picker accepts only `.app` bundles ([863041](https://developer.apple.com/forums/thread/863041)).
- **Reported.** `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility` opens SAPO on 27.3
  ([TypeWhisper#2054](https://github.com/TypeWhisper/typewhisper-mac/issues/2054); AeroSpace uses it).
  - DTS says the `com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility` form was never documented
    ([857997](https://developer.apple.com/forums/thread/857997)).
  - Apple dropped the `Privacy_AllFiles` deep link in 27.3 (194595765, in the release notes).
  - **Not found:** a documented URL for SAPO.

---

## 3. How other window managers and automation tools handle it

| Tool | What they did / said | Source |
|---|---|---|
| **AeroSpace** | Merged 15 Dec 2026 (fe2dc612): on 27.3, checks `AXIsProcessTrustedWithOptions` with `kAXTrustedCheckOptionTargetBundleIdentifier = kAXTrustedCheckTargetAllApplications`, looking the constants up at runtime for older SDKs. Shows its own NSAlert ("Please add AeroSpace to the list in 'System & App Protection Override'… macOS will rightfully scream at you…") and opens `…?Privacy_Accessibility`. nikitabobko: "`kAXTrustedCheckOptionPrompt` doesn't prompt for a dialog anymore, so apparently we have to implement the dialog ourselves." | [PR #2461](https://github.com/nikitabobko/AeroSpace/pull/2461), [commit fe2dc612](https://github.com/nikitabobko/AeroSpace/commit/fe2dc612), [discussion #2403](https://github.com/nikitabobko/AeroSpace/discussions/2403) |
| **Amethyst** | Fresh install on 26C62: not listed, no prompt. Works after a manual SAPO grant. PR #1930 (15 Dec) adds an alert with the steps and an "Open Privacy & Security" button on 27.3 and later. | [#1929](https://github.com/ianyh/Amethyst/issues/1929), [#1930](https://github.com/ianyh/Amethyst/pull/1930) |
| **Rectangle** | Owner (20 Nov): "Apple hasn't published details on how to handle this yet." Merged #2007 (15 Dec): a new 27.3 permission window that explains what Rectangle does and doesn't do, and walks through the steps. | [#1974](https://github.com/rxhanson/Rectangle/issues/1974), [#2007](https://github.com/rxhanson/Rectangle/pull/2007) |
| **Loop** | The maintainer got Loop working with the new model on 15 Dec and shipped in-app instructions in a dev build on 16 Dec. | [Loop#1212](https://github.com/mrkai77/Loop/issues/1212) |
| **swm (starkwm)** | Version-aware error message with the binary path, and documented manual steps, including re-adding after an upgrade or rebuild. | [swm#104](https://github.com/starkwm/swm/pull/104) |
| **Rift** | Owner: "it needs to be added through the scary dangerous menu unfortunately." | [rift discussion #712](https://github.com/acsandmann/rift/discussions/712) |
| **yabai** | **Nothing found** about the permission change in asmvik/yabai (only unrelated 27.x bugs). | — |
| **Hammerspoon** | v1 is unmaintained ([#3916](https://github.com/Hammerspoon/hammerspoon/issues/3916)). Hammerspoon2's cmsj: `AXIsProcessTrusted()` can be true while posted events are dropped, so HS2 will check and request PostEvent explicitly and warn when events can't be posted. | [Hammerspoon2#553](https://github.com/Hammerspoon/Hammerspoon2/issues/553) |
| **BetterTouchTool** | Andreas Hegenberg (14 Dec): "nothing has changed. BTT uses the same APIs… the permission prompts just look much more scary… macOS doesn't offer a more fine granular permission system for apps like BTT". Explains how to turn off the Live Activity per app. | [folivora community](https://community.folivora.ai/t/macos-27-3-system-app-protection-override-permissions/48517) |
| **Keyboard Maestro** | Peter Lewis (15–16 Dec): cautions against upgrading. Existing grants carry over. New users add Keyboard Maestro Engine.app by hand with **+** and ⌘⇧G to `/Applications/Keyboard Maestro.app/Contents/MacOS`. | [KM forum](https://forum.keyboardmaestro.com/t/mac-os-27-3-privacy-security-changes/52144) |
| **Raycast** | Changelog: "Raycast now asks for and walks you through the new app protection permission in macOS 27.3". | [raycast.com/changelog](https://www.raycast.com/changelog) |
| **Karabiner-Elements** | Needs SAPO for its core service. tekezo will update after release. | [#4625](https://github.com/pqrs-org/Karabiner-Elements/issues/4625) |
| **Scroll Reverser** | pilotmoon: must use **Override System Protections** ("choosing individual apps will not work"). | [#224](https://github.com/pilotmoon/Scroll-Reverser/issues/224) |
| **Ghostty** | No prompt on 26C60. Considering asking for Input Monitoring instead where that's enough. | [#15453](https://github.com/ghostty-org/ghostty/issues/15453) |

**Apple guidance so far** (DTS, Quinn):
- Nothing has been removed; Apple has "reorganised how we gate access to that functionality".
- Input Monitoring is for `.listenOnly` taps, and posting or consuming events needs PostEvent, which now falls under
  SAPO for apps that aren't assistive technology.
- File feedback in Feedback Assistant.

Sources: [857997](https://developer.apple.com/forums/thread/857997), [858570](https://developer.apple.com/forums/thread/858570).

**Commentary:**
- [TidBITS, 8 Dec](https://tidbits.com/2026/12/08/macos-27-3-makes-powerful-app-permissions-scarier-and-more-confusing/):
  the change is alarmist and confusing; there's no reason string.
- [Daring Fireball, 8 Dec](https://daringfireball.net/2026/12/macos_27-3_live_activity_protection_override):
  fine with the dialogs, but the Live Activity goes too far.
- [St. Clair Software, 14 Dec](https://www.stclairsoft.com/blog/2026/12/14/system-app-protection-override-in-macos-27-3/):
  user-facing explainer.
- [Wojciech Kulik](https://wojciechkulik.pl/blog/macos-27-3-new-accessibility-permission-warning-is-beyond-ridiculous),
  author of a tiling WM: counts nine clicks; notes drag and drop worked before 27.3.

**Open Feedback reports cited publicly:**

| FB | Subject | Where cited |
|---|---|---|
| FB25788262 | Prompt option doesn't prompt | 860570 |
| FB25721881 | Narrower grant for input-blocking apps | 862005 |
| FB25923374 | Global tap succeeds without events under a per-app grant | 863041 |
| FB25922745 | SAPO UI doesn't refresh | 863042 |
| FB25922834 | Removing a child app removes the parent | 863047 |
| FB25626409 | PostEvent consent can't be re-granted | Apple's bug, beta 2; cited by DTS via Hammerspoon2#553 |

The FB25646769 / FB25817796 reports (Screen Recording, [858698](https://developer.apple.com/forums/thread/858698))
were withdrawn by their author.

---

## 4. What Dinky needs for new users on 27.3

Current state, read from the repo:
- `Resources/dinky.entitlements` has only `com.apple.security.automation.apple-events`.
- `scripts/bundle.sh` signs with `Apple Development: …` (dev) or Developer ID with `--options runtime --timestamp`
  (release, via `scripts/package-release.sh`), and embeds no profile.
- `Onboarding.isTrusted()` calls `AXIsProcessTrustedWithOptions` without a target, and onboarding says "Turn dinky
  on under Privacy & Security, Accessibility".
- `HotkeyEngine` and `Swipe` create `.defaultTap` (consuming) session taps; `SpaceDragGesture` and `switch.m` post
  events.

### a) Entitlement and provisioning profile: not possible today

- **Confirmed.** There is no request route, no documentation and no Xcode capability (§1). Adding the key to
  `dinky.entitlements` now would be a restricted entitlement with no profile behind it. **Inference:** at best
  ignored; at worst amfid refuses to launch the app.
- **If Apple opens it, and if Dinky qualified** (doubtful, §1). **Inference**, based on how restricted entitlements
  work on macOS today ([TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)):
  1. Request the capability for the explicit App ID `com.brnbw.dinky`.
  2. Create a **Developer ID** provisioning profile for that App ID (needs the Account Holder; Developer ID
     profiles are long-lived).
  3. In `bundle.sh`, copy it to `build/dinky.app/Contents/embedded.provisionprofile` before signing the app.
  4. Add `<key>com.apple.developer.assistive-technology</key><true/>` to the entitlements.
  5. Keep `--options runtime --timestamp`, then notarize as now.
  6. Dev builds would need a separate **development** profile for the Apple Development identity, which ties the app
     to registered Macs. Builds without a profile must leave the entitlement out (two entitlement files, or strip
     it when no profile is present).

### b) Info.plist usage string: none exists

- **Confirmed (checked).** No `NS…UsageDescription` key exists for Accessibility, PostEvent or SAPO: none in the
  27.3 SDK headers, none read by universalAccessAuthWarn, and none in Apple's notice. TidBITS complains that there's
  no reason string. Nothing to add.

### c) Onboarding changes (do these now)

1. **Detect full access correctly.** On 27.3 and later, treat Dinky as ready only when `AXIsProcessTrustedWithOptions`
   with `kAXTrustedCheckOptionTargetBundleIdentifier = kAXTrustedCheckTargetAllApplications` is true.
   - Plain `AXIsProcessTrusted()` / no-target checks return **true after a single per-app grant** (SDK header;
     KiwiDesk measurement).
   - Dinky's global consuming taps and event posting don't work under per-app grants (reported, §2).
   - Build with the 27.3 SDK, or resolve the constants at runtime as AeroSpace does.
   - Optionally also gate on `CGPreflightPostEventAccess()` (stays false under per-app grants), but test it under
     the full override first. TypeWhisper warns about reading it as "may post".
2. **Explain the new path in Dinky's own UI**, because the system won't prompt:
   1. System Settings → Privacy & Security → **System & App Protection Override**
   2. **+**, then pick dinky. It may already show under "Recently Requested" after a request call.
   3. **Override System Protections**, not "Choose Apps".
   4. Confirm the five warnings, then **Allow System & App Protection Override**, then authenticate.
   - Rename "Accessibility" in the copy on 27.3 and later; keep the current text for 15–27.2.
   - Like Rectangle, AeroSpace and BTT, say plainly what Dinky does and doesn't do with the access.
3. **Deep link:** `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility` (what Dinky
   already uses) is reported to open SAPO on 27.3, but it isn't documented. Keep the written steps as a fallback.
4. **Keep polling** (Dinky already polls every second). A grant was seen to change `AXIsProcessTrusted()` without a
   relaunch (TypeWhisper). Whether taps created before the grant start working without recreating them is
   **not verified**; recreate taps on transition.
5. **Optional:** call the prompt option once anyway, so dinky shows under "Recently Requested" (Inference: that's
   what the `recentlyDenied` phase records).
6. Mention the per-app **Live Activities** switch, so users can silence the indicator (Daring Fireball, BTT).
7. `Doctor.swift` could report "per-app only" vs "full" using the same check.

### d) Local dev builds and test helpers

- **Dev builds.** Keep signing with the stable Apple Development identity (bundle.sh already does this "so the
  grant survives rebuilds"). **Inference:** a grant made once by hand via SAPO should then survive rebuilds, as it
  did before.
- **Ad-hoc-signed helpers** (your `notEntitled` → `recentlyDenied` case):
  - They will never get a prompt.
  - Each rebuild changes the cdhash and so the TCC identity (Inference).
  - SAPO's picker accepts only `.app` bundles (reported).
  - A bare executable can't carry a restricted entitlement anyway (TN3125).
  - **Recommendation:**
    1. Build helpers as `.app` bundles (e.g. `DinkyFuzzHelper.app`) with stable bundle IDs.
    2. Sign them with the same Apple Development identity, not `-`.
    3. Grant each one once by hand via SAPO → + → Override.
    4. Check with the all-apps option before running.
- **VMs and test rigs.** `tccutil reset` still works for clearing. Apps can't write the TCC database (27.0). MDM
  PPPC still grants Accessibility on 27.3 and locks the setting, but the key is deprecated and users are notified
  ([enterprise notes](https://support.apple.com/en-us/148830)). That's only an option if the VM is MDM-enrolled.
  **Not found:** any other supported unattended grant path.
- **Not found:** any way for a non-entitled app to get the old one-click prompt back.

---

## Worth knowing

- macOS 27.3 (26C62) is the public release of 14 Dec 2026. Apple's two key texts are dated 16 Nov 2026
  ([News](https://developer.apple.com/news/?id=oqng0zjk), [Support 149699](https://support.apple.com/en-us/149699)).
  Neither has been updated with the promised entitlement details as of 16 Dec.
- No WWDC26 session covers this: it landed in a point release after WWDC. The latest edition of the Apple Platform
  Security guide I found is dated August 2026, before the change.
- "Known apps" keep the old experience without the entitlement, but the list is unpublished and DTS says there's no
  way to apply to it.
- Under a per-app grant, a global `tapCreate` *succeeds but delivers nothing* (reported). Don't read "tap created"
  as "tap works".
- `x-apple.systempreferences:…?Privacy_AllFiles` is officially dead in 27.3. The `Privacy_Accessibility` link
  happens to open SAPO, but it isn't documented either.
- The Live Activity / menu bar indicator shows whenever an app uses SAPO, MDM-granted apps included. Users can turn
  it off per app (admin auth required). The `defaults` workaround from the betas was blocked at RC (Daring Fireball).
- Many of the GitHub issues cited were written with AI assistance (several say so). I relied on them only where
  their measurements agree with each other or with SDK headers, Apple text or system binaries.
- The `com.apple.developer.assistive-technology` key name comes only from strings in Apple's binaries. If Apple
  publishes the entitlement under a different key, the binaries will tell you which one is right.
