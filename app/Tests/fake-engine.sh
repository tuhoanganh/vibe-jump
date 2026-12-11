#!/bin/zsh
# Stand-in for the vibe-jump engine. FAKE_MODE: ok (default) | fail | garbage | slow | killfail | focusfail | agentsfail | planrepro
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
{"version":1,"generatedAt":$now,"remoteSetupVersion":11,
 "hosts":[
  {"key":"user@192.0.2.10","label":"192.0.2.10","source":"remotes","reachable":true,"connect":true,"setupVersion":11},
  {"key":"dev@192.0.2.11","label":"192.0.2.11","source":"remotes","reachable":true,"connect":true,"setupVersion":10},
  {"key":"old@192.0.2.12","label":"192.0.2.12","source":"file","reachable":false,"connect":true}],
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
  --focus-iterm)
    if [[ "${FAKE_MODE:-ok}" == focusfail ]]; then print -u2 "iTerm2 tab not found"; exit 1; fi
    ;;
  --local-agents)
    if [[ "${FAKE_MODE:-ok}" == agentsfail ]]; then print -u2 "claude agents failed"; exit 1; fi
    if [[ "${FAKE_MODE:-ok}" == planrepro ]]; then
      print '[{"pid":4242,"cwd":"/Users/user/Dropbox/git/svtech/grafana-entities","kind":"interactive","startedAt":1,"sessionId":"planrepro","name":"grafana-entities-24","status":"idle"}]'
      exit 0
    fi
    cat <<JSON
[
 {"pid":1001,"id":"0badf00d","cwd":"/work/bg-one","kind":"background","startedAt":1,"sessionId":"0badf00d-aaaa-bbbb-cccc-000000000001","name":"nightly-sweep","status":"busy","state":"working"},
 {"pid":1002,"id":"zzzz","cwd":"/work/bg-two","kind":"background","startedAt":2,"sessionId":"bgbadid-0000","name":"broken-id","status":"idle","state":"idle"},
 {"pid":1004,"id":"0BADF00D","cwd":"/work/bg-three","kind":"background","startedAt":4,"sessionId":"bgbadid-0002","name":"upper-id","status":"idle","state":"idle"},
 {"pid":1003,"cwd":"/work/inter","kind":"interactive","startedAt":3,"sessionId":"interactive-0001","name":"listed-interactive","status":"idle"}
]
JSON
    ;;
  --attach-bg) ;;
  --bridge-notify)
    cat >/dev/null
    print VJ_NOTIFY_OK
    ;;
  --bridge-setup)
    env_lines=( ${(f)"$(cat)"} )
    print -r -- "$(date +%H:%M:%S) stdin ${(@)env_lines%%=*}" >> "$LOG"
    if [[ "${FAKE_MODE:-ok}" == setupfail ]]; then
      print "VJ_SETUP_OK version=11 tmux=unchanged curl=unchanged hooks=unchanged statusline=unchanged bridge=skipped-no-python3"
      print "VJ_BRIDGE_FAIL bridge-not-running"
      exit 1
    fi
    print "VJ_SETUP_OK version=11 tmux=unchanged curl=unchanged hooks=unchanged statusline=unchanged bridge=systemd"
    ;;
  --bridge-uninstall)
    if [[ "${FAKE_MODE:-ok}" == uninstallfail ]]; then print "VJ_BRIDGE_UNINSTALL_FAIL unreachable"; exit 1; fi
    print "VJ_BRIDGE_UNINSTALL_OK service=removed hooks=removed"
    ;;
  --tunnel)
    print -r -- "pid $$ $*" >> "$LOG"
    case "$2" in
      up@*) print -u2 "Allocated port 40001 for remote forward to 127.0.0.1:$3"
            read -r -t 5 line && print -r -- "stdin $2 $line" >> "$LOG"
            exec cat >/dev/null ;;
      busy@*) print -u2 "Error: remote port forwarding failed for listen port 0"; exit 255 ;;
      flaky@*) print -u2 "Allocated port 40001 for remote forward to 127.0.0.1:$3"
               read -r -t 5 line && print -r -- "stdin $2 $line" >> "$LOG"
               sleep 0.4
               print -u2 "Timeout, server flaky not responding."; exit 255 ;;
      silent@*) exec cat >/dev/null ;;
    esac
    ;;
  *) exit 0 ;;
esac
