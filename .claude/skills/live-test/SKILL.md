---
name: live-test
description: "Run the VibeJump Telegram bridge live test on the Local Machine and the Remote Machine: start test Claude sessions, drive Telegram Desktop to send each command, check the bridge logs and screens, report a pass/fail table, clean up. Use after an install when a slice needs a live check, or for /live-test."
---

# VibeJump live test

## When

Run after the owner runs `./install.sh` for a slice that changes Telegram behaviour.

## Flow

1. Prepare everything first: confirm the install, start the test sessions (below), send one short prompt to each so its topic is created, and find the thread ids in the logs (`tg topic` lines).
2. Ask the owner ONE AskUserQuestion. Say which steps will run and ask them to keep hands off the Local Machine keyboard and mouse.
3. Run every step with no further confirmations. Report one table at the end.

## Sessions

Local Machine: open a new iTerm2 window with AppleScript:

    create window with default profile command "/bin/zsh -lc 'cd <mktemp -d /tmp/vj-live.XXXXXX> && claude --permission-mode default; sleep 5'"

Keep the session's `unique ID`. Read the screen and type with small AppleScripts that loop over windows, tabs and sessions and match `unique ID`. Reading returns `contents`. Writing uses `write text <body> newline NO`, then `character id 13` for Enter.

Remote Machine (`ssh juniper@10.98.99.100`): claude is not on PATH for non-login shells, so wrap it in `bash -lc`:

    tmux new-session -d -s vjrc -c <mktemp dir> "bash -lc \"claude --permission-mode default; sleep 30\""

Type with `tmux load-buffer -`, `paste-buffer`, then `send-keys Enter`. Read with `tmux capture-pane -p`.

## Driving Telegram Desktop (macOS app "Telegram")

- Open a topic: `open "tg://privatepost?channel=<chat id without -100>&post=<thread>&thread=<thread>"`. Get the chat id from `defaults read local.vibejump telegram.chatId`.
- Send a message with osascript: save the clipboard, set it to the message, activate Telegram, press Cmd+V through System Events, press key code 36 (Return), restore the clipboard.
- Wait about 5 s between steps.
- For busy-state steps, use a long prompt (for example "Write a 1500-word story about X, then list 40 facts about X"). Send the next command 5-7 s later, and check the screen shows a spinner line first.
- Inline buttons (for example /kill Confirm) could not be clicked by script (System Events click failed, -609). Ask the owner to press it, or skip and report.

## Steps per topic (Local Machine and Remote Machine)

/status, /screen, /key down, /key bogus, /rename <name>, /now while idle, /now while busy, /interrupt twice while busy (Claude must not exit), a prompt while busy (it must queue), /kill then Confirm.

- Local Machine: /kill replies that it cannot end Local Machine sessions.
- Remote Machine: a real kill needs a `claude-*` tmux session running claude directly.

Add the slice's own new behaviour as extra steps.

## Checking

- Local Machine log `~/Library/Logs/vibe-jump.log`: `tg command`, `tg command done ... <outcome>`, `tg prompt react`, `tg message post ... reply=<id>`.
- Remote Machine log `~/.config/vibe-jump/bridge/bridge.log`, read over ssh: `tg command ... name=... action=...`, `tg command done ... outcome=... busy=...`, `tg prompt ...`.
- The Remote Machine log does not record replies or reactions. Confirm those with a screenshot of the Telegram window (`screencapture -x`, then read the image).
- Grep both logs yourself after each batch. A Monitor on both logs is too noisy.
- The Remote Machine sometimes receives Telegram updates late (a 60 s long poll). If a batch lands at once, redo the busy steps one at a time.
- ssh drops on the VPN give rc 255: retry.

## Cleanup (always)

- Close only your own iTerm window, by unique ID.
- Kill only your own tmux sessions (`vjrc...`).
- Remove the temp dirs and their `~/.claude/projects/<mangled temp path>` dirs on both hosts.
- Never touch other tmux sessions (for example `claude-SVTECH-installation-automation`, `claude-tmp`).
- Never launch the VibeJump app UI with a fake HOME.
- Never put tokens or message text in logs or argv. Never write a bot token anywhere.

## Report

One table: step by host, pass or fail, with the evidence (log line or screenshot). Then list the bugs found.
