# AeroSpace fork plan

Behaviour spec for the changes in this fork. Based on upstream `main` (ahead of v0.21.3-Beta).

Daily setup this is designed around: a laptop that docks and undocks several times a day across several desks
with different monitors, five workspaces (5 forced to the secondary monitor), most apps floating by default.

## Build order

1. Floating window fixes (bugs hit today)
2. Desk-aware monitor restore
3. Sticky floating windows
4. Per-app scratchpads
5. Focused window border

## Progress

Branch `fork/floating-fixes`.

- **Done: popups from tiled apps.** The cause was the user config, not AeroSpace. The rules for Cody, Outlook,
  Slack, Mail, Calendar and WhatsApp ran `layout tiling` on every new window from those apps. That included
  dialogs and compose windows that AeroSpace had already decided should float. Those rules now only run
  `move-node-to-workspace`, and normal windows still tile by default. Backup:
  `~/.config/aerospace/aerospace.toml.bak-2026-12-01`.
- **Done, needs build and test: hidden and minimised windows return to their exact spot.** This uses
  `PrevTilingSlot` in `Window.swift` and `enterMacOsNativeUnconventionalState` / `bindToPrevTilingSlot` in
  `normalizeLayoutReason.swift`, with tests in `PrevTilingSlotTest.swift`.
- **Done, needs build and test: closed windows are never "restored" into a new window.** If macOS reuses a closed
  window's native id for a new window of the same app (upstream #2234), the new window was put into the closed
  window's old spot and skipped `on-window-detected`. Windows closed while the screen is unlocked are now never
  restored. See `reallyClosedWindowIds` in `closedWindowsCache.swift`.
- **Moved to section 2: floating windows off-screen after a display change.** AeroSpace has no display-change
  hook. Clamping on every layout pass races with unhiding windows from the corner when switching workspaces, so
  the fix belongs with the desk-restore display-change handling.
- **Needs a repro: stacking.** AeroSpace only raises a window when it focuses it (`MacApp.nativeFocus`). It never
  reorders windows while re-tiling, so we need a concrete case where a floating window ends up behind.
- **To investigate once the build works: slow window detection** (upstream #1615).
- **Note on tombstones:** upstream is moving toward tombstones (`WindowLifeStatus.invisible`), meaning windows
  that stay in the tree while invisible. That may eventually replace both `PrevTilingSlot` and the closed-windows
  cache. Keep these changes small so they're easy to drop.

Branch `fork/desk-restore`, stacked on `fork/floating-fixes`.

- **Done, needs a real-world test: desk memory.** See `Sources/AppBundle/desk/`.
  - `DeskState.swift` holds the pure model and the restore planner. They're unit-tested, because the test
    infrastructure can't simulate multiple monitors (upstream #1490).
  - `deskMemory.swift` covers recording after each layout, restoring once displays settle (1.5 s), saving to
    `~/.local/state/aerospace/desk-memory.json`, and bringing off-screen floating windows back.
  - Displays are identified by UUID (`MonitorInfo.displayId`).
- **Done, tested with a restart: each desk remembers each workspace's tiling tree** (`deskTilingLayout.swift`).
  Container structure, tiles or accordion, orientation and each window's part of its container (parts, not
  points, so it fits another display). This was missing at first: a workspace kept one tree across desks, so an
  accordion set on the laptop came back when docking. Restored on a desk change and at startup; recorded after
  every layout. Closed windows are skipped, windows opened since get a tile at the end, and a window of a hidden
  app keeps its spot in the restored tree (its `PrevTilingSlot` is rewritten). Only windows already on the
  workspace are rearranged; none move between workspaces. Memory saved before this has no trees: a desk learns its
  layouts the first time it's used after the update. The laptop desk was seeded with the user's accordion for
  workspaces 2 and 3.

Branch `fork/sticky`, stacked on `fork/desk-restore`.

- **Done, needs a real-world test: the `sticky [on|off]` command. With no argument it toggles.** Sticky windows follow the visible
  workspace of their monitor (`moveStickyWindowsToVisibleWorkspaces` in `refreshModel_nonCancellable`) without
  becoming any workspace's most recent window. `layout tiling` clears sticky.

Branch `fork/scratchpad`, stacked on `fork/sticky`.

- **Done, needs a real-world test: the `scratchpad <name>` command and `[scratchpad.<name>]` config.**
  - Hiding uses macOS-native app hide, so cmd-H and Tinycast's second press both dismiss the scratchpad.
  - `onNativeFocusChangedForScratchpads` (called from `updateFocusCache`) summons the window to the focused
    workspace when the app is activated in any way, and hides the app on click-away.
  - New scratchpad windows skip `on-window-detected`.

Branch `fork/border`, stacked on `fork/scratchpad`.

- **Done, needs a real-world test: `[focused-border]`.** It's an overlay `NSWindow` ordered above the focused
  window (`FocusedWindowBorder.swift`), updated at the end of every refresh session.
- **Risk to check live:** `NSWindow.order(.above, relativeTo:)` with another app's window number. If macOS
  ignores it, the border would show above everything at the normal window level.

Branch `fork/settings-ui`, stacked on `fork/border`.

- **Done, tested live: the Settings window** (menu bar → Settings…, or `aerospace settings [<section>]`).
  The TOML file stays the source of truth. Code: `Sources/AppBundle/settings/`.
  - `ConfigTomlWriter` writes the config in a canonical layout. TOMLDecoder doesn't keep comments or key
    order, so custom comments are dropped on save (user's choice, option A). Every save keeps a backup in
    `~/.local/state/aerospace/config-backups`.
  - `ConfigDocument` is the draft. Keys the UI doesn't know survive edits. Validation is the real `parseConfig`,
    plus a check for blank values.
  - Border and gaps preview live by changing the global `config`. Everything else applies on save.
  - Hotkeys are paused while a key is being recorded.
- Tested live with a GUI driver: every section renders the user's config; the border width preview, Revert,
  Save (file, backup, reload), "Create Rule for Windows Like This…", and the key recorder all work.

Branch `fork/settings-redesign`, stacked on `fork/settings-ui`.

- **Done, tested live: the Settings redesign and the window panel.** Same engine (writer, draft, validation,
  backups, live preview), new screens: Apps, Workspaces, Shortcuts, Look, General.
  - No Save button. Valid changes are saved and applied 0.5 s after they're made. ⌘Z / ⇧⌘Z undo and redo
    (quick changes such as a slider drag are one step). One backup before the first save after loading.
    A config with errors isn't saved; the status at the bottom of the sidebar says so.
  - Apps (`AppBehavior.swift`): one tile per app with a rule or scratchpad. Behaviour is worked out the way
    AeroSpace runs the rules (first match stops unless `check-further-callbacks`). An edit changes only that
    app's own rule, in place, keeping its condition (name regex or app ID). A name rule that also matches other
    installed apps is split off into an app-ID rule first. Rules the pane can't show stay as they are and are
    editable under "All Rules…" and in the config editor.
  - Workspaces: displays to scale; drag a workspace onto a display to keep it there
    (`workspace-to-monitor-force-assignment`); remembered desks.
  - Shortcuts (`ShortcutCatalog.swift`): bindings grouped by intent (⌥H/J/K/L is one row), keycaps, click to record.
  - Look: live miniature, presets, sliders; a separate value for the built-in display (`monitor.built-in`).
  - General: startup, layout, mouse, keyboard, config file editor, restore a backup, advanced options.
- **`window-panel` command** (`alt-cmd-w` in the test config): a glass HUD over the focused window. Tile, float,
  every workspace, fill screen, send to a workspace, and "Always do this for <app>" which writes the app's rule
  (for another window of the app: its "Other windows" setting; for a call window: "Calls follow me"). Keys: T F S
  M R 1–9, Esc.
- Tested live: Edge Float → Tile wrote the Edge rule in place, ⌘Z restored the file byte for byte; Roomy preset
  changed only the built-in values, undone; key recording ⌥H → ⌥Y, undone; Teams "Calls follow me", undone;
  the panel's "Always do this" wrote an app-ID rule, undone from Settings; Esc and a second `window-panel` close it.
- Also end to end: Calculator as a pop-up with a recorded ⌥C shortcut (⌥C showed and hid it, Reset to Default
  removed the scratchpad and the shortcut); an edit made in a text editor is picked up; panel keys with real
  keyboard events (S, R, Esc) and a real ⌘Z. Synthetic keys from the GUI driver activate AeroSpace, which closes
  the panel, so panel keys have to be tested with real key events (`CGEvent` posted to the HID tap).
- Reviewed in a loop (GPT-6.2 Astra, P0/P1 only) until clean, fixes in the "Settings: …" commits after the
  redesign. "Calls follow me" used to write a sticky rule by title; that's replaced by `[extra-windows]` (below),
  because a title-only rule also matched the main Teams window ("Chat | Eske Team meeting").
- Known limitations: choosing a layout for an app whose own rule continues to a later per-title exception that
  stops the checks (only in hand-written configs) can't beat a catch-all `layout floating` after it. The pane
  shows the effective layout, so it's visible. Fill Screen in the window panel isn't remembered.

- **Done, tested live: windows' minimum sizes** (`layout/minimumSize.swift`). Some apps don't let a window be as
  small as its tile; the size is learned a moment after the layout and the split is fitted around it, kept per app
  in `~/.local/state/aerospace/minimum-sizes.json`. Fixed after Outlook got stuck at half the Dell: it had learned
  1672 pt, the laptop's whole width, when macOS squeezed it to fit after undocking, and a learned size could only
  grow. Now a size as big as the display isn't learned, nothing is learned for 5 s after displays change, a window
  dragged smaller by its own edge lowers its minimum to the size the app shows (the app stops the drag at its real
  one), and the remembered size is the latest one, so it can go down.
  - At first, a drag forgot the minimum of every window that shrank and learned it again after release. That broke
    twice: the neighbour of a window dragged wider lost its protection and was pushed off the screen until release;
    and a window that the app stopped at its minimum during the drag fitted its new slot exactly, so it "learned"
    no minimum at all. Now nothing is forgotten. The neighbour stays on screen at its minimum; the dragged window
    can still overlap it until release (AeroSpace doesn't resize a window during a live drag), then snaps back.
  - A minimum that was never learned can't protect a neighbour: the first such drag for an app still pushes it off
    until release, which teaches the minimum for good.
- **Done, tested live: dragged windows stop growing at the limit of their layout** (`mouse/resizeLimits.swift`).
  macOS has no maximum size one app can set on another's window, so an event tap (on its own thread) keeps the
  left-mouse drag events within the limit: the edge and the cursor stop where the windows beyond the edge get their
  minimum (the far side of the container, minus their minimums and the gaps; the screen edge if nothing is beyond).
  - The limit is set at mouse-down, from the last layout, when the press is within 3 pt inside or 12 pt outside a
    tile's edge and no other window is on top there (checked with the window list, only near edges). Waiting for
    the app's resize notification was too late for Teams: the edge was 400 pt past the limit before it arrived.
    The resize notifications then update the limit, only for an axis whose edge moved while the other stayed.
  - Setting the window's size back during the drag instead (prototype) fought the app's live resize and threw Teams
    off the screen.
  - Tested with synthetic drags: Teams stopped at 1873 with the cursor held at 1904 (limit 1903 for Outlook's
    1045), Aside at 2339 with the cursor at 2375 (limit 2374 for Edge's 574). The synthetic first drag step (30 pt)
    is lost by the apps, so the edge stops that much short; a real drag's first step is a few points.
  - Limits: a corner grabbed farther than 3 pt inside is limited only on the axis it's caught on; an unknown
    minimum counts as zero.
- **Done, tested live: one place per app (`[extra-windows]`, `tree/extraWindows.swift`).** A window that opens
  while its app already has a tiled window floats at its own size, centred over the tiles of its workspace, so the
  tiles don't reshuffle. It runs after `on-window-detected`, so an app rule like Teams' `layout tiling` no longer
  tiles meeting or compose windows. A title rule that tiles still wins, and so does `layout --for-next-detected-window`.
  - Call windows (an extra window whose title, up to the first ` | `, has `meeting|call|huddle|webinar`) of
    `calls-follow-apps` (default: Teams, Zoom) go to the focused workspace, sticky and floating, docked
    bottom-right at 30% × 35% of the screen (the app may keep it bigger). Titles set late are re-checked for 6 s.
  - Settings: per app "Other windows: Float / Tile like the main window" (`tile-apps`) and "Calls follow me"
    (`calls-follow-apps`). The window panel tiles once (T) or always (R → "Always do this for other <app> windows").
  - Skipped: windows open at AeroSpace startup, and windows an app opens in its first 10 s (restored windows).
  - Tested live with TextEdit (a tiling rule to workspace 4 and calls on): a second window floated centred
    (656×422) with the tile untouched; a "Meeting join" window docked 559×355 bottom-right of workspace 1 and
    followed me to other workspaces; closing it left Cody's tile as it was; a window opened in the background on
    hidden workspace 4 showed up centred when switching there; panel T tiled it and R wrote `tile-apps`.
  - **Limit: calls can't stay on top.** macOS only lets an app reorder its own windows. `kAXRaiseAction` on a
    background app's window and `SLSOrderWindow` (error 1000) both leave it behind the active app; yabai needs its
    scripting addition with SIP off for this. A focused tile under the corner covers the call.
  - **Limit: a call that is the app's only window isn't docked**, e.g. Zoom opened from a link with its home window
    closed. Title alone can't tell a meeting window from the main one.
- **Done, measured live: performance.** Measured before (debug build, Time Profiler + frame-by-frame window
  positions): a workspace switch took ~80 ms of AeroSpace work, an activation 100–150 ms before anything moved, the
  desktop showed for ~28 ms between Cody leaving and Teams arriving, and dragged edges trailed by 68–83 ms.
  After (optimized build, same steps): main-thread work over the run 3.5 s → 0.92 s; per-session work 11–74 ms →
  2–4 ms; command switches show after 59–130 ms (was 110–240; ~60 ms of it is the CLI starting, which hotkeys skip);
  activations 44–95 ms (was 104–150), Teams included; no desktop flash in 8 switches. The rest is the apps moving their
  windows: Outlook acknowledges a move at once but shows it up to ~100 ms later.
  Dragged edges still trail by ~80–90 ms; AeroSpace's work per drag event is ~2 ms now, so the rest is the apps (no
  baseline without AeroSpace yet).
  - 68% of the main thread went to `Thread.callStackSymbols` on every tree unbind, and every refresh re-attached the
    five force-assigned workspaces. Now raw return addresses are kept and symbolized only when printed, and a
    workspace that's already in place isn't re-attached.
  - A frame is set only if it changed, the app failed to set it, or the window moved since (checked against the
    window server on AX moved/resized notifications). Every layout used to set every window's frame, including the
    ones parked in the corner, and toggle `AXEnhancedUserInterface` around each (up to 283 ms for Outlook).
  - Outgoing windows are hidden once the incoming apps have set their frames (at most 200 ms; reported before the
    app's accessibility setting is switched back on), so the desktop doesn't show through between a fast app and a
    slow one.
  - Activation lays out as soon as the focus moves to the app's workspace, before the full refresh.
  - A cancelled AX job returns at once instead of waiting for a busy app's thread.
  - During a drag: no AX calls to the dragged app (its rect comes from the window server), no full refresh per
    resize event (one on mouse-up). The edge of a window that isn't focused can be dragged too: the window grabbed at
    mouse-down counts (it used to be snapped back on every refresh).
  - Smaller: concurrent hidden/native state queries, running apps listed only after a launch or quit (or every 10 s;
    reading each one's pid costs a call to another process), monitor infos cached within a main-queue job, menu bar
    model assigned only on change.
  - `script/run-fork-app.sh` builds an optimized build by default (`--debug` for the debug one).
  - A window's size is set only if it isn't the one asked for already (asking for the size is quick). A window shown
    from the corner keeps its size, but setting it anyway took Teams 8–10 ms per set (twice per move). AeroSpace's AX
    time per shown window, median: Teams 16 → 5 ms, Outlook 13 → 4 ms, Cody 4 → 1.5 ms. On screen it's within the
    noise: what's left is macOS telling AeroSpace about an activation (~27 ms), Teams answering which window is focused
    (~16 ms), and the apps showing the move (Cody and Teams ~25–50 ms after accepting it; Outlook up to ~450 ms on the
    first move after it has been idle).
  - Not done: windows sometimes slide in from the bottom-right corner. Another app (most likely Tinycast) switches
    `AXEnhancedUserInterface` back on in Cody/Teams/Outlook while AeroSpace moves their windows (2 slides in ~24
    moves). Once a slide has started, AX can't stop it, and checking the setting again right before the move didn't
    help (3 slides in 2 runs).
  - **Tested and rejected (2026-12-03): moving an activated app's window before its AX focus reply.** The prototype
    queued a position-only move when the app had one known parked window and its tile was unambiguous. Focus still came
    from the app. On the laptop, the same 48 app/workspace shortcuts ran on release `f9046b46`, the optimized prototype,
    and the original release again. All 144 ended on the intended native window and workspace. The early move ran on
    25 of 26 single app activations; on rapid pairs, 3 of 8 early moves had to be undone.
    - Median key-down to target app frontmost **and** at its final WindowServer bounds (original / prototype / original,
      four trials per case per block): Outlook with Teams last focused **261 / 205 / 218 ms**; Outlook with Outlook last
      focused **90 / 97 / 96 ms**; Aside with Edge last focused **70 / 76 / 62 ms**. The baseline drift was substantial;
      the prototype didn't give a reliable overall gain. On the three early moves in the first Outlook case, the first
      AX read was now `AXEnhancedUserInterface` and still took **144–156 ms**. Moving the focus read later shifted the wait.
    - Intermediate on-screen window positions occurred in **1 / 5 / 0** of the 48 trials in the three blocks. These were
      bounds samples, not content-paint timings; they don't identify who enabled an animation. No focus-path change kept.
  - **Done, measured live (2026-12-03): generic switching & AX pipeline optimizations.** Eliminated four generic
    hot-path bottlenecks without any app-specific logic:
    - Self-move refresh suppression & refresh serialization (`FrameState.checked(windowServerRect:)`, `movedObs` /
      `resizedObs`, `HeavyRefreshGate`, batched `windowServerRects`): stops AeroSpace's own moves from triggering
      redundant heavy refreshes, and serializes heavy refreshes while `runLightSession` is running.
    - Floating-window fast path & event-driven waits (`unhideFromCorner()` returning known rects to
      `layoutWorkspace(knownFloatingRects:)`, batched `hideInCorner` rect prefetch, `AwaitableSignal` replacing 2 ms
      polling in `waitForFrames`, `getQuickRect` in `FocusedWindowBorder`, deferred tray/secure-input refresh,
      `.userInteractive` AX thread QoS, and App Nap activity token).
    - Debounced `AXEnhancedUserInterface` restore (`EnhancedUiAnimations.swift`): keeps `AXEnhancedUserInterface` off
      across rapid switches and restores it once after 350 ms idle (flushed on termination with a 200 ms cap).
    - Ordering fix caught by the first live A/B/A run: calling `nativeFocus()` before queueing outgoing corner hides
      improved `alt 3→1` `key_to_target` (37–40 → 22 ms) but regressed `alt 3→1` `key_to_all` (53–58 → 112 ms) when
      Outlook was frontmost because macOS deactivated Outlook before its hide was queued. Queueing `.hideWindows`
      before `.nativeFocus` (keeping `.waitForFocusedWindow` when nothing is hiding) resolved the regression.
    - Verified in a matched 144-trial laptop A1/B/A2 run (`20261203-111819-abab`, baseline `C7712621` vs candidate
      `74776731`, 48 trials/block, 144/144 ended on intended app/window/workspace, 0/48 intermediate slide rects in B vs
      0/48 in A1 and 2/48 in A2):
      - Workspace hotkeys `key_to_target` (A1 / B / A2 medians, ms): `alt 2→1` **32.9 / 16.3 / 33.9** (−17.9 ms, 95% CI
        [−21.8, −14.1]); `alt 3→1` **42.1 / 20.0 / 36.5** (−19.3 ms, CI [−24.5, −14.8]); `alt 3→1 after rapid`
        **32.4 / 14.9 / 26.0** (−13.8 ms, CI [−19.6, −9.2]).
      - Workspace hotkeys `key_to_all`: `alt 2→1` **55.1 / 35.2 / 52.8** (−20.4 ms, CI [−30.8, −8.5]); `alt 3→1`
        **52.0 / 36.4 / 59.2** (−18.2 ms); `alt 3→1 after rapid` **42.2 / 28.8 / 42.6** (−13.4 ms, CI [−23.4, −3.8]).
      - External Tinycast app switches `key_to_all` (clearing outgoing windows): `S show` (both) **134.3 / 92.0 / 134.7**
        (−43.5 ms, CI [−57.9, −30.2]); `A show, ws3 last focused Teams` **293.6 / 226.4 / 272.9** (−50.9 ms, CI [−88.3,
        −33.0]); `A show, ws3 last focused Outlook` **143.7 / 110.0 / 137.1** (−33.1 ms, CI [−41.8, −25.9]); `F show`
        **120.7 / 84.9 / 232.0** (−41.6 ms, CI [−251.6, −33.5]); `rapid A→S 40ms` **382.6 / 112.0 / 368.5** (n=1/block).
        External app-switch `key_to_target` was unchanged within noise (still gated by Tinycast activating the app
        before AeroSpace is notified).
      - Signpost internals across the three blocks (A1 / B / A2): heavy refreshes/switch **3.82 / 1.73 / 4.36**,
        overlapping heavy refreshes during `runLightSession` **7/18 / 0/18 / 12/18**, median `runLightSession`
        **35.8 / 18.4 / 34.2 ms**, total `AXEnhancedUserInterface` write time **1,322 / 196 / 1,865 ms** (stalls ≥ 10 ms:
        **37 / 1 / 37**). Limits: single laptop display, WindowServer bounds sampling (~4.2 ms interval, not content
        paint), small n per sub-condition.
  - **Done, measured live (2026-12-03): eliminate duplicate corner hides, AX ID lookups, and same-monitor size
    readbacks.** Second generic engine pass on top of `d63d022d`:
    - Removed the synchronous `windowServerRect` call inside `setAxFrame`'s AX thread closure (which stalled
      `waitForFrames` and captured pre-move rects) and taught `FrameState.checked` to recognize macOS's upward titlebar
      clamp on corner hides, character-cell grid snapping, min-size clamping, and a 100 ms async WindowServer commit
      grace window.
    - Passed the native window ID via `AXObserverAddNotification` `refcon` (`AxSubscription.bulkSubscribe`) so
      `movedObs` and `resizedObs` avoid `_AXUIElementGetWindow` IPC; in `refreshAndGetAliveWindowIds`, fetched
      `Ax.windowsAttr` first so `containingNativeWindowId()` only runs on cached windows not listed by the app.
    - Skipped the post-move `getIndividual(Ax.sizeAttr)` readback in `setFrame` for same-monitor moves
      (`shouldVerifySizeAfterMove`, keeping the check for cross-monitor or unknown-origin multi-monitor moves).
    - Used settled rects and known layout slots (`knownRectBeforeHide`) in `hideWindowsOfInvisibleWorkspaces` so tiled
      workspaces skip `windowServerRects` IPC before `nativeFocus()`.
    - Verified in a matched 144-trial laptop A1/B/A2 run directly against Phase 1 (`20261203-122107-abab`, baseline
      Phase 1 `74776731` vs candidate `60F0AB43`, 48 trials/block, 144/144 correct, 0/48 intermediate slide rects in B
      vs 1/48 in A1 and 2/48 in A2):
      - Signpost internals (A1 / B / A2): `setAxFrame`/switch **4.43 / 3.00 / 4.48** vs 3.00 moved windows (**1.00×**,
        zero redundant moves), heavy refreshes/switch **1.98 / 1.00 / 2.48**, `runLightSession` median
        **17.1 / 14.7 / 19.0 ms**, total `containingNativeWindowId()` time **2,468 / 350 / 2,810 ms** (stalls ≥ 1 ms:
        **214 / 39 / 280**).
      - Wall-clock latency on top of Phase 1 (A1 / B / A2 medians, ms): `alt 3→1` `key_to_target` **15.2 / 12.6 / 15.0**
        (IQR `[12.2–13.3]`, warm −2.6 ms, CI [−4.8, +0.1]), `key_to_all` **33.3 / 28.4 / 31.7** (−4.6 ms); `F show`
        `key_to_all` **73.9 / 66.7 / 70.3** (−6.9 ms, 95% CI [−12.6, −0.7]); `S show` `key_to_all` **82.6 / 75.0 / 81.4**
        (−6.8 ms); `A show` `key_to_all` **107.9 / 94.9 / 245.8** (−12.3 ms). `alt 2→1` (n=4/block: 16.8 / 18.6 / 17.6)
        and `D show` `key_to_target` were within single-sample noise. Limits: single laptop display, 5-window topology
        (no open accessory windows during this run), ~4.2 ms bounds sampling.
  - **Done, measured live (2026-12-03): generic `focus-app` command, stale-focus guard, and hot-path signposts.**
    - Added generic `focus-app [--no-launch] [--cycle] <app>` (matching by exact bundle ID, case-insensitive bundle ID,
      or case-insensitive app name; preferring managed windows via an in-memory `MacApp.allAppsMap` fast path before
      falling back to `NSWorkspace.shared.runningApplications`; never hiding on a second press; launching if not running
      unless `--no-launch`), CLI docs/BNF grammar, and Settings `ShortcutCatalog` integration.
    - Added a stale-focus guard to `PendingNativeFocus.focusIfPending()` so a session that resumes after `globalFocus`
      moved elsewhere never steals macOS focus back.
    - Added `os_signpost` intervals on `waitForShownWindows`, `waitForFocusedWindow`, `hideWindows`, `nativeFocus`,
      `updateTrayText`, `updateFocusedWindowBorder`, and `menuBarImageRenderer`.
    - Zero-regression A1/B/A2 check vs Phase 1.5 (`20261203-125258-abab`, 114 trials, baseline `60F0AB43` vs candidate
      `E9FBE1B8`): no regressions (`alt 3→1` **17.2 / 13.4 / 17.4 ms**, `alt 2→1` **18.1 / 17.7 / 17.0 ms**, 0
      intermediate slide rects in B).
    - Direct app-switch comparison on Phase 2 (`20261203-125728-focus-app`, temporary `--config-path` copy with
      `alt-6..9 = 'focus-app ...'`, 42/42 completed trials `ok=True`; non-overlapping min–max ranges vs Tinycast A1,
      n=4/condition):
      - `A show (ws3 last Teams)`: **84.1 [81.2–96.6] → 20.2 [19.6–21.6] ms** (**4.2× faster**; `key_to_all` **84.1 → 20.2 ms**)
      - `A show (ws3 last Outlook)`: **83.4 [78.3–84.5] → 18.3 [13.7–23.8] ms** (**4.6× faster**; `key_to_all` **83.4 → 21.9 ms**)
      - `S show (ws2 last Aside)`: **62.6 [60.3–66.6] → 21.3 [17.7–22.1] ms** (**3.0× faster**; `key_to_all` **67.7 → 21.3 ms**)
      - `D show (from Aside)`: **57.7 [45.5–60.8] → 16.5 [12.5–20.2] ms** (**3.5× faster**; `key_to_all` **66.3 → 24.1 ms**)
      - `F show (ws3 last Outlook)`: **58.3 [58.2–126.9] → 14.9 [12.7–17.2] ms** (**3.9× faster**; `key_to_all` **71.4 → 26.2 ms**)
      - Same-workspace `Teams→Outlook` **11.7 ms**, `Outlook→Teams` **12.5 ms** (n=1 each).
      - Limits: single laptop display, ~4.2 ms bounds sampling; Block A2, 2nd-press no-hide, and rapid `focus-app` trials
        aborted cleanly after a slight pointer nudge (`refused=user input: pointer moved`), so live `focus-app` numbers
        are A1/B (with full 114-trial A1/B/A2 Tinycast baseline captured immediately prior) and 2nd-press/rapid remain
        unit-tested pending the next live run.
    - Hot-path signpost findings from Block B (`signposts-B-pid76930.ndjson`) identifying Phase 3 targets:
      `nativeFocus` (`nsApp.activate()` on main thread) **5.65 ms** median / **11.62 ms** p90 / **16.05 ms** max;
      `waitForShownWindows` waiting **2.5–5.6 ms** *after* the AX move already finished; `updateTrayText` **0.91 ms**
      (up to **6.21 ms**); `updateFocusedWindowBorder` **0.19 ms** (up to **5.15 ms**); `menuBarImageRenderer` **0.68 ms**
      (up to **4.70 ms**, 59× per block).
  - **Phase 3 (AX wakeup, tray/menu-bar & border hot-path optimizations):**
    - `FrameCompletion` + direct AX-thread `frameJobsChanged.signal()` in `MacApp.swift` so `waitForShownWindows` wakes
      directly from the app's AX thread instead of bouncing through a `@MainActor` task.
    - 64-entry LRU `MenuBarImageCache` + `MenuBarRenderKey` in `MenuBarLabel.swift`, cached `textEditorToOpenConfig()`
      (invalidated on config reload), 0.25 s `TimedCache` for `monitorInfosCache` (invalidated on
      `didChangeScreenParametersNotification`), `NonRegularPids` scan skipping in `refreshAllAndGetAliveWindowIds`, and
      `MacApp.activateNow(_:)` cancelling pending `focusJob` before direct activations in `FocusAppCommand` and
      `ScratchpadCommand`.
    - Coalesced `TrayMenuModel.update(trayText:trayItems:workspaces:)` (single `objectWillChange.send()` instead of up to
      3) + cached `MacApp.name` (avoiding per-window `NSRunningApplication.localizedName` LaunchServices IPC on every
      `runLightSession`).
    - GPU layer-backed `BorderView` (`CALayer` `borderWidth`/`cornerRadius`/`cornerCurve = .circular` under
      `CATransaction.setDisableActions(true)`) + `FocusedBorderChanges` diffing in `FocusedWindowBorder.swift` (skips
      redundant `setFrame` when only z-order changes).
    - **Rejected sub-change (`NativeFocusDispatcher`):** Tested offloading `NSRunningApplication.activate()` to a
      background `.userInteractive` serial queue in a 142-trial A1/B/A2 run (`20261203-131509-abab`, candidate
      `81287F61` vs Phase 2 `E9FBE1B8`, aborted at A2 #46 on pointer nudge). It regressed `alt 3→1` `key_to_target` by
      **+4.3 ms** (`17.4 / 15.2 → 20.4 ms`, 95% CI `+0.3` to `+8.9 ms`): 6/6 Block B trials with main-thread
      `tray + border ≥ 3.5 ms` stalled frontmost activation by `+4.8` to `+11.4 ms` behind `updateTrayText` +
      `updateFocusedWindowBorder` (which also saw stale `frontmostApplication` and hid the border), vs 0/32 lag trials
      with synchronous `@MainActor` activation. Reverted before adopting Phase 3.
    - **Measured live (Phase 3a, `E09ECCDD` vs Phase 2 `E9FBE1B8`, full 144-trial A1/B/A2 `20261203-143223-abab`,
      restoration `ALL OK`, 0 `intermediate_rects` in Block B):**
      - `updateTrayText`: **1.08 / 1.06 → 0.09 ms** median (**12× faster**, total **231.1 / 247.5 → 18.1 ms**, **−92%**).
      - `menuBarImageRenderer`: **68 / 73 → 10 calls** (**−86%**), total **48.6 / 53.9 → 12.4 ms** (**−75%**).
      - Combined `updateTrayText + updateFocusedWindowBorder` (no-`nativeFocus` light sessions, n≈160/block):
        **1.33 / 1.27 → 0.53 ms** median (**2.5× faster**, total **223.2 / 216.2 → 102.3 ms**, **−54%**); `with nativeFocus`
        total **126.6 / 181.6 → 120.6 ms**. (Standalone `updateFocusedWindowBorder` no-NF median rose `0.19/0.18 → 0.44 ms`
        because `updateTrayText` no longer warmed LaunchServices IPC before `updateFocusedWindowBorder` polled
        `nsApp.isHidden` / `frontmostApplication`.)
      - `runLightSession`: **4.22 / 3.99 → 3.01 ms** median (**−27%**), total **1,283 / 1,474 → 1,141 ms**.
      - `waitForShownWindows` wakeup (`last set end → wait end`): p75 **3.69 / 2.42 → 1.60 ms**, p90 **4.78 / 4.17 → 3.66 ms**.
      - Wall-clock `key_to_target` (zero regressions across all groups; `alt 3→1` `front−rect` lag eliminated, `1/12`
        matching A1/A2):
        - `alt 3→1` warm (excl. cold 1st pair, n=9/18): **16.3 [12.3–17.7] → 10.0 [8.7–12.2] ms** (`−3.8 ms` HL, CI95 `−8.3` to `+0.7`; all 12 trials `16.8 / 12.4 → 12.1 ms`).
        - `alt 2→1`: `12.6 / 12.2 → 12.5 ms` (`+0.4 ms` HL, within noise).
        - `D show`: `62.0 / 59.5 → 56.8 ms` (`−3.6 ms` HL); `S show` (both): `66.8 / 69.4 → 69.1 ms` (`−1.2 ms` HL);
          `A show` (both): `138.5 / 92.3 → 95.5 ms` (`+0.3 ms` HL).
      - Limits: single laptop display, ~4.2 ms sampling, small n per external-app condition; GPU `CALayer` border
        visual check and live `focus-app` 2nd-press/rapid check pending next brief hands-off window.
    - Phase 4 targets identified from Phase 3a signposts: (1) external-activation `getNativeFocusedWindow`
      (`AXFocusedWindow` IPC blocks 15–41 ms on Aside/Outlook before layout starts), and (2) caching
      `frontmostApplication` / `isHidden` from `NSWorkspace` notifications to remove the remaining ~0.44 ms
      LaunchServices IPC in `updateFocusedWindowBorder`.
  - **Phase 4 (drag pre-layout fix, border app-state cache, `setFrame`/AX/batching optimizations):**
    - Preserved `.yes` optimistic pre-layout on drag mouse-up (`GlobalObserver.swift`, `resizeWithMouse.swift`,
      `leftMouseUpAction`): `.leftMouseUp` no longer immediately cancels the drag-end `.yes` refresh with a `.no`
      refresh (saving 10–80 ms drop-to-snap delay).
    - Added `FocusedBorderAppState` (`FocusedBorderAppState.swift`) updated synchronously from `NSWorkspace`
      activate/hide/unhide/terminate/`sessionDidBecomeActive` notifications (with 500 ms optimistic activation expiry
      and 10 s rescan re-seed) for `FocusedWindowBorder` only — removing LaunchServices IPC from the border hot path
      while keeping live `NSWorkspace` queries for focus resolution (`getNativeFocusedWindow`, `refresh`).
    - Skipped redundant `setFrame` `AXSize` reads when WindowServer-confirmed `FrameState.settled` size is known
      (`MacApp.swift`, invalidated by `isCheckDeferred` while a move/resize check is batched).
    - Coalesced and deferred non-drag `windowFrameChanged` WindowServer checks (`WindowFrameChangeChecks` /
      `DeferredFrameChecks`) across `runLightSession`'s layout + `nativeFocus` critical section into a single
      `windowServerRects` IPC call.
    - Skipped repeated `AXEnhancedUserInterface` reads within 100 ms bursts (`EnhancedUiAnimations.swift`), batched
      floating-window `windowServerRects` in `layoutRecursive.swift`, skipped `publishResizableTiles()` while
      dragging (`refresh.swift`), processed `runningApplications` KVO `[.old, .new]` deltas (`RunningAppsChangeLog`),
      and added fine-grained signposts (`borderStatusCheck`, `borderApply`, `windowFrameChangedBatch`,
      `checkFramesOfAllWindows`, `publishResizableTiles`, `heavyRefreshWait`).
    - Ruled out external-activation `AXFocusedWindow` bypass via Phase 3a Block B traces: even when Outlook replied to
      `AXFocusedWindow` in 0.3–1.1 ms and AeroSpace sent the move at ~30 ms, Outlook's busy main thread still landed
      at 89–224 ms; `focus-app` (Phase 2, 3.0–4.6× faster) remains the real fix for app hotkeys.
    - **Measured live (Phase 4, `8E8E49C8` vs adopted Phase 3a `E09ECCDD`, full 144-trial A1/B/A2
      `20261203-151757-abab`, restoration `ALL OK`, 0 `intermediate_rects`, 0 `hide_notes`, `rapid A→S 40ms ok=True`):**
      - `updateFocusedWindowBorder`: **0.53 / 0.52 → 0.01 ms** median (**53× faster**), p90 **4.98 / 5.14 → 0.78 ms**
        (**6.4× faster**), total **208.5 / 218.8 → 38.1 ms** (**−82%**; `borderStatusCheck` **0.01 ms** median/p90).
      - `runHeavyCompleteRefreshSession`: **18.55 / 16.40 → 11.14 ms** median (**−36%**), p90 **83.59 / 79.76 → 72.93 ms**,
        total **7,385 / 7,601 → 5,723 ms** (**−24%**, −1.77 s saved per 58 s block).
      - `runLightSession`: **3.79 / 3.53 → 3.09 ms** median (**−16%**), p90 **17.70 / 16.77 → 14.53 ms**, total
        **1,115 / 1,076 → 836 ms** (**−24%**).
      - `waitForShownWindows`: **4.10 / 4.94 → 3.94 ms** median, p90 **9.83 / 7.85 → 6.36 ms** (**−28%**), total
        **297.7 / 281.5 → 214.4 ms** (**−26%**).
      - AX IPC volume dropped across all categories: `getIndividual` `2,135 / 2,285 → 1,979` (**−10.5%**),
        `getMultiple` `1,234 / 1,213 → 1,126` (**−8%**), `set` `616 / 654 → 549` (**−13.5%**).
      - Wall-clock `key_to_target`: zero regressions across all groups (`alt 3→1` `17.5 / 13.0 → 17.3 ms`, `key_to_all`
        `34.7 / 34.1 → 33.6 ms`; `alt 2→1` `16.0 / 10.5 → 15.2 ms`; `A show` both `−5.4 ms` HL, `A show Teams`
        `−30.7 ms` HL; `S show` / `D show` / `F show` all within A1–A2 drift and 95% CIs).
      - Live follow-up checks on Phase 4 (`79322E95`):
        - `focus-app` sanity check (12/12 `ok=True`, temp config copy): cross-ws `A` 12.3 ms, `F` 12.8 ms, `D` 16.5 ms,
          `S` 19.8 ms; same-ws `Teams→Outlook` 8.8 ms, `Outlook→Teams` 3.9 ms; all 4 `2nd-press no-hide` (`D/S/A/F`)
          `ok=True` (0.0 ms, nothing hidden); both rapid `focus-app A→S` (`40 ms` & `120 ms`) `ok=True`.
        - Fixed a Phase 4 z-order bug caught via `CGWindowListCopyWindowInfo`: `optimisticFrontmost` placed the border
          above the target before macOS finished raising it, leaving it behind once `didActivateApplicationNotification`
          arrived with unchanged state. Calling `FocusedWindowBorder.shared.invalidateOrder()` on app activation and
          `.refresh` mouse-up fixed it cleanly; verified live `borderZ=1` directly above `Cody z=2` (`1704×1065` at
          `(12, 39)`, `#3AEAA0B3` alpha `0.702` rendered on Retina `3408×2130`, transparent center).
      - Limits: single laptop display, ~4.2 ms bounds sampling, small n per external-app condition; live tile-edge drag
        drop-to-snap, Ghostty, and external 4K display remain to be measured when available.
  - **Phase 5 (tile-edge drag overhaul, off-`@MainActor` cancellable WindowServer queries, refresh-gate & fast paths):**
    - Offloaded `windowServerRects` IPC off `@MainActor` onto a dedicated `.userInitiated` serial queue
      (`windowServerRect.swift`: `fetchWindowServerRectsAsync`, plus a cancellable variant reusing `JobContinuation` so
      cancelled refreshes exit immediately and skip queued WindowServer fetches). Wired through `WindowFrameChangeChecks`
      (async serial flush loop), `MacApp.windowFramesChangedAsync`, `MacApp.checkFramesOfAllWindows`, and
      `prefetchFloatingRects`.
    - Added conservative O(1) `FrameEnvelope`, `SizeMatchStatus`, and `FrameSetOrder` (`.sizeThenPosition` /
      `.positionThenSize` 2-set same-monitor ordering, falling back to 3-set `.sizePositionSize` across monitors or when
      clamping could occur) in `MacApp.swift` so continuous drags and resizes skip redundant `get(AXSize)` and third
      `set(AXSize)` calls without risking minimum-size/cell-grid mis-sizing.
    - Fixed 3 trace-proven drag/refresh bugs:
      1. `dropFrameChangedBySomethingElse` (`MacApp.swift`): when an external move/resize (e.g. edge drag) drops
         `frames[windowId]`, also clear `setFrameJobs[windowId]` when it matches that frame's job (preserving native
         fullscreen/minimize jobs). Eliminates false `hasPendingFrameChange == true` on every drag tick that previously
         forced slow `getAxRect` AX IPC instead of 0.1 ms `windowServerRect`.
      2. Intermediate 2-step commit tolerance in `FrameState.checked` (`MacApp.swift`, `earlierRequestedRects` capped
         at 2): within the 100 ms WindowServer commit window for non-corner-hide moves/resizes, keep state across
         half-committed `(prevTopLeft, newSize)` / `(newTopLeft, prevSize)` frames so `FrameEnvelope` stays intact for
         2-set `S+S` drags and spurious mid-drag heavy refreshes stop firing.
      3. Preserved unfulfilled `.yes` drag-end pre-layout in `HeavyRefreshGate` (`refresh.swift`) across cancelling
         refreshes and light sessions, and executed `.yes` pre-layout before `getNativeFocusedWindow`.
    - Added fast paths: drag tick #1 `windowGrabbedByEdge()` skip for `getNativeFocusedWindow` (`refresh.swift`), 25 ms
      `getNativeFocusedWindow(timeout:)` guard on light sessions (`getNativeFocusedWindow.swift`), zero-suspension
      `floatingWindowsContainer.layoutRecursive` when all floating rects are known (`layoutRecursive.swift`), empty
      fast-path in `mapConcurrentlyOnMain` (`CollectionEx.swift`), zero-subscriber fast-path in `@MainActor
      broadcastEvent` (`subscriptions.swift`), `.bottomLeftCorner` `settledRect`/`prefetchedRect` reuse
      (`MacWindow.swift`, `refresh.swift`), `MonitorInfo` 5.0 s TTL invalidated on wake/display changes
      (`MonitorInfo.swift`, `GlobalObserver.swift`), and `matchesFocusAppQuery` pre-filter (`FocusAppCommand.swift`).
    - **Rejected sub-changes (`EnhancedUiAnimations.swift` timing bumps):**
      - Raising `recentDisableWindow` from `100 ms → 500 ms` (tested in Phase 5b `88F017C9`) let Outlook self-re-enable
        `AXEnhancedUserInterface` between switches (~337 ms later), triggering 6 full 350–500 ms slide animations and
        +140 spurious heavy refreshes.
      - Raising `restoreDelay` from `0.35 s → 1.5 s` (tested in Phase 5b `88F017C9` and Phase 5c `91051356` with
        `recentDisableWindow = 15 ms`) left `AXEnhancedUserInterface = false` ~1.1 s after hiding Outlook/Teams,
        regressing warm `A show, ws3 last focused Teams` by **+49 ms HL** (95% CI `+42.6..+65.9`, Outlook activation
        stall `122–160 → 206–212 ms`) and triggering an 18-frame Teams slide animation (`305.8 ms`) in `F show after
        rapid`.
      - Reverted `EnhancedUiAnimations.swift` cleanly back to Phase 4 (`restoreDelay = 0.35 s`, `recentDisableWindow =
        100 ms`) before adopting Phase 5d (`0D10B72B`).
    - **Measured live vs adopted Phase 4 (`79322E95`):**
      - **Live tile-edge drag A1/B/A2** (`Aside | Edge`, 18 drags, `20261203-164412-drag-abab` on Phase 5c `91051356`,
        identical drag path; reproduced prior Phase 5b `20261203-163211-drag-abab` win; zero frame diffs on restore):
        - Exact 1:1 width tracking: **6/6 drags exact (`dW == -nW`)** vs 2/6 corrupted/overshot drags in A2 (and 5/12
          in the prior Phase 5b run).
        - `runLightSession` per drag tick: **6.52 / 9.77 → 4.18 ms** median (**−49%**), p90 **12.55 / 17.89 → 8.49 ms**
          (**−44%**), total **461.9 / 715.6 → 424.5 ms** (**−28%**).
        - `get_frame` (`getIndividual` + `getMultiple`): **260 / 209 → 77 calls** (**−67%**), total **1,200.8 / 1,038.2
          → 261.4 ms** (**−77%**).
        - `set_frame`: **219 / 232 → 193 calls** (**−14%**), total **1,078.0 / 1,303.0 → 945.6 ms** (**−21%**; 2-set
          `S+S` burst pattern fired across continuous drag ticks vs 0 in A1/A2; spurious mid-drag heavy refreshes
          dropped **−76%**, `61/64 → 15` in the prior run).
      - **114-trial workspace & app-switch A1/B/A2** (`20261203-165955-abab`, Phase 5d `0D10B72B` vs Phase 4 `79322E95`,
        restoration `ALL OK`, 0 animations in B vs 2 Outlook animations in A2, 0 HR bursts in B vs 2 in A2):
        - `heavyRefreshWait`: p90 **3.69 / 1.06 → 0.29 ms**, total **179.0 / 205.6 → 49.4 ms** (**−74%**).
        - `runHeavyCompleteRefreshSession`: **196 / 280 → 194 sessions** (lowest of all 3 blocks), median **9.64 / 9.10
          → 9.03 ms**.
        - Wall-clock `key_to_target` (zero regressions; `+49 ms` `A show` regression completely gone): `A show, ws3 last
          focused Teams` **182.8 / 179.7 → 148.6 ms** (`−11.4 ms` HL; 1 trial `B #20` hit an external 615.8 ms Outlook
          main-thread AX freeze during Tinycast activation), `alt 3→1` **12.7 / 12.7 → 12.5 ms** (`front_to_target 0 ms`),
          `alt 2→1` **19.7 / 12.7 → 15.0 ms** (`key_to_all −4.8 ms` HL), `D show` **60.3 / 54.9 → 57.7 ms** (`−0.5 ms`
          HL), `rapid A→S 40ms` and `rapid A→D 40ms` both `ok=True`.
      - Limits: single laptop display, ~4.2–4.5 ms bounds sampling, small n per external-app condition; external 4K
        display and Ghostty remain pending when attached/running.
- **Done: windows swapping sides.**
  - Dragging a tile's left or top edge moves the window too. AeroSpace took that as dragging the window onto the tile under
    the cursor and swapped them. Now a drag that started on an edge (the resize-limits event tap knows) is only a resize.
    Not reproduced live: on the laptop display, dragging Edge's left edge 210 pt didn't swap with the old build either,
    and it resized correctly with the new one.
  - An app's window that opens again (e.g. Teams restarting to update) takes the tile of the app's last tiled window
    that closed, if the rules put it on the same workspace. It used to go at the end, so Teams came back to the right of
    Outlook. Live: Terminal and Activity Monitor tiled by a rule like Teams', Terminal quit and reopened: back on the
    left. Not while the screen is locked (windows only seem closed then), not at startup, and not for an app that still
    has another tiled window (a new window is an extra one then).

## Live test checklist

For daily use, install **Aeroman** with `./script/install-aeroman.sh`. Updates are in Settings → General. For a development build, Aeroman-Debug uses a separate socket and disables the installed **Aeroman** while enabled:

```sh
./script/run-fork-app.sh --config-path ~/.config/aeroman/aeroman.toml
.debug/aerospace <command>   # development CLI; use `aeroman` for the installed app
```

The app is signed with the same local Aeroman identity on each update so macOS can retain its Accessibility grant.

Results of the 2026-12-01 run, laptop screen only:

1. **Pass:** hide and unhide a tiled app. Outlook came back to its own side, left or right. Known
   difference: the split ratio resets to the default.
2. **Not tested yet (needs the user):** undock and redock.
3. **Pass:** `sticky` on the Teams window. It followed workspaces 1, 2 and 3 at the same position.
   `sticky off` leaves it on the current workspace.
4. **Pass:** scratchpad. Summoned centered at 70% x 80%, dismissed by a second press, by click-away
   and by cmd-H. Activating Aside from workspace 3 brought it to workspace 3 without switching workspaces.
5. **Pass:** border, blue for tiled and yellow for floating. It's ordered directly above the focused
   window, not above all windows. **Not tested yet:** hidden while dragging.
6. **Pass, no problem found:** window detection takes 0.7 to 1.2 s from launch, including app startup
   (Edge, TextEdit, Calculator, Ghostty).
7. **Not tested yet (needs the user):** Tinycast hotkeys, a mouse click-away, and the Zoom sticky rule
   in a real meeting.

## Config to add once running the fork

```toml
[scratchpad.aside]
app-id = 'at.studio.AsideBrowser'

[focused-border]
width = 4
color = '#88C0D0'
floating-color = '#EBCB8B'

[[on-window-detected]] # before the catch-all floating rule
if.app-id = 'us.zoom.xos'
if.window-title-regex-substring = 'meeting'
run = 'sticky on'

[mode.main.binding]
alt-shift-s = 'sticky'
```

Remove the Aside `on-window-detected` rule. Scratchpad apps ignore it anyway.

## 1. Floating window fixes

- **Popups from tiled apps float.** A rule that tiles an app (Outlook, Slack, ...) applies only to its main
  windows. Dialogs, sheets, preferences, compose windows and huddles float.
- **System dialogs and panels float.** Quick Look, settings dialogs, file pickers and similar never get tiled.
- **Floating apps stay floating.** Find out why apps covered by the catch-all `layout floating` rule sometimes get
  tiled. Suspects: windows that already exist when AeroSpace starts, window-id reuse (upstream #2234), and
  windows re-detected after a display change.
- **Normal macOS stacking.** AeroSpace never reorders windows itself. Re-tiling, switching workspaces or
  reacting to display changes must not push floating windows behind tiled ones. Only the window you focus comes
  to the front.
- **Floating windows land on screen after display changes.** Never off-screen or on a missing display. Exact
  positions come back through the desk restore (section 2).
- **New windows get placed promptly** (upstream #1615). Investigate where detection stalls.
- **Hidden and minimised tiled windows return to their exact spot.** Today, when an app is hidden (cmd-H, or a
  second press of a launcher's per-app hotkey such as Tinycast's Caps+key) or a window is minimised, the window
  leaves the tiling. When it comes back, `exitMacOsNativeUnconventionalState` → `relayoutWindow(forceTile:)` puts
  it next to the most recently used window with an automatic size. Instead, remember its parent container, its
  position within it and its size when it leaves. When it returns, put it back in the same place at the same size.
  If that container no longer exists, fall back to today's behaviour.

## 2. Desk-aware monitor restore

Technical notes from reading upstream `main`:

- **How monitors work today.** `Monitor` nodes are keyed by top-left corner (`pointToMonitor` in `Monitor.swift`).
  `rearrangeMonitors()` runs lazily whenever a `MonitorInfo` isn't found. When a monitor disappears, its
  workspaces are bound to the main monitor. Workspace trees (tiling layout and sizes) stay intact, because a
  workspace just moves with all its windows.
- **What's missing:**
  - A stable identity per physical display. Plan: use `CGDisplayCreateUUIDFromDisplayID` via the NSScreen's
    `NSScreenNumber`, so the desk key is the sorted set of display UUIDs.
  - Any memory of which workspace was visible on which monitor.
  - Floating window positions per desk.
  - An explicit display-change event. Plan: use `NSApplication.didChangeScreenParametersNotification` with a
    debounce, so that sleep and wake and docking settle first.
- **`workspace-to-monitor-force-assignment`** is re-applied on every refresh (`Workspace.forceAssignWorkspaces`).
  It binds workspace 5 back to the secondary monitor on redock, but doesn't make it visible.
- **Restarts.** Native window ids are stable while an app runs, so desk memory saved to disk can match windows by
  (bundle id, native window id). Fall back to (bundle id, title) after the app restarts.
- **Also fix here:** floating windows left off-screen or oversized after a display change. Clamp them into the
  visible rect once, on the display-change event, not on every layout pass.

Behaviour:

- **A desk is the set of connected monitors**, recognised automatically from stable monitor identifiers. No
  config needed. The laptop screen on its own is a desk too.
- **Each desk remembers:**
  - which workspace is visible on each monitor
  - the tiling layout of each workspace (container structure, orientation, layout type, sizes)
  - the position and size of each floating window, relative to its monitor
- **Memory is saved to disk**, so it survives restarting AeroSpace or the Mac.
- **On undock:** workspaces from a missing monitor stay separate workspaces on the remaining screen (alt-5 still
  goes to workspace 5). Then the laptop desk's own memory is applied.
- **On redock:** wait for the displays to settle (including after sleep and wake), then restore that desk's
  memory.
- **Restore what fits:** windows that still exist go back. Windows opened since stay where they are. Closed
  windows are skipped.
- **Focus is not restored.** You stay on whatever you were using.

## 3. Sticky floating windows

- **Two ways to make a window sticky:** an app rule in the config (e.g. Zoom and Teams meeting windows), or a
  key that pins or unpins the focused window.
- **Sticky implies floating.**
- **A sticky window stays on its monitor** and shows on whichever workspace is visible there.
- **Activating a sticky window's app never switches workspace**, whether by app shortcut, cmd-tab or Dock. The
  window is already visible, so it just gets focus.

## 4. Per-app scratchpads

i3-style: a scratchpad app lives only in the scratchpad. It is never tiled into a workspace.

- **Each scratchpad is defined in the config with its own key**, e.g. alt-w toggles WhatsApp and alt-n toggles
  Notes.
- **An app in the config always belongs to its scratchpad.** Its windows are taken out of any workspace, including
  ones already open when AeroSpace starts or the config reloads.
- **When summoned, it floats centred** on the focused monitor at a configured size and takes focus.
- **It hides back into the scratchpad when you focus something else**, or when you press its key again. It never
  goes back into a workspace.
- **If the app isn't running**, its key launches it.
- **Activating the app any other way summons it the same way.** This covers an app shortcut (e.g. Caps+S),
  cmd-tab or clicking its Dock icon. It never switches workspace. If it's already visible, it just gets focus.
- **Hiding the app the macOS way also dismisses it.** This covers cmd-H and a launcher's "press again to hide",
  e.g. Tinycast's per-app hotkey. That way an existing app shortcut works as the scratchpad toggle on its own.
- **To use the app normally again,** remove it from the scratchpad config. It then follows the usual
  `on-window-detected` rules.

## 5. Focused window border

- **Border on the focused window only.**
- **Configurable:** width, colour, a separate colour for floating windows, and corner radius (rounded corners
  matching macOS windows).

## 6. One place per app

- **The main window follows the app's setting** (Tile, Float or Pop-up).
- **Other windows float.** A window that opens while the app already has a tiled window floats at its own size,
  centred on the app's workspace, without reshuffling the tiles. Per app: "Tile like the main window".
- **Calls follow me.** Meeting and call windows (never the main window) float on every workspace, docked compact
  in a corner. On by default for Teams and Zoom.
- **The window panel tiles a floating window once, or always.**

## Defaults chosen, not yet confirmed

- **Config beats memory.** `workspace-to-monitor-force-assignment` wins over desk memory when they disagree.
- **Restore ignores minimised and native-fullscreen windows.** They are left alone.
- **Sticky windows follow their monitor.** When a sticky window's monitor disconnects, it moves to a remaining
  monitor and stays sticky. On redock it goes back.
- **A scratchpad key focuses before it hides.** Pressing the key while the window is visible but not focused
  focuses it. Pressing it again hides it.
- **Scratchpad apps skip other rules.** They ignore `on-window-detected` rules, e.g. Aside would no longer be sent to
  workspace 2.
- **Scratchpads use the main window.** For apps with several windows, the scratchpad uses the main or most recent
  one.
- **The border hides in native fullscreen.** It also hides while you're dragging a window.
- **Other windows float for every app** unless it's in `tile-apps`, including a second browser or terminal window.
- **Calls dock bottom-right** at 30% × 35% of the screen, clamped to 420–640 × 320–480 pt.
