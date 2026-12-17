# terminal-mac-manager

Share a [terminal-mac](https://github.com/govijr/terminal-mac) guest across agents without sharing the keyboard at the same time. `tmm` grants desktop access to one client per VM. Other clients can keep background work running with independent runtime leases.

## Install

Requires Apple silicon, macOS 14 or later, Swift 6 and an existing terminal-mac installation. Finish guest setup, login and helper permissions first. The manager does not install macOS or grant permissions.

```sh
./install.sh --enable default
~/.local/bin/tmm --vm default mcp --config
```

The installer builds the Swift package and installs `tmm` in `~/.local/bin`, the [client skill](skills/terminal-mac-manager/SKILL.md) in `~/.agents/skills`, and the [operator workspace](manager/AGENTS.md) in `~/.local/share/terminal-mac-manager/manager`. Omit `--enable default` to install without automatic power control. Set `PREFIX` or `TMM_SKILLS_DIR` to change installation paths.

Replace the raw `terminal-mac` entry in your MCP client with the printed entry, then reconnect. Do not run both. Give each agent its **own stdio connection**. The manager forwards the upstream tool schemas and replies, including screenshots. No keyboard or image data is stored in the queue.

## Use a guest

1. Call `lease_request` with `{"kind":"desktop","reason":"Check picker layout","ttl":600}`. Desktop leases include runtime demand. `runtime` alone never grants screenshots or input.
2. For `queued`, use `tmm wait ID` or return to other work. Check `lease_status` on the original connection. Once `granted`, check the native `status` for guest readiness and take a fresh screenshot before interacting.
3. Call `lease_renew` before expiry if needed. Save work and call `lease_release` with `{"kind":"desktop"}` when finished. For a background test that can run without focus, request a separate runtime lease before releasing the desktop.

The MCP bridge keeps tickets private to the connection and releases them on a clean disconnect. Abruptly abandoned tickets expire. A client that reconnects must request again. No agent needs to relay individual actions through an operator.

### CLI

```sh
tmm request desktop --owner editor --reason 'Verify application settings' --ttl 600
tmm status
```

`request` returns a private `token` and a public `lease`. Use `tmm inspect TOKEN` to check the state, `tmm renew TOKEN` to extend it and `tmm release TOKEN` to release or cancel it. A granted CLI lease can call `tmm action TOKEN screenshot --output /tmp/guest.png` and the other native input verbs. `tmm wait ID --timeout 60` returns the current lease, which can still be queued on timeout. Run `tmm --help` for all commands. Prefix commands with `--vm NAME` to target a different guest.

## Scheduling and power

Each VM has a separate SQLite ledger in `$TERMINAL_MAC_HOME/manager/NAME` (the default root is `~/Library/Application Support/terminal-mac`). The desktop queue is FIFO within `background`, `normal` and `urgent` priority levels. Every five minutes of waiting adds a level, capped at urgent. Queued requests expire after 15 minutes unless renewed. Their requested duration starts on grant. Expiry, cancellation and release advance the queue atomically. An in-flight desktop action finishes before the next grant can take effect.

A dedicated AI session is optional. For example, start `omp --cwd "$HOME/.local/share/terminal-mac-manager/manager"` to negotiate conflicts. The operator can reprioritize queued IDs and ask the current holder to hand off. It cannot force an active request out through those commands.

`--enable NAME` registers `dev.deltaiota.terminal-mac-manager.NAME` with the current user's `launchd`. Power requests run outside the requesting conversation. The job wakes on ledger changes and checks for missed events and idle deadlines once a minute. It starts a stopped guest only on demand. It does **not** take ownership of a VM that was already running. For a clean transition, save work and shut that guest down normally before requesting its next lease.

By default, a manager-started guest pauses after 10 idle minutes. After 30 idle minutes it resumes if needed to request a graceful shutdown. Pass `--pause-after SECONDS` and `--stop-after SECONDS` after the VM name at install time; `0` disables the corresponding action. A fresh boot can require a human login. Hold a runtime lease during manual work; the manager cannot infer unsaved work from the guest. It never forces power-off.

To disable automation for `default`, unload the job and move its property list out of `~/Library/LaunchAgents`:

```sh
plist="$HOME/Library/LaunchAgents/dev.deltaiota.terminal-mac-manager.default.plist"
launchctl bootout "gui/$(id -u)" "$plist"
mv -i "$plist" "$HOME/"
```

**Scope:** this is coordination for cooperating agents under one macOS account, not a security boundary. Raw terminal-mac, direct host access, or a shared MCP connection can circumvent exclusive use. Existing `agent.lock` holders block managed actions. Store only non-sensitive labels and task summaries.

## Development

```sh
swift test
swift run tmm --help
```

Tests use temporary state directories and do not require an active VM. Set `TERMINAL_MAC_BIN` to an absolute terminal-mac executable if it is not in `~/.local/bin` or `PATH`.
