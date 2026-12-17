#!/bin/bash
# stub-claude-check.sh: drives stub-claude.sh's question dialog through the key sequences measured on Claude
# Code 2.1.345 and diffs each screen, from the dialog's rule down, against the real capture in
# fixtures/claude-2.1.345. It needs tmux, so bridge-test.sh runs it on the Remote Machine. Prints only the screens that
# differ and exits 1 when any does.
HERE="$(cd "$(dirname "$0")" && pwd)"
FX="$HERE/fixtures/claude-2.1.345"
W="$(mktemp -d "${TMPDIR:-/tmp}/vj-stub-check.XXXXXX")" || exit 1
S="tmux -L vj-stub-check"
trap '$S kill-server 2>/dev/null; rm -rf "$W"' EXIT
mkdir -p "$W/st"
$S new-session -d -s stub -x 240 -y 60 "sh $HERE/stub-claude.sh $W/st"
sleep 0.5
pane=$($S list-panes -t stub -F '#{pane_id}')
n=${pane#%}
fails=0

dialog() { sed 's/─\{10,\}/RULE/' | awk '{a[NR]=$0} /^RULE$/{r=NR} NF{l=NR} END{for(i=r;i<=l;i++) print a[i]}'; }
same() {
  sleep 0.5
  if ! diff <($S capture-pane -p -t "$pane" | dialog) <(dialog < "$FX/$1.txt") > "$W/d.txt"; then
    echo "DIFF $1"; cat "$W/d.txt"; fails=$((fails + 1))
  fi
}
keys() { local k; for k in "$@"; do $S send-keys -t "$pane" "$k"; sleep 0.15; done; }
paste() { printf %s "$1" | $S load-buffer -b t -; $S paste-buffer -p -d -b t -t "$pane"; sleep 0.3; }
ask() { printf '%s\n' "$1" > "$W/st/$n.question"; sleep 1.2; }
ended() {   # <answered line>: the dialog closed with that outcome
  sleep 0.6
  if [ -e "$W/st/$n.question" ] || [ "$(tail -1 "$W/st/$n.answered")" != "$1" ]; then
    echo "OUTCOME $(tail -1 "$W/st/$n.answered" 2>/dev/null), expected $1"; fails=$((fails + 1))
  fi
}

CITY='{"questions":[{"question":"Which city for the trip?","header":"City","multiSelect":false,"options":[{"label":"Hanoi"},{"label":"Hue"},{"label":"Saigon"}]}]}'
SNACKS='{"questions":[{"question":"Which snacks to pack?","header":"Snacks","multiSelect":true,"options":[{"label":"Banh mi"},{"label":"Pho"},{"label":"Che"},{"label":"Xoi"}]}]}'
COLOR3='{"questions":[{"question":"Pick a color?","header":"Color","multiSelect":false,"options":[{"label":"Red"},{"label":"Blue"}]},{"question":"Pick letters?","header":"Letters","multiSelect":true,"options":[{"label":"A"},{"label":"B"},{"label":"C"}]},{"question":"Type a word?","header":"Word","multiSelect":false,"options":[{"label":"Foo"},{"label":"Bar"}]}]}'
STOP2='{"questions":[{"question":"Where to stop?","header":"Stop","multiSelect":false,"options":[{"label":"Hue"},{"label":"Hoi An"}]},{"question":"Which seasonings?","header":"Season","multiSelect":true,"options":[{"label":"Salt, pepper"},{"label":"Fish sauce"},{"label":"Chili"}]}]}'
TWO='{"questions":[{"question":"Pick one?","header":"One","multiSelect":false,"options":[{"label":"X"},{"label":"Y"}]},{"question":"Pick some?","header":"Some","multiSelect":true,"options":[{"label":"P"},{"label":"Q"}]}]}'

ask "$CITY"; same a01-shown
keys Down; same a02-down
keys Down Down; same a04-down-free
keys Enter; same e05-enter-empty
keys Down; same a05-down-past
keys Up Up; same a07-up
keys Down Down; paste "Da Lat"; same e10-pasted
keys Enter; ended '{"answers": ["Da Lat"]}'

ask "$SNACKS"; same b01-shown
keys Enter; same b02-enter1
keys Down Down Enter Enter; same b06-enter-che-off
keys Enter Down Down; same b09-down-free
keys Down; same b10-down-submit
keys Enter; ended '{"answers": [["Banh mi", "Che"]]}'

ask "$SNACKS"; keys Enter Down Down Down Down; paste "Banh cuon"; same d17-pasted
keys Enter; same d18-enter-free
keys Enter; ended '{"answers": [["Banh mi", "Banh cuon"]]}'

ask "$SNACKS"; keys Down Down Down Down Enter; same e26-enter-empty-multi
keys Enter; same e29-after
keys Down; same e30-down-cancel
keys Enter; ended '{"declined": "cancel"}'

ask "$COLOR3"; same c01-shown
keys Enter; same c02-enter-red
keys Enter Down Down Enter; same c06-enter-c
keys Down Down; same c08-next
keys Enter; same c09-enter-next
keys Down Down; paste "Quux"; same c12-pasted
keys Enter; same c13-review
keys Enter; ended '{"answers": ["Red", ["A", "C"], "Quux"]}'

ask "$STOP2"; keys Down Down; paste "Hue, then Hoi An"; same g04-pasted
keys Enter Enter Down Down Enter Down; paste "lime, mint"; same g11-pasted
keys Down Enter; same g13-review
keys Enter; ended '{"answers": ["Hue, then Hoi An", ["Salt, pepper", "Chili", "lime, mint"]]}'

ask "$TWO"; keys Enter Enter Down Down; paste 'say "hi", ok'; keys Down Enter; same h08-review
keys Enter; ended '{"answers": ["X", ["P", "say \"hi\", ok"]]}'
ask "$TWO"; keys Enter Enter Down Down; paste 'say "hi" \ back'; keys Down Enter; same i08-review
keys Enter; ended '{"answers": ["X", ["P", "say \"hi\" \\ back"]]}'
ask "$TWO"; keys Down Down; paste 'a "q", b'; same j04-pasted
keys Enter Down Down; paste 'back\slash'; keys Down Enter; same j10-review
keys Enter; ended '{"answers": ["a \"q\", b", ["back\\slash"]]}'

if [ "$(wc -l < "$W/st/$n.empty" 2>/dev/null)" != 2 ]; then
  echo "EMPTY the stub should have recorded the two Enters on an empty row"; fails=$((fails + 1))
fi
[ "$fails" -eq 0 ]
