---
name: codex-usage-card
description: Install, build, deploy, repair, and verify Codex Usage Card for Windows. Use when another Windows computer needs one-click installation, the Codex desktop usage card is missing, used and remaining values are reversed, official-account quota support is required, or the helper must recover after a Codex update without modifying WindowsApps, themes, or exposing API keys.
---

# Codex Usage Card

## UI source and build

Edit the JavaScript modules and styles in `native-patch/ui/`. The build generates `native_patch.js`. Run `npm ci`, `npm run build`, and `npm run build:check`; the build bundles Motion's native mini API, Lucide icons, and component-prefixed Tailwind utilities into both deployed JavaScript copies. No CDN, React runtime, or Node.js service is required on the target computer. Keep Tailwind Preflight and global selectors out of the injected CSS. Dependency licenses remain embedded in the bundle.

Edit the C# Helper modules in `native-patch/helper/*.cs` in the source checkout. Run `npm run build:helper-source` to regenerate both copies of `CodexNativeQuotaPatch.cs`. The build compiles the modules for verification and builds the shipped executable from the generated single file.

From a source checkout, run `./scripts/sync_and_verify.ps1` to compile the Helper and refresh the Skill mirrors. Use `-Check` to compile and compare without replacing repository files. The published installer keeps its release pin during development. Run `tests/release_update_regressions.ps1 -DevelopmentBuild` for a candidate with a newer version.

The initial geometry and data contracts are archived in `docs/archive/quota-sidebar-v3/spec.md`; later approved appearance and motion decisions are archived in `docs/archive/codex-bar-proposal-20260926.html` in the source repository. Use one collapsed-by-default trigger and one native auto popover. Keep component-local CSS, stable DOM during data updates, reduced-motion support, refresh feedback and sanitized data paths. Build both JavaScript copies; browser tests cover geometry, interactions, request deadlines and account isolation.

## Local analysis entry

The current development UI is local usage analytics, not a replacement official quota card. Keep one `data-cq-kind="local"` trigger immediately above the native usage meter in its actual bottom button group, independent of the list column. If the native meter has not mounted, use the same bottom stack and remount when it appears. No list footer or old quota home. Clicking opens local statistics directly to its right in one auto popover; reuse the host menu spacing, radius, surface, foreground and shadow tokens, clamp to the viewport, keep the icon stationary and every animation interruptible. Never hide native quota, change its behavior, or override Statsig. Clear old hidden markers on upgrade. Keep local token/cache/API-equivalent data primary; ModelDial projections stay in optional details. Local refresh must not force an official request. Preserve existing account history, request/cooldown/account isolation, installer/network and update semantics. Doctor accepts Local and legacy Official entries; native quota alone does not prove plugin readiness. See `docs/archive/native-analysis-20261104.md`.

One usage page offers Last 10 minutes, Today, This week and Custom. Every reading and chart uses interval.local, including its precise daily buckets. Sources and tier selection live in settings. In local-only mode use recorded tokens and API estimates. Copy and export the loaded interval and its daily model counts using only the statistics fields. See `docs/archive/unified-usage-20261104.md`.

The Helper and Doctor prefer CIM state 2 (Listen) and compatible state 0. They use a bounded netstat fallback and match loopback address, wildcard remote address, and owning Codex session. Connect to the same address and port and verify the main page route. Retain the quota-request limits and loopback checks.

## Historical Sidebar v3 maintenance

The following describes v2.6 and earlier. The current local analysis entry above governs mounting, the main page and geometry. The data and safety contracts below still apply.

Release checks use the Helper's anonymous GitHub connection and configured proxy. Automatic checks persist a one-hour interval or a 15-minute interval after an offline transport failure. Manual checks bypass that cache with a shared ten-second guard. Persist attempts before HTTP and preserve the last confirmed stable release on failure. Acknowledge the update dot only when the version row is visible, and merge the highest read version across windows. A confirmed newer stable release may be installed outside development checkouts. A fresh response with the required-update marker and installer archive starts the same updater automatically. Verify the tagged installer's pin and the Skill ZIP SHA-256, then run the existing offline installer with the current InstallRoot. The runner records a sanitized result for the re-injected UI. When publishing, match ProductVersion to install.ps1's release tag and hash. Run tests/release_update_regressions.ps1, tests/self_update_regressions.ps1 and the release UI regressions when changing this path.

Preserve settings, alerts and diagnosis, rendered as a replacement pane inside the same popover. Official bars mean used. API quota support and the standalone API balance card were removed on 2026-10-05. Never invent windows or aggregate independent percentages. Known-window rings derive elapsed time from the actual reset timestamp and window duration using the existing visibility-aware timer. Primary official bars are 2px high, the 5h secondary track is 1.5px, and fill has a 3px minimum, per the approved design revisions. Light track is #E2D8C4 and fill is #8E4617; dark fill mixes 65% host foreground with 35% warm ochre. Quota numerals use weight 600 and -0.01em tracking; known-window rings are 10px with a 2.75 stroke. Prefer host surface/foreground tokens and retain forced-colors overrides. The list-column trigger has light glass blur and a thin border. The collapsed rail uses a 20px custom gauge, 1.33px strokes and the host tertiary foreground; its idle surface is transparent with no border/blur/shadow. Read its corner radius from the host navigation button. The needle displays remaining official quota: -90deg at 0%, 0deg at 50%, +90deg at 100%; choose the window with least remaining quota and name it in the tooltip. Update from existing responses with a 240ms transform transition, no additional polling; hide it when unavailable and retain the last success on failure. Reduced motion disables the transition. Actual Pro weekly-only and Plus 5h/weekly data use a 32px graphical trigger with only a weekly bar; other data and insufficient measured width keep a 30px text trigger. Remeasure footer alignment after changing height. Warnings follow each window independently. Both trigger and popup use host --radius-sm; the popup uses 90% host surface, blur(8px), no border and the existing shadow; unsupported blur/high contrast use an opaque surface and .8px border. Settings switches use native checkbox semantics with :checked-driven 28×16px tracks, keyboard focus and forced-colors support. Do not copy proposal markup into production or modify the startup/request/account-isolation chain for visual work.

Expanded-sidebar motion uses the existing Motion spring to precompute keyframes and native WAAPI to play shared elements: stiffness 420, damping 42, mass 1. Keep one stationary bottom-right expand/collapse control; plan, digits, percent, bar and time ring move independently. Preserve velocity on reversal and restore original-trigger hit testing and keyboard access as soon as native closing starts. Do not write styles or animate height/top per frame. The card shares the measured trigger bottom and right edge, within column bounds; never leave a blank trigger below it. The collapsed rail reuses the same spring: fade the intact panel and content together with at most 6px drift toward the icon, keeping the icon visible and interactive. Never shrink material into a tile or strip. Entering settings during the fade must retain current material opacity and translation; settings reuse the same spring/WAAPI clock with continuous outgoing and incoming panes, current-presentation retargeting, inert inactive content and a 700ms native exit window. Explicit collapse/Escape restores trigger focus. Clear temporary layers on interruption, session changes and reinjection; reduced-motion and hidden pages switch immediately.

Use 8px spacing for the main layout and a shared left alignment for the heading, labels, primary value and final reset line. Header settings and bottom collapse share the measured arrow axis, with space reserved inside the header rather than negative margins. Normal cards must have zero horizontal/vertical overflow. Use a thin scrollbar when settings or the statistics editor overflow. Keep keyboard and wheel access in short windows. Draw refresh/settings/success/failure SVGs at 16px with a 1.5px stroke and 24px hit areas; preserve their optical size on press. The independent HTML refresh rotor loops through native transform; fixed icon layers crossfade opacity for 140ms. Cancel only after the rotor is invisible, or immediately for hidden/closed/reduced-motion cleanup. Never add artificial request delays or reset a running refresh clock on rerender.

Visibility is the viewport/ancestor clipping intersection, with at least 1 CSS px in both dimensions; a positive fractional sliver is not visible. For list mounting, also reserve the measured native hit area, fixed badge/chevron sizes, entry spacing and footer insets. If the remaining column cannot fit that entry, move the same trigger into the rail. Otherwise fit the footer and popup inside the column's actual visible region while preserving avatar alignment. Observe every column candidate and its clipping ancestors, including currently unusable columns, so width animations can restore list mounting. Keep Doctor and Python visibility probes consistent; their health contract still requires only a visible official entry, not quota data or an open popup. Compatibility regressions must cover fractional residues, DPR, CSS zoom, narrow columns, cold start and animated fold/unfold.

Old compact/remaining/transparency preferences do not override v3. Unknown windows remain separate. Missing data is unavailable, never zero. Every failed update retains the previous successful values and visibly reports failure plus the last successful time, including cooldown retries.

Alerts use only sanitized quota data and a random helper-provided session scope. Never put credentials or account identifiers in browser storage. Low-quota and recovery alerts have independent switches. Cross-window state changes must run under Web Locks and recheck the active scope before publishing. Store only the latest deduplication state, not history. Official recovery requires a real response with a later reset window and increased remaining quota. Helper restart starts a new reminder scope; do not claim persistent per-account deduplication across restarts.

Low-quota alerts replace the existing entry content in place with a red surface and border; do not create an independent Toast. Keep the entry frame, plan badge and chevron fixed. Use 12px labels, 14px remaining digits and an 11px percent sign, with locally available Noto Sans SC / Microsoft YaHei UI fallbacks only for the alert layer. Normal content retains the host font. Each window receives six stable visible seconds; pause for hover, focus, hidden pages, invisible entry and open details/settings. Queue simultaneous windows, keep recovery neutral and retain the rail gauge. Preserve spring progress/velocity on interruption, and hand the current alert frame into the existing shared opening animation without treating remaining digits as used digits. Explicitly copy computed font longhands into the handoff snapshot. Dispose timers and layers on account reset and reinjection.

Connect all discovered main pages, reuse server cooldowns across windows, and invalidate old in-flight requests when login files change. Keep a stable reminder scope for the same official account across token refreshes. Newly created windows in an attached browser are discovered through Target events, not polling.

Do not queue historical console requests replayed by `Runtime.enable`. Continue queueing real requests while other CDP commands await replies. Preserve an unexpired 429 or explicit 503 Retry-After cooldown across configuration generations for the same account scope, while keeping normal response data generation-specific. Helper failure caching has a 60-second minimum shared by manual refresh and all windows; consecutive transient failures back off through 60/120/240/480/900 seconds. Successful quota or a repaired credential generation resets ordinary backoff. Failed replies include an absolute UTC retryAt and remaining retryAfterSeconds; cached replies must never restart or extend that deadline. Retain the previous successful quota and original success time. Background fatal logs use only exception type/HRESULT in the existing startup.log, without raw messages, account data or a new diagnostic state file.

Quota console requests carry a second argument: a page-lifetime nonce plus sequence, stored in `__codexQuotaOfficialRequestId`. Return the event's original ID as the second argument to the corresponding update callback; never substitute the latest page ID when a response arrives. Pending requests reject missing or mismatched IDs and responses beyond their absolute 25-second deadline. Timeout releases the busy state while retaining prior quota data; visibility restoration and reinjection preserve the original deadline. Ship the matching JavaScript and Helper together. The Helper bounds HTTP reads and active CDP commands to 15 seconds with disposed cancellation registrations, while idle event listeners remain blocking without polling.

Require actual finite JSON numbers for official quota fields, object-shaped present windows, and a nonblank string plan. Check account fingerprint before HTTP and scope/generation before publishing; retain same-account Retry-After when discarding an old session response. Local CDP discovery has a 3-second whole-response deadline. If the config directory disappears during watcher setup, close the unwatched session and reuse the existing login waiter. Pending notification permission must not save settings after a newer toggle, pane disposal, or reinjection.

Successful manual refresh feedback distinguishes changed quota from unchanged quota. Known official layouts keep their height on failure: expose a warning action and accessible description, with the full message in a keyboard-accessible top-layer popover. Keep amounts unchanged until valid data arrives. Initial no-data and unknown-window layouts retain meaningful inline status. Do not report timeout, authentication failure or rate limiting as success.

Use the fixed read-only Doctor script for diagnosis through PowerShell 7. The network settings panel calls the Helper’s allowlisted System/HTTP configuration operation. Try the Program Files installation, PATH and the current user’s app execution alias. Report PWSH7_NOT_FOUND when PowerShell 7 is unavailable. Ship `scripts/doctor.ps1` under the runtime install root as well as the Skill. Doctor must inspect every discovered window and report missing/unknown windows without hiding them behind another window's success. Return only whitelisted diagnostic fields to the page. Do not substitute Windows PowerShell 5.1: its .NET Framework WebSocket handshake is rejected by the tested Electron CDP endpoint.

Installation must validate task identities before stopping anything, retain exact previous files and task XML under `backups`, and restore them if deployment or startup checks fail. Before stopping a discovered Helper, hold its process handle and revalidate executable path and creation time to reject PID reuse. Default uninstall preserves user data and backups. Explicit -RemoveSkill removes the owned Skill files. Explicit -Purge removes plugin data and keeps unresolved shortcut backups. -HistoryBefore removes only daily files before the selected UTC date and leaves the running Helper and clock boundaries intact. Successful deployments and network changes retain five completed backups of each kind. Public installer tags and archive hashes change only when the actual release artifact is published.

In addition to Python and JavaScript checks, run `node --test tests/runtime/*.test.cjs` with the existing Playwright runtime, and run `tests/native_helper_regressions.ps1` and `tests/installer_regressions.ps1` in Windows PowerShell 5.1. Compile to an isolated candidate before stopping the exact deployed helper; retain the old executable before replacement.

Use this skill to install the bundled helper on another Windows computer or maintain the existing implementation in a checked-out project. Treat the project as the source of truth; do not redesign the card or invent a second authentication flow.

## Local usage estimates

The single local-usage entry sits above the official quota icon and opens an anchored popover. Keep official quota separate. Read sessions and archived_sessions for explicit statistics requests and visible turn labels; refresh actively running visible turns without increasing official requests. Never upload logs. Reuse cumulative deltas, deduplicate copied and inherited events, retain local-date boundaries and report incomplete attribution. Local data may include prior accounts or imported histories and cannot represent complete multi-device account usage.

For per-turn labels, the native duration and previous-message summaries are alternative presentations of the same turn key, not a request to sum N turns. Preserve unavailable states for unmatched logs. Avoid rewriting unchanged labels on scroll. Reconcile copied lifecycle events by thread and operation; only a strictly later timestamped end resolves an older active copy. Keep missing or equal timestamps unresolved, and stop polling an aborted root once all child tasks are known to have ended while retaining the partial marker.

The statistics layout shows the local weekly estimate, the account change and a Token/API summary. The summary opens details with exact counts, Credits and export. Compact token units retain exact counts in title and accessible text. Derive cache hit rate from cached input divided by input. With no input, show it as unavailable. Use component-width responsive numerals, host surfaces and full-row details with chevrons. Keep coverage details and preserve estimate labels, source references and calculations.

The daily chart uses buckets from the same deduplicated precise interval. Preserve missing and incomplete days, exact model counts, semantic colours, keyboard operation and reduced motion. One anchored page contains a unified today/week/custom selector, daily chart and expandable composition/model details. Preserve visible loading and failure states and successful values during refresh.

Use ModelDial weekly references for Plus or explicitly selected Pro $100/$200/$500; never infer price from a generic Pro label. Pro $200 uses legacy 20x. For models with direct references show the envelope of Token and API ratios; for other priced models use the Astra and Sol API-equivalent anchors as an explicitly labelled indirect range. Never claim the range bounds true usage. Per user-confirmed policy codex-auto-review consumes zero weekly quota but its recorded tokens remain in totals; its API-equivalent price remains unknown. Unknown models and incomplete logs must not become zero. Persist reference-tier selection per account in the Helper; never expose account identifiers to the page.

The Helper checks anonymous ModelDial references after 24 hours when the current token catalog succeeds, or with durable 1/3/6-hour backoff when it fails. A legacy-only failure keeps its own status and leaves the current catalog on its daily schedule. Persist attempts and bounded failure counts before HTTP so restarts never retry early. Current token, API-equivalent and legacy data are validated independently. Preserve the actual check time and omit unverified fields. Public fetches allow at most three same-origin redirects. Accept both Token/Token 单位 captions only with 亿 units and old/new Pro 100 row IDs. Fetch ModelDial directly. Leave GitHub snapshot requests disabled until a maintained feed exists. Stream SubscriptionPage lists without a total length cap, prioritizing the last distinct same-origin paths before script tags. Check at most 16 candidates. Filter unrelated model IDs before scanning row bodies. Preserve network, missing-source and validation error codes across retries. Stream the page and scripts through EOF with 64 Ki-character lookahead. Limit each fragment to 65,536 characters, retained page evidence to 1,048,576 and script evidence to 4,194,304. Keep the 524,288-character snapshot/cache limit. Never cap the total page or bundle length or stop before checking later conflicting rows. Downloaded JavaScript is only parsed as literal data, never executed. Canonical Pro 200 may represent 20x only with the source's explicit old-ID migration and validated same-model previous-record projection; read actual weekly fields, never derive replacements. Identical canonical copies may be deduplicated, conflicting rows must fail. Preserve confirmed data on failure; without successful legacy history use the verified snapshot with null lastSuccessAt, never fake fresh checks. Failed source links explicitly show failure, with success/attempt/next-check times in the title. No credentials or usage go to ModelDial, and no extra official requests are introduced. Unknown models remain counted but unestimated; API equivalent is never a bill.

Custom range editing shows the start and end date, time to second precision, calendar and two rows of presets. Hide usage results and disable refresh while editing. The 30 min, 1 h, 3 h and 5 h presets fill a draft ending now. The date presets cover yesterday and the last 24 hours, 7 days and 30 days. Apply submits the draft. Escape closes the calendar first, then discards the draft and restores the applied result. A new interval displays its result after the matching reply. Retain the prior result during a refresh of the same interval, and suppress identical pending submissions. Preserve keyboard navigation, reduced-motion and forced-colors. Aggregate local events in `(start,end]` in the existing scan, independent of day summaries. Official account measurements use only contained successful samples in `[start,end]`, including other devices; two points can yield an explicitly partial result with actual endpoints. Never interpolate, include outside samples, or fabricate zero when history is absent or crosses resets/counter corrections. Persist successful official HTTP samples as append-only UTC-day JSONL under native-patch/account-usage-history, keyed by the stable account fingerprint (URL-safe digest, never raw IDs). Store only time/weekly used/reset/random continuity segment; no credentials or uploads. No four-hour retention or automatic deletion. Restore across helper restarts, query only selected days plus necessary boundary days, and preserve data on upgrades and default uninstall. A confirmed clock rollback opens a durable new set of daily files and prevents subtraction across the clock change. Mark continuity gaps and disk write/read/corruption explicitly; storage failures must not fail official quota. Across reset changes, display each period with at least two samples and, when the boundary is unambiguous, their sum as partial sampled change only. If reset time changes early while the counter decreases, show the separately sampled segments but leave the total unavailable. Counter-decreased ranges remain unknown. Cached replies must not append; no extra official requests. Data never collected cannot be reconstructed. Match request IDs and exact interval endpoints before rendering. Preserve existing dates, motions, official polling/limits and account resets. Run `tests/local_usage_regressions.ps1`, `tests/recent_usage_regressions.ps1`, `tests/modeldial_reference_regressions.ps1` in Windows PowerShell 5.1 and affected UI checks.

## Install on another Windows computer

When this skill is installed without a source checkout, run `scripts/install.ps1`. It copies the bundled native helper to `%LOCALAPPDATA%\CodexUsageCard`, registers the current-user task `Codex Usage Card`, and starts one windowless instance. Use the original Codex shortcut. A successful upgrade archives the old desktop `Codex（额度卡）.lnk` only when its target, arguments and working directory match the current installation or a validated legacy installation. Preserve unrelated shortcuts. `-SkipTaskRegistration` must not touch shortcuts. The installer migrates the legacy `Codex Quota Card Repair` task only when that task points to the exact legacy install path. If either task name points somewhere else, stop and report the path instead of overwriting it.

Use `scripts/uninstall.ps1` only when the user explicitly asks to remove Codex Usage Card. It removes only the exact task and files installed by this skill.

## Official packaged shortcuts

The installer and existing Helper maintain current-user Desktop, Programs and pinned TaskBar `.lnk` files only when their native Shell target matches the registered Codex package application's AUMID. Deploy `scripts/official_shortcuts.ps1` as the shared maintenance module; it is never a startup wrapper or scheduled-task action. Use `IShellLinkW.SetArguments` to append missing `--remote-debugging-address=127.0.0.1 --remote-debugging-port=0`; preserve the package PIDL, other arguments and all non-argument link properties. Do not use WScript's empty TargetPath for packaged links, replace their target with an EXE, add remote-allow-origins, or create new links on the user's behalf through this utility.

Correct existing parameters are a byte-preserving no-op. Conflicting debugging parameters fail installation explicitly; background maintenance preserves conflicting links and continues with other candidates. Back up original bytes and record ownership in the installation's `official-shortcuts` directory. A rebuilt official link may establish a new restoration baseline while retaining old backups and all upstream metadata. Roll back changes if installation later fails. Uninstallation restores only links still matching this tool's last written hash; preserve subsequent user edits and report them. Never delete an original official link. `-SkipTaskRegistration` copies the maintenance module but must not execute it or access shortcuts. Missing package/real `.lnk` is reported as PackageNotFound/NotFound, not success; virtual Start menu entries are not writable `.lnk` files. Run `tests/official_shortcut_regressions.ps1` and `tests/installer_regressions.ps1` in PowerShell 5.1 and 7 using isolated links; never close the user's Codex to test startup.

## Read-only diagnosis

Run `scripts/doctor.ps1` to inspect the exact task action, exact helper process, windowless state, Codex process, local CDP main page, and visible official entry (closed popovers are healthy) without changing system state. Its structured result uses non-sensitive `StageCodes` and never reads or prints credentials, account identifiers, or API responses. Explicit `--launch` processes are not extra background helper instances. The current Helper has no startup confirmation UI; any retained prompt diagnostic fields are compatibility fields for older builds. `CardVisible = $null` means the page could not be inspected because Codex, its debugging endpoint, or its main page was unavailable; it does not mean installation failed. `CardVisible = $false` means the main page was inspected and no supported visible entry was found.

## Scope

- Quota requests use the independent Helper HTTP stack, not the host Electron session. Fresh installs persist system/default network settings. Upgrades without settings migrate the old HTTPS_PROXY / HTTP_PROXY / encrypted-file precedence once in the Helper environment. Then only `native-patch/network-settings.json` chooses the route; never silently fall back on invalid settings. `scripts/configure_network.ps1 -Mode System|Proxy` explicitly changes this choice and backs it up. Only HTTP proxy endpoints are supported (HTTPS destinations still use CONNECT); proxy URIs are DPAPI CurrentUser encrypted. GUI fields accept addresses without credentials. Configure authenticated proxies with the CLI. A changed configuration can end an ordinary network cooldown, with server Retry-After enforced separately. Default uninstall preserves these files. Never commit either file.
- Network diagnosis is metadata from the existing quota response, read through the existing local CDP inspection. Do not issue extra connectivity probes or write a diagnostic state file. Retain request-ID/session gates, last successful quota, cache and service cooldown. Report only allowlisted mode/source/error, timestamp and a scheme/host/port endpoint without credentials.

- Run only in Windows PowerShell. Do not use Linux, WSL, `/mnt/data`, or shell-specific substitutes.
- Accept the project directory from the user or discover it from the current workspace. Never hard-code another user's absolute path.
- Work on the native helper and page script, not the Codex WindowsApps installation directory.
- Support official ChatGPT-account quota only. API-only login and incomplete official credentials clear stale data and wait for configuration events; never request external balances or extract API keys. Do not add an Account/API switch.
- Keep the helper windowless: compile the C# target as `winexe`, and do not reintroduce `python.exe`, `pythonw.exe`, `wscript.exe`, or a console launcher into the scheduled task.
- Preserve the user-requested v1.9 startup behavior. Snapshot existing Codex root identities when the Helper starts and leave those sessions untouched. When waiting for a debuggable client, automatically terminate each newly observed root missing debugging arguments at most once, wait up to 5 seconds for exit, and relaunch with a dynamic loopback debugging port. Validate the exact process identity immediately before termination; do not restart for quota, login or transient network errors. Keep handled identities in memory, with no confirmation UI or persisted prompt decisions. Both automatic recovery and optional `--launch` use the same launcher mutex. `--launch` runs before the Helper single-instance lock: focus an existing Codex without restarting it; otherwise resolve the current user's registered `OpenAI.Codex` application ID and activate it once through Windows package activation. The background helper waits on native window-show/foreground events, with no polling or privileged process-trace subscription.

## Project files

Inspect these relative paths before changing code:

- `native-patch/CodexNativeQuotaPatch.cs`
- `native-patch/ui/` and its generated `native_patch.js`
- `scripts/register_usage_card_task.ps1`
- `scripts/doctor_usage_card.ps1`
- `tests/`

The implementation must continue to use the task name `Codex Usage Card` and the deployable output `native-patch/CodexNativeQuotaPatch.next.exe`. Never overwrite the old `CodexNativeQuotaPatch.exe` when Windows has it locked.

## Non-negotiable safety rules

1. Never read, print, log, persist, commit, or send an API key.
2. Never modify, replace, or inspect files inside the Codex WindowsApps install directory.
3. Never change Codex theme settings, global fonts, or host page colors. Scope styles to the widget: official cards use the user-approved warm paper/brown palette. Preserve high-contrast and forced-colors support.
4. Never stop an unrelated process. During deployment, stop the scheduled task first, then stop only a process whose executable path exactly equals the project `.next.exe` path.
5. Preserve Codex sessions already open when the Helper starts; do not close them for maintenance or testing. The user explicitly authorized restoring automatic termination and relaunch only for subsequently observed roots missing debugging arguments. Reject identity changes before termination; an exit timeout must not trigger a replacement launch. An existing session opened through `--launch` is only focused, never terminated.
6. Use `apply_patch` for source and documentation edits. Do not hide errors with fallback behavior, guessed API fields, or high-frequency polling.
7. Do not commit `auth.json`, `config.toml`, `api-proxy.dat`, API responses, screenshots containing secrets, or generated executables unless the user explicitly requests a release artifact.

## Required workflow

### 1. Establish the host and source

Run `Get-Location` first. Confirm Windows PowerShell and that the requested project is accessible. Read the current `task_plan.md`, `findings.md`, and `progress.md` when present. Preserve unrelated worktree changes.

### 2. Review before editing

Check `WaitForLoginConfigurationChangeAsync()` and its callers:

- Resolve the configuration directory from nonblank `CODEX_HOME` in the Helper process environment; otherwise use the user profile’s `.codex`. A configured directory that is missing must never fall back to credentials in the default directory.
- Existing configuration directory: watch `auth.json` creation, modification, deletion, and rename events, matching both old and new rename paths once.
- Missing configuration directory: watch the nearest existing ancestor for creation or rename of the next directory in the path.
- The scheduled Helper cannot observe a `CODEX_HOME` value private to a separately launched client process. The Helper and client must receive the same environment value; this implementation does not read another process’s environment or persist an installation-time override.
- Start the watcher before the final state recheck so a write cannot fall into a setup gap.
- Release every `FileSystemWatcher` with deterministic disposal. Surface watcher errors to the reconnect path; do not turn them into an endless loop.
- A temporary incomplete login file must wait for the next file event. A real access or transport error must remain visible to the outer reconnect path.

Check the explicit launcher before changing it:

- Only current-session, version-independent `OpenAI.Codex_*\app\ChatGPT.exe` roots are eligible. Reject `--type=` children, other ChatGPT packages and missing creation timestamps. Revalidate PID, creation time and executable path while holding the process handle immediately before automatically terminating a newly observed root. Protect the identities present at Helper startup.
- Resolve current-user package registration and the manifest application matching `app/ChatGPT.exe` with a hidden, bounded Windows PowerShell query. Resolve a free loopback port before the single activation. Use `IApplicationActivationManager.ActivateApplication` with `AO_NONE` and a `CLSCTX_LOCAL_SERVER` object so the process retains MSIX package identity and the short-lived launcher does not own activation-argument lifetime. Initialize COM on the calling thread, release the object, then pair successful initialization with `CoUninitialize`. Do not launch the packaged executable through raw `CreateProcess` with a substituted Explorer parent.
- Report explicit launch failures with a visible message and nonzero exit code. Keep the background service windowless. Register out-of-context WinEvent hooks before inspecting roots in the waiting loop; hold callbacks alive and unregister on the same message-pump thread. Coalesce events and apply startup grace before discovery. Record a new root as handled only after acquiring the launcher mutex, then allow at most one automatic attempt for that identity. `Win32_ProcessStartTrace` is denied in the tested limited-user context and must not gate startup detection. Resolve package registration and a free loopback port before termination; call `Kill()`, require `WaitForExit(5000)` to succeed, and submit the replacement activation. A transient forwarding root must not cancel the activation; Codex owns its single-instance lock. Keep bounded startup diagnostics without account data or full command lines; a returned activation call is not a doctor success.
- Run `tests/launcher_regressions.ps1` and `tests/startup_window_regressions.ps1` in Windows PowerShell 5.1. Native event tests use invisible, self-exiting probes; fake process decisions alone do not validate event delivery. Verify desktop shortcut identity and preserve the running Codex PID during deployment. Report a real cold launch as unverified until the user naturally closes and reopens Codex; do not close their session to test it. Run `tests/packaged_activation_smoke.ps1` only with an already open debug client; it checks real activation and `GetPackageFullName` while preserving that client. For a manual cold launch, verify the new root package identity, dynamic port and actual quota entry. The removed startup confirmation UI has no required prompt regression.

Review the page script for these invariants:

- Reuse Helper-validated official payloads and native single-window fallback. Credentials never enter the page. Keep request identifiers, deadlines, rate limits, alert scope and account reset behavior intact.
- Mount a normal-flow footer in the measured `.sidebar-navigation` flex column. Align trigger and visible avatar tops from actual rectangles, converting viewport pixels before writing padding inside the host zoom root. Never use prototype sidebar or avatar dimensions as host interfaces.
- Render all real windows individually; only known 5h/Weekly durations produce elapsed rings. Without a timestamp retain native reset text and an unfilled ring. Do not average windows or manufacture missing ones.
- Move the same trigger into `nav[data-app-navigation-rail]` bottom stack above help when the list column is hidden, and move it back when restored. Observe host geometry/visibility/replacement while ignoring own mutations and chat streaming.
- Official quota uses one auto popover: width min(272px, measured list width minus 16px), within the list column and viewport; collapsed rail mode uses viewport bounds. Settings replace its content; native light dismissal and Escape keep aria-expanded and focus coherent.
- Official refresh uses one visibility-aware adaptive one-shot timer. Recent focus/manual interaction uses 2 minutes for 5 minutes, warm interaction uses 5 minutes through 1 hour, 1–4 hours idle uses 15 minutes, and longer idle uses 30 minutes; a changed usage fingerprint keeps the 5-minute activity tier. For visible official cards with reset timestamps, the same timer wakes at the earlier of the next network refresh or minute boundary and updates elapsed-time rings locally without another request. Clear the timer while hidden, bring stale data forward on focus/visibility restoration, replace the previous handler on reinjection, and keep failure retries behind the existing 60-second minimum and server-directed cooldown. Do not scan processes, session files, keyboard input, or add a continuously polling interval.
- `card_present()` and Doctor accept the actual visible v3 trigger even with its popover closed or quota unavailable. Preserve CardVisible field and multi-window aggregation; internal patch markers are insufficient. Retain old-card detection only for old installations.
- The script does not touch model pickers, model labels, menus, or option lists.

If an invariant is unclear, stop and report the evidence instead of guessing.

The existing Helper maintains official shortcut arguments through the deployed `scripts/official_shortcuts.ps1` module. Preserve package identity and all unrelated metadata. Runtime repair may rebaseline an upstream-replaced official shortcut, retaining the older backup. Install, repair, rollback and uninstall share the `Local\CodexUsageCard.OfficialShortcuts` mutex. Stop the Helper before restoration; invoke the locked restore even if no state file is visible yet, because an in-flight first repair may still publish it. A queued repair must validate the parent Helper PID and UTC start ticks after acquiring the lock. Do not terminate a maintenance transaction midway or bypass the machine's PowerShell execution policy.

For shortcut changes also run `tests/official_shortcut_regressions.ps1`, `tests/shortcut_monitor_regressions.ps1` and `tests/installer_regressions.ps1` using isolated fixtures. Runtime maintenance uses event debounce and bounded retries; its own failed-write events must not restart an unlimited loop. The original app target stays unchanged, and this does not guarantee that an updater's direct relaunch will carry shortcut arguments.

### 3. Test and compile

From the project directory, run:

```powershell
npm run build:check
npm run test:mirrors
npm run test:release-pins
python -m unittest discover -s tests -p "test_*.py"
node --check native-patch\native_patch.js
```

Report only the total passed and failed test counts. Compile the helper with the Visual Studio Roslyn `csc.exe` using `/codepage:65001` and `/target:winexe` to:

```text
native-patch\CodexNativeQuotaPatch.next.exe
```

Use scripts/sync_and_verify.ps1 to resolve and verify the .NET Framework references. The JSON mode reader uses System.Runtime.Serialization and System.Xml without extracting API-key fields. The removed startup panel requires no WPF references. Preserve UTF-8 when generating candidate sources; PowerShell/native stdout conversion must not corrupt Chinese literals. Do not route output to the old executable.

### 4. Replace the background instance safely

Operate only on `Codex Usage Card`. During a verified upgrade, the installer may remove the legacy `Codex Quota Card Repair` task only when its single action points to the exact legacy install path:

1. Verify its action points to the exact `.next.exe` path, then stop the task.
2. Resolve processes by exact executable path, not by process name alone.
3. Stop only exact matches, if any.
4. Compile the new `.next.exe`.
5. Start the same task.
6. Recheck the action path, exact background process count, and windowless state through Doctor. Verify that the Codex PID and creation time present before deployment are unchanged. The newly started Helper must record and protect those existing sessions; automatic relaunch applies only to subsequently observed roots lacking debugging arguments.

If any identity check fails, stop before changing state.

### 5. Verify the real page

Use the active Codex debugging target only when it is available. Without a running client or debugging port, report that the page cannot be verified; never fabricate a result.

For official mode, run the v3 17-check geometry/interaction matrix and its data regressions. Verify known and unknown windows, used bars, timestamp-derived rings, plan switching, session reset, default collapse, avatar alignment, rail relocation, host zoom and unchanged host theme. Escape, outside clicks, motion feel and native screenshot match still require human acceptance on the real client.

Verify API-only and partial official login produce no quota requests, old API state is cleared on reinjection, and doctor never accepts a retired API card as healthy. Use isolated credentials for these checks; do not switch real login configuration for screenshots.

### 6. Record and review

Use `apply_patch` to update the project plan and findings with the actual test count, compiler result, task path, process state, page result, and anything not verified. Then review from first principles:

- no unnecessary polling;
- ordinary Codex updates, process restarts, debug-port changes, and page reloads rediscover and reinject without using a version-specific WindowsApps path;
- no permanent exit on transient login state;
- no duplicate helper instance;
- no UI-language dependency;
- no host theme mutation;
- no API-key disclosure;
- no more complex implementation than the requirement needs.

End with a concise Chinese report: changes, passed/failed counts, task/process state, page result, and remaining unverified items.

## GitHub packaging

This skill is a workflow layer, not a copy of a user's login state. Keep the repository portable:

- use relative paths and environment discovery;
- bundle the reviewed AnyCPU `winexe` release artifact so a target computer does not need Visual Studio;
- keep the matching C# and JavaScript source beside the release artifact for auditing and rebuilding;
- exclude credentials, proxy blobs, runtime logs, screenshots with secrets, and local caches;
- keep the source project and this skill directory separate so the skill can be installed from the repository;
- document required user approval for scheduled-task changes and any missing compiler/debug-port dependency.

The usage-card skill must never alter the Codex model picker. A duplicate model label such as `5.6 Luna` is outside this skill's scope and should be investigated in Codex's own model catalog.
