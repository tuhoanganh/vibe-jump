#!/bin/bash
# Regenerates the two committed Telegram avatar MP4s from the real menu bar creature.
# usage: creature-build.sh <VibeJump binary> [--check]
# --check renders into a temp dir and fails when either committed file differs.
# Rendering needs /opt/homebrew/bin/ffmpeg and ffprobe, or FFMPEG/FFPROBE in the environment.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)/Resources/creature"
BIN="${1:?usage: creature-build.sh <VibeJump binary> [--check]}"
CHECK="${2:-}"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/vj-creature.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT

"$(dirname "$0")/creature-encode.sh" "$BIN" "$OUT" > /dev/null

rc=0
mkdir -p "$DIR"
for name in creature-A-indigo.mp4 creature-B-ember.mp4; do
  if [[ "$CHECK" == "--check" ]]; then
    if cmp -s "$OUT/mp4/$name" "$DIR/$name"; then
      echo "same $name"
    else
      echo "differs $name"
      rc=1
    fi
  else
    cp "$OUT/mp4/$name" "$DIR/$name"
    echo "wrote $DIR/$name"
  fi
done
exit $rc
