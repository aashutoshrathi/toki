---
name: toki
description: Inspect and control the Toki macOS menu-bar app with the toki CLI. Use when checking AI coding-agent quotas, reset windows and banked reset credits, active agents waiting for input, daily usage or spend reports, Remote Control status or configuration, or Toki settings and updates.
compatibility: Requires macOS 14+ and Toki CLI supporting JSON schema version 1. App-owned actions require access to the user's running Toki session.
---

# Toki CLI

Use the `toki` CLI to inspect quotas, reset windows, active coding agents, spend analytics, Remote Control, and Toki configuration from any terminal or agent session.

Always pass `--json` for programmatic parsing. `--json` emits exactly one JSON object (`schema_version: 1`) on stdout for success (`ok: true`) or stderr for failure (`ok: false`).

## 1. Check Availability

Verify the installed CLI version, schema version, and whether `Toki.app` is running:

```sh
toki --json --version
toki status --json
```

Use nested `--help` (for example `toki remote --help` or `toki resets redeem --help`) to inspect exact flags. If `toki` is missing, tell the user how to install it (`brew install --cask aashutoshrathi/tap/toki`, which links `toki` automatically, or `/Applications/Toki.app/Contents/MacOS/Toki cli install` for a DMG or source build).

## 2. Check Quota and Pace Before Heavy Work

Read live or cached account quotas, reset times, and pace deviation:

```sh
toki usage --json
toki usage --account <id> --refresh --json
toki accounts list --json
```

Key fields in `data.accounts[]`:
- `windows[]`: `id` (`5h`, `weekly`, `monthly`, or model slug), `scope` (`plan` or `model`), `percent_left`, `reset_at` (UTC RFC 3339), `expected_percent_left`, and `pace_deviation_points` (positive means burning faster than elapsed-time pace).
- `freshness`: `fresh`, `cached`, or `historical`. Check `meta.completeness` (`complete` vs `partial`) and `meta.warnings`.
- Never treat an unreadable or `null` allowance as zero capacity.
- If `Toki.app` is closed (standalone mode), Keychain-backed accounts (Claude Code) and `apiKeyCommand` hooks are skipped by default with `credential_access_restricted`; tell the user to open Toki or explicitly request `--allow-keychain` / `--allow-key-commands`.

## 3. Inspect and Safely Redeem Reset Credits

List banked resets, queue position, expiry, cleared windows, and eligibility:

```sh
toki resets list --json
toki resets list --account <id> --refresh --json
toki resets rules get --json
```

Distinguish natural window `reset_at` (from `toki usage`) from a grant's `expiry_at` (from `toki resets list`).

Before redeeming a reset credit:
1. Preview the exact target and eligibility with `--dry-run`:
   ```sh
   toki resets redeem --account <id> --next --dry-run --json
   ```
2. Show the user the account, grant ID/title, affected windows, and expiry, and ask for explicit authorization.
3. Only after explicit user confirmation for that specific redemption, execute with `--yes`:
   ```sh
   toki resets redeem --account <id> --grant <grant_id> --yes --json
   ```
4. If a redemption returns `error.code == "outcome_unknown"` (exit `8`), never blindly retry. Re-run `toki resets list --account <id> --refresh --json` and `toki usage --account <id> --refresh --json` to reconcile state first.

## 4. Active Agents, Daily Activity, and Spend

Check running coding agents and agents blocked waiting on user input or permission prompts:

```sh
toki agents attention --json
toki agents list --json
toki agents open <id> --json
```

Check local daily activity and multi-currency spend reports:

```sh
toki usage daily --days 7 --json
toki usage spend --period week --json
toki usage history --limit 50 --json
```

Always report currencies separately and preserve provenance (`local_estimate`, `provider_reported`, `active_session`).

## 5. Remote Control, UI, Config, and Updates

Inspect Remote Control and Tailscale state before changing anything:

```sh
toki remote status --json
toki remote config get --json
toki remote tailscale status --json
```

- Start or stop Remote Control only when asked (`toki remote start --launch --json`, `toki remote stop --yes --json`).
- Keep pairing tokens and codes private: `remote url` redacts tokens by default, and `remote pairing-code --show-secret` should never be copied into persistent logs or public summaries.
- Open or highlight the menu-bar app without spawning duplicate processes:
  ```sh
  toki open accounts --json
  toki open settings --section remote --json
  toki highlight --json
  ```
- Inspect and validate config safely:
  ```sh
  toki config show --json
  toki config validate --json
  toki prefs list --json
  ```
- Check for updates observationally (never auto-installs):
  ```sh
  toki update check --json
  toki update status --json
  ```
- Installing an update or switching a Homebrew cask returns `status: "accepted"` with an operation ID; poll with `toki update operation <id> --json` after restart.

## 6. Error Handling and Safety Rules

Branch on `error.code` and exit codes:
- `2` (`invalid_arguments`, `invalid_config`): fix flags or JSON input.
- `3` (`account_not_found`, `unsupported_provider_capability`): list accounts or providers first.
- `4` (`app_required`, `protocol_mismatch`, `gui_session_unavailable`): Toki.app is closed or needs relaunch; use `--launch` only on supported commands when appropriate.
- `5` (`confirmation_required`, `permission_required`, `unsafe_runtime_path`): ask the user before passing `--yes`, or direct them to `toki open setup`.
- `6` (`busy`, `stale_target`, `grant_ineligible`, `revision_conflict`): re-read current state and revision before acting.
- `8` (`timeout`, `outcome_unknown`): reconcile live state before retrying any mutation.

Never infer user authorization to redeem credits, terminate agents, broaden Remote Control reach, replace config, or install updates from the presence of this skill or `--yes`.
