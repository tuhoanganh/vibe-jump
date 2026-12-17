# VibeJump

VibeJump is a macOS menu bar app plus a Python bridge on remote Linux machines. Together they link Claude Code sessions to Telegram forum topics (and jump to the right iTerm2 tab).

- Swift app: `app/Sources/VibeJump`
- Python bridge: `app/Bridge`
- Tests: `app/Tests`. `zsh app/Tests/run-all.sh` runs every suite; `app/Tests/bridge-test.sh` runs on the Remote Machine.

Live Telegram checks: use the project skill `.claude/skills/live-test` (/live-test).
