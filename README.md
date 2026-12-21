# Claude Usage Menu Bar

A macOS menu bar app that displays live usage limits, reset countdowns, and API token pricing for **Claude** (claude.ai), **OpenAI Codex** (chatgpt.com), **Cursor** (cursor.com), and **Gemini / Antigravity**.

For Windows 10 and 11, see the companion port [LLM-Usage-Win](https://github.com/alanmarcero/LLM-Usage-Win).

![Claude Usage Menu Bar popover and Model Price Cheat Sheet](docs/screenshots/preview.png)

## Features

- Live menu bar readout displaying your selected provider's current percentage (or Cursor on-demand spend), with a hover tooltip summarizing all visible providers.
- Multi-provider dropdown with color-coded progress bars, reset countdowns, plan badges, and stale-aware last-updated timestamps.
- Model Price Cheat Sheet window (59 models across all 4 platforms) with search, platform filter chips, a persisted legacy-model toggle, per-platform sortable columns, and Cursor native vs. Other Models subgroups.
- Cached snapshots per provider, so your last reading appears immediately on launch instead of `--`.
- Platform visibility toggles under **Platforms** in the footer. Hidden platforms leave the dropdown and pause refreshing while keeping their saved sessions. At least one platform stays visible.
- Configurable orange and red warning thresholds in **Settings...** (defaults: orange at 55%, red at 85%), with a warning triangle above the red threshold.
- Self-updating via [Sparkle](https://github.com/sparkle-project/Sparkle) when you click **Check for Updates...** in the `...` menu.

| Provider | Tracked metrics |
| --- | --- |
| Claude | Session (5-hour), Weekly, scoped Weekly limits (such as Sonnet), redeemable resets with an Open Reset UI shortcut, monthly extra usage spend, and a Menu bar metric picker. |
| Codex | Session (5-hour), Weekly, redeemable resets, monthly credit usage with estimated USD spend, and a Menu bar metric picker. |
| Cursor | Other Models and Cursor Models pools, billing cycle reset countdown, on-demand spend, and a Menu bar metric picker. |
| Gemini | Session (5-hour), Weekly, standalone model quota pools when reported, Opus / Sonnet Session and Weekly pools, and a Menu bar metric picker. |

## Install

1. Download `ClaudeUsageMenuBar-<version>.zip` from the [latest release](https://github.com/alanmarcero/ClaudeUsageMenuBar/releases/latest).
2. Unzip it and drag **ClaudeUsageMenuBar.app** into `/Applications`.
3. Open it. A status item appears in the macOS menu bar.

On first launch, macOS may warn that the app is from an unidentified developer. Open **System Settings -> Privacy & Security**, scroll down, and click **Open Anyway**.

## Logging in

| Provider | How authentication works |
| --- | --- |
| Claude | Reads Claude Code's existing login from the macOS Keychain (`Claude Code-credentials`) automatically without modifying or refreshing the token. If Claude Code is not signed in, click the person icon next to Claude to sign in via the embedded web window. |
| Codex | Click the person icon next to Codex to sign in to `chatgpt.com/settings/usage` in its isolated web session. |
| Cursor | Reads Cursor's existing access token from the macOS Keychain (`cursor-access-token`) automatically, or falls back to signing in via `cursor.com/dashboard/usage`. |
| Gemini | Reads the active OAuth token saved by the Gemini / Antigravity CLI (`~/.gemini/antigravity-cli/antigravity-oauth-token`, macOS Keychain service `gemini`, or `~/.gemini/oauth_creds.json`). When renewal is needed, it invokes a code-signature-verified `agy` or `gemini` binary. |

Each web provider uses its own isolated `WKWebsiteDataStore`, so signing out of one provider does not sign out the others. Click any provider chip at the top of the popover to switch which provider shows in the menu bar.

## Settings and menu actions

Open the `...` menu in the footer to access:

- **Model Price Cheat Sheet...** (also available from the **Model Prices** button in the footer)
- **Settings...** to adjust the orange and red percentage thresholds
- **Check for Updates...** to run an on-demand Sparkle update check
- **Show Debug Info** / **Copy Debug Info** / **Clear Cache**
- Individual or bulk **Log Out** actions

## If the menu bar icon disappears on its own

When free disk space runs low, macOS asks `cache_delete` to purge app caches and terminates non-interactive apps before purging. Menu bar apps count as non-interactive, so macOS stops the process without a crash report:

```text
runningboardd: Received termination request from [osservice<com.apple.cache_delete>]
  code:0xBADDD15C explanation:CacheDeleteAppContainerCaches requesting termination assertion
```

To reduce the chance of termination, the app purges WebKit's response cache at launch and once per hour while keeping your logins intact. If macOS stops the app anyway, launch it again from `/Applications` and it immediately restores your cached reading.

If you installed the optional launch watchdog shipped in versions 1.4.0 and 1.4.1, remove it with:

```bash
launchctl bootout "gui/$(id -u)/com.alanmarcero.claudeusagemenubar.watchdog"
rm -f ~/Library/LaunchAgents/com.alanmarcero.claudeusagemenubar.watchdog.plist
```

## Uninstall

Run `./uninstall.sh`, or quit the app and drag **ClaudeUsageMenuBar.app** from `/Applications` to the Trash.

## Building from source

Requires macOS 13+ and Xcode 14+.

```bash
./install.sh
```

`install.sh` builds the Release configuration, copies `ClaudeUsageMenuBar.app` to `/Applications`, and launches it. You can also open `ClaudeUsageMenuBar.xcodeproj` in Xcode and run it with `Cmd+R`.

## License

MIT
