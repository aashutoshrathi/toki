# Toki CLI

The `toki` CLI lets you and AI coding agents inspect and control Toki from any terminal without launching a duplicate menu-bar app process.

## Installation

### Homebrew

Installing either Homebrew cask links `toki` automatically under Homebrew's bin directory (`/opt/homebrew/bin/toki` on Apple Silicon or `/usr/local/bin/toki` on Intel):

```sh
brew install --cask aashutoshrathi/tap/toki
```

### Direct DMG or Source Build

Install or repair the CLI symlink explicitly (defaults to `~/.local/bin/toki`):

```sh
/Applications/Toki.app/Contents/MacOS/Toki cli install
toki cli doctor
```

You can also choose another writable directory with `--bin-dir /usr/local/bin`, or build and link from source with:

```sh
scripts/install-app.sh --install-cli
```

## How It Works

- When `Toki.app` is running, `toki` communicates with it over an owner-only Unix domain socket (`~/.toki/run/toki.sock`) authenticated with `getpeereid`.
- A single-instance lock (`~/.toki/run/toki.lock`) ensures launching `Toki.app` twice focuses the existing menu-bar app instead of spawning a second process.
- When `Toki.app` is closed (or `--standalone` is passed), read-only queries (`status`, `usage`, `usage daily`, `usage history`, `usage spend`, `agents list`, `config`, `prefs`, `update check`, `service status`) run directly in the CLI. In standalone mode, Keychain and `apiKeyCommand` reads are off by default unless `--allow-keychain` or `--allow-key-commands` is passed.

## Common Commands

```sh
toki                                       # compact read-only status summary
toki status --json                         # structured status JSON
toki usage                                 # current quota windows, resets, and pace
toki usage --account <id> --refresh        # observational refresh (never auto-redeems)
toki usage daily --days 7                  # daily token and cost totals
toki usage spend --period week             # spend breakdown by currency and source
toki usage history --limit 50              # historical quota samples

toki resets list                           # banked reset credits, expiry, and eligibility
toki resets redeem --account <id> --next --dry-run
toki resets redeem --account <id> --next --yes
toki resets rules get
toki resets rules set --enabled on --weekly-left 10 --weekly-min-hours 12 --yes

toki agents list                           # running AI coding agents
toki agents attention                      # agents waiting for user input or permission
toki agents open <id>                      # focus host terminal or editor
toki agents terminate <id> --yes           # SIGTERM verified process

toki remote status                         # Remote Control server and route status
toki remote start --launch                 # start Remote Control (auto-launches app if needed)
toki remote config get                     # effective settings (persisted vs session scope)
toki remote config set --host tailscale --restart --yes
toki remote url                            # redacted connect URL (add --show-secret to reveal)
toki remote pairing-code --show-secret     # current 6-digit rotating pairing code
toki remote devices list
toki remote devices revoke <id> --yes

toki open [accounts|agents|analytics|events|settings|setup|changelog]
toki open settings --section remote
toki open settings --section resets
toki toggle | close | highlight | quit --yes

toki config show                           # ~/.toki/config.json with secrets redacted
toki config get /refreshMinutes
toki config set /refreshMinutes --value-json 5
toki config validate
toki config edit                           # edit in $EDITOR and validate before saving
toki prefs list
toki prefs set dnd on

toki update status
toki update check                          # observational check (never auto-installs)
toki update channel set beta --yes
toki update automatic set off
toki update install --yes
toki update operation <id>

toki doctor                                # check app IPC, CLI link, config, permissions
toki logs --tail 50
```

## JSON Contract & Exit Codes

Pass `--json` on any command (or `--json --version`) to receive one UTF-8 JSON object (`schema_version: 1`) on stdout for success (`ok: true`) or stderr for failure (`ok: false`).

| Exit Code | Meaning |
| --- | --- |
| `0` | Success (including empty lists, up to date, or `accepted` async handoff) |
| `2` | Invalid arguments, flags, or config JSON |
| `3` | Account, agent, device, or capability not found |
| `4` | App, IPC protocol, or GUI session unavailable |
| `5` | Confirmation (`--yes`), permission, or safe runtime path required |
| `6` | Precondition failed, busy, stale target, or revision conflict |
| `7` | Upstream provider, subprocess, port, or I/O failure |
| `8` | Timeout or unknown mutation outcome (reconcile state before retrying) |
| `130` | Interrupted |

### Claude reset failures

For `resets redeem --json`, a failed Claude check **before** the reset request
can return `error.details.reset_request_sent: false` with `preflight_reason`:

- `rate_limited`: wait at least `retry_after_seconds` when supplied (numeric
  Retry-After), otherwise back off. Recheck the weekly window, account and
  original grant before any bounded retry. Avoid polling again immediately.
- `sign_in_required`: restore the Claude Code sign-in and refresh Toki first.
- `validation_failed`: check the account and grant before proceeding.

The exit code (7) and error code (`provider_unavailable`) are unchanged.
Without that explicit false flag, a failed command may still have spent the
grant. Check usage before taking any further action. Never retry based on a
message substring, a timeout or a missing response.

## Agent Skill

Toki ships a standard Agent Skill at `skills/toki/SKILL.md` compatible with Claude Code, Codex, Cursor, OpenCode, Antigravity, and other agents supporting the Agent Skills convention. Install it globally (user-level across all projects) via [skills.sh](https://skills.sh/):

```sh
npx skills add aashutoshrathi/toki --skill toki -g
```

Omit `-g` (or `--global`) to install into the current project only. You can also point your agent directly at `skills/toki/SKILL.md` or browse compatible installs at [skills.sh](https://skills.sh/).
