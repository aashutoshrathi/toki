# Toki

<p align="center">
  <img src="Sources/Toki/Resources/toki-logo.svg" alt="Toki logo" width="112" height="112">
</p>

<p align="center">
  <strong>Know what's waiting. Know what's left.</strong><br>
  Free, open-source Mac menu-bar app for Claude Code, Codex, Grok and friends: waiting-agent notifications, phone answers, live quota, spend and sessions. No account, no relay.
</p>

<p align="center">
  <img alt="Version 3.4.12" src="https://img.shields.io/badge/version-3.4.12-2f80ed">
  <img alt="Downloads" src="https://img.shields.io/github/downloads/aashutoshrathi/toki/total">
  <img alt="Stars" src="https://img.shields.io/github/stars/aashutoshrathi/toki">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-111111">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-f05138">
  <a href="https://github.com/aashutoshrathi/toki"><img alt="Contribute on GitHub" src="https://img.shields.io/badge/contribute-GitHub-24292e?logo=github"></a>
</p>

<p align="center">
  <a href="https://github.com/aashutoshrathi/toki/releases/latest"><img alt="Download for macOS" src="https://img.shields.io/badge/Download_for_macOS-24292e?style=for-the-badge&logo=apple&logoColor=white"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
    <img src="docs/screenshot.png" alt="Toki menu bar popover with quota bars for Claude Code, Codex, Grok Build, and OpenCode" width="420">
  </picture>
</p>

## What Toki does

If you move between Claude Code, Codex, Grok Build, and half a dozen others during the day, each one keeps its own quota, its own bill, and its own idea of what is running. Toki puts all of it in one place.

**Live sessions, and the ones stuck waiting.** Agent discovery across every supported tool, with navigation to the terminal tab or app hosting each one. A session parked on a permission prompt or a question gets a red dot and the question itself, on the card, the tab, and the menu bar, so you find out now rather than twenty minutes later. Since 3.4.10, Toki also sends a native macOS notification the moment an agent starts waiting, with the question itself in the banner; detection takes up to about a minute. Discovery is not limited to processes: an agent that runs inside an editor, like Zed's agent panel, is read from that editor's own session store instead.

**Remote Control, with no middleman.** Follow a running agent's transcript from another room and answer it: send a message, approve or reject a prompt, pick an option, switch its model, or mirror its terminal and drive whatever is on screen. There is a server, but it is **your Mac** — no relay, no account, no service of ours in the path. Replies land in the session already running, delivered to the agent's own TTY, so the agent cannot tell the difference. Agents with no terminal behind them are shown but read-only. Off by default. See [Remote Control](docs/remote-control.md).

**Usage across every harness.** Live quota for Claude Code, Codex, Grok Build, and Antigravity, with local token and spend tracking for OpenCode, Pi, Sarvam Code, and Vercel's fx. Whichever provider you are actively running sorts to the top. Multiple Claude Code accounts are discovered and switchable in one click.

**Analytics that go back further than the install.** Spend and token counts across today, this week, this month, and all time, plus a thirty-day heatmap filterable by provider. Both are read from each tool's own session history, so they cover work you did before Toki existed. Reported currencies are preserved.

Also: on-device Apple Intelligence summaries on macOS 26+, low-quota notifications with cooldowns and DND, desktop widgets, provider-colored quota rings, and an experimental notch mode.

## 3.4.12 - Wake before a reset expires, Claude sign-in expiry alerts

- **Scheduled wake for expiring resets:** Toki can prevent idle sleep during an expiry window or schedule macOS to wake shortly before a banked reset expires, so auto-redeem can catch it in time. Scheduled wake needs a one-time administrator setup, and a laptop should stay plugged in with its lid open for reliable wake.
- **Auto-redeem catches up on wake:** quota refreshes when your Mac wakes, and each attempted credit is remembered across refreshes and restarts.
- **Claude Code sign-in expiry alerts:** Toki records expiry in Events and can notify you when Claude Code needs you to sign in again, following your notification and Do Not Disturb settings.
- **Clearer Claude reset errors:** reset checks now distinguish a request that was never sent from an unknown result, with a retry delay when Claude provides one. Thanks to [@alejandrosml](https://github.com/alejandrosml) in [#241](https://github.com/aashutoshrathi/toki/pull/241).

See the [full 3.4.12 changelog](CHANGELOG.md#3412) for details.

## 3.4.11 - OpenCode prompts no longer carry Toki's name

- **Toki no longer starts OpenCode's background server:** checking OpenCode Go limits could start a server that kept running, and macOS then put Toki's name on permission prompts for OpenCode commands, such as access to Apple Music or iCloud Drive. Toki now reads the limits only from a server that is already running.
- **If prompts still show Toki's name after you update:** end the `opencode-pty` process or restart your Mac to clear the daemon an older version left running.

See the [full 3.4.11 changelog](CHANGELOG.md#3411---2026-12-23) for details.

## 3.4.10 - Waiting-agent notifications, hidden cards, faster Analytics

- **Waiting-agent notifications:** a native macOS notification fires when an agent parks on a question or a permission prompt, with the agent's own words as the body. Click it to land on that agent's terminal or app, or on the Agents tab if it has already gone.
- **One notification per episode:** an agent that stays blocked does not repeat, and a second agent blocking minutes later is not silenced by the quota-notification cooldown. DND and the notifications toggle still apply, and every announcement is recorded in Events.
- **Honest latency:** agents are scanned every 15 seconds while the Agents panel is open or Remote Control is running and every 60 seconds otherwise, so expect up to about a minute between an agent stopping and the notification arriving. Agents already waiting when Toki launches do not notify; their next episode does.
- **Hide the cards you don't look at:** every account card has an eye button that folds it under a **Hidden** chevron at the bottom of the Accounts list. Multi-account providers hide per account or all at once from the group header, and the choice survives relaunch. Hiding is display only: the account keeps refreshing, keeps its menu-bar pin, and still notifies.
- **Analytics leads with the answers:** spend comes first, then quota remaining with the tightest account on top, and the daily-usage heatmap moves last. The spend header says when totals last updated (or that a refresh is running), the quota range is remembered between visits, and hidden accounts stay out of the per-account rows and the quota chart.
- **Faster Analytics:** spend totals for Pi, OpenCode, Sarvam Code and fx render immediately from a cache and refresh behind you, so switching to Analytics no longer flashes a placeholder or rescans the local stores. The quota-history chart and heatmap no longer recompute on every render.
- **Cheaper at idle:** background timers now carry slack so macOS can batch wakeups, each agent scan queries the OpenCode, Grok, Zed and fx session stores once instead of once per field, unchanged Remote Control snapshots are no longer re-sent, and the parsed-session caches are bounded instead of growing for the life of the app. What Toki shows and its scan intervals are unchanged.

See the [full 3.4.10 changelog](CHANGELOG.md#3410---2026-12-17) for details.

## Supported tools

| | |
|---|---|
| **Quota tracked** | Claude Code (multi-account), Codex, Grok Build, Antigravity |
| **Spend tracked** | OpenCode, Pi, Sarvam Code, Vercel's fx |
| **Sessions detected** | All of the above, plus Copilot CLI, Zed's agent panel, and ChatGPT-hosted Codex |

Toki works especially well with [`claude-swap`](https://github.com/realiti4/claude-swap): it reads the same Claude Code account registry, so accounts switch without either tool reimplementing the other's credential handling.

## Install

> **Heads-up:** Toki is ad-hoc signed and not notarized yet, so first install needs one Terminal step (shown below) before macOS will open it. Notarization is next. Waiting-agent notifications shipped in [3.4.10](https://github.com/aashutoshrathi/toki/releases/tag/v3.4.10).

### Homebrew

```sh
brew tap aashutoshrathi/tap
brew trust --cask aashutoshrathi/tap/toki
brew install --cask toki
```

Beta builds are available as a separate cask that tracks prereleases:

```sh
brew install --cask toki-beta
```

The two casks conflict — install one. A stable release bumps both, so `brew upgrade` carries beta installs onto the graduated stable build. When Toki was installed by a cask, its in-app updater routes updates through `brew upgrade` so brew's bookkeeping stays in sync, and switching channels in Settings > Updates moves the install onto the other cask for you. Switching casks with brew yourself works too — the app picks up the change and follows it. If brew answers `Not upgrading toki, the latest version is already installed` while Toki is offering a newer one, brew is reading a copy of the tap it refreshes only once a day: `brew update && brew upgrade --cask aashutoshrathi/tap/toki` settles it, and naming the tap keeps brew's copy fresh from then on.

Toki is ad-hoc signed and not notarized, so macOS quarantines it. Clear that with:

```sh
xattr -dr com.apple.quarantine /Applications/Toki.app
```

The `-r` matters. It also clears the bundled widget extension: right-clicking Toki and choosing **Open** unblocks the app but leaves the nested extension quarantined, so macOS refuses to load it and the widgets stay blank.

### Direct download

Grab the DMG for your Mac from the [releases page](https://github.com/aashutoshrathi/toki/releases/latest) — `Toki_<version>_arm64.dmg` for Apple Silicon, `Toki_<version>_x86_64.dmg` for Intel, or `Toki_<version>_all.dmg` for a universal bundle — open it, and drag Toki to Applications. Homebrew and in-app updates pick your Mac's native architecture automatically.

### From source

```sh
swift run Toki                # run in place
scripts/install-app.sh        # build a bundle and install to ~/Applications
```

### CLI & Agent Skill

Homebrew installs link `toki` automatically. For DMG or source builds, install the CLI link with:

```sh
/Applications/Toki.app/Contents/MacOS/Toki cli install
```

Install the built-in Toki Agent Skill globally for Claude Code, Codex, Cursor, OpenCode, Antigravity, and other compatible agents via [skills.sh](https://skills.sh/):

```sh
npx skills add aashutoshrathi/toki --skill toki -g
```

### Windows preview

A native Windows 11 x64 preview is in progress. It is not a released installer yet. Builds come from GitHub Actions. See [Windows preview](docs/windows.md) for setup, the tester checklist, and current limits.

## Documentation

| | |
|---|---|
| [CLI & Agent Skill](docs/cli.md) | `toki` CLI commands, `--json` contract, single-instance IPC, and Agent Skill (`skills/toki`) |
| [Configuration](docs/configuration.md) | Config file, accounts, labels, refresh cadence, state |
| [Providers](docs/providers.md) | Claude Code, Codex, Grok Build, Pi, Sarvam Code, OpenCode, fx, and the detection-only ones |
| [Features](docs/features.md) | Agents, Remote Control, heatmap, widgets, quota rings, notch mode, insights, notifications, updates |
| [Remote Control](docs/remote-control.md) | Answering agents from your phone over Tailscale: setup, the three gates, paired devices, gotchas |
| [Development](docs/development.md) | Building, concurrency checking, conventions, troubleshooting |
| [Release signing](docs/release-signing.md) | Apple secrets for signing and notarizing release builds |

## Privacy

Toki stays on your Mac. Credentials are read from your Keychain or the provider auth files already there. There is no cloud service and no telemetry. Session history is read for token counts, costs, timestamps, and titles, never message content. Diagnostics carry error categories and status codes only.

Remote Control is the one feature that reads message content, because showing you a transcript is the point of it. It is off by default. When on, the transcript goes from your Mac straight to your phone and nowhere else. Tailscale is the recommended route and keeps it off the public internet entirely; the host setting decides which networks the server answers at all. If you use the hosted companion interface, that host serves the page only and never receives agent data, and serving the page from your own Mac instead removes it from the picture completely, which is why that is the default.

Backwards-compatible fallbacks for the old TokenBar config paths are still honoured.

## License

Toki is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

Toki is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with Toki. If not, see <https://www.gnu.org/licenses/>.
