# vibe-jump

Makes clicks in Vibe Island jump to the right iTerm2 tab.

- Local session: focuses the iTerm2 tab (or the tmux client tab).
- Remote VM session running in tmux: focuses the existing `ssh ... tmux attach` tab, or opens a new tab that attaches.
- Remote session not in tmux: opens a tab with a shell on the VM in the session's directory, and says so.

Vibe Island calls `vibejump://focus?...`; the `VibeJump.app` applet hands the URL to `~/.local/bin/vibe-jump`.

## Install

    ./install.sh        # once; local only

It builds and registers the applet, installs `vibe-jump` and `remote-setup.sh`, copies the Vibe Island
integration (`iterm2.json`), then runs `vibe-jump --sync --force` to set up every VM. Restart Vibe Island afterwards.

## How hosts are found (no per-VM step)

In order, deduplicated by `user@host`:

1. Vibe Island's deployed SSH hosts (its preferences), including their `sshOptions` (`-p`, `-i`, `-J`, `-o ...`; allowlisted only).
2. `~/.vibe-island/ssh/tunnels/*.json` (`sshTarget`).
3. Optional `~/.config/vibe-jump/hosts` (one `user@host` or ssh alias per line) for hosts not deployed in Vibe Island.

`vibe-jump --hosts` prints the resolved list with options.

## What gets changed on a VM

`vibe-jump --sync` (also started in the background after each click, throttled) runs `remote-setup.sh` on any VM whose
`~/.config/vibe-jump/version` is older than the current version:

- `~/.bashrc` (and `~/.zshrc` if present): a `# >>> vibe-jump >>>` block with a `claude()` wrapper that starts Claude Code in a new tmux session (`claude-<dir>`, then `-2`, `-3`, ...). Old `vibe-jump cct` blocks are removed.
- `~/.tmux.conf`: a `# >>> vibe-jump >>>` block (passthrough, focus events, extended keys).
- `~/.config/vibe-jump/version`.
- Backups, made once: `~/.bashrc.vibe-jump.bak` (also `.zshrc` / `.tmux.conf` equivalents if they existed).

VMs set up by `vibe-jump --sync` (remote-setup v6) also get VibeJump hooks in `~/.claude/settings.json` (backup `settings.json.vibejump-<time>.bak` next to it before any change). They stay silent unless the VibeJump tunnel is up, because the tunnel writes the `~/.config/vibe-jump/hook.curlrc` they need. Remove them with `ssh <host> 'sh -s -- --uninstall-hooks' < ~/.local/share/vibe-jump/remote-setup.sh`. The `PermissionRequest` hook passes the reply through and waits up to a day, so a VibeJump card can answer Allow or Deny; the other hooks still discard the reply.

## Find sessions Vibe Island has hidden

Vibe Island removes a remote session from its list after 2 hours without hook events (log: `cleanup: session ... remote idle 7202s > 7200s -> removing`). Claude keeps running in tmux on the VM; only the list entry is gone.

- `vibe-jump --list` queries every host in parallel (read-only) and prints a table of Claude tmux sessions: host, session, pane, attached, idle time, folder. Unreachable hosts are listed as `host: unreachable`.
- Launching `VibeJump.app` (Spotlight, Raycast: "VibeJump") runs `vibe-jump --pick`: a chooser lists those sessions, and your choice focuses the existing iTerm2 tab or opens a new one that attaches.
- Hotkey: open the macOS Shortcuts app, create a shortcut with the "Open App" action set to VibeJump, then in the shortcut's details (the "i" button) set a keyboard shortcut.

- New tabs run `vibe-jump --exec-attach` (or `--exec-shell` for sessions not in tmux) instead of typing a long ssh command. The tab and window title is `<IP or host> — <session>` (a leading `claude-` is dropped), e.g. `192.0.2.10 — my-project`. The picker and `--list` use the same label.
- When you detach from tmux normally, the tab closes. If ssh fails, the tab prints `couldn't attach ... (ssh exit N). Press Enter to close.` and waits, so you can read the error. Re-run `./install.sh` after updating so the installed `vibe-jump` knows these modes.

## Engine commands (used by the VibeJump app)

- `vibe-jump --list --json` prints one JSON object (`version`, `generatedAt`, `hosts`, `sessions`) with each session's host, tmux session, pane, attached flag, activity epoch, cwd, pane title and `status` (`idle`, `working`, `unknown`; inferred from the Claude Code terminal title).
- `vibe-jump --attach <host> <session> <pane>` focuses the existing iTerm2 tab or opens a new one, like a click.
- `vibe-jump --new <host> <dir>` opens an iTerm2 tab that starts Claude in `<dir>` (absolute, `~`, or `~/sub`) in a new tmux session. It first brings the VM's setup up to date.
- `vibe-jump --shell <host> <dir>` opens an iTerm2 tab with a plain login shell on the VM in `<dir>` (absolute, `~`, or `~/sub`), with no Claude and no setup sync. The app's SSH option runs it with `~`.
- `vibe-jump --kill <host> <pane>` kills a Claude pane on the VM (refused for non-Claude panes) and prints `{"ok":true}` or `{"ok":false,"error":"..."}`.

## Escape hatches

On the VM: `command claude ...` or `VIBE_JUMP_NO_TMUX=1 claude ...` run Claude directly. The wrapper also skips
non-interactive use (`-p`, `--version`, subcommands like `mcp`, ...) and when already inside tmux.

## Custom menu bar glyph

To use your own menu bar glyph, place `glyph@1x.png` and `glyph@2x.png` (black on transparent, about 18 pt tall) in `~/Library/Application Support/VibeJump/menubar-icon/`. The app tints it with the most urgent session status and draws the same glyph on each card. Without these files the default icon and round dots are used.

## Debugging

- Log: `~/Library/Logs/vibe-jump.log` (override with `VIBE_JUMP_LOG`).
- `VIBE_JUMP_DRYRUN=1 vibe-jump '<url>'` logs the osascript/ssh actions instead of doing them. With `--pick`, `VIBE_JUMP_PICK_CHOICE=<n>` (dry run only) skips the dialog and picks row n.
- Force a resync: `vibe-jump --sync --force [user@host]`. Stamps live in `~/Library/Caches/vibe-jump/`.

## Uninstall

1. Delete `~/Applications/VibeJump.app`.
2. Delete `~/.local/bin/vibe-jump`, `~/.local/share/vibe-jump/`, `~/.config/vibe-jump/`, `~/Library/Caches/vibe-jump/`.
3. Delete `~/.vibe-island/integrations/iterm2.json` and restart Vibe Island.
4. On each VM, remove the lines between `# >>> vibe-jump >>>` and `# <<< vibe-jump <<<` in `~/.bashrc`, `~/.zshrc` and `~/.tmux.conf`, and delete `~/.config/vibe-jump/`.
