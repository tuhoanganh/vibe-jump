#!/bin/zsh
# Stand-in for the vibe-jump engine. FAKE_MODE: ok (default) | fail | garbage | slow | killfail
LOG=${FAKE_ENGINE_LOG:-/tmp/vj-fake-engine.log}
print -r -- "$(date +%H:%M:%S) $*" >> "$LOG"

case "${FAKE_MODE:-ok}" in
  fail) print -u2 "fake engine failure"; exit 3 ;;
  garbage) print "this is not json"; exit 0 ;;
  slow) sleep 5 ;;
esac

case "$1" in
  --list)
    now=$(date +%s)
    cat <<JSON
{"version":1,"generatedAt":$now,
 "hosts":[
  {"key":"user@192.0.2.10","label":"192.0.2.10","source":"prefs","reachable":true},
  {"key":"dev@192.0.2.11","label":"192.0.2.11","source":"tunnels","reachable":true},
  {"key":"old@192.0.2.12","label":"192.0.2.12","source":"hosts","reachable":false}],
 "sessions":[
  {"id":"user@192.0.2.10|%0","host":"user@192.0.2.10","hostLabel":"192.0.2.10","session":"claude-my-project","name":"my-project","pane":"%0","attached":false,"activity":$now,"cwd":"/home/user/my-project","title":"✳ Claude Code","status":"working"},
  {"id":"user@192.0.2.10|%3","host":"user@192.0.2.10","hostLabel":"192.0.2.10","session":"claude-infra-2","name":"infra-2","pane":"%3","attached":true,"activity":$((now - 7500)),"cwd":"/home/user/infra","title":"Claude Code","status":"idle"},
  {"id":"dev@192.0.2.11|%1","host":"dev@192.0.2.11","hostLabel":"192.0.2.11","session":"claude-a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row","name":"a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row","pane":"%1","attached":false,"activity":$((now - 200000)),"cwd":"/srv/dev/long","title":"","status":"mystery"}
 ]}
JSON
    ;;
  --kill)
    if [[ "${FAKE_MODE:-ok}" == killfail ]]; then print '{"ok":false,"error":"pane not found"}'; else print '{"ok":true}'; fi
    ;;
  *) exit 0 ;;
esac
