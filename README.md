# Toki

<p align="center">
  <img src="Sources/Toki/Resources/toki-logo.svg" alt="Toki logo" width="112" height="112">
</p>

<p align="center">
  <strong>Know the moment your coding agent is waiting on you — and answer it from your phone.</strong><br>
  Free, open-source Mac menu-bar app for Claude Code, Codex, Grok and friends. No account, no relay. Quota, spend and live sessions included.
</p>

<p align="center">
  <img alt="Version 3.4.9" src="https://img.shields.io/badge/version-3.4.9-2f80ed">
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

**Live sessions, and the ones stuck waiting.** Agent discovery across every supported tool, with navigation to the terminal tab or app hosting each one. A session parked on a permission prompt or a question gets a red dot and the question itself, on the card, the tab, and the menu bar, so you find out now rather than twenty minutes later. Since 3.4.10 (currently in beta), Toki also sends a native macOS notification the moment an agent starts waiting, with the question itself in the banner; detection takes about 15–30 seconds. Discovery is not limited to processes: an agent that runs inside an editor, like Zed's agent panel, is read from that editor's own session store instead.

**Remote Control, with no middleman.** Follow a running agent's transcript from another room and answer it: send a message, approve or reject a prompt, pick an option, switch its model, or mirror its terminal and drive whatever is on screen. There is a server, but it is **your Mac** — no relay, no account, no service of ours in the path. Replies land in the session already running, delivered to the agent's own TTY, so the agent cannot tell the difference. Agents with no terminal behind them are shown but read-only. Off by default. See [Remote Control](docs/remote-control.md).

**Usage across every harness.** Live quota for Claude Code, Codex, Grok Build, and Antigravity, with local token and spend tracking for OpenCode, Pi, Sarvam Code, and Vercel's fx. Whichever provider you are actively running sorts to the top. Multiple Claude Code accounts are discovered and switchable in one click.

**Analytics that go back further than the install.** Spend and token counts across today, this week, this month, and all time, plus a thirty-day heatmap filterable by provider. Both are read from each tool's own session history, so they cover work you did before Toki existed. Reported currencies are preserved.

Also: on-device Apple Intelligence summaries on macOS 26+, low-quota notifications with cooldowns and DND, desktop widgets, provider-colored quota rings, and an experimental notch mode.

## 3.4.9 - CLI, guided setup, and Grok Build

- **Terminal CLI and Agent Skill:** check quotas, reset credits, spend, running agents, Remote Control, and updates from the `toki` CLI, which talks to the running app over a private socket and supports deterministic `--json` output. Install the Agent Skill with `npx skills add aashutoshrathi/toki --skill toki -g`.
- **Guided setup:** a dedicated setup window connects accounts and walks through every macOS permission, including an Accessibility guide that stays beside System Settings.
- **Grok Build:** replaces the separate Cursor provider, carries over Cursor quota history and menu-bar pins, fixes monthly plans, and shows **Cursor Models** and **Other Models** as separate pools on supported team plans.
- **Remote Control and update security:** Terminal.app tabs are read-only unless the agent runs in tmux, concurrent connections and stalled requests are bounded, Local Network mode warns about unencrypted HTTP, and developer-signed builds require a readable publisher signing requirement before updating.
- **Automatic updates:** on by default now, while respecting an existing choice. Change it in **Settings → Updates**.

See the [full 3.4.9 changelog](CHANGELOG.md#349---2026-12-13) for details.

## Supported tools

| | |
|---|---|
| **Quota tracked** | Claude Code (multi-account), Codex, Grok Build, Antigravity |
| **Spend tracked** | OpenCode, Pi, Sarvam Code, Vercel's fx |
| **Sessions detected** | All of the above, plus Copilot CLI, Zed's agent panel, and ChatGPT-hosted Codex |

Toki works especially well with [`claude-swap`](https://github.com/realiti4/claude-swap): it reads the same Claude Code account registry, so accounts switch without either tool reimplementing the other's credential handling.

## Install

> **Heads-up:** Toki is ad-hoc signed and not notarized yet, so first install needs one Terminal step (shown below) before macOS will open it. Notarization is next. Waiting-agent notifications are in the [3.4.10 beta](https://github.com/aashutoshrathi/toki/releases/tag/v3.4.10-beta.1); stable is 3.4.9.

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
