# Changelog

## 3.4.12

One Line: Toki can wake your Mac before a banked reset expires and flag Claude Code sign-in expiry.

### What's new

- **Auto-redeem catches up when your Mac wakes.** Toki refreshes Claude and Codex quota on wake so it can redeem a valid reset as soon as either enabled rule matches.
- **Two sleep options for the expiry rule.** In Settings, find **Mac sleep for resets** under **Resets**, just above **Notifications**. Toki can prevent idle sleep during an expiry window or schedule macOS to wake shortly before it. Scheduled wake requires a one-time administrator setup. Keep Toki running and leave a laptop plugged in with its lid open for reliable wake.
- **Claude Code sign-in expiry alerts.** Toki records expiry in Events and can notify you when Claude Code needs you to sign in again. Alerts follow your notification and Do Not Disturb settings.

### Fixes

- **Auto-redeem remembers each attempted credit.** When multiple resets are close to expiry, Toki keeps track of each grant across refreshes and restarts. A rate-limited Claude check pauses both automatic rules for that account.
- **Claude reset checks distinguish a blocked request from an unknown result.** CLI JSON reports when the reset request was never sent and includes a numeric retry delay when Claude provides one. A rate-limited manual or CLI reset check no longer forces an immediate usage refresh. Thanks to [@alejandrosml](https://github.com/alejandrosml) in [#241](https://github.com/aashutoshrathi/toki/pull/241).

## 3.4.11 - 2026-12-23

One Line: macOS permission prompts for OpenCode commands no longer carry Toki's name.

### What's new

- **Toki dresses up for the holidays.** The logo in the popover wears a Santa hat from 23 to 29 December and New Year lights from 29 December to 2 January. The lights twinkle only while the popover is open, and stay still when **Reduce motion** is on. The menu-bar icon does not change. To keep the plain logo all year, turn off **Add festive decor to logo** in Settings > Cosmetics.

### Fixes

- **Toki no longer starts OpenCode's background server.** Checking OpenCode Go limits while that server was stopped started one that kept running, so macOS put Toki's name on later permission prompts for OpenCode commands, such as access to Apple Music, Photos or iCloud Drive. Toki now reads the limits only from a server that is already running. While the server is stopped, the card keeps the last limits read since Toki launched until each window resets.
- If OpenCode prompts still show Toki's name after you update, an older version left an OpenCode terminal daemon running. End the `opencode-pty` process or restart your Mac to clear it.

## 3.4.10 - 2026-12-17

One Line: Get a native notification the moment an agent starts waiting on you.

### What's new

- **Toki now tells you when an agent starts waiting.** A native macOS notification fires when a session parks on a question or a permission prompt, with the agent's own words as the body, and clicking it lands on that agent's terminal or app. One notification per waiting episode - an agent that stays blocked does not repeat, and a second agent blocking minutes later is not silenced by the quota-notification cooldown. DND and the notifications toggle still apply, and every announcement is recorded in Events. Detection is not instant: agents are scanned every 15 seconds while the Agents panel is open or Remote Control is running and every 60 seconds otherwise, and a session has to sit quiet for 10 seconds before it counts as blocked rather than busy, so expect up to about a minute between an agent stopping and the notification arriving. Agents already waiting when Toki launches do not notify; the next episode does.
- **Hide the account cards you don't look at.** Every card in the Accounts list has a small eye button; hiding a card folds it under a **Hidden** chevron at the bottom of the list, where it can be expanded and restored. Multi-account providers hide per account - or all at once from the group header - and the choice survives relaunch. Hiding is display only: the account keeps refreshing, keeps any menu-bar pin, and still notifies.

### Improved

- **The Analytics tab leads with the answers.** Spend comes first, then quota remaining (tightest account first, labelled as percent left), and the daily-usage heatmap moves last. Spend blocks say "This week" and "This month" because those are calendar windows, the spend header shows when totals last updated (or that a refresh is running), the quota range (24h / 7d / 30d / All) is remembered between visits, session-cost rows carry the donut's colour dots and each agent's share, and hidden accounts no longer appear in Analytics rows or the quota chart, matching the Accounts list. Aggregate spend totals still include every provider.
- **The Analytics tab opens instantly.** Spend totals for Pi, OpenCode, Sarvam Code and fx are now cached and shown immediately when you switch to Analytics, then refreshed in the background - no more placeholder flash and full rescan of the local stores on every tab switch. Rapid tab switching no longer rescans at all, the four provider scans run in parallel when they do refresh, and the quota-history chart and daily-usage heatmap no longer recompute on every render.
- **Toki uses less CPU and memory while it sits in your menu bar.** Background timers now carry slack so macOS can batch their wakeups instead of waking the processor for Toki alone, each agent scan queries the OpenCode, Grok, Zed and fx session stores once instead of once per field it displays (OpenCode went from four database processes per agent to one), unchanged Remote Control snapshots are no longer re-sent on every scan, and the parsed-session caches that previously grew for as long as the app ran are now bounded. What Toki shows is unchanged, and agent-scan intervals are unchanged; timer slack can only let a tick land a second or a few seconds late when macOS batches wakeups.

### Fixes

- Analytics spend no longer drops a provider's totals when its local store cannot be read during a refresh. The last good totals for that provider stay in the aggregate, the tab retries on the next open instead of serving the incomplete total as fresh, and a failed first load retries instead of caching an empty tab. The hidden-accounts footnote in Analytics now says rows are hidden while totals still include every provider.
- A CLI-triggered agent refresh (`toki agents list --refresh`) no longer repeats a waiting-agent notification or skips the next episode.
- Settings and Events copy now name waiting-agent alerts, and the notification cooldown row says it does not apply to them.

## 3.4.9 - 2026-12-13

One Line: Check quota and spend from your terminal, follow guided macOS setup, and see both Grok Build usage pools.

### What's new

- Check quota, spend, running agents, and updates from your terminal with the new `toki` CLI. It talks to the running menu-bar app without opening a second instance, and read-only commands can run on their own. Homebrew installs the command automatically. See the [CLI guide](https://github.com/aashutoshrathi/toki/blob/v3.4.9/docs/cli.md) for direct-download setup and JSON output.
- Give your coding agent the Toki Agent Skill with `npx skills add aashutoshrathi/toki --skill toki -g`.
- Follow a dedicated setup window to connect accounts and grant macOS permissions. The Accessibility guide opens System Settings and explains when to restart. Reopen it anytime from **More → Set up Toki**.
- Grok Build replaces the separate Cursor provider and carries over existing Cursor quota history and menu-bar pins. Monthly plans load successfully, and supported team plans show **Cursor Models** and **Other Models** in separate rings.
- Automatic updates are on by default. Toki respects your existing choice, and you can change it in **Settings → Updates**.

### Remote Control and update security

- Terminal.app tabs are read-only from your phone. Run the agent in tmux inside Terminal.app to send replies to its pane.
- Remote Control limits simultaneous connections and times out stalled requests before pairing. Local Network mode also warns when pairing and session traffic uses unencrypted HTTP.
- Developer ID builds require a readable publisher signing requirement to verify updates before installing them.

### Fixes

- The first-run setup window stays dismissed after you continue, and `toki config edit` can save your first config file.
- CLI update status stays pending while the installer is running and reports the result after Toki restarts.

## 3.4.8 - 2026-12-01

One Line: Security and reliability hardening across Remote Control, the self-updater, multi-account Claude state, and agent discovery.

### Highlights
- **End-to-end hardening release.** Closes four audit tracks across Remote Control (`#215`), the self-updater (`#216`), `UsageStore` and Claude Code multi-account handling (`#217`), and the companion web app, agent discovery, and diagnostics (`#218`).

### Security
- **Remote Control proxy, origin, and terminal hardening.** `toki_remote.py` validates repeated and malformed `X-Forwarded-For` headers fail-closed under `loopback`, `tailnet`, and `private`, evaluates the rightmost untrusted hop, enforces Origin scheme and normalized authority matching, requires `closeToken` on HTTP `/api/close`, passes `--` before `tmux send-keys` text, and launches `Terminal.app` sessions via ASCII base64 `os.execvp` instead of typing raw prompts into a PTY. `RemoteControlServer` separates `stderr` from the control pipe, prevents `.hosted` + `.localhost` from advertising an unreachable `100.x` fallback, and rejects launching `.custom` mode with a blank host.
- **Self-updater provenance and helper bounds.** `UpdateInstaller` restricts downloads to `/aashutoshrathi/toki/`, validates redirect hosts against approved GitHub asset domains, checks SHA-256 asset digests when published, re-verifies the staged bundle immediately before swapping, enforces a positive parent PID and bounded wait in `--install-update`, and bounds `BrewCask` commands with `SIGTERM`/`SIGKILL` timeouts and clean recovery when `brew` hangs.
- **Private credential storage and log redaction.** `SecureStore.write` creates replacement files with `0o600` upfront before writing bytes, `DiagnosticLogger` creates and repairs `toki.log` and rotated archives with `0o600` permissions, and `redacted(_:)` strips `sk-ant-`, `sk-proj-`, `xai-`, and JWT tokens before truncation.
- **Explicit opt-in for legacy query-token transport.** The Remote Control web app no longer caches `/?token=...` URLs in `sw.js`, stops falling back to `?token=` probes after a `403` `Bearer` rejection, and scopes legacy query-token fallback to a per-document opt-in nonce bound to the current host and session.

### Fixed
- **Onboarding Keychain gate, refresh races, and Claude account isolation.** Local-only onboarding no longer unlocks background Keychain reads without explicit approval, `UsageStore.refresh()` guards against stale `config` reloads and queues follow-up refreshes, manual reset redemptions are shielded from concurrent stale auto-redeem passes, DND recording no longer burns notification delivery cooldowns or re-arms low-quota alerts across loading/error placeholders, and `renameAccount` matches Claude labels by organization UUID/name before email without persisting auto-detected rows unnecessarily.
- **Claude Code token identity, reset recovery, and 429 scope.** `ClaudeCodeUsageClient` verifies `claude-swap` tokens against the profile before use, re-reads expired credentials on reset and preserves reset credits across verified fallback reads, and `UsageFetcher` scopes 429 rollbacks and cache lookups to the owning account instead of rolling back healthy siblings.
- **Web UI synthetic PIDs, upload deadlines, and Markdown rendering.** `toki_remote.py` supports negative synthetic T3 Code / Zed PIDs on `/api/transcript`, `/api/files`, and `/api/screen`, rejects non-object JSON bodies with `400`, bounds `git` and HTTP body reads so stalled uploads release upload slots, and `markdown.js` prevents `\u0000F<n>\u0000` sentinel collisions from crashing rendering.
- **Agent cwd/Codex home accuracy, process timeouts, and Sarvam JSONL bounds.** `AgentSessionResolver.workingDirectory(fromCommand:)` verifies decoded paths and defers to `lsof` for dashed folders, `codexHome` inspects `KERN_PROCARGS2` exact boundaries, `ZedThreadStore` and resolver caches are synchronized, `Shell.run` and `SecretResolver.runShell` bound execution and drain inherited pipes cleanly, and `SarvamCodeUsageClient.forEachEntry` discards oversized JSONL lines through the next newline.

## 3.4.7 - 2026-12-01

One Line: Start and close agent sessions from your phone, with a redesigned Remote Control app and optional automatic updates.

### Highlights
- **Remote Control can now start work, not only answer it.** Open a new Claude, Codex, OpenCode, Antigravity, Sarvam or fx session in any project from your phone, watch it come up, and close it when you are done. The companion app is rebuilt around a slide-over session drawer and a floating composer that sits under your thumb.

### Added
- **Automatic updates, when you choose.** Enable **Automatically install updates** in Settings > Updates to install releases from your selected Stable or Beta channel and restart without a confirmation prompt. It is off by default. Homebrew installs update through their cask; direct installs use the verified DMG updater. After the new version starts, Toki shows a dismissible success notice and sends a macOS notification when allowed. A failed attempt stops automatic retries for that version and offers manual retry, snooze, or skip.
- **Start a session from your phone.** **New session** in the drawer lists the agent CLIs installed on this Mac, recent projects with their git branch, a folder browser, and the terminals you can launch into: tmux, Rex, Ghostty, iTerm2, or Terminal. Pick a model and an optional first prompt, and the new agent appears in the list. The prompt and model reach the CLI as separate arguments and are never pasted into a shell command, model names are checked, and launches are limited to five a minute.
- **Close a session from your phone.** The **✕** on a session closes its tmux pane, Rex block, or Ghostty terminal. For an agent with no closable terminal, Toki ends the process only after it confirms the running command is still the one you saw. Sessions owned by an app, such as the Codex and ChatGPT desktop apps or Zed, have no close button.
- **A native model picker.** **Model** opens a searchable list of the agent's models on the phone, with the live terminal picker as a fallback when the list is not known.
- **`@` file suggestions in the composer.** Typing `@` offers files from the session's project, read from `git ls-files` with a bounded folder walk for projects outside git.
- **Inline diffs for edits.** Edit and Write approvals show the change as a short red and green diff, and tapping a tool group or tool card opens its parameters and diff.

### Changed
- **A redesigned Remote Control app.** Sessions move into a left slide-over drawer with terminal badges, **Approve** chips and **Disconnect device** at the bottom. The header shows the session's terminal and the active agent's 5-hour and 7-day quota, with pace and reset times visible without hover. Approval and question cards sit just above a floating composer. Code blocks have a **Copy** button, the keypad adds **Mode** (Shift+Tab) and **^C**, and pairing uses a six-box code entry.
- **New sessions start clean.** A session started from the phone shows a loading state until its own transcript appears, instead of picking up an older transcript from the same folder.
- **The new app still works with an older Toki.** A phone that opens the redesigned app against a Mac running an earlier version hides the features that server does not support.

### Fixed
- **Session launches keep the right history.** Slow terminal lookups no longer hide a new session's own transcript, and launches without an immediate PID or TTY protect newly discovered sessions from older conversations in the same folder.
- **Remote Control handles more edge cases.** Malformed Claude and Codex project history is skipped, file suggestions retain Unicode filenames, expired authentication dismisses sheets and confirmations and stops screen polling, and quota panels retain focus without leaving reset controls disabled.
- **Remote Control keeps commands and drafts with their intended session.** Switching sessions dismisses stale suggestions, older session-list responses cannot undo a new selection, and a missing session keeps its draft until it returns or you choose another. New session discovery retries after temporary connection failures.
- **Codex reset credits show their own expiration dates.** The confirmation sheet lists each credit separately instead of grouping the queue under the first credit’s deadline. Missing expiration details are shown as not provided, and redeeming a credit updates the remaining dates.
- **Remote Control shares Tailscale with other apps.** A configurable HTTPS port defaults to 8766, and connection links retain that port. Setup refuses occupied ports and leaves existing Serve routes intact.
- **Remote Control detects lost server connections.** Timed health checks show a reconnecting state, preserve drafts, and block commands while disconnected. Lost responses are never retried automatically.
- **Delayed session launches preserve your draft.** If a new session takes time to appear, text and images in the current composer stay in place. The launch prompt stays attached to the intended session, with recovery controls and saved prompts if that session exits.
- **Malformed Antigravity metadata no longer blocks new sessions.** Invalid database values or transcript records are skipped so the session launcher can still list providers and models.
- **Codex backend protection follows command arguments.** Standalone sessions can close when their prompt mentions `app-server`, while shared backends stay protected. If exact arguments are unavailable, ambiguous option values keep the process protected.
- **Two Antigravity sessions in the same folder no longer share a transcript.** Toki matches each `agy` process to its own conversation, and Antigravity tool calls show their summaries, parameters and file diffs.

### Thanks

[@thepushkarp](https://github.com/thepushkarp) designed and built the Remote Control redesign, session launching and closing, the model picker, and the Antigravity session fixes, and reviewed automatic-update recovery and lifecycle behavior.

## 3.4.6 - 2026-11-28

One Line: The surprise release: Rex terminal support, more reliable Remote Control, Sarvam usage fixes, and smaller Mac downloads.

### Highlights
- **A small Sarvam fix grew into a broader release.** 3.4.6 adds Rex terminal support and improves Remote Control, alongside usage corrections, separate Mac downloads, clearer quota ordering, and the removal of Gemini CLI support. Here is what changes when you update.

### Added
- **Rex joins the supported terminals.** Toki discovers agents in Rex and opens their tab and pane. Remote Control sends replies, drives pickers, and mirrors the terminal with colors through Rex's local CLI, without stealing focus or requiring macOS Automation or Accessibility permission. Rex sessions inside tmux use the exact tmux socket and pane for input and screen capture.

### Fixed
- **Remote Control no longer duplicates messages when refreshes overlap.** Polling and send-triggered transcript refreshes are serialized, stale responses cannot append the same entries again, and a preceding assistant reply no longer breaks deduplication of the message you just sent.
- **Remote Control shows the active Claude and Antigravity model more accurately.** Claude's synthetic records no longer replace the real model name. Antigravity prefers the model reported in its response transcript over fallback metadata that can contain subagent configuration.
- **Clicking an agent inside tmux focuses its window and pane.** Toki selects the agent's tmux pane and raises the terminal hosting its attached client. Long terminal and editor bundle paths are no longer truncated during host detection.
- **Terminal.app setup explains the Accessibility requirement.** When Remote Control is running with Terminal.app, the permissions checklist includes the access needed to send keystrokes through System Events. Rex does not need these permissions.
- **Local SwiftPM builds find their logos and Remote Control server.** Resource lookup supports the nested bundle layout used by newer SwiftPM builds, so `swift run Toki` can load both.
- **Sarvam usage from OpenCode and T3 now reaches the Sarvam card and analytics.** Toki combines usage recorded under OpenCode's `sarvam` provider with standalone Sarvam Code history, including existing local history. Mixed-provider sessions attribute each message to its provider and day, so Sarvam tokens and reported cost are counted once instead of also appearing under OpenCode. Sarvam can be detected from OpenCode history without installing the standalone CLI.
- **The 5-hour quota comes before the 7-day quota.** Antigravity and Codex show the shorter window first in account details and Remote Control. Codex keeps its provider-selected headline and reset behavior.

### Changed
- **Smaller Apple Silicon and Intel downloads, with a universal fallback.** Each release includes `_arm64.dmg` for Apple Silicon, `_x86_64.dmg` for Intel, and `_all.dmg` for both. Homebrew and the in-app updater choose the native build automatically; older updaters continue to receive the universal build.
- **Updates check compatibility without requiring developer tools.** The installer verifies both the app and widget for this Mac before replacing the installed app. Apple Silicon Macs running Toki through Rosetta receive the native Apple Silicon build on their next direct-download update. The release workflow checks all three DMGs and uploads them before publishing the release.

### Removed
- **Gemini CLI support is removed; Antigravity remains supported.** Gemini CLI accounts and detection are no longer available in Toki. Existing configuration files still load: retired Gemini CLI entries are ignored while other providers remain available. Gemini CLI users will no longer see that provider after updating.

## 3.4.5 - 2026-11-27

One Line: Cut background work, keep Remote Control stable across restarts, and read Cursor usage without a Keychain prompt.

### Changed
- **Less background agent scanning.** Toki scans once a minute while the popover is closed and idle. Opening the popover scans immediately; scans stay at 15 seconds while it is open, an agent needs input, or Remote Control is running. Repeated manual refreshes share one follow-up scan instead of overlapping.
- **Fewer menu-bar redraws.** Unchanged quota readouts, input counts, Remote Control indicators, and display density no longer trigger another menu-bar render.
- **Tailscale checks follow Settings visibility.** Toki polls Tailscale while Settings is visible and Remote Control uses Tailscale or the hosted companion app. Concurrent status requests share one check, and unchanged status values no longer trigger UI updates. Opening Settings rechecks a stopped or LAN setup, and a successful HTTPS setup no longer reuses a status read taken before it.
- **Cursor usage without a Keychain prompt.** Toki reads Cursor usage from a plaintext desktop sign-in or an existing CLI session in `~/.cursor/auth.json`, and shows local activity when neither is available. The Connect Cursor Usage action is gone. Encrypted desktop sign-ins now show local activity only; sign in with `cursor-agent` to see usage again.

### Fixed
- **Remote Control survives a closed pipe.** A companion that closes its input no longer terminates Toki with SIGPIPE.
- **Remote Control restarts cleanly.** A restart waits for the old server to release port 8765 before launching the replacement, Stop stays available while it waits, and output from a replaced server can no longer change the new one's state.
- **Remote Control snapshots stay fresh.** Replacing the snapshot pipe invalidates the old heartbeat timer, so only the current pipe receives heartbeats.

## 3.4.4 - 2026-11-21

One Line: Track Cursor, Grok, and Antigravity quotas, see shared Cursor and Grok usage once, and focus quota rings by hovering.

### Added
- **Cursor weekly allowance.** Cursor accounts on The X Subscription show their shared weekly allowance and reset time. Older plans keep their billing-cycle spend and token readouts.
- **Grok Build weekly usage.** Toki reads the weekly allowance and reset from your signed-in Grok CLI. If quota cannot be read, active sessions remain available.
- **Antigravity quotas by model group.** See each model group's five-hour and weekly limits from the signed-in Antigravity CLI (`agy` 1.1.11 or later). The account summary reflects the best group you can still use, while the individual bars retain each group's limits.
- **One view for shared Cursor and Grok quota.** When both providers report the same account and weekly reset, Toki combines the allowance into a Cursor & Grok card with sessions from both tools. Pinned menu-bar entries, widgets, and Remote Control show that shared allowance once.

### Changed
- **Provider colors and focused quota rings.** Cursor, Grok, and Antigravity have distinct provider colors. All quota rings show by default; hover a provider row or ring to focus its ring.
- **Account identity and plan details.** Cursor, Grok, and Gemini cards show the account email when available. Cursor and Grok also show plan details, with account emails covered by Hide sensitive info.

### Fixed
- **Encrypted Cursor sign-ins can connect to usage.** Expand the Cursor card, select Connect Cursor Usage, and approve the macOS Keychain prompt to read an encrypted desktop sign-in. Background refreshes do not prompt for access.

## 3.4.3 - 2026-11-20

One Line: See which reset credit will be redeemed next and what is queued behind it, separate Claude Standard and Fable resets, and view Sarvam token usage.

### Added
- **Rich reset confirmation modal with upcoming queue table.** Replacing the plain macOS alert dialog, a new custom sheet shows exactly which reset credit is being redeemed now (with credit kind, windows cleared, and expiry) alongside an upcoming queue table (`NEXT IN QUEUE`) detailing queued credits, limit conditions, and expiration times.
- **Separate Claude reset types (Standard vs Fable).** Claude rate limit reset credits are now separated into Standard (clearing 5-hour and 7-day windows) and Fable-only resets. Each type displays its own badge, expiry, and redemption requirements (such as whether reaching the rate limit is required).
- **Smart Claude auto-reset selection.** Auto-apply reset now chooses the most helpful credit for Claude: for weekly quota triggers, it automatically selects Standard resets that clear 7d/5h limits (skipping Fable-only resets) prioritizing earliest expiry; for expiring resets, it identifies whichever credit is facing immediate loss across all groups and redeems that specific grant.
- **Context-aware quota waste warnings.** The reset confirmation modal warns when quota remains in the active window (explaining that redeeming now discards that quota) or confirms that an exhausted quota is being restored, strictly scoped to the exact windows that credit will clear.
- **Sarvam token usage readout.** Sarvam accounts display token counts (today and all-time) in the menu bar and card when monetary spend is unavailable.

### Changed
- **Precise multi-day expiry countdowns.** Expiration and reset countdowns across cards, badges, and sheets now report exact days and hours (e.g. `11d 4h` or `11d`) instead of coarse rounding to `1w`.
- **Compact reset chips.** Reset badges use crisp typography and compact padding (⟲ 1 for Standard, ⟲ Fable: 2) with distinct iconography (`sparkles` for Fable, `bolt` for Standard).

### Fixed
- **Anthropic serial queue and head-of-line blocking enforcement.** Toki strictly respects Anthropic's `next_grant_id` queue order, preventing failed redemptions when a credit is queued behind another, and clearly surfaces in tooltips and alert sheets when credits are queued or waiting on a specific rate limit.
- **Visibility of credits requiring rate limits.** Grants with `use_requires_limit: true` remain visible with a clear "requires limit" indicator rather than disappearing when the user is not yet at the limit.
- **Codex reset targeting safety.** Manual Codex redemptions are prevented from sending synthetic client-side credit IDs, ensuring Codex always redeems its soonest-expiring credit and maintains expiry bookkeeping.
- **Sensitive information masking in reset modal.** The reset confirmation sheet masks account email addresses when "Hide sensitive info" is turned on.
- **Live grant re-validation and window-drift protection.** Re-validates Claude reset grants and quota windows against live server data before redeeming to prevent burning credits against shifted reset windows.
- **Thread safety in agent process cache.** Guarded active agent cache access to prevent concurrent dictionary access crashes.

## 3.4.2 - 2026-11-06

One Line: A Claude account that recovers its sign-in stops showing a stale "Sign-in expired" card.

### Fixed
- **A recovered Claude sign-in stops showing a stale card.** After Claude renews a sign-in, the Accounts tab could keep showing "Sign-in expired" while the menu bar showed live quota, and the card stayed stale through later refreshes and popover reopens. Account rows are now keyed by provider instead of by their position in the list, so a recovering account that re-sorts by health redraws its card rather than keeping the old contents.

## 3.4.1 - 2026-11-05

One Line: OpenCode Go usage shows up, accounts of one provider group into a single card, and the menu bar picks the Codex account that matters.

### Added
- **OpenCode Go subscription usage.** A signed-in OpenCode with a Go subscription now shows its three allowances - the rolling 5-hour, weekly and monthly caps - read from the local OpenCode server (`opencode api get /api/experimental/usage/limits`). A BYO-key install with no Go plan keeps the local spend card it always had, so nothing is lost when the subscription is absent.
- **More than one account of a provider becomes one card.** When a provider has several signed-in accounts, the Accounts tab draws it once. The collapsed card shows a bar divided into one segment per account, with a legend and a "Lowest N%" summary; expanding it shows each account as its own full card with its quota bars, pace markers, resets and sessions. The sub-cards show only what tells the accounts apart - email and workspace - instead of repeating the provider logo and alias.
- **The menu bar picks the Codex account that matters.** With several Codex homes, the menu bar's Codex segment shows the account closest to running out rather than whichever came first in config order, so a nearly spent home cannot hide behind a fuller one. Hovering the readout names the account it is showing. In Settings › Menu bar you can pin a specific account instead; Lowest mode still compares every account across every provider.

### Fixed
- **Each Codex account keeps its own usage and reset credits.** The reset flow now names the account it is acting on, and refuses to redeem when the live account no longer matches the card. Two homes configured for the same sign-in are flagged as a configuration error and excluded from reset redemption, so a banked reset cannot be spent against the wrong account.
- **Codex sessions are attributed to the account that signed them in.** Toki reads each running Codex process's `CODEX_HOME` and matches it to the account whose home it was launched from, so a session's transcript and Sessions tab land on the right card instead of being provider-scoped. A session whose home cannot be read stays visible everywhere.
- **CLIs installed through fnm are found.** The agent command search path now includes fnm's `default/bin`, so a Codex or OpenCode installed with fnm is discovered rather than reported as not found.

### Changed
- **The grouped card's bar is tinted by provider, not by alarm.** The per-account segments no longer use saturated quota green/orange/red. They fill with a muted provider accent, and the fill length plus the "% left" label carry the health signal.

## 3.4.0 - 2026-10-31

One Line: Toki finds all your Codex accounts, recovers renewed sign-ins, and refreshes Codex usage faster.

### Added
- **More than one Codex account.** Sign an extra account in to its own Codex home, for example `CODEX_HOME=~/.codex-work codex login`. Toki finds each `~/.codex*` folder that holds a Codex sign-in, asks Codex which account it is, and adds a card for it, such as `Codex (work)`. Each card shows its own limits and resets, and all of them refresh at the same time. A folder that is a copy of an account Toki already shows is skipped. Before, only `~/.codex` was found, and a second account needed a hand-written `codexAuthPath`.

### Changed
- **After you update, Toki can add cards for Codex folders you forgot.** If an old `~/.codex-*` folder is still signed in, it gets a card. To stop tracking it, sign it out with `CODEX_HOME=<folder> codex logout`, then remove its account from the config.
- **A custom Claude directory stays separate from default accounts.** When Toki inherits `CLAUDE_CONFIG_DIR`, it tracks that directory independently of the default claude-swap list. A missing credential file reports that custom-directory Keychain lookup is unsupported instead of using another account. While usage relies on a fallback file, reset redemption is unavailable.

### Fixed
- **Claude usage can recover after Claude Code renews a sign-in.** Toki rereads the selected credential source once after an expired token or rejected sign-in, verifies the replacement through Claude's profile endpoint, and retries usage once. Real credential files work without an embedded email. A valid default file can replace an expired Keychain token only when the account's known email and organization match the verified profile. Claude Code still renews the token; Toki does not run `/status` or `/login`.
- **Sign-in failures keep useful guidance.** An expired Claude token shows "Sign-in expired". A failed recovery keeps the original sign-in error and records the recovery failure separately. Open Claude Code or try `/status`, then refresh Toki; use `/login` only if access cannot be restored. A signed-out Codex account also gets a clear sign-in message.
- **Codex can recover a rejected sign-in during refresh.** After a verified usage-backend 401 for a signed-in ChatGPT account, Toki asks Codex to refresh credentials and retries usage once. Manual and automatic refresh use the same Codex home and binary, with one recovery attempt per home per minute. Missing sign-ins, permission errors, rate limits and network errors do not trigger recovery.
- **Codex refresh no longer waits for a sleeping input feeder.** Toki keeps app-server input open only until replies arrive and closes inherited descriptors during cleanup. A synthetic transport check fell from about 2.6 seconds to 0.67 seconds; real provider latency still affects refresh time.

## 3.3.11 - 2026-10-29

One Line: The phone page is safe from hostile links, T3 Code chats find their Claude transcript, and Codex and OpenCode usage load correctly.

### Security
- **The Remote Control phone page no longer runs code sent by a hostile server.** The page accepts any Tailscale (`*.ts.net`) address from a link, and anyone can own one. A server at such an address could put script into an agent ID or a reset count, and the page ran it. That script could read your saved connection and type into your agents. The page now escapes these values, and it opens the T3 Code phone link only when it is a real `t3code://` link.
- **A link can no longer send your saved token to another address.** A link that named only an address used it together with your saved token, so the token went to that address. A saved connection now always uses the address it was saved with.

### Fixed
- **T3 Code chats find their Claude transcript.** Claude Code names a project folder by changing every character that is not a letter or digit to a dash. Toki changed only `/`, so for any folder with a dot in its path (all of `~/.t3`, and `.claude/worktrees`) it looked in the wrong place. Those chats had no usage, no "waiting on you" state, and no T3 link. Toki now uses Claude Code's exact rule, including emoji and paths longer than 200 characters.
- **Codex usage loads about 4 times faster.** Toki waited for a field that current Codex versions no longer send, so each usage check waited the full 10 second limit and each reset redeem waited 45 seconds. Toki now stops when the reply arrives.
- **OpenCode "Today" starts at your local midnight.** It started at midnight UTC read as local time: 5:30 AM in India, and the evening before in California.

## 3.3.10 - 2026-10-28

One Line: T3 Code chats show again, and Toki no longer uses gigabytes of memory when a Claude session gets very large.

### Fixed
- **T3 Code chats show in the Agents list again.** The latest T3 Code stops a chat's Claude or Codex process when the chat goes idle. Toki found agents only by their process, so idle T3 chats disappeared from the list. Toki now also reads the chats T3 Code has open from its database. An idle chat shows with its T3 title and usage, and a click opens it in T3 Code. Archived chats do not show.
- **Toki stays small when a Claude session file is very large.** Toki loaded the full transcript of each active Claude agent again on each scan, to find its title, usage and pending tool. A 760 MB session made Toki use more than 4 GB of memory. Toki now reads a transcript one line at a time, keeps its place, and reads only the new lines when the file grows. A refresh of the same 760 MB session now takes milliseconds.
- **The usage chart scan uses less memory and time.** The daily activity scan read each recent Claude transcript into memory whole. It now reads one line at a time and skips lines that have no usage before it parses them. On a 3.4 GB history, peak memory went from 975 MB to 416 MB.

## 3.3.9 - 2026-10-22

One Line: Toki can redeem a banked reset for you, the phone shows every quota bar and opens T3 Code chats, and Claude agents no longer show "Allow Bash?" when they are not waiting on you.

### Added
- **Auto-redeem resets.** Turn on "Auto-redeem resets" in Settings › Resets. The weekly rule requires both a percentage left and a minimum number of hours (1-168) before the natural weekly reset. Toki redeems only when weekly quota is at or below the percentage **and** the natural weekly reset is more than that many hours away, so it does not spend a banked reset just before the quota refreshes. The hours setting starts at 12 for new and existing rules; change it in Settings. The weekly rule stays off until you enter a percentage. Separately, you can redeem a banked reset that expires within 1-60 minutes, even when the weekly rule does not match. Auto-redeem is off by default. Before spending, Toki checks the full rule again on live Claude or Codex data and stops if it no longer holds. The weekly rule redeems at most once per weekly window, and the expiry rule at most once per expiring reset; Toki remembers these guards across restarts. A failure before spending can retry on a later refresh. Toki schedules the expiry check for the exact trigger time. When both weekly fields are set, the weekly bar has a purple marker at the percentage threshold. Its tooltip explains the percentage and hours conditions.
- **Model weekly limits show as bars on the Claude card.** When Anthropic reports a weekly limit for one model, such as Fable 5, the card shows it as a bar under the 5h and 7d bars, with the same pace marker and reset time. Before, it was only a line in the card's details.
- **The phone shows every quota bar the Mac card shows.** In Remote Control, each Claude and Codex account now has its 5h, 7d and model bars (such as Fable), with the pace marker, the pace text, the reset time and the auto-reset marker. A phone page from an older Toki still shows one bar per account.
- **Open a T3 Code chat from the phone.** You can follow a T3 Code agent on the phone, but you cannot reply from Toki, because it has no terminal. Its read-only view now has **Open on Mac**, which opens the chat in T3 Code on your Mac. If your phone is signed in to T3 Code on the same system (Android or iOS), it also has **Open in T3 Code**, which opens the chat in the T3 app on the phone.

### Fixed
- **Claude agents no longer ask for permission they do not need.** Claude Code 2.1.306 and later repeat each tool call in the session file after the call has finished. Toki read the copy as a new call that was still waiting, so idle agents showed "Allow Bash?" with a red dot. Toki now skips these copies.
- **A Codex redeem spends the reset that expires first.** Toki let Codex choose which banked reset to spend, so a reset that was about to expire could stay unused and expire. Toki now names the reset that expires first, as the Codex app does.
- **A click on a T3 Code agent opens its chat in T3 Code.** Toki did not know T3 Code, so the click brought iTerm to the front. Toki now opens the thread in T3 Code. If it cannot find the thread, it brings T3 Code to the front.
- **T3 Code agents show the chat title from T3 Code, and their own usage.** Toki showed the title Claude wrote into its transcript, which is often an old or different one, such as "Sentry issue 7804915414" for the T3 chat "Investigate Production Sentry Error". Toki now reads the title from T3 Code. Also, T3 Code starts Claude with `--session-id=<id>`, and Toki read only `--session-id <id>`. Toki then guessed the session from the project folder, so a T3 thread could show the title or usage of another agent in the same folder.
- **Agents in bypass-permissions mode never show a permission alert.** Tools in that mode run without a prompt, the same as auto mode. T3 Code starts its Claude threads in this mode, so a long-running command there showed "Allow Bash?" too. Questions and plan approvals still show.

## 3.3.8 - 2026-10-05

One Line: Resets can no longer be lost to a slow confirmation, and provider cards follow what you actually use.

### Fixed
- **A Codex reset can no longer be spent without Toki noticing.** Toki gave Codex about 10 seconds to confirm a redeem, then stopped the request and reported a failure. A slow confirmation could still spend the reset on OpenAI's side. Toki now waits up to 45 seconds, and if it gets no answer it retries once with the same request key. Codex then reports the first attempt's result instead of spending a second reset.
- **Toki checks that a Codex reset is available before redeeming.** It reads the live reset count from Codex first and stops if none is left, instead of relying on the card's last refresh.
- **Redeeming a reset now updates the card.** If Toki was already refreshing when a reset was redeemed (opening the popover starts a refresh), the follow-up read was dropped or given up on after 10 seconds. The card then kept the old limit and the reset badge, although the reset was already spent. The read now always runs as soon as the current refresh ends, for Claude and Codex. It also runs after a failed redeem, because a request that fails on the Mac can still spend the reset on the server.
- **The Claude reset badge only shows for a reset that can be redeemed.** Anthropic accepts a claim only on the grant it names as next. When it named no grant, or a grant that was not usable, Toki still showed the badge and sent a claim that Anthropic could only refuse.
- **The Remote Control app no longer says a reset was redeemed before it was.** The phone showed "Reset redeemed" as soon as it passed the request to the Mac. It now says the reset was sent, and the usage panel shows the result.
- **Provider cards are ordered by what you actually used last.** Codex never had a last-used time, and Claude only had one while a `claude` process was running. Any provider with an old timestamp, such as fx or OpenCode, sorted above them. Claude and Codex now read their last activity from local session files, and activity older than 7 days no longer affects the order.
- **A background `opencode serve` or `opencode web` process no longer counts as an active OpenCode agent.** It kept OpenCode marked active and pushed it up the list.
- **Switching update channels no longer fails because of an unrelated Homebrew tap.** Toki refreshes Homebrew before switching between the `toki` and `toki-beta` casks, and `brew update` fails if any tap on the Mac is broken, for example one whose GitHub repo was deleted. That failure now only gets logged, and the switch continues with Homebrew's auto-update turned off, so the download and the install still use the same version.

### Added
- **Report a bug** in Settings. Toki saves a debug report with the last 30 days of logs, then offers to email it to toki@aashutosh.dev or open a GitHub issue. The report leaves out credentials, prompts, file paths and account settings.
- **The update banner says why to update.** It shows the release's one-line summary instead of a generic "Install the latest GitHub release". Its What's New and Update buttons are also slightly taller and easier to hit.
- **Every failed API request is now written to the local log** (`~/.toki/logs`), along with rate-limited, offline and signed-out usage reads. Logs and saved reports older than 30 days are deleted automatically.

## 3.3.7 - 2026-09-23

### Added
- **Claude banked resets support.** A banked rate-limit reset for Claude subscription users now shows as a badge on the collapsed Claude Code card, and the badge is itself the redeem control. The badge only appears for a reset Anthropic would actually honour, shows the count when more than one is banked, and carries the grant's expiry so you can decide whether to spend it now or wait.
- **Redeem a reset from the Remote Control app.** An account holding a banked reset now shows a redeem button in the companion app's usage panel, with the same confirmation step the Mac card uses. Works for Codex resets too.

## 3.3.6 - 2026-09-17

### Added
- **Menu bar quota windows can be configured separately.** You can now set the quota window (Auto, 5h, or 7d) specifically for the menu bar display, decoupling it from the quota rail and overview.

## 3.3.5 - 2026-09-15

### Fixed
- **The 3.3.4 interface is back to its old size.** The visual overhaul in 3.3.4 grew text and spacing throughout the native app, which left the popover feeling loose and pushed content out of view. The 3.3.3 layout, typography, settings controls, and widgets are restored, while everything 3.3.4 added to quota itself is kept: the per-provider Auto / 5h / 7d preference shared by the menu bar, quota rail, and quota overview, along with the interval labels and a short note explaining what Auto picks.
- **Quota bars read more clearly and stop shifting.** Each window gets its own thin bar with a pace marker and a short utilization hint, and the space for the reset countdown is now reserved, so a row no longer jumps as timing data arrives. Bar color and percentage text now change at the same points - neutral above 75% remaining, amber from 43% to 75%, and red at 42% or below - in both light and dark appearance.

## 3.3.4 - 2026-09-15

### Added
- **One quota window preference per provider.** Accounts can now be set to **Auto**, **5h**, or **7d**, and that single choice drives the menu bar, the quota rail, and the quota overview together, so the number in the menu bar and the number in the popover are always the same window. Auto shows whichever limit has the least left, preferring the weekly window when the two are level. If a provider stops reporting the window you picked, the display falls back to one it does report instead of going blank, and every compact display now labels the interval it is actually showing.
- **Quota pacing and reset detail.** Each limit gets its own bar with a readable percentage and an hour-and-minute countdown to its reset, plus a pace marker showing whether you are ahead of or behind an even burn for the window. Compact account rows can trigger a reset directly.

### Changed
- **Settings, editors, and pairing now live inside the popover.** Navigation, scroll positions, account expansion, and in-progress editor drafts survive the popover closing, and unsaved edits are protected when quitting. The Accounts, Agents, Analytics, and Events pages were reworked for clearer agent identity and attention grouping, selectable daily activity and spend with separate currencies, and event filtering with date grouping and expandable detail. Remote Control setup separates required access from optional integrations and reads better on a phone.

### Fixed
- **Quota colors now match across light and dark appearance.**

## 3.3.3 - 2026-09-12

### Added
- **Branch and Worktree Context:** The companion server now resolves the Git branch and root worktree directory for each agent session. This context is now displayed alongside the workspace path in both the Remote Control webapp and the native macOS session cards.

### Fixed
- **Local provider tokens missing in Spend rows:** The Spend Analytics panel now properly shows the all-time tokens processed for local providers (e.g., OpenCode, Pi, fx, Sarvam Code) even when no API cost is accrued.
- **Button click hit areas:** Expanded the clickable area for header buttons in the native app (Refresh, Show/Hide, Settings, etc.) to fully cover their background padded area, not just the small 13x13 center icon.

## 3.3.2 - 2026-09-09

### Fixed

- **A Homebrew update that brew said it had already done.** For the first day of a release, clicking Update on a cask install could come back with "brew finished but Toki wasn't updated", and running `brew upgrade --cask toki` by hand answered "the latest version is already installed" while the app stayed on the old version. Homebrew only refreshes a third-party tap every 24 hours when the cask is named on its own, and every five minutes when it is named with its tap — so brew was answering truthfully about a copy of the tap taken before the release existed, and saying so as a warning with a successful exit status. Toki names the tap on every command that has to resolve a version now, refreshes the tap before a channel switch caches anything so the download it relies on cannot be for a version the install then skips past, refreshes brew and retries once if an upgrade reports nothing to do, and if it still cannot deliver, it says which version is still installed, repeats brew's own last line, and points at `brew update && brew reinstall --cask ...` rather than the upgrade that just no-opped.

## 3.3.1 - 2026-09-09

### Fixed

- **A first run can get past the permissions checklist.** The checklist lists every permission Toki will ever ask for, and on a shorter screen that ran past the bottom of the panel and took the button that dismisses it with it, leaving a fresh install with no way forward. Skipping moved up beside the heading where it cannot be pushed off, and the rows scroll.
- **The agent picker no longer runs off under the keys.** Remote Control's list was a flat 60% of the viewport, but the key pad and composer are painted over the header, so on a phone the foot of the list sat behind the key pad: the last row was cut in half, and scrolling only moved another row into the same covered strip. The list is measured against the room actually left above the footer now, re-measured whenever the composer grows or the screen turns, and it opens with the current agent already in view.

## 3.3.0 - 2026-09-09

### Added

- **An outage indicator on the provider cards.** A coloured dot on the account logo when a provider's own status page reports an outage or degraded service, and a line in the opened card naming what is down, with a link to the page. Claude, Codex, Copilot, and Cursor are covered.
- **Zed's agent panel is a tracked provider.** Toki finds both kinds of session Zed runs: the ACP agent servers it launches as real processes, and its built-in agent, which leaves no process at all. Titles, project folder and last activity come from Zed's own thread store, across every installed release channel, and clicking a row raises Zed. Zed sessions are watch-only in Remote Control, because they talk to the editor over a pipe rather than a terminal.

### Fixed

- **Switching update channels works again.** Homebrew now refuses to load a cask from a third-party tap until that exact cask is trusted, and trust is per cask: installing `toki` never trusted `toki-beta`, so every switch failed with "nothing changed". Toki trusts the one cask it is moving to before switching, and a switch that fails anyway now carries the reason brew gave.
- **The Switch button stays inside the account card.** An account with a switch target and more than one quota window had a header row wider than the panel, so the button was sliced off at the right edge. Switch is an icon button carrying its name in the tooltip now, the shape the action already has elsewhere, and what little the row still has to give comes off the account name rather than the button.
- **Toki notices when Sarvam Code is waiting on an answer.** The app read pending questions for Claude and OpenCode only, so a Sarvam agent parked on a question looked busy rather than blocked in the agents list. It reads Sarvam's own session now, the same `request_user_input` call the companion app already understood.
- **A Zed thread started after Toki is running now shows up.** Zed commits its threads through a write-ahead log, which leaves the database file Toki keyed its cache on untouched, so the first read of the app's life was served forever: a thread opened later never appeared, and one that was live at launch went stale and dropped off. A failed read is no longer remembered as "no threads" either.
- **Sarvam Code's questions reach your phone as questions.** When Sarvam Code pauses to ask you something, the companion app showed an approval alert carrying raw JSON, whose Approve button blindly submitted whichever option the cursor sat on. The card now renders each question with its tappable options and answers with the option numbers Sarvam's own picker expects.
- **`brew` stops warning about Toki's casks on every command.** Both casks used `postflight`, which Homebrew now reports as deprecated on every command that touches them. They use the declarative `postflight_steps` instead.
- **A cask fix now reaches the tap people install from.** The release only ever rewrote `version` and `sha256` there, so a fix anywhere else in a cask stayed behind in this repo. The cask body is copied from here on each release now, then stamped.

## 3.2.0 - 2026-09-03

### Added

- **Per-model weekly limits show as their own quota.** A model with its own weekly allowance, like Fable 5, is metered separately from the shared week, so spending one leaves the other untouched. Toki now reports each of them beside the 5h and 7d windows instead of showing only the shared pair.
- **Answer agents running in Ghostty from your phone.** Replies, picker keys and terminal mirroring now route to a bare Ghostty session by its exact tty, so an agent started there is as reachable as one in tmux, iTerm or Terminal. Cursor and VS Code integrated terminals stay writable through the same path.
- **A roomier reply box in the companion app.** The field now spans the full width with the tools under it, rather than being squeezed between them, and Send is a labelled button instead of an unlabelled arrow. An avatar and placeholder name the agent you are replying to, and the box expands for a longer message.
- **A beta channel you can install from Homebrew.** `brew install --cask toki-beta` tracks pre-release builds, and a stable release bumps it too, so `brew upgrade` carries testers onto the graduated build. Switching channels in Settings moves a Homebrew install onto the matching cask for you, and swapping the cask with brew yourself moves the channel to match — either way the two stay in agreement.
- **A quota rail down the screen edge.** Opt-in from Settings: a ring per provider tucked under the menu bar, showing what is left at a glance, with a card on hover carrying every quota window the provider reports and when each one resets. It anchors to the screen rather than the notch, so it runs on external displays and Macs without one, and it steps aside in full screen.

### Changed

- **Interactive controls now use native adaptive Liquid Glass.** Header and Settings utility actions use equal-sized interactive glass surfaces, while banked Codex resets use compact regular glass with a system accent tint and adaptive contrast instead of a fixed translucent blue badge. Reset credits keep their full count label below the quota, and quota-based cards reserve the same compact action row so their heights stay consistent while providers without quotas remain compact. The controls follow macOS' Liquid Glass appearance preference and accessibility display settings automatically.

### Fixed

- **A Homebrew install no longer gets downgraded by its own updater.** Installing an update replaced the app underneath brew, leaving brew's records pointing at a version that was no longer there — so the next `brew upgrade` quietly put the older build back. Toki now hands the install to `brew upgrade` when a cask owns the app, so both sides agree on what is installed.
- **Universal release packages build a real Intel slice.** The packaging script now asks SwiftPM to plan the x86_64 build at the architecture level, instead of compiling arm64 objects and handing them to an Intel linker.
- **Local app bundles carry a real changelog resource.** The build script now follows the source symlink, so What's New survives moving the app away from the working tree and strict signature verification no longer encounters a dangling file.

### Thanks

[@thepushkarp](https://github.com/thepushkarp) contributed the Liquid Glass controls and account card alignment, Ghostty remote sessions, the Homebrew beta channel, and the fixes for the universal Intel slice and the updater fighting brew.

## 3.1.0 - 2026-08-29

### Added

- **Pin exactly which providers the menu bar shows.** Any connected provider, in the order you pin them, replacing the modes hardcoded to Claude and Codex.
- **Logo only mode, for a menu bar that is already full.** Just the Toki mark, roughly a quarter the width, with every number still one click away.
- **A size setting for the menu bar readout.** Stacked is the new default: two providers on two half-height rows, roughly half the width. Comfortable is the old layout, Compact sits between them.
- **The menu bar says when a pin will not fit.** Comfortable and Compact draw three providers, Stacked draws two, and anything past the limit is named rather than quietly dropped.
- **Banked Codex resets show when they expire.** The expiry sits beside the count, so you can tell whether to redeem one now or wait for the quota to reset on its own.
- **A beta build says which beta it is.** A badge beside the version names the prerelease, so a bug report can say which build it came from.

### Changed

- **Recent and weekly quotas share one compact account-card view.** Claude Code and Codex show every applicable window side by side, with reset countdowns where provided.
- **The menu bar mode list is current again.** Claude + Codex only duplicated Smart and Accounts drew an anonymous dot and a count; both are gone, and existing settings carry over.
- **Settings are grouped into named sections.** Remote Control and Permissions lead with headers of their own, and the panel's display toggles move into a new Layout section.
- **Remote Control wears a joystick.** The antenna glyph is now an arcade stick, everywhere the feature appears.
- **Toki sits further right in the menu bar.** It now takes the right-hand end of the third-party area, next to the system icons, and stays wherever you drag it instead of moving between launches.
- **Release notes are one line per change.** The release page carries each entry's headline; the full text stays here and in What's New.

### Fixed

- **Toki actually asks macOS about notifications now.** The check reported granted unconditionally, so "Send a test" claimed success whether or not anything ever arrived.
- **The permissions list notices a granted Accessibility tick.** macOS only hands new trust to an app when it starts, so the row offers a restart instead of reading "Allow" forever.
- **What's New renders its markdown.** Asterisks, backticks, and link brackets were showing as literal text.
- **What's New and Quit Toki respond to the pointer.** They were system menu items, the only controls in the panel without hover treatment.
- **Separators inside a settings card line up with the ones between cards.** They were inset differently and visibly overhung.
- **The permissions card stops repeating its own name.** Its collapsed row leads with how many permissions are granted.

### Thanks

[@thepushkarp](https://github.com/thepushkarp) contributed the compact recent-and-weekly quota windows on the account cards.

## 3.0.0 - 2026-08-27

### Added

- **Sarvam Code joins usage tracking.** Toki auto-detects the CLI and reads token activity from its local session history without loading transcript content. Its card, active-agent list, spend view, heatmap, and widgets use the official Sarvam mark; cost fields preserve their reported currency, fall back to USD when unspecified, and show `$0.00` when Sarvam has not logged a cost.
- **Sarvam Code sessions in Remote Control.** A running `sarvam-code` CLI now shows up on your phone like Claude, Codex, and OpenCode do: its transcript streams live, permission prompts surface as attention alerts, the model badge reads the session's current model, and the Model button opens its `/model` picker. Sarvam Code shares Codex's session format, so its sessions resolve from `~/.sarvam/sessions` (honoring `SARVAM_HOME`) through the same reader.
- **Token counts sit beside the money in the spend view.** Every Today, Week, Month, and All Time block in Analytics now shows the tokens behind the figure, and each cost-tracked card carries today's count next to its spend, so a quiet bill reads as either a quiet day or a cheaper model rather than being ambiguous.
- **Change an agent's model from your phone.** The companion app's composer has a Model button that opens the running CLI's own model picker (`/model`, or `/models` for OpenCode) and mirrors it live on your phone, so you choose with the same arrow, Tab, and Enter controls you already answer prompts with. It works for Claude, Codex, OpenCode, fx, and Antigravity, wherever Toki can read the terminal (tmux, iTerm, or Terminal).
- **Each agent shows the model it is running.** A small badge next to every agent's name in the companion app reads the current model from the provider's own session (best-effort for Antigravity), so you can tell at a glance what each one is on.
- **Slash commands from the companion open the CLI's own view.** Sending `/usage`, `/help`, or any slash command from the composer now mirrors the screen it draws and lets you drive it with the key footer, the same way the Model button does, instead of sending it as a plain reply that leaves the phone waiting on an answer that never comes. A message that reads as a file path with a directory in it, like `/Users/me/notes.txt`, is still sent as text.
- **Mirror any agent's terminal from your phone.** A new Screen button on the composer opens a live mirror of whatever the agent's terminal is showing, for every app Toki can read (tmux, iTerm, Terminal), without sending a command first. Whatever picker or prompt is on screen, you watch it and drive it with the arrow, Tab, Enter, and Esc footer, so the mirror is no longer limited to the model picker and slash commands.

### Fixed

- **Antigravity clarifying questions are answerable from your phone, options and all.** When an Antigravity (`agy`) session asks a question (`ask_question`), the phone shows every question with its options, single- or multi-select, instead of a blank panel; before, its attention parser only recognized approval-gated commands, so a pending question left the agent stuck. You make your picks and hit Submit, and Toki drives Antigravity's own picker with the exact keystrokes it expects (a single-select number selects and advances, a multi-select toggles and Enter submits), so multi-question and multi-select prompts answer correctly.
- **Antigravity permission prompts reach Remote Control.** A pending approval in an Antigravity (`agy`) session now surfaces on your phone the way Claude, Codex, and OpenCode prompts already do. Its attention was being read through OpenCode's path, which expects a session id rather than a transcript, so the prompt never appeared.
- **The mirrored picker shows its colors, so OpenCode's model list is usable.** The companion mirrors a CLI's own picker by capturing its terminal, but it was dropping color, and OpenCode marks the selected row only with a highlight color, not a text cursor, so the phone showed a list with no visible selection to move. The mirror now keeps and renders terminal color, so the highlighted row reads clearly (as do OpenCode's two-step model and variant dialogs); Claude and Codex pickers, which already drew a text cursor, just gain their real colors.
- **Codex approval prompts show the real command.** A pending Codex approval on your phone now reads the actual command text, including unified-exec calls that carry it in `input` rather than `arguments`, instead of a blank summary. A running `wait` poll is also no longer mistaken for a pending approval, so the prompt only appears when Codex genuinely needs an answer.
- **Codex signs in through its own credential store.** A Codex account backed by the macOS Keychain (`cli_auth_credentials_store` set to `keyring` or `auto`) is now detected and refreshed without an `~/.codex/auth.json` on disk. Toki lets the Codex app-server resolve whichever store is configured instead of preflighting the auth file, so a valid Keychain-only login is no longer rejected, and the access token stays inside Codex. File-backed profiles still work through `codexAuthPath`/`CODEX_HOME`.
- **Auto-detected providers can be renamed.** Pi, OpenCode, fx, Sarvam Code, Cursor, and Antigravity are detected rather than configured, so there was no saved entry for a new name to land in and the card quietly reverted whatever you typed. The first rename now writes that entry, keeping the account's existing history and usage.
- **The provider you are using ranks above the ones you are not.** Cost-tracked providers have no quota percentage to sort by, so they fell back to the fixed order Toki detects them in, and a running Sarvam Code sat below an idle Pi no matter what you did. A live session now breaks that tie, without letting it outrank quota headroom or lift an errored card up the list.
- **OpenCode's token count no longer reads far too low.** It counted only input and output while Pi and fx also include cache reads and writes, and all three add into the same total, so OpenCode came in roughly 28x under: 9.6M tokens against 275.2M actual on a real database. Databases predating the cache columns still aggregate instead of blanking the panel.
- **Token totals follow the currency each provider bills in.** They were pinned to the USD row, so an install billing in something else (Sarvam Code in INR, say) grew a phantom USD row reading `$0.00` for every period beside the real one. Each provider's tokens now land on its own currency row, and the four blocks in a row keep a matching height when only some periods have usage.
- **Session Costs stays inside its panel.** The donut's legend wrapped onto several lines once eight or more sessions were running and overlapped both the chart and the list under it. That list already names every session with its logo, cost, and token count, so the legend is gone and the list scrolls within a fixed height rather than pushing the spend blocks and quota chart out of view. Sessions are ordered costliest first.

### Thanks

[@thepushkarp](https://github.com/thepushkarp) contributed Sarvam Code usage tracking and the Codex Keychain sign-in fix.

## 2.7.0 - 2026-08-20

### Added

- **Antigravity and fx join the roster.** Toki detects Google's Antigravity (`agy`) and Vercel's `fx`, each as a card on the main page and a live row in the Agents tab while a session runs. Antigravity has no usage API, so its card reads "No usage API available" like Cursor and Grok; fx gets a real usage card with today, this-week, and this-month token spend read from its local ledger, plus the AI Gateway credit balance.
- **Antigravity and fx agent rows show the conversation's name.** Both resolve the session title and last activity from each tool's local index (fx's session index, Antigravity's live history log), so their rows read the chat title rather than the folder and sort by recency alongside every other agent.
- **Cards sort by recent activity.** The account cards now order by the most recent activity of their sessions, so whatever you touched last floats to the top.
- **No-usage-API cards open to their sessions.** Providers with no usage API (Grok, Cursor when signed out, and the like) read "No usage API" collapsed and expand straight to their linked sessions, skipping the empty Usage tab. The expanded usage headline is also toned down to match the rest of its row.
- **The companion's typing indicator counts up.** While an agent works on your reply, the typing dots now show elapsed time, so a long task reads differently from a stalled one.
- **The companion's usage list skips no-usage-API accounts.** Providers with nothing to report (Grok, Cursor when signed out, and the like) no longer clutter the phone's usage dropdown.
- **The companion composer follows ChatGPT/Claude.** Attach and send now live inside one rounded input that grows upward as you type, over a glass footer, instead of buttons flanking a boxed field.
- **The menu bar shows when Remote Control is on.** A small broadcast glyph sits in the status item while the companion server is accepting connections, and clears when you stop it.
- **The pairing code counts down to its rotation.** The verification code on the connect sheet now shows a live shrinking bar and seconds until it rotates, like an authenticator app, instead of a static "rotates every 2 minutes" note.
- **The companion app sees Antigravity and fx sessions.** Both now surface on the phone with their own logos and their conversation transcripts (fx's session events, Antigravity's brain log), and their terminals accept typed replies and keypresses like Claude, Codex, and OpenCode sessions do.
- **Cursor is detected from its desktop app, not just the CLI.** The Cursor card now appears when Cursor.app is installed, so desktop-only users see it without the `cursor-agent` CLI on their PATH.
- **Cursor shows real usage with a spend ring.** When you are signed into Cursor, the card reads your usage from cursor.com: spend this cycle against your plan's limit as a health ring, plus token counts and the cycle reset, alongside your plan tier. Since the desktop agent has no separate process, the card also reads local AI-edit and chat activity to show Active and sort by recency, and falls back to that when signed out.
- **Permissions are a checklist, not a series of surprises.** Every macOS permission Toki needs is one list, in onboarding and permanently under **Settings › Permissions**, each explained and read with a check that never prompts. Nothing is requested until you press its button.
- **Allow all.** First run can request every permission at once, one dialog at a time with Accessibility last; refusing one only disables what it was for. The list includes starting Toki at login, and a refused permission offers System Settings instead of an **Allow** button macOS would ignore.
- **Quota on your phone.** The companion app shows the account with least left, expanding to the full list on tap, from the same reading the Mac renders; a reading the Mac stopped refreshing says so.
- **Tool calls in the companion app show progress.** Calls appear in flight, then succeeded or failed, with how long they took and a line saying what the call is doing. Output stays on the Mac.
- **Tappable links in the companion app.** Every message linkifies bare URLs (agent replies, approval prompts, your messages, tool targets); only `http`/`https` are linked, a URL inside code is left as text, and trailing punctuation stays out of the link.
- **Multi-question, multi-select prompts.** The phone now answers OpenCode's `question` tool and Claude's AskUserQuestion, showing each question with its options and turning your picks into the exact keypresses the picker needs. Before, a multi-select was mistaken for a plain approval and could not be answered at all.
- **Send an image from your phone.** A reply can carry a picture from your library, camera, or clipboard; Toki saves it on your Mac and references its path so an image-reading agent picks it up. Image files only, and to your Mac only.
- **The browser tab names the Mac and the chat** (`<Mac name> - <chat title>`), so tabs across Macs and conversations are distinguishable from the tab strip alone. It follows the privacy toggle.
- **Leaving a paired session asks first**, so the companion app's Home button no longer drops pairing on an accidental tap. The connect screen's Home, with no session to lose, still goes straight back.

### Changed

- A fresh install no longer raises the Keychain dialog just from opening the menu; reading Claude Code's sign-in now waits for the checklist's Keychain row. A file-based sign-in is still found either way.
- Toki turns on Tailscale HTTPS itself, running `tailscale serve` once per start rather than reporting it as off and waiting for a click. A handler already serving :443 is left alone.

### Fixed

- The companion app keeps its session when you close the browser; it now lasts as long as the Mac says, and a 403 no longer ends a session by itself.
- `tailscale serve` detection now distinguishes `localhost`, IPv6, and shared serves from genuinely not serving, and an unreadable status from an empty one.
- Auto-serve no longer gates on the Mac's `.ts.net` name, so it runs on Macs whose Tailscale ships no usable CLI, takes the name from serve's own config, and says when it declines.
- The permissions checklist reports what it actually checked: Automation behind a closed terminal, Keychain, and test notifications no longer claim a success macOS never confirmed, and each offers a retry.
- Codex quota works with only the Codex app installed, falling back to the `codex` CLI inside `Codex.app` when none is on `PATH`. A `PATH` install still wins, and a broken one is named instead of quietly skipped.
- An agent's transcript and name follow the live conversation across `/clear`, chat switches, and rollovers; sessions are now assigned per project folder so no two agents share a file.
- The companion server stops trusting a snapshot forever: past 90 seconds it treats the pipe as quiet and discovers agents itself.
- The Enable-HTTPS button appears for a hand-typed host too, not only when `tailscale status` yields a DNS name, and hands over the command to run where no `tailscale` exists.
- A `tailscale serve` refusal names its fix (not the tailnet operator, no HTTPS certificates, signed out) with a copy button instead of raw stderr.
- Enabling HTTPS shares the timeout and force-kill handling of every other `tailscale` call, and each Claude agent's session is resolved once per scan instead of four times.

## 2.6.1 - 2026-08-08

### Fixed

- **A Claude Code account no longer reads "Not connected" just because Claude Code has not run for a while.** Toki sent whatever access token was sitting in the Keychain without ever looking at the `expiresAt` beside it. Claude Code renews that token lazily, when it next runs, so overnight the stored token goes stale and every Toki refresh replayed it and collected an HTTP 401. Toki now checks the expiry first and skips the request entirely when the token is past it, showing "Signed out" with what to do about it rather than a raw `authentication_error` payload.
- **Toki recovers on its own the moment the token is renewed.** An expired token records no API call, so the usual refresh interval never gates the retry: the next tick, or opening Toki, re-reads the Keychain and picks up a token Claude Code has just renewed. That re-read is local and costs nothing until the sign-in is usable again.
- A stored `claude-swap` account that is not the active one says so plainly. Nothing renews the copy Toki reads for an inactive account, so it expires within hours of being stored and stays that way; the card now points at `claude-swap` instead of reporting a failure with no remedy.
- Repeatedly replaying a dead token no longer gets the usage endpoint to rate-limit the account, which used to hide the real state behind a stale reading once the 401s turned into 429s.
- An error whose request ID happens to contain "429" is no longer misread as a rate limit. The check matched that substring anywhere in the response body, so an unrelated failure could be quietly papered over with the previous snapshot instead of surfaced.

## 2.6.0 - 2026-08-08

### Security

- **The Remote Control host setting now decides who can reach the server, not just what the Connect link says.** The companion server listened on every network interface regardless of the host you picked, so choosing **Localhost** or **Tailscale** still left its port open to whatever Wi-Fi the Mac had joined; only the link token stood in the way. Each host mode now carries an access policy the server enforces on every connection: **Localhost** and **Cloudflare Tunnel** answer this Mac only, **Tailscale** answers your tailnet, **Local network** answers your LAN and tailnet. Changing the host restarts the server so a narrowed setting takes effect immediately, which also ends any paired sessions.
- The companion server answers only to the addresses Toki hands out, so a hostname someone else controls cannot be pointed at your Mac and treated as same-origin by a browser. A **Custom** host is trusted once you name it.
- Replies and pairing attempts are rejected unless they come from the companion app itself or a non-browser client, closing the cross-origin POST that CORS preflight does not cover.
- Session tokens travel in an `Authorization` header instead of the URL, keeping them out of your phone's history and out of the request logs of anything between the phone and the Mac (Cloudflare's, on the tunnel path). The companion app also clears the token from the address bar once it has been stored.
- **A proxy cannot smuggle the public internet past the host setting.** `tailscale serve` relays from this Mac, so its requests arrive looking local. Tailscale **Funnel**, or any other reverse proxy pointed at the port, looks identical. Toki now applies the host setting to the address the proxy says it is relaying for, so a public request is refused under **Tailscale** or **Localhost** instead of admitted for having arrived over loopback. **Cloudflare Tunnel** is the one exception, because relaying the internet to your Mac is what that option is for. Only a proxy on this Mac is believed; a direct caller cannot claim an address with a header.
- A single reply is capped well below the request-body limit, so one call can no longer push a quarter-megabyte of keystrokes into a terminal. Sessions and the failed-pairing table are capped too, and a malformed `pid` or `offset` no longer drops the connection mid-poll.

### Added

- **Paired devices, with per-device revoke.** Settings now lists every phone currently holding a Remote Control session, showing the name its browser reports, the random ID Toki assigned it at pairing, where it connected from, and when it was last seen. **Revoke** ends that one session immediately and leaves your other devices alone; previously the only way to cut off a device was stopping the server on all of them. The list travels over Toki's private pipe to its server, never over HTTP, so a paired phone cannot enumerate your other devices or revoke them. Where a request came through `tailscale serve` or `cloudflared` the address reads "via proxy" rather than claiming an address Toki cannot actually know.
- A guide covering Remote Control setup, the three gates a phone passes to connect, what each host option exposes, and the gotchas worth knowing. An info button beside the Remote Control heading in Settings opens it.

### Changed

- **Toki now recommends the options with no third party in them.** Serving the companion app from your own Mac ("Same as host") is the recommended App choice rather than the hosted `rc.toki.aashutosh.dev` interface, which is now labelled "Toki RC (hosted)". The hosted page never receives your agent data, but it is still code loaded from a web server and handed your connection token, and serving it from your Mac removes that exposure instead of mitigating it.
- **Cloudflare Tunnel is presented as the last resort it is.** It is labelled "public", offered last in the Host list instead of first, and Toki warns while it is selected. A quick tunnel puts your Mac behind an address anyone on the internet can reach; Tailscale keeps it off the public internet entirely and is recommended everywhere the choice comes up.

### Fixed

- The Remote Control server no longer stalls on startup behind a reverse DNS lookup. Python's HTTP server resolves the address it just bound before serving anything, which on a network whose DNS does not answer (a captive portal, a hotel) left Toki with a server that had launched and gone quiet, showing no Connect link and no error. Nothing used the resolved name.
- Changing the Remote Control host while the server is running restarts it reliably. The replacement used to race the outgoing process for the port and could exit immediately, leaving Remote Control off. The custom host field is now fixed while the server runs, matching the session lifetime, since the running server is told which host to answer to when it launches.
- A multi-line reply sent from the companion app reaches agents running in iTerm2 and Terminal. The newline broke the AppleScript that delivers it, so the message was silently lost; agents in tmux were unaffected.

## 2.5.4 - 2026-08-07

### Added

- **Remote Control (#64): follow and reply to your agents from your phone.** Toki can run a local Remote Control server and pair a browser over Tailscale (recommended), your local network, or this Mac, using a six-digit code that rotates every two minutes and a scoped session you can limit from 1 hour up to 2 days. The web app lists the same active agents as the menu bar, streams their transcripts with GitHub-style Markdown tables, and lets you reply, send terminal keys, and approve or reject prompts; non-terminal sessions such as Codex desktop are clearly read-only. It installs as a phone app (PWA) with an offline-capable shell and Add to Home Screen, and you can start a session by scanning the Connect QR or entering a host and token by hand. Agent data stays between your browser and your Mac; the hosted interface only serves the UI. A teal status icon in the header opens the Remote Control settings while the server is running.
- **Connect from anywhere over Tailscale.** An info button beside the Host picker walks through the one-time setup (MagicDNS, HTTPS certificates, and `tailscale serve`), with the links and a copyable command you need. A live reachability indicator tells you whether your phone can actually reach this Mac, or that `tailscale serve` still needs to start, instead of handing you a QR that silently fails. An "Enable HTTPS access" button starts `tailscale serve` for you and re-checks reachability, warning you first if Tailscale already serves another app on 443. When your Tailscale name can't be read automatically you can type it in, so the Connect link and QR use your real `.ts.net` host; the name is remembered on this device.
- New **Cloudflare Tunnel** host option (when `cloudflared` is installed) gives you a public HTTPS address with no Tailscale, account, or DNS setup.
- The companion app can notify you when an agent needs your input or approval, with a one-tap prompt to turn alerts on. (Notifications fire while the app is open or backgrounded.)
- The companion app has an eye toggle in the header that masks agent names in the picker, handy for screen recordings.
- The companion app's agent picker now shows the folder each agent is working in, under its title, with your home folder written as `~`. Several agents often carry the same title (or none worth reading), and the folder is what tells them apart. The eye toggle masks the folder along with the name.
- A **Clear** button beside Send in the companion app sends `/clear` to the agent, so you can drop a finished conversation and free up its context from your phone. Clearing can't be undone and the button sits next to Send, so the first tap arms it and a second tap within five seconds does it.
- An Edit menu, so text fields across the app support the standard Cut, Copy, Paste, and Select All shortcuts. The menu-bar app previously shipped none, so Cmd+V did nothing.

### Changed

- Remote Control settings lead with a single **Reach** choice, "On my network" or "From anywhere", with the detailed host and app options tucked under Advanced.
- The companion app interface got a visual refresh built on a cohesive color system: layered surfaces with hairline borders, chat-style message bubbles, a brand-teal "private by design" note, a subtle background grain, and refined buttons, inputs, and code blocks for a cleaner, more legible read on the phone.
- The companion chat now feels immediate: your message appears the instant you send it (with a subtle typing indicator while the agent replies) instead of waiting for the next poll, and sending refreshes the transcript right away. Answering a question or approving a prompt dismisses it at once, and a message that fails to send can be resent with a tap.
- The companion app renders an agent's question and its choices more clearly, with a labeled header and numbered options.
- Debug mode (now seven taps on the version badge) mirrors the diagnostic log live in the in-app debug panel, so agent, usage, and Remote Control events are visible without exporting a report.
- The companion app's agent picker now lists every agent you can reply to before the read-only ones, which are grouped at the bottom under a single "Read-only" heading. A busy read-only session (Codex desktop and the like) used to sort to the top on recency and get selected by default, putting a session you can only watch in front of the one waiting on you.

### Fixed

- A Claude or Codex account that won't connect now tells you what to do about it. "No Claude Code OAuth access token found" named nothing you could act on and was truncated to "No Claude Code OAuth access token fo…" in the card, so the fix was guesswork; the message now says which places Toki looked, what it found in each, and that the sign-in it needs comes from running `/login` in Claude Code (installing the CLI alone doesn't produce one, and an API key or Bedrock/Vertex setup produces none at all). Codex does the same, naming the auth file path it couldn't find instead of just "Codex auth file not found". Credential values are never included, only the names of the fields that were present.
- Toki now finds a Claude Code sign-in that isn't where it usually lives. It reads the Keychain item under your username, under the macOS account name when those differ, and then under any account at all (for an item filed under a name Toki can't work out), before falling back to `.credentials.json` in `$CLAUDE_CONFIG_DIR`, `~/.claude`, `$XDG_CONFIG_HOME/claude`, and `~/.config/claude`. Those two variables are usually set in a shell profile that a Finder-launched app never sees, so Toki asks your login shell for them once and remembers the answer.
- The credential file Toki now searches for is checked before it is trusted, because what comes out of it is sent to Anthropic as your access token. Toki skips a candidate whose path isn't absolute or contains control characters, and refuses a file that is a symlink, isn't a regular file, is owned by another user, is writable by anyone but you, or is far too big to be a credentials file. One that is merely readable by others still works but is noted in the diagnostic log.
- An agent CLI installed through a version manager (nvm, fnm, volta, bun, pnpm, mise, asdf) is no longer missed. Toki runs these through a login shell, which reads `.zprofile` but not `.zshrc`, and that is where those tools put themselves on `PATH`; their bin directories are now searched too, so Codex stops reporting `command not found: codex` on a machine where your own shell runs it fine.
- Hardened the Remote Control companion server as defense in depth: its web app is now served with a strict Content-Security-Policy (plus `X-Content-Type-Options`, `Referrer-Policy`, and frame-denial headers), and request bodies are capped, so the surface that can inject terminal input stays locked down even if a rendering bug ever slipped through.
- Sending a message to a terminal agent no longer occasionally inserts a newline instead of submitting: the message text and the Enter that submits it are now delivered as separate keypresses, which agents like Claude Code need to treat the Enter as "send".
- Scanning Toki's Connect QR from inside the companion app works again. A scanned link is now saved before the reload that applies it, so it survives on an installed home-screen app, where a reload comes back at the app's start address and the freshly scanned link used to be lost; this also affected entering a host and token by hand. Separately, the scanner only accepted a code pointing at the exact page you were already on, so a direct Tailscale link (`https://<your-machine>.ts.net/?token=…`) scanned on the hosted Toki RC interface, or a Toki RC link scanned on the Mac's own page, was refused even though both name the same Mac. Either link now connects. A local-network link still can't be used from the hosted interface (an HTTPS page cannot call a plain-HTTP address), but it now says which address it couldn't reach instead of calling the code invalid.
- Remote Control now shows each agent's own transcript when several agents run in the same folder, instead of occasionally attributing one agent's conversation (and your reply) to another.
- The companion app no longer shows a stale conversation after an agent starts a new session. It tracked its place in a transcript by byte offset and only noticed a switch when the new transcript was shorter than that offset, so a session that overtook it between two polls left the old messages on screen and skipped the start of the new one. The server now names the transcript an offset belongs to, and the app starts over whenever that name changes.
- The installed companion app (Add to Home Screen) reopens to your saved connection instead of an "invalid link" screen after it has been closed.
- The companion app can no longer strand you on the verify screen. A link pointing at a Tailscale address your phone can't currently reach left the app asking for a six-digit code with no way back, and because the link is remembered on the device and repeated in the address bar, reloading or reopening the app only restored it. A home button is now always on screen (in the header once connected, on the connect screen otherwise) and starts you over on the landing page, where you can scan a fresh QR or type a different host.
- The companion app layout no longer drifts on iPad and other large screens: the shell is pinned to the viewport height with the transcript scrolling inside it, so the header and reply bar stay put while the composer no longer creeps up the page.
- Remote Control "From anywhere" now always shows the Connect QR when Tailscale is up, pointing the phone straight at this Mac's Tailscale address with the session token in the URL (`https://<your-machine>.ts.net/?token=…`). When the MagicDNS name can't be read it falls back to the tailnet IP so the QR and its verification code still work, and settings now explain why the name was unreadable (command not found, not signed in, or MagicDNS off) instead of failing over quietly. Detection also looks in more locations for the `tailscale` CLI and searches a real PATH, so the name is found on more setups.
- Remote Control settings no longer keep telling you MagicDNS is off after you've dealt with it. The "Turn on MagicDNS, or enter the host by hand" warning stayed on screen even once a valid `.ts.net` name had been typed into the box right below it, and Toki was already using that name for the Connect link; it now clears as soon as the name is usable. The warning was also the fallback for every way of failing to read a Tailscale name, so an unreadable or unexpected `tailscale status` was reported as "MagicDNS is off" whether or not it actually was. Each case now says what really happened, and the underlying reason is recorded in the diagnostic log.
- Tailscale lookups can no longer wedge the app: each `tailscale` command now times out (and the timeout or failure is logged), so a misbehaving Tailscale binary can't leave the popover stuck.
- Running Toki from source with `swift run` can now start the Remote Control server and serve its web UI; both the companion script and its assets are located whether they sit in a packaged app or SwiftPM's flattened resource bundle.
- The "Advanced" row in Remote Control settings now expands when you click anywhere on it, not only the disclosure triangle.

## 2.5.3 - 2026-07-28

### Changed

- On macOS 26, the usage and quota-rings widgets now render on the system's Liquid Glass material, bringing them in line with the app's redesigned popover. Older macOS keeps the existing look.

### Fixed

- The header controls (refresh, privacy, Settings, and More) now respond to a click anywhere on the button, not just on the icon. The glass square was larger than its tappable area, so clicks near the edges did nothing.
- On multiple displays, the popover now stays below the menu bar item that was clicked instead of rejecting the display change and falling back to stale coordinates from another screen.
- When Toki has Accessibility access, clicking an agent running in a VS Code integrated terminal now tries to raise the specific workspace window that hosts it, so on a multi-display setup you are more likely to land on the right window and screen. Without that permission it falls back to bringing VS Code forward as before.

## 2.5.2 - 2026-07-27

### Fixed

- The reset-credit badge (redeem a banked Codex reset) is clickable again on the collapsed account card. The card's tap-to-expand gesture was swallowing taps meant for the buttons inside it.

## 2.5.1 - 2026-07-27

### Added

- Cursor support (#33): auto-detected as a card when the `cursor-agent` CLI is installed, with live `cursor-agent` sessions appearing in the Active Agents panel (showing the conversation title and last-active time) and a proper Cursor logo.

### Changed

- The popover now follows macOS' native Liquid Glass hierarchy instead of applying glass to every card (#34). The system popover provides one continuous material, a compact glass header anchors app actions, navigation stays with the content below the insight, and account and quota data use borderless rows, dividers, and subtle interaction states. The same content-first treatment applies to widgets.
- What's New and Quit now live in a standard More menu, leaving refresh, privacy, and Settings as the persistent header actions.
- Settings section headings use the system's title-style capitalization rather than forced uppercase.

### Fixed

- The header now keeps its version/debug affordance, uses aligned glass squircle controls and a layered glass Toki mark, while quota rings stay pinned and loading states no longer shift nearby content.
- Quota rings now draw one ring per account instead of collapsing accounts that share a provider, so two Claude (or two Codex) accounts each get their own ring and side card. Each is given a distinct color (the account's label color, or a shaded provider color), and multiple accounts of a provider show their alias to tell them apart. The same fix applies to the quota-rings widget and the usage widget.
- The quota rings now scale to the available height so they read clearly next to the account cards.
- With multiple Claude Code accounts, a running session was shown on every Claude card. It is now attributed to the active account only (the one `claude-swap` has switched to), so inactive accounts no longer double-count it.
- Beta builds now carry their full release version (e.g. `2.5.1-beta.3`), so the in-app updater on the beta channel correctly offers the next beta and graduates to the stable release. Previously every build of a version reported the same base version, so betas never saw each other.

## 2.5.0 - 2026-07-26

### Added

- **Desktop widgets.** Two new widgets you can add from the macOS widget gallery, in small and medium sizes. One shows your account quota, how many agents are waiting on you, and a nudge to take a break once everything's used up; the other draws your remaining quota as colorful rings.
- **Quota rings in the app.** Provider-colored rings show how much of each provider you have left at a glance, with the provider name and percentage on hover. On by default — hide them with the button on the panel or the toggle in Settings.
- **"What's New" on the update banner.** When an update is ready, a button takes you straight to the release notes on GitHub before you install.
- **Hide the AI insight card.** A Settings toggle hides the insight card at the top of the panel; its prompt instructions now sit in the same card, only showing when the insight is on.

### Changed

- Toki keeps showing your last known usage when you lose internet, and refreshes on its own the moment you're back online. The refresh button now shows an offline icon instead of spinning for nothing.
- The header is simpler: the session-tracking button is gone, and Save buttons across the app use a floppy-disk icon.
- Settings is now a consistent set of cards: every row shares the same icon, title, and right-aligned control, so it reads as one tidy stack. The update channel is tinted apart as a developer setting, and "Check for updates" is its own card.

### Fixed

- Redeeming a Codex reset now updates your quota and clears the reset badge instantly, then confirms it with the server.
- Widgets no longer go blank in the gap between refreshes, and unsigned builds no longer trigger repeated macOS prompts asking to access other apps' data.

### Removed

- The `toki status`, `toki usage`, and `toki pi` terminal commands. Toki is a menu bar and widget app now.

## 2.4.4 - 2026-07-26

### Added

- Update channels. Settings > Updates now has a Stable/Beta picker: Beta offers GitHub pre-releases (tags like `v2.5.0-beta.1`) so upcoming builds can be tested before they ship, while Stable keeps ignoring them. Once the stable version is published, beta testers are offered it automatically and graduate back onto the production build.

### Fixed

- Update version comparison is now semver-aware. The old numeric string compare ranked `2.5.0-beta.1` above `2.5.0`, which would have kept re-offering a beta over its own final release.

## 2.4.3 - 2026-07-25

### Fixed

- Switching between tabs with different content heights could resize the entire popover and make AppKit re-anchor it at the left edge when the menu bar auto-hides. The popover now keeps a stable frame while it is open.

## 2.4.2 - 2026-07-25

### Added

- An eye button in the header masks account emails and org info across the cards, so you can share a screenshot or demo without leaking PII. It resets on relaunch.

### Changed

- Release builds now strip symbol tables from the binary before signing, cutting the shipped app bundle from 5.3MB to 2.3MB.

### Fixed

- Clicking an active agent running inside tmux did nothing. tmux runs panes under a detached server, so the walk up from the agent to its terminal dead-ended; Toki now hops through tmux to the attached client and focuses the terminal hosting it.
- Clicking an agent hosted in VS Code's integrated terminal did nothing: the walk resolved a "Code Helper" process whose activation policy is .prohibited. Toki now raises the real app instead, and picks the right one when VS Code and VS Code Insiders are both open.
- An agent's "in" token count showed only uncached input, reading as a few hundred tokens against a six-figure context. It now includes cache reads and writes, matching how the session cost is already computed.
- Agents in auto-accept mode showed a false "Allow Bash?" prompt: a tool running without asking looks the same on disk as one awaiting permission. Toki now reads the session's permission mode and only flags a prompt in a mode that would actually ask.
- Several agents in one project folder all showed the same title and token usage, because Toki could only find the folder's newest session. Each agent now prefers the session file created closest to when it launched, and any titles that still match get a terminal-tty marker so the rows stay distinct.
- With the menu bar set to auto-hide, opening Toki could drop the popover in the top-left corner: the status item reports an unsettled far-left position mid-reveal. Toki now rejects that jump and anchors near the icon instead.

### Codex

- A banked rate-limit reset now shows as a badge on the collapsed Codex card, and the badge is itself the redeem control: clicking it confirms first, stating how much of the window is still left, so a reset is never spent by accident. The old rule that greyed the control out until the window was 80% spent is gone. The soonest window reset also appears in the card's subtitle.

## 2.4.1 - 2026-07-22

### Added

- `Toki usage` charts daily agent activity in the terminal for Claude Code, OpenCode and Pi. Reads session files directly, so it works with the app closed. Supports `--days=N`, a provider filter, and `--json`.
- The update banner can be snoozed for six hours instead of only skipped for good.

### Changed

- The daily usage heatmap resolves into 64 shades instead of 4, interpolated through the same measured anchor colours. The legend is now a continuous bar.
- Hovering a day with no activity says "No usage" rather than showing a bare date.
- Both refresh buttons show a spinner and disable while a refresh runs.
- The README keeps what you need to decide whether to install Toki; the reference material moves to `docs/`.
- Comments that restated the code are gone. What survives explains why something is the way it is.

### Fixed

- Token and cost figures were inflated by ~78%. Claude Code writes one session line per content block, each repeating the same cumulative usage, and every line was counted. Messages are now counted once.
- Clicks on the notch panel landed in empty space: the hit-test rect was flipped to bottom-left, but `NSHostingView` is already top-left.
- The agent scan re-walked each agent's process tree every tick, bypassing the cache meant to prevent it.
- Quota chart x-axis labels collided and truncated; they now scale to the selected range. Its legend showed the internal account key rather than the account name.
- Compact figures gained a billions step, so a heavy month reads "1B" instead of "1,023M".
- A day whose history could not be read looked identical to a day with no work. The two are now distinct, and the failure says which provider it was.
- Empty heatmap cells were dark enough in dark mode to read as activity, making a busy day look idle.
- Diagnostics logged the type of an error and threw away its message, so a repeat of the state-decode incident would have been just as hard to diagnose. Decode failures now name the field that broke.
- A partial scan failure drew a normal-looking heatmap with one provider silently missing. The notice now appears above the grid, not only when every provider fails.
- `Toki usage` documented a non-zero exit for unreadable history and always returned 0, so a cron job could ingest incomplete data indefinitely.
- `Shell.output` returned whatever a failed subprocess had already written. A sqlite3 query dying mid-stream looked like a complete, shorter result.
- A missing Keychain item told you to allow a prompt that never appears; it now says to sign in to Claude Code.
- A login shell profile that prints to stdout no longer breaks every account read through the shell. Whatever `~/.zprofile` or `~/.zshenv` emitted landed ahead of the command's own output: the Keychain credential read came back as "banner text" followed by the JSON and failed parsing - Claude reported "The data couldn't be read because it isn't in the correct format" - and the same stray line was surfaced as the Codex error, hiding the real failure. The shell now prints a sentinel after the profiles have run, and everything before it is discarded, stderr included.
- A credential payload that still is not valid JSON now says so instead of escaping as the raw Cocoa parse error, which named neither the data nor a remedy.
- Diagnostic entries for system errors now record domain and code (`domain=NSCocoaErrorDomain code=3840`) alongside the message, so a debug report can tell a JSON parse failure from a Keychain refusal even when the message is generic.

## 2.4.0 - 2026-07-21

### Added

- Agents waiting on you are flagged with a red dot and the question they asked, on the card, the Agents tab and the menu bar. Claude Code and OpenCode.
- Daily usage heatmap in Spend Analytics: 30 days, filterable by provider, covering Claude Code, OpenCode and Pi. Read from each tool's own session history, so it includes work done before Toki was installed.
- Per-session dollar cost for Claude Code, priced from recorded token counts. Cache tokens are priced at their own rates, and an unrecognized model shows tokens without a cost rather than a guess.
- Experimental "live in the notch" mode, off by default and notched Macs only, with three resting positions and hover expansion.

### Changed

- claude-swap accounts read as "Claude - user@example.com" instead of the registry's internal `claude-1-…` key. Account ids are unchanged, so aliases and cached state stay attached.
- Default history retention raised from 14 to 30 days so the heatmap can fill its window.

### Fixed

- Adding a preference wiped saved history. `AppPreferences` used the synthesized decoder, which rejects any file missing a key, so the loader discarded the state and overwrote it. Preferences now decode field by field, and an unreadable file is kept as `.unreadable`.
- Menu bar text was invisible in full screen: the view followed the app's light/dark setting rather than the menu bar's own.
- Agent cards were not reliably clickable. Rows re-ordered under the pointer, and terminal lookup could raise the wrong build when two iTerms were running.
- The popover jumped while open whenever the status item resized. Width changes are now deferred until it closes.
- Update checks stopped after finding one update, so releases behind it went unnoticed.
- Keychain reads shared a 15-second timeout meant for non-interactive commands, so a missed access prompt looked like an account that would not connect.
- A failed account shows the real error on its card instead of the word "Unavailable".


## 2.3.3 - 2026-07-19

### Added

- Spend Analytics tab with quota history line chart (7/30/all days), per-agent session cost bars, and Pi spend breakdown.

## 2.3.2 - 2026-07-19

### Security

- Config, state, cache, and debug-report files now written with `0o600` permissions via new `SecureStore.write()` helper.
- `SecretResolver.runShell()` hardened with 15-second timeout, concurrent pipe reads (deadlock-safe), and generic error messages — no command or path leakage on failure.
- `CodexUsageClient.call()` raw output in errors truncated to 200 characters.
- `FileManager.enumerator` in `PiUsageClient` now filters symbolic links.
- Log redaction extended with patterns for `sk-` prefixed tokens and base64-like credential strings.
- `expandedPath()` now calls `standardizingPath` to resolve `..` traversal in env-var path overrides.
- `SecureStore.write()` resolves symlinks before writing (prevents atomic-write symlink following).
- `safeSQLPath()` validates absolute paths and rejects single quotes before SQL interpolation in agent session queries.
- `HTTPClient.requestJSON()` debug log no longer includes response body preview; error body truncated to 200 chars.
- Debug report filenames use `UUID().uuidString` instead of predictable timestamps.
- Config and Codex auth errors use generic messages instead of leaking full file paths.
- `CodexUsageClient` unparsed output truncated to 200 characters.
- Keychain access retained via `security` CLI (reverted from `SecItemCopyMatching` which requires code-signing entitlements for unsandboxed binaries).

### Changed

- README reorganized — Install sections moved above Requirements and Features.
- README header now has downloads and stars badges.
- README hero section replaced with a split table showing the menu bar screenshot alongside a `toki status` CLI output sample.

## 2.3.1 - 2026-07-19

### Added

- Pi spend is now broken out into this-week and this-month estimated totals alongside today and all-time, so the card reads as a proper spend tracker rather than just a daily figure. Week and month use half-open calendar ranges (matching the existing day window), so a turn on a week or month boundary lands in exactly one bucket.
- Pi now shows its today-spend directly in the menu bar. Cost-based providers have no quota percentage, so they were never chosen for the Claude/Codex quota segments and stayed invisible there - a Pi-only user was left staring at the "-- / --" placeholder. Pi's compact spend value ("$1.20") fills a menu-bar slot in Smart mode when one is free. Smart mode is hard-capped at two segments so the status item never grows wide enough for macOS to drop it entirely on a crowded or notched menu bar; quota providers take priority and a cost provider only fills a remaining slot, so a Pi-only user still sees Pi while a Claude+Codex+Pi user stays at two.
- CLI grew several scriptable options. `Toki status <filter>` narrows output to a provider (`pi`, `codex`, `claude`, ...) or account name; `Toki status --watch[=secs]` redraws live every few seconds; `Toki status --exit-code` exits 2 when the matching tracked quota is exhausted (so `Toki status codex --exit-code || notify` works without parsing text); and `Toki status --help` lists it all. A new `Toki pi [--json]` prints Pi's today/this-week/this-month/all-time spend breakdown - computed directly from local session history, so unlike `Toki status` it needs no running app or cache.
- Active agent cards now show session-wise cost and token usage when available - OpenCode (cost + tokens), Pi (cost + tokens), and Claude Code (token counts only) all display their per-session figures directly on the card, so you can see what each running session has burned at a glance without switching to the account overview.

### Changed

- Pi usage aggregation no longer re-reads and re-parses every session file on every poll. Each file's parsed per-message contributions are cached and keyed by the file's size and modification date; since session logs are append-only, an unchanged file is served from cache and only the cheap dedup/date-bucketing re-runs. The sliding today/week/month windows are still recomputed against a fresh clock each poll, so the cache never staleness-skews the totals. This also collapses what were two reads per file (session header, then messages) into one.
- Trimmed the README again - condensed the auto-detection, AI insight, updates, and Pi sections, and removed a paragraph that restated recommendation behavior already covered elsewhere.
- The save icon on the Config JSON editor and AI instructions editor was replaced from `square.and.arrow.down` to `arrow.down.doc` for a less ambiguous document-oriented save affordance.
- Update check interval reduced from 6 hours to 5 minutes for faster discovery of new releases, with rate-limit (429) responses handled silently without error messages.
- The Config JSON and AI instructions editors now properly respond to Cmd+A (select all) by routing `selectAll:` through the coordinator, and the account alias TextField auto-focuses when entering edit mode.
- Added 12 new tests covering `AgentSessionUsage` display formatting, Claude Code JSONL token parsing, and session usage dispatch. CI workflow runs tests on every PR.

### Fixed

- Active-agent cards ignored a Claude Code chat's `/rename`, always showing the AI-inferred title instead. Claude Code records the auto-generated title as `aiTitle` and a user's explicit rename as a separate `customTitle`, but Toki only ever read `aiTitle`. It now prefers `customTitle` when present and falls back to the inferred `aiTitle` only when the chat was never explicitly named. (Grok, OpenCode, and Pi were already correct - each overwrites its single title field on rename, so the name Toki already reads is the renamed one.)
- OpenCode today-spend always showed "0 in / 0 out" because `strftime('%s', ...)` returns TEXT, not INTEGER, and SQLite's type-rules for NONE-affinity expressions treat TEXT as always greater than INTEGER, causing the `>=` comparison against `time_updated/1000` to always evaluate to false. The `strftime` result is now explicitly cast to INTEGER so the comparison works correctly.
- The popover could still open pinned to the top-left corner of the screen when the menu bar is set to auto-hide, when the status item is mid-reveal, or when the item is hidden behind the notch / collapsed into the overflow menu: the button exists and its local `bounds` are non-empty, so the previous `bounds.isEmpty` fallback never triggered, but the button's *window* has no valid on-screen position, and NSPopover falls back to the screen origin. Toki now checks the button's actual screen position (converting its bounds to screen coordinates and confirming they land on a connected display) and briefly retries until the status item settles before anchoring. When it never settles - the notch/overflow case, where retrying can't help because the item has no reachable position at all - the popover anchors to a transient 1x1 window parked just under the menu bar (on the screen under the pointer), so it opens near the top center instead of the corner. That anchor window is click-through and is torn down as soon as the popover closes.
- Active agent card navigation was only tappable on the label text area, not the full card surface. The navigate button's background styling was moved from the inner label to the outer card container and the quit button was moved to a sibling position alongside (instead of nested inside) the navigate button, so the whole card responds to click-to-navigate while the quit button works independently without triggering navigation.

## 2.3.0 - 2026-07-18

### Added

- Pi support (#16, by @thepushkarp) using local JSONL session metadata for token and estimated-cost usage, active-agent detection with session titles, and automatic session-root discovery without authentication or Toki account configuration.

## 2.2.1 - 2026-07-16

### Added

- Active agent cards now show memory usage (RSS, the same figure Activity Monitor's "Memory" column shows) alongside the host app.
- A quit button on each active agent card, with a confirmation dialog before it sends the process a terminate signal. Since the confirmation can sit open for a while (and PIDs get reused), it re-verifies the process still matches what was shown before actually signalling it, rather than trusting a possibly-stale PID.

## 2.2.0 - 2026-07-16

### Added

- A "What's new" page, reachable from a header icon, that renders this changelog inside the app. The popover is a bit wider to give the header room for the new icon.

### Changed

- Custom AI insight instructions now genuinely override Toki's default behavior instead of just nudging it. Several things were limiting how much a custom prompt could actually change the output: the instructions were composed after a fixed grounding rule and only given priority over tone/length, not format or content; the guided-generation schema declared its suggestions list with an exact-count guide, so the model was structurally forced to produce exactly 3 suggestions no matter what you asked for; the instructions text itself was only ever stated once, in an early system prompt, with the summary field's own guide referring to it abstractly rather than restating it; the summary field's guide description and property name both hardcoded "a summary of coding usage" as required content - schema-level constraints the model has to satisfy regardless of the system prompt; and the account/quota data was always handed over unconditionally as the thing to respond to, which a small on-device model anchors on hard even when told to ignore it. Custom instructions now lead the request entirely, account data is offered as optional reference the model is explicitly told it may disregard, and a separate, content-agnostic guided-generation schema (with a neutral `response` field instead of `summary`) is used whenever custom instructions are set.
- The AI insight instructions editor moved from its own page back into an expandable row inline in Settings, so editing a prompt doesn't lose your place in the rest of the list.

### Fixed

- The AI insight instructions box in Settings showed its placeholder text and real typing caret at slightly different positions, because the placeholder was drawn with hand-picked padding that didn't match SwiftUI TextEditor's own (private, undocumented) internal inset. It's now backed by a custom text view with an explicit inset that the placeholder matches exactly.
- Provider logos (menu bar icon and account cards alike) could get stuck showing the generic SF Symbol fallback instead of the real brand mark for the rest of the app's lifetime. The logo loader cached failed lookups exactly like successful ones, so if the very first attempt to load a given logo - which can happen as early as the menu bar status item's first render, before the rest of the app has finished starting up - ever came back empty for a transient reason, nothing ever re-tried it. Only successful loads are cached now.
- Provider logos and the new changelog page both failed to load when running from source via `swift run Toki` (the documented dev workflow) - none of their resource-lookup candidates reached the SPM-generated resource bundle that layout actually uses, so every logo showed its SF Symbol fallback and the changelog page always said "unavailable." Both now also check that bundle.

## 2.1.9 - 2026-07-16

### Added

- Grok (xAI's own CLI) and Gemini support: detection, sign-in, and a real account card for each. Neither has a usage API (confirmed directly against both CLIs), so their cards show active session count instead of a percentage - and Grok's sessions now resolve their real conversation title instead of a generic "Grok agent" label.
- Providers auto-connect the moment they're detected, signed in and running - no manual "Connect" click needed. The "Add account" button/page is gone; opening the popover is enough.
- "Remove" action on each account card's expanded section, with a confirmation dialog (only edits local config, doesn't sign anything out).
- A small session-count badge on every account card's logo, and on the Agents tab icon.
- AI insight instructions get their own Settings page, reachable even when Apple Intelligence isn't available yet on the Mac (with an inline note explaining why generation is inactive).
- Basic syntax highlighting in the Config JSON editor.

### Changed

- Custom AI instructions now take priority over Toki's default tone and length instead of competing with a hardcoded "summarize in one sentence" line - they're composed with the anti-hallucination grounding rather than replacing it outright.
- Settings reorganized into labeled sections (General, Notifications, Updates, Advanced) instead of one flat list.
- The main account list now orders cards by how much they can actually show: real usage data first, then agent-detection-only accounts with something running right now, then idle ones.
- Assorted polish: smaller toggles, de-emphasized "Send debug report"/Save/Revert buttons, cleaner error-state cards (no more mid-word truncation, no redundant provider badge), plainer Accounts tab icon, "Active coding agents" renamed to "Active agents".
- Removed the unused History tab.

### Fixed

- `ConfigLoader.validate()` still rejected any config.json account for Grok/Copilot, a holdover from before either had a real config entry - this would have made connecting Grok fail outright, and broken loading the entire config on the next launch.
- Several icon buttons (header row, event-log clear, account-card actions) were only clickable on the glyph itself, not the visible rounded button behind it.
- The menu bar icon (and the popover anchored to it) could shift position on refresh, since its width was recalculated from the fitted percentage text and digit count changes (e.g. "9%" to "58%" to "100%") every poll. The percentage now renders in a fixed-width field so the status item's width - and therefore its screen position - stays stable.
- Rarely, the popover would open pinned to the top-left corner of the screen instead of under the menu bar icon - a timing race where the popover anchored before the status item's own layout pass had settled. The popover now defers to the next run loop tick before anchoring, and falls back to a sane rect if the button's bounds are momentarily degenerate.

## 2.1.8 - 2026-07-15

### Changed

- Codex's collapsed account-card summary now shows its two rate-limit windows (rolling 5h and 7-day/weekly) explicitly and separately instead of one generic percentage - or, when only one window has data, just that one - rather than falling back to a raw token count whenever the other window happened to be unavailable. Claude's card is unaffected; it only ever has one window.

## 2.1.7 - 2026-07-15

### Fixed

- Codex accounts were completely broken in 2.1.6: `codex app-server` is a single-client stdio transport that exits as soon as it sees EOF on stdin, but the 2.1.6 poll-loop rewrite closed stdin within ~0.4s of sending the last request (no trailing sleep), so app-server tore itself down before the network round-trip for `account/rateLimits/read` could return. Combined with 2.1.6's new hard failure on a missing rate-limits response, every Codex fetch errored out. The subshell feeding stdin now stays open for the full poll window so app-server isn't killed mid-round-trip; the process is still torn down explicitly as soon as (or as soon after as) all expected responses arrive.

## 2.1.6 - 2026-07-13

### Added

- "Reset now" button on the Codex account card when OpenAI has banked rate-limit reset credits available (shows the count when more than one is banked). Disabled until the current window is at least 80% used, so a reset isn't spent while there's still plenty of quota left.

### Fixed

- Codex usage sometimes displayed a raw token count instead of the percentage-based rate limit like Claude Code does. The `account/usage/read` and `account/rateLimits/read` app-server calls were fired together but raced a single fixed 5s sleep before the pipe closed; rate limits (which round-trip to OpenAI's backend) could lose that race while usage won, silently falling back to token display. Now polls for every expected response instead of guessing a fixed delay.

## 2.1.5 - 2026-07-13

### Added

- Launch at login toggle in Settings, backed by `SMAppService` so it stays in sync with System Settings > Login Items (including surfacing a "Needs approval" prompt when macOS requires it).
- `Toki status` CLI (`--compact` / `--json`) for scripting and shell prompt integrations. Reads a cache the app writes after every refresh at `~/.toki/status.json` instead of doing a live fetch, so it's instant.
- Optional Developer ID signing and notarization in the release pipeline, gated entirely on repo secrets - inactive (falls back to the existing ad-hoc signing) until those are configured.
- Gemini CLI agent detection, matching the existing Copilot tier: shows up in the Agents tab when running, and in onboarding as signed-in (via its Google OAuth token). No quota tracking - confirmed directly against the `@google/gemini-cli` package source that it has no such API for personal accounts, same situation as Copilot.
- "Add account" button in the header (next to Settings), reopening the connect screen after the first account is already set up - useful for starting with just Claude and adding Codex (or anything else) later without hand-editing config.json. Only offers providers not already connected.

### Changed

- Internal restructuring, no user-facing changes: split the `UsageStore` god-object (685 lines mixing config/onboarding, refresh, sessions, notifications, AI insight, and debug logging) into per-concern extension files, and broke up `SmartPanels.swift` (a 532-line grab-bag of unrelated views accumulated across the last few features) into one file per view, matching the rest of the codebase's one-type-per-file convention.

## 2.1.4 - 2026-07-12

### Added

- Click-to-connect onboarding: when no `config.json` exists yet, the popover scans for Claude Code (Keychain), Codex (`~/.codex/auth.json`), and OpenCode (local database) and lets you add them with one click instead of hand-writing JSON. A manual JSON editor link remains for advanced setups.

### Fixed

- `ConfigLoader.save` now creates `~/.toki` if it doesn't exist yet, so the first-ever config write (including from the new onboarding flow) no longer fails on a fresh install.

## 2.1.3 - 2026-07-12

### Fixed

- Fixed a launch crash in the released app: resources are now resolved via `Bundle.main` from `Contents/Resources` instead of the SwiftPM `Bundle.module` accessor, which fatal-errored because its resource bundle can't sit at the code-signed app root.

## 2.1.2 - 2026-07-12

### Added

- Settings editor for the AI insight instructions (`aiInstructions`), with the default prompt shown as placeholder and reset-to-default; saving regenerates the insight immediately. Shown only when on-device AI is available.

### Changed

- Release builds now run on the macOS 26 runner so the on-device AI insight (Foundation Models) is compiled into the shipped app instead of being stripped on an older SDK.

### Fixed

- Settings back button now responds across its whole surface, not only the chevron glyph.
- AI instructions editor surfaces a save failure inline instead of showing a false "Saved".

## 2.1.1 - 2026-07-12

### Added

- Active-agent discovery for Codex, Claude Code, Copilot CLI, OpenCode, and ChatGPT-hosted Codex with runtime, terminal metadata, and working directory display.
- Conversation title and project folder display for each agent, shown relative to home (`~/Code/project`).
- Best-effort navigation to matching terminal tabs (iTerm2, Terminal, WezTerm) and editor-hosted sessions (VS Code, Cursor, ChatGPT) via bundle ID resolution.
- On-device AI insight card using Apple Intelligence (macOS 26+) for natural-language account summaries, with a deterministic recommendation fallback and expandable suggestions.
- Session recording banner with a live animated stopwatch while tracking is active.
- Session play/stop toggle moved to the header controls bar.
- OpenCode usage tracking from its local SQLite database (today's spend, tokens, all-time totals), auto-detected when available.
- OpenCode SVG logo resource.
- Claude SVG logo resource.
- Automatic GitHub release checks and verified one-click DMG installation.
- Six-hour update polling with a manual "Check now" action in Settings.
- Privacy-safe rotating local diagnostics and an attached debug-report share action.
- Config migration from `name`/`provider`/`id` to `label`/`type` with automatic migration and `.bak` backup.
- In-app JSON config editor.
- Optional `aiInstructions` config field for customizing the on-device LLM prompt.
- Homebrew cask installation (`brew install --cask toki`).
- Cask update automation script.
- Full-page settings view replacing the Settings tab.
- Copilot provider entry (agent-detection only, no quota tracking).

### Changed

- Release bundles are ad-hoc signed so downloaded updates can be verified before installation.
- Overview panel now uses a unified AIInsightCard replacing three separate stat blocks.
- Account config format migrated to `label`/`type`; legacy configs load and convert automatically.
- Provider logos switched to SVG assets with fallback marks for new providers.

### Fixed

- Pipe deadlock in subprocess runner: drain stdout and stderr before `waitUntilExit`.
- Update download URL validation now enforces `https` scheme alongside host check.

## 2.1.0 - 2026-07-11

### Added

- Smart recommendation panel that suggests the healthiest AI coding account to use next.
- One-click switch to the recommended Claude Code account from the overview (Claude Code accounts only, via `claude-swap`).
- Native low-quota and session-warning notifications with DND mode, cooldowns, and local event history.
- Local usage history retained in `~/.toki/usage-state.json`.
- Session mode for tracking quota burn during focused coding work.
- Settings tab for notifications, DND, thresholds, history retention, and menu bar display mode.
- Menu bar display modes for smart, lowest, Claude, Codex, combined, or account-count status.

## 2.0.5 - 2026-07-08

### Changed

- Refactored monolithic 3166-line `main.swift` into ~30 files organized by concern (models, API, credentials, discovery, networking, utilities, views, config, store).
- Modularized all types into dedicated files for better maintainability and Swift 6 concurrency safety.
- Added GNU General Public License v3 and updated README license section.

## 2.0.4 - 2026-07-08

### Added

- CI workflow that automatically builds and attaches DMG to GitHub releases.

### Fixed

- Release CI uses `gh release create` instead of `upload` to handle fresh tag-triggered runs.

## 2.0.3 - 2026-07-08

### Added

- Debug mode accessible by tapping the version badge 5 times, showing live network request logs and error details.
- Universal binary build with DMG packaging in `scripts/package-release.sh`.
- CI workflow that automatically builds and attaches DMG to GitHub releases.

### Fixed

- Refresh guard now logs when skipped due to an in-progress refresh.

## 2.0 - 2026-07-08

### Changed

- Rebranded the product from TokenBar to Toki, including package, executable, app bundle, docs, and visible app chrome.
- Overhauled the menu bar popover with a `/toki` header, quota summary strip, compact account rows, always-visible progress, and cleaner expanded details.
- Swapped the popover header to a new `/toki` wallet-and-terminal app logo.
- Reworked README and repository docs for a more professional open-source project surface.
- Expanded the example config with `claudeSwapCommand`, `codexAuthPath`, and an optional manual ChatGPT ledger entry.
- Updated README guidance for the v2.0 UI and Codex logo resource.
- Moved header controls to the right side of the popover.
- Added provider-aware refresh throttling: Claude Code API calls paced at 7.5 minutes, Codex at 5-minute cadence, popover/manual reload at 1-minute floor.
- Handle 429 rate-limit responses by keeping the last good usage snapshot.

### Added

- Added the bundled Codex SVG logo resource and copy step for generated `.app` bundles.
- Added a bundled `/toki` SVG logo asset.
- Added a self-contained README preview image and contribution guide.

## 1.1 - 2026-07-08

### Added

- Codex usage support through the local Codex app-server and Codex credentials in `~/.codex/auth.json`.

## 1.0 - 2026-06-22

Toki 1.0 is the first stable release.

### Added

- Native macOS menu bar app for monitoring Claude Code usage.
- Claude Code account discovery through the same local account registry used by `claude-swap`.
- Keychain reads for active Claude Code credentials and inactive `claude-swap` credentials.
- Per-account utilization display for Claude Code 5-hour and 7-day usage windows.
- Account metadata display for email, slot, organization, and active status.
- Account switching for inactive Claude Code accounts through `claude-swap --switch-to`.
- Optional account presentation labels for nicknames, emoji, and colors.
- Manual consumer usage ledgers and API usage views for OpenAI and Anthropic organization keys.
- Build and install scripts for creating a local macOS app bundle.
