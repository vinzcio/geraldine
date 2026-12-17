# Geraldine development handoff

**Updated:** 2026-12-17

Geraldine is a local-only macOS utility. It has no account system, backend, or cross-device sync, and clipboard history must not be reintroduced. Published builds update themselves from `geraldine.hemisthia.com` ([`docs/updates.md`](docs/updates.md)); that check is the only request Geraldine makes on its own. Preferences and app state remain on this Mac in `UserDefaults` and Application Support. Preserve unrelated user work and the existing opt-in Dock window-preview behavior.

## Source checkout after migration

The main checkout is `skyward:/root/Coding Projects/Geraldine`, with a secondary
Fasaj clone at the same path. The OneDrive folder is a pointer. The Mac mini
(`ssh mac-mini`) is a test machine with no repository copies: native builds
and tests run from a temporary copy that is deleted afterwards (see
[`README.md`](README.md)). App state and the installed app remain on the Mac.

The three completed-session output directories named in `.gitignore` retain
all 168 original evidence files. They are generated verification records,
kept byte-for-byte for their historical proof; they are not app source.

## Terminal control surface

- `docs/agent-cli.md` is the contract: surface inventory, commands, result shapes, settings catalog, JSON envelope, security, and performance evidence.
- `GeraldineControl` is Foundation-only; `GeraldineCLI` is packaged as `Geraldine.app/Contents/Helpers/geraldine` and symlinked into `~/.local/bin` by `geraldine install-cli`. Regular files and unrelated links are preserved; app replacements at the same path keep the link current.
- The app answers on `~/Library/Application Support/Geraldine/control.sock` (directory `0700`, socket `0600`, `getpeereid` UID check). `ControlHost.shared` starts it at the end of `applicationDidFinishLaunching` and stops it first in `applicationWillTerminate`. Keep it off the main thread's polling paths: the server waits on a dispatch read source.
- Commands must change live state through the existing controllers and persist through their normal `didSet` hooks. Do not write a preference behind a live object, and do not add a second state owner.
- CLI/socket repair, 2026-10-23: strict argument validation and JSON help/version/errors; explicit endpoints disable installed-app fallbacks; failed or uncorrelated replies never trigger another transport; stale cleanup and stop preserve foreign/replaced paths. Socket permissions and options are checked without process-wide SIGPIPE changes. Focused regression fixtures inject launch/URL effects and use fake helper sources.
- CLI/socket review repair, 2026-10-23: bare invocation means status; current-user process lookup and Foundation JSON numeric types are corrected. Typed catalog arguments describe conditional offline reads and provider CLI effects. No added duration/process/frame ceilings or implicit socket deadlines remain; watch requires its interval and explicit launch retries without a fixed sleep. Connections own handler cancellation and descriptor close. Doctor uses caller PATH and containing-bundle metadata; unbundled identity stays unknown. `AgentControlRound2Tests` covers these boundaries.
- Approved startup permission repair, 2026-10-23: only Geraldine's owned default directory may tighten from `0755` to `0700`, with descriptor checks and permission read-back. Custom directories, symlink parents, foreign owners, and other non-private modes fail without repair. The Oct 23 source tests used disposable fixtures; live startup permissions were verified on Oct 24 (below).
- Destructive actions (cleanup, uninstall, eject, launchd changes, maintenance, updater, Free RAM) stay GUI-only. Scans are read-only and preserve all scanner-returned JSON items and diagnostics; pre-existing scanner limits remain.
- Keep the compatibility surface: the four `keepAwake.*` keys, the `geraldine:` URLs, the `Geraldine Keep Awake` assertion name, the main binary path, and the helper path.
- Performance invariants: original uncapped status animation and one-second visible thermal sampling, completed-image/signature dedupe, the existing shimmer policy, thermal/GPU only while displayed, no monitor timer while displays sleep. Source demand/render tests guard intended state decisions; Oct 24 live measurements exposed a startup sleep-state gap (below). Awake-screen CPU and visual parity remain unverified. Thermal caches successful metadata without a read-count TTL or guessed cache capacity.

### Historical verification — 2026-10-23

- CLI child proof, 2026-10-23: 64 focused tests and 35 isolated executable smokes passed on actual SDK 27.0; debug-helper start-to-exit over 50 isolated launches measured 6.75 ms median and 9.71 ms p95 against an isolated socket fixture.
- Parent SDK 27.0 proof, 2026-10-23: 93 combined focused tests passed with no failures or skips, including the actual CLI → isolated socket → production `ControlHost` → fake IOPM/isolated defaults workflow. The full suite reused that test binary with `--skip-build`: 516 XCTest cases (9 optional visual/UI skips, 0 failures) plus 8 Swift Testing passes, totaling 515 passes and 9 skips. The 60-second Stay Active timer check recorded successful fake pulses in 28 of 60 seconds; no real input or app entry point ran.
- Temporary release-package proof, 2026-10-23: the initial clean compile/package took 80.11 seconds. After the helper rpath correction, parent reassembly/resigning passed in 8.10 seconds using actual SDK 27.0 and unchanged default ad-hoc signing. Final metadata: `a086cb2f64c1-dirty`, `release`, built `2026-10-23T08:23:54Z`. Strict deep app and helper signatures passed; both binaries' rpaths are exactly `/usr/lib/swift` and `@loader_path`. `LSUIElement` is true; the helper links no AppKit/SwiftUI.
- Final packaged-helper proof: 7 isolated checks passed in 3.22 seconds, covering JSON version, the 22-command typed catalog, fixture install and idempotent reinstall via symlink, catalog via symlink, socket status, and doctor metadata/caller PATH. All 197 staged source/test/resource files plus `Package.swift` matched the working tree; runtime source/tests were unchanged since the passing full suite. Shell syntax and the existing Dock-presentation packaging check passed after the correction.
- Limits at that record: canonical `verify.sh` stopped before building because pinned SDK 26.5 was unavailable; SDK 27.0 results did not satisfy that gate. Installed-path correspondence, live CPU, and visual acceptance were unverified; the running installed revision was `993433a`. No production install, notarization, app entry-point execution, real input, or live preference/permission change occurred in that verification round.

### Shipping evidence — 2026-10-24

- [PR #31](https://github.com/vinzcio/geraldine/pull/31) merged as `a78fd0475de044c3b3b632006a7b1cf747b931ed`. The canonical `build.sh` release install used SDK 27.0 and the existing Developer ID certificate, Lloyd Vincent Luardo (team `4S9BMP9GU3`), from clean merged source; build time was `2026-10-24T13:18:09Z`. Strict deep app/helper signatures passed and built/installed CDHashes matched. PID `20389` was verified at `/Applications/Geraldine.app/Contents/MacOS/Geraldine`; background `open -g` left the foreground ASN unchanged.
- Live controls passed: Keep Awake ON indefinitely, Stay Active ON/pulsing with the preserved one-minute idle delay, and `allowDisplaySleep=false`. Independent `pmset` inspection confirmed both IOPM assertions; all 9 doctor checks passed. The owned default directory was `0700`, socket `0600`, UID `501`; `~/.local/bin/geraldine` resolved to the installed helper and worked.
- Actual installed `status` over 50 process launches measured 99.7905 ms median / 117.0821 ms p95. Profiling found 1,732 of 1,737 handler samples blocked in `SMAppService.status`. Fresh authoritative launch-at-login status is preserved; no latency code or freshness-policy change was made. The historical <50 ms fixture checks prove helper/transport performance only.
- Display-asleep CPU samples (15 × 2 seconds each) measured old `993433a` mean 0.8067% / median 0.6%, and `a78fd04` mean 1.0267% / median 0.9% of one core. The earlier old mean 9.7733% / median 10.5% lacked a recorded display state and is not a matched comparison. No CPU improvement is established. `a78fd04` launched while the display was already asleep but continued monitor/thermal sampling. At record time, the source follow-up reconciled initial/start sleep state and shared it with menu-bar rendering; final parent checks and installed follow-up verification were pending. See [`docs/agent-cli.md`](docs/agent-cli.md#app-idle-cpu).
- SDK 26.5 verification and full awake-screen CPU/visual parity remain unproved. Both old and new bundles assessed as `Unnotarized Developer ID`; no trust, quarantine, or signing-policy change was made. This records the PR #31 deployment, not final acceptance of the subsequent sleep-state repair.

## Self-updates

- Contract, runbook, keys, host, and tests: [`docs/updates.md`](docs/updates.md). Feed: `https://geraldine.hemisthia.com/updates/appcast.xml` (skyward nginx site `geraldine-updates.conf`, files in `/var/www/geraldine.hemisthia.com/updates`). Every published build has this URL compiled in; moving it means shipping a release that points elsewhere first.
- Only `scripts/release/package-update.sh` builds the production channel (`GERALDINE_UPDATE_CHANNEL=production`). A plain `./build.sh` install has no feed and stops that Mac's updates until a published release is installed again. Deploying now means package + publish; Macs then update themselves.
- `CFBundleVersion` is the commit count of `HEAD`. Publish only from `origin/main`, so build numbers only grow; the scripts refuse a build that is not newer than the live feed.
- The update private key is at `~/Library/Application Support/Geraldine Release/sparkle-ed25519.key` on the Mac mini (rotated 2026-12-07). Losing it strands every installed client. Back it up with the Developer ID identity.
- Update restarts carry a running Keep Awake session (same end time) and Stay Active's idle stretch through `appUpdate.relaunchHandoff`. The after-install Keep Awake/Stay Active step below still applies to manual installs and to the first install of an updater build over 0.1.0.
- `GeraldineSupportFolderName` (Info.plist) exists only for the isolated update-test lane: it moves the control socket and chart history out of `Application Support/Geraldine`. Production bundles never set it.
- Never publish a rehearsal payload (the publisher refuses one), and never reuse an archive name with different bytes (the publisher refuses that too).

### Shipping status — 2026-12-17

- **Current release: 0.2.0 (153)**, the early start at login, from merge
  `7317fb7`. On that code 707 XCTest cases ran with no failures (27 opt-in
  skips; the helper and socket ones then passed in a separate run), and 23 Swift
  Testing cases passed. `package-update.sh` notarized it on the Mac mini, and
  `e2e-update-test.sh` passed on the payload before it was published. Payload:
  `~/geraldine-releases/0.2.0-build153`; archive `Geraldine-0.2.0-153.zip`,
  6,499,688 bytes, SHA-256
  `83ecad68547dd6e858392ea3fb59386ce27f80302d31ef5fd5df7eebd82398e5`.
- Installed on the Mac mini at 11:17:18Z over build 149 by copying the packaged
  app, because two update checks in a row hit the failing connections described
  under 2026-12-16. The installed CDHash
  `dfb88964b96de6fed27c7ec26faaabf1bf6d2fb2` matches the release, Gatekeeper
  reports Notarized Developer ID, and all nine doctor checks pass. Keep Awake,
  Stay Active, settings, and widgets are unchanged. Proof is beside the payload
  in `verification/`.
- Copy an app into `/Applications` from the SSH session itself. macOS refuses
  the same copy from a launchd job, and `rsync --delete` had already removed
  files when it did: the installed app was broken for 90 seconds, until the copy
  ran again over SSH.
- **Released earlier that day: 0.2.0 (149)**, Keep Awake after a restart, from
  merge `c42a8de`. On that commit 684 XCTest cases ran with no failures (28 opt-in
  skips). `package-update.sh` notarized it on the Mac mini, and
  `e2e-update-test.sh` passed on the payload before it was published. Payload:
  `~/geraldine-releases/0.2.0-build149`; archive `Geraldine-0.2.0-149.zip`,
  6,460,209 bytes, SHA-256
  `cb1bb0e68dc6b92c80f0e123d15f635e5a40f966c183f9caac86ac7af1b052b0`.
- The Mac mini updated itself from the public feed at 03:54:39Z, over build 146.
  The installed CDHash `78b59de1a9ee31af9d90de7ef0230b5830cb2a35` matches the
  release, Gatekeeper reports Notarized Developer ID, and all nine doctor checks
  pass. Keep Awake and Stay Active carried over. Proof is beside the payload in
  `verification/`.

### Shipping status — 2026-12-16

- **Released then: 0.2.0 (146)**, the Mac appearance switch, from merge
  `3aa8b0a`. On that commit 674 XCTest cases ran with no failures (28 opt-in
  skips). `package-update.sh` notarized it on the Mac mini, and
  `e2e-update-test.sh` passed on the payload before it was published. Payload:
  `~/geraldine-releases/0.2.0-build146`; archive `Geraldine-0.2.0-146.zip`,
  6,454,630 bytes, SHA-256
  `94cd3fcb93f14e362ececf4cd79fb1a488beedc2c89e5391ab315c069b3800fd`.
- The Mac mini updated itself from the public feed at 08:48:47Z, over local build
  145. The installed CDHash `8b5a0ba9172da1759e1abe0f8bbf033c66de65ea` matches the
  release, Gatekeeper reports Notarized Developer ID, and all nine doctor checks
  pass. Keep Awake, Stay Active, permissions, settings, and layout carried over.
  Proof is beside the payload in `verification/`.
- New connections from the Mac mini to the update host can fail for minutes at a
  time while other sites work. An interrupted publish is safe to run again, and
  a missed update check is retried an hour later.

### Shipping status — 2026-10-28

- [PR #36](https://github.com/vinzcio/geraldine/pull/36) merged as `f24152602a7468607879ef2bab27f59af747d9e9`. `package-update.sh` built 0.2.0 (100) from that commit with the Developer ID identity; notarization `f2f0b3f6-9511-4db4-bacb-e00d1bf0b752` was Accepted and stapled, and Gatekeeper reports Notarized Developer ID. Archive `Geraldine-0.2.0-100.zip`: 6,231,158 bytes, SHA-256 `797d6f32b687d57ea0f847ef79e986ebcc17e8de22190c080a89d5e668ec9469`. The payload, with its signed `appcast.xml`, is at `~/geraldine-releases/0.2.0-build100` on the Mac mini.
- Installed on the Mac mini at 05:33Z over 0.1.0 (`1e741c768a55`) with the bundle root kept in place: CDHash `f8dece58345e24003bed4dbed9ff3d529cd39cbf` matches the release, deep strict signature and stapler checks pass. Accessibility, Full Disk Access, launch at login, and menu-bar-only carried over. Keep Awake was turned back on indefinitely (both assertions held by the new process) and Stay Active came back on with its one-minute delay.
- **Installed then: 0.2.0 (109).** [PR #39](https://github.com/vinzcio/geraldine/pull/39) merged as `30f2a1441e9988f7e1870bb380c0d3ea79d5b223`, moving filtering event taps off the main thread and fixing the macOS 27.2 appearance redraw loop. `package-update.sh` packaged the production channel with the existing Developer ID and a stapled notarization ticket. Payload: `~/geraldine-releases/0.2.0-build109`; archive `Geraldine-0.2.0-109.zip`, 6,382,563 bytes, SHA-256 `dae0af281f5997fd0842713cd40a548f68d64b9e3b6e6eb3a4b747d7834c529b`.
- Installed at 15:49Z over local build 107, preserving the bundle root. Installed and packaged CDHash match: `21ce0565329f8c6f238fbc6224a66de2079411e7`. Strict deep signature, stapler, and Gatekeeper checks pass (Notarized Developer ID). PID `30813` answers from `/Applications/Geraldine.app`; all nine doctor checks pass. Accessibility, Full Disk Access, launch at login, menu-bar-only, and the foreground app were preserved. The exact prior state was restored: Keep Awake on indefinitely with both assertions, Stay Active off with its one-minute delay preserved.
- Runtime verification: all three filtering taps remained enabled; the process sample confirms `com.vincent.geraldine.event-taps` runs separately from the main thread. CPU measured 4.19 seconds over 45.01 seconds, or 9.31% of one core, with animation uncapped. The listen-only probe saw no mouse events, so physical trackpad/effort-selector acceptance remains unverified. The prior source verification was 592 tests, zero failures, 18 skipped; this shipping record does not claim a new test run. Compact install/runtime/doctor proof is retained beside the release payload in `verification/`.
- **Not yet published.** At 15:47Z, `geraldine.hemisthia.com` still did not resolve (`curl` error 6); no DNS or server configuration was changed. Once DNS exists, run `deploy/updates/setup-update-host.sh --apply`, then `scripts/release/publish-update.sh --payload ~/geraldine-releases/0.2.0-build109`. Build 109 has the production feed configured, but update checks cannot succeed until the host is reachable.

## Background usage — 2026-10-29

- Quota refreshes are independent per identity, with one in-flight request per
  login and the existing five-minute cadence. Successful display snapshots and
  discovered account names restore from preferences before background work.
  Disconnected/stopped generations cannot overwrite current state.
- `AppState` owns the history monitor. Requested histories refresh while their
  view is closed; public pricing never gates token totals. Only aggregate
  default-source summaries persist. Custom history folders remain session-local.
- Widgets, cards, history, and `geraldine usage --refresh` return cached values
  immediately and label age. The CLI refresh flag requests background work;
  its `refreshed` result remains false because it does not await new values.
- Cursor quota uses native CLI sign-in with a 45-second timeout. No quota token
  reader remains. Cursor history retains its previously approved file-token
  dashboard source. Do not run live history checks when credential reads are
  prohibited; use synthetic fixtures.
- `AgentPTY` closes its master before waiting, then escalates process-group
  SIGTERM to SIGKILL. The native Cursor check and synthetic cold-start, flooded
  terminal, graceful shutdown, and stubborn descendant tests cover the path.

## Mac appearance — 2026-12-16

- `SystemAppearanceController` switches the whole Mac between Light, Dark, and
  Auto for the Appearance page, the popover tile, and
  `settings set systemAppearance`. macOS owns the setting: Geraldine reads it
  live and keeps no copy.
- macOS re-checks Auto about once a minute but switches only after 60 seconds
  without any input. Working through sunset holds that off, and so does Stay
  Active, which pulses every 2.0–2.4 seconds. Apple documents the idle rule:
  https://support.apple.com/guide/mac-help/mchl52e1c2d2/mac
- Sending Auto again while it is already on skips that wait, and macOS still
  picks and animates the theme. The controller asks macOS for day or night every
  minute and on wake, and sends Auto only when the answer changes, because each
  send starts a macOS helper process. The day-or-night call is the one macOS's
  own `AquaAppearanceHelper` makes: a schedule override wins, then the time
  zone's sunrise and sunset. It runs off the main thread, one call at a time:
  the first answer can take 30 ms, and macOS keeps an unlocked cache behind it.
- A one-off Light or Dark picked in Control Center survives those checks until
  the next sunrise or sunset. Choosing Auto in Geraldine drops it.
- The calls are private SkyLight functions found with `dlsym`, checked on 27.2.1.
  If macOS drops one, the control is disabled and the CLI reports `null`.
- Tests use `FakeMacAppearance`. The live setters change the whole Mac, so no
  test may call them.
- Tested on the Mac mini's current SDK, not the pinned 26.5: 674 XCTest cases
  with no failures (28 opt-in skips), the opt-in CLI, socket, and native-click
  tests, and the real 60-second timer against a stand-in Mac.
- On the live Mac, Light, Dark, and Auto each took effect in under a second, and
  Auto switched while macOS's log still said the user was not idle. Since then
  Auto has also switched at a real sunset, and clicks on Light and Auto in the
  live app worked. Not seen yet: a sunrise.

## Keep Awake after a restart — 2026-12-17

- `KeepAwakeController` saves the running session's start and end in
  `keepAwake.session` whenever they change, and clears the key when the session
  ends. A launch that finds one continues it, or drops it if its time is up or
  the battery policy refuses.
- Quitting Geraldine ends the session, so the post-install step below still
  applies. Only a quit macOS sends to log out, restart, or shut down keeps it.
  That reason is readable in `applicationShouldTerminate`; by
  `applicationWillTerminate` the event is gone.
- An update's `appUpdate.relaunchHandoff` goes first, because it also carries
  Stay Active's idle stretch. After a restart Stay Active waits its normal delay.
- macOS took up to 10 seconds to write the key to disk when measured, so a power
  cut right after a change can bring back the previous state.
- Seen on the Mac mini after a real power cut: one second after Geraldine opened,
  Keep Awake was on again with the same session. A restart from the Apple menu
  kept the session too.

## Early start at login — 2026-12-17

- macOS opens login items only after the apps it reopens have finished
  launching. Build 153 adds a launchd agent in the app bundle,
  `com.vincent.geraldine.early-login`, that macOS wakes as soon as the desktop is
  up (`com.apple.system.loginwindow.desktopUp`). It runs the bundled helper,
  which opens Geraldine. `applicationDidFinishLaunching` turns Keep Awake on
  before any other work.
- Measured on the Mac mini from the desktop appearing to Keep Awake holding the
  Mac: 18.6 seconds before, 1.3 seconds now. In the second start macOS opened the
  login item itself after 13.1 seconds.
- The login item stays, as the fallback and the only source of truth for
  `launchAtLogin`. macOS later opens it too, which does nothing to the running
  app.
- The helper opens Geraldine with the mark macOS gives login items (`lgit`), so
  no app loses focus. A login start may have no main window at all, so
  `showMainWindow` can create one.
- `SMAppService` answers `.notFound`, not `.notRegistered`, for an agent that was
  never registered. Both mean "register it". `.requiresApproval` means someone
  switched it off in System Settings: leave it off.
- macOS ties the agent to the helper's signing identifier and team, not to one
  build, so updates keep it working.
- If someone removes Geraldine from Login Items in System Settings, the agent
  opens it once more at the next login. That launch removes the agent and quits,
  and keeps the saved Keep Awake session. Unit tests cover this; nobody has tried
  it on a live Mac.
- To see what the helper did: `/usr/bin/log show --last 1h --predicate
  'subsystem == "com.vincent.geraldine" AND category == "early-login"'`. In zsh,
  plain `log` is a different command.

## Current state

The Plan 001–019 queue is closed; [`plans/README.md`](plans/README.md) remains the historical status record. The source-only completion gate is documented in [`README.md`](README.md).

**Active pickup:** remaining-usage tiles in the **menu-bar popover**. Showing a tile fetches usage. Claude Max draws Fable + all-models bars; Plus draws all-models only. Cursor draws Cursor models + other models. Codex and Grok stay one pooled bar. Grok uses the grok.com mark. Details: [`docs/product/coding-usage-handoff.md`](docs/product/coding-usage-handoff.md).

## Architecture and product boundaries

- After every authorized rebuild/reinstall on Vincent's Mac, restore only the pre-reinstall **Keep Awake** session and **Stay Active** state, then verify both in the running installed app. Preserve the existing end time, duration, activity delay, and display-sleep choice. Vincent explicitly corrected this on 2026-10-28: an off feature must remain off. This is a post-install workflow requirement, not a change to app launch defaults.
- Stay Active uses mouse nudges and paired Control-key pulses at randomized 2.0–2.4-second intervals after idle activation, targeting 24–30 distinct active seconds (40–50%) per uninterrupted minute. No arrow keys. Preserve the real-input, stop, pause, and permission handling; see the timing contract and tests in `README.md`.

- `Package.swift` defines a native SwiftUI executable plus the C `CThermal` target. Its one third-party package is Sparkle 2.10.0, pinned exactly, for self-updates; change it only as a reviewed source change.
- `AppState` composes feature services; AppKit owns app, menu-bar, Finder, Dock, and other system integration seams.
- Power Tools' filtering CGEvent taps (Dock actions, window buttons, Mission Control close, keyboard shortcuts) deliver on `EventTapThread`, never the main run loop. macOS holds each matching click or key until the callback answers, so on 2026-10-28 a busy main thread delayed, reordered, and dropped clicks across the Mac. Tap handlers rule events out without messaging other processes first, bound accessibility queries with `AXTools.eventTapMessagingTimeout`, treat an unanswered query as pass-through, and hand work to the main queue asynchronously. Only listen-only taps may deliver on the main run loop.
- On macOS 27.2, setting a status bar button's image re-sends `effectiveAppearance` eight times (DarkAqua and VibrantDark alternating in Dark Mode). Status redraws therefore key on `Theme.adaptive`'s light or dark choice (`StatusAppearanceChanges`); invalidating on raw appearance notices redrew nonstop at full CPU on 2026-10-28.
- Extend the established semantic `Theme`, `Components`, and `Motion` layers, plus `GeraldineMark` and `EyeView`, instead of creating parallel styling primitives.
- Do not pursue a generic system-monitor or AI-dashboard redesign before Geraldine has a personal identity brief.
- Keep the manual status-item architecture unless a fresh installed reproduction and explicit authorization justify reconsidering it.

The historical Keep Awake visual record and its evidence limitations are in [`design-qa.md`](design-qa.md).
