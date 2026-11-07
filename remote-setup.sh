#!/bin/sh
VJ_VERSION=3
# vibe-jump remote setup. Run on the VM:  ssh <opts> user@host 'sh -s' < remote-setup.sh
# Idempotent. Installs (1) a claude() wrapper block in ~/.bashrc (and ~/.zshrc if present),
# (2) a tmux.conf block, (3) ~/.config/vibe-jump/version. Old vibe-jump blocks are replaced.
# POSIX sh, no sed -i (works on Linux, macOS, FreeBSD).

# vj_strip <file> <start-marker> <end-marker>: remove the marked block(s); an unterminated
# start marker leaves the following lines untouched.
vj_strip() {
  [ -f "$1" ] || return 0
  awk -v s="$2" -v e="$3" '
    !skip && $0 == s { skip = 1; buf = ""; next }
    skip { buf = buf $0 "\n"; if ($0 == e) { skip = 0; buf = "" } ; next }
    { print }
    END { if (skip) printf "%s", buf }
  ' "$1" > "$1.vj.$$" && cat "$1.vj.$$" > "$1"
  rm -f "$1.vj.$$"
}

# vj_nl <file>: make sure the file ends with a newline (or is empty)
vj_nl() {
  if [ -s "$1" ] && [ -n "$(tail -c1 "$1" 2>/dev/null)" ]; then echo >> "$1"; fi
}

# ---- 1. shell rc files ----------------------------------------------------------------
BASHRC="$HOME/.bashrc"
[ -e "$BASHRC" ] || : > "$BASHRC"
[ -e "$BASHRC.vibe-jump.bak" ] || cp "$BASHRC" "$BASHRC.vibe-jump.bak"
[ -f "$HOME/.zshrc" ] && { [ -e "$HOME/.zshrc.vibe-jump.bak" ] || cp "$HOME/.zshrc" "$HOME/.zshrc.vibe-jump.bak"; }

vj_rc_block() {
cat <<'VJ_RC_BLOCK'
# >>> vibe-jump >>>
# claude() starts Claude Code inside a NEW tmux session, so Vibe Island can jump back to it.
# Escape hatches: `command claude ...` or `VIBE_JUMP_NO_TMUX=1 claude ...` skip the wrapper.
__vj_should_wrap() {
  [ -z "${TMUX:-}" ] || return 1
  if [ -z "${__VJ_ASSUME_TTY:-}" ]; then   # __VJ_ASSUME_TTY: test hook only
    [ -t 0 ] && [ -t 1 ] || return 1
  fi
  command -v tmux >/dev/null 2>&1 || return 1
  [ -z "${VIBE_JUMP_NO_TMUX:-}" ] || return 1
  local __vj_a
  for __vj_a in "$@"; do
    case "$__vj_a" in
      -p|--print|-h|--help|-v|--version|--output-format*|--input-format*) return 1 ;;
    esac
  done
  for __vj_a in "$@"; do
    case "$__vj_a" in
      -*) ;;
      agents|attach|auth|auto-mode|doctor|gateway|import|install|kill|logs|mcp|plugin|plugins|purge|respawn|rm|setup-token|stop|ultrareview|update|upgrade|config|migrate-installer|remote-control) return 1 ;;
      *) return 0 ;;
    esac
  done
  return 0
}

__vj_exported_names() {
  if [ -n "${BASH_VERSION:-}" ]; then compgen -e
  else eval 'print -rl -- ${(k)parameters[(R)*export*]}'; fi
}

# __vj_q <value>: print value single-quoted for sh (keeps newlines; ' becomes '\'')
__vj_q() {
  local __vj_rest="$1" __vj_out=""
  while case "$__vj_rest" in *\'*) true ;; *) false ;; esac; do
    __vj_out="$__vj_out${__vj_rest%%\'*}'\\''"
    __vj_rest="${__vj_rest#*\'}"
  done
  printf "'%s'" "$__vj_out$__vj_rest"
}

claude() {
  local __vj_bin __vj_base __vj_name __vj_n __vj_k __vj_v __vj_envf
  if ! __vj_should_wrap "$@"; then command claude "$@"; return; fi
  if [ -n "${BASH_VERSION:-}" ]; then __vj_bin="$(type -P claude)"; else __vj_bin="$(whence -p claude)"; fi
  if [ -z "$__vj_bin" ]; then command claude "$@"; return; fi
  __vj_base="claude-$(printf '%s' "$(basename "$PWD")" | tr -c 'A-Za-z0-9_-' '_')"
  __vj_name="$__vj_base"; __vj_n=2
  while tmux has-session -t "=$__vj_name" 2>/dev/null; do
    __vj_name="$__vj_base-$__vj_n"; __vj_n=$((__vj_n + 1))
  done
  # Pass PATH/auth env to the new pane through a private file, never on a command line
  # (argv of the long-lived tmux client is readable by other users via ps).
  __vj_envf="$(umask 077; mktemp "${TMPDIR:-/tmp}/vj-env.XXXXXX")" || { command claude "$@"; return; }
  for __vj_k in $(__vj_exported_names); do
    case "$__vj_k" in
      PATH|ANTHROPIC_*|CLAUDE_*) ;;
      *) continue ;;
    esac
    case "$__vj_k" in *[!A-Za-z0-9_]*|[0-9]*) continue ;; esac
    eval "__vj_v=\${$__vj_k}"
    printf 'export %s=%s\n' "$__vj_k" "$(__vj_q "$__vj_v")" >> "$__vj_envf"
  done
  tmux new-session -s "$__vj_name" -c "$PWD" sh -c '. "$1"; rm -f "$1"; shift; exec "$@"' vj-env "$__vj_envf" "$__vj_bin" "$@"
  rm -f "$__vj_envf"
}
# back-compat with the old helper
cct() { claude "$@"; }
# <<< vibe-jump <<<
VJ_RC_BLOCK
}

vj_install_rc() {
  vj_strip "$1" '# >>> vibe-jump cct >>>' '# <<< vibe-jump cct <<<'
  vj_strip "$1" '# >>> vibe-jump >>>' '# <<< vibe-jump <<<'
  vj_nl "$1"
  vj_rc_block >> "$1"
}
vj_install_rc "$BASHRC"
[ -f "$HOME/.zshrc" ] && vj_install_rc "$HOME/.zshrc"

# ---- 2. tmux.conf ---------------------------------------------------------------------
TMUXCONF="$HOME/.tmux.conf"
if [ -f "$TMUXCONF" ]; then
  # back up the user's original only (never a file we already modified)
  grep -q '^# >>> vibe-jump >>>$' "$TMUXCONF" || [ -e "$TMUXCONF.vibe-jump.bak" ] || cp "$TMUXCONF" "$TMUXCONF.vibe-jump.bak"
else
  : > "$TMUXCONF"
fi
vj_strip "$TMUXCONF" '# >>> vibe-jump >>>' '# <<< vibe-jump <<<'
vj_nl "$TMUXCONF"
cat >> "$TMUXCONF" <<'VJ_TMUX_BLOCK'
# >>> vibe-jump >>>
# Claude Code inside tmux: https://code.claude.com/docs/en/terminal-config#configure-tmux
set -g allow-passthrough on
set -g focus-events on
set -s extended-keys on
set -as terminal-features 'xterm*:extkeys'
# <<< vibe-jump <<<
VJ_TMUX_BLOCK
if command -v tmux >/dev/null 2>&1 && tmux ls >/dev/null 2>&1; then
  tmux source-file "$TMUXCONF" >/dev/null 2>&1 || true
fi

# ---- 3. version stamp -----------------------------------------------------------------
mkdir -p "$HOME/.config/vibe-jump"
echo "$VJ_VERSION" > "$HOME/.config/vibe-jump/version"

if command -v tmux >/dev/null 2>&1; then VJ_TMUX=yes; else VJ_TMUX=no; fi
echo "VJ_SETUP_OK version=$VJ_VERSION tmux=$VJ_TMUX"
