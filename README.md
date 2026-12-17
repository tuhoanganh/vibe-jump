# vibe-jump

Makes clicks in Vibe Island jump to the right iTerm2 tab.

- Local session: focuses the iTerm2 tab (or the tmux client tab).
- Remote Machine session running in tmux: focuses the existing `ssh ... tmux attach` tab, or opens a new tab that attaches.
- Remote session not in tmux: opens a tab with a shell on the Remote Machine in the session's directory, and says so.

Vibe Island calls `vibejump://focus?...`; the `VibeJump.app` applet hands the URL to `~/.local/bin/vibe-jump`.

## Install

    ./install.sh        # once; local only

It builds and registers the applet, installs `vibe-jump` and `remote-setup.sh`, copies the Vibe Island
integration (`iterm2.json`), then runs `vibe-jump --sync --force` to set up every Remote Machine. Restart Vibe Island afterwards.

## How hosts are found (no step on each Remote Machine)

In order, deduplicated by `user@host`:

1. `~/.config/vibe-jump/remotes.json`, written by VibeJump's Remote Machines settings, including each host's `sshOptions` (`-p`, `-i`, `-J`, `-o ...`; allowlisted only). A host with `connect` false is listed but not contacted.
2. Optional `~/.config/vibe-jump/hosts` (one `user@host` or ssh alias per line) for hosts not in the list.

`vibe-jump --hosts` prints the resolved list with options, and `connect=no` for a disconnected host.

## What gets changed on a Remote Machine

`vibe-jump --sync` (also started in the background after each click, throttled) runs `remote-setup.sh` on any Remote Machine whose
`~/.config/vibe-jump/version` is older than the current version:

- `~/.bashrc` (and `~/.zshrc` if present): a `# >>> vibe-jump >>>` block with a `claude()` wrapper that starts Claude Code in a new tmux session (`claude-<dir>`, then `-2`, `-3`, ...). Old `vibe-jump cct` blocks are removed.
- `~/.tmux.conf`: a `# >>> vibe-jump >>>` block (passthrough, focus events, extended keys).
- `~/.config/vibe-jump/version`.
- Backups, made once: `~/.bashrc.vibe-jump.bak` (also `.zshrc` / `.tmux.conf` equivalents if they existed).

Remote Machines set up by `vibe-jump --sync` also get VibeJump hooks in `~/.claude/settings.json` (backup `settings.json.vibejump-<time>.bak` next to it before any change). They stay silent unless the VibeJump tunnel is up, because the tunnel writes the `~/.config/vibe-jump/hook.curlrc` they need. Remove them with `remote-setup.sh --uninstall`, which `./uninstall.sh` runs on every Remote Machine. `--uninstall-hooks` removes only the hooks and the statusLine wrapper. The `PermissionRequest` hook passes the reply through and waits up to a day, so a VibeJump card can answer Allow or Deny; the other hooks still discard the reply.

## Find sessions Vibe Island has hidden

Vibe Island removes a remote session from its list after 2 hours without hook events (log: `cleanup: session ... remote idle 7202s > 7200s -> removing`). Claude keeps running in tmux on the Remote Machine; only the list entry is gone.

- `vibe-jump --list` queries every host in parallel (read-only) and prints a table of Claude tmux sessions: host, session, pane, attached, idle time, folder. Unreachable hosts are listed as `host: unreachable`.
- Launching `VibeJump.app` (Spotlight, Raycast: "VibeJump") runs `vibe-jump --pick`: a chooser lists those sessions, and your choice focuses the existing iTerm2 tab or opens a new one that attaches.
- Hotkey: open the macOS Shortcuts app, create a shortcut with the "Open App" action set to VibeJump, then in the shortcut's details (the "i" button) set a keyboard shortcut.

- New tabs run `vibe-jump --exec-attach` (or `--exec-shell` for sessions not in tmux) instead of typing a long ssh command. The tab and window title is `<IP or host> — <session>` (a leading `claude-` is dropped), e.g. `192.0.2.10 — my-project`. The picker and `--list` use the same label.
- When you detach from tmux normally, the tab closes. If ssh fails, the tab prints `couldn't attach ... (ssh exit N). Press Enter to close.` and waits, so you can read the error. Re-run `./install.sh` after updating so the installed `vibe-jump` knows these modes.

## Engine commands (used by the VibeJump app)

- `vibe-jump --list --json` prints one JSON object (`version`, `generatedAt`, `hosts`, `sessions`) with each session's host, tmux session, pane, attached flag, activity epoch, cwd, pane title and `status` (`idle`, `working`, `unknown`; inferred from the Claude Code terminal title).
- `vibe-jump --attach <host> <session> <pane>` focuses the existing iTerm2 tab or opens a new one, like a click.
- `vibe-jump --new <host> <dir>` opens an iTerm2 tab that starts Claude in `<dir>` (absolute, `~`, or `~/sub`) in a new tmux session. It first brings the Remote Machine's setup up to date.
- `vibe-jump --shell <host> <dir>` opens an iTerm2 tab with a plain login shell on the Remote Machine in `<dir>` (absolute, `~`, or `~/sub`), with no Claude and no setup sync. The app's SSH option runs it with `~`.
- `vibe-jump --kill <host> <pane>` kills a Claude pane on the Remote Machine (refused for non-Claude panes) and prints `{"ok":true}` or `{"ok":false,"error":"..."}`.

## Escape hatches

On the Remote Machine: `command claude ...` or `VIBE_JUMP_NO_TMUX=1 claude ...` run Claude directly. The wrapper also skips
non-interactive use (`-p`, `--version`, subcommands like `mcp`, ...) and when already inside tmux.

## Menu bar creature

The menu bar shows the same pixel creature as the session cards, for the most urgent session status, next to the session count. With nothing urgent it sleeps in the menu bar's own text color. Other states use the card colors and play the card animation. With Reduce Motion on, it holds still.

## Debugging

- Log: `~/Library/Logs/vibe-jump.log` (override with `VIBE_JUMP_LOG`).
- `VIBE_JUMP_DRYRUN=1 vibe-jump '<url>'` logs the osascript/ssh actions instead of doing them. With `--pick`, `VIBE_JUMP_PICK_CHOICE=<n>` (dry run only) skips the dialog and picks row n.
- Force a resync: `vibe-jump --sync --force [user@host]`. Stamps live in `~/Library/Caches/vibe-jump/`.

## Uninstall

Run `./uninstall.sh` from this repo. It removes what `install.sh`, the app and `vibe-jump --sync` added, on this Local Machine and on every Remote Machine. It keeps the settings backups.

On this Local Machine it runs these steps in order.

1. Stop the running app and its tunnels.
2. Remove the Claude Code hooks and statusLine wrapper.
3. Remove the login item.
4. Remove every saved OmniRoute key.
5. Remove the app preferences.
6. Reset the privacy permissions.
7. Delete `VibeJump.app`.
8. Delete the engine.
9. Delete the config.
10. Delete the installed `remote-setup.sh` copy.
11. Delete the caches.
12. Delete the support files.
13. Delete the log.
14. Close the shared ssh connections.
15. Delete the Vibe Island `iterm2.json`, only when it is VibeJump's.

On each Remote Machine it removes the hooks, the statusLine wrapper, the rc and tmux blocks, and `~/.config/vibe-jump`.

It keeps `~/.claude/settings.json.vibejump-*.bak` and, on the Remote Machines, `*.vibe-jump.bak`.

`./uninstall.sh --list-targets` prints the processes it would stop. It stops none.

The app does steps 2 to 5. If the installed app is older than this script, the script never runs it. It builds the app from this repo, uses that build, then deletes the build. Without `swift`, or if that build fails, it reports the hooks as failed and exits 1. It then keeps `VibeJump.app` and the support files, because `~/.claude/settings.json` still uses them. Run `./install.sh`, then `./uninstall.sh` again.

If a Remote Machine is unreachable, the script keeps the engine and the host list, prints that Remote Machine's command, and exits 1. The command is `ssh <host> 'sh -s -- --uninstall' < remote-setup.sh`. Run `./uninstall.sh` again later.

`--uninstall-hooks` still removes only the hooks and the statusLine wrapper.

Restart Vibe Island when the script says to.
