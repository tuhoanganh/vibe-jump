#!/bin/bash
# Prototype: turn VibeJump's menu bar creature into Telegram avatar previews.
# usage: creature-encode.sh <VibeJump binary> <outdir>
# Renders the real IndicatorFrame dots with `--render-creature`, then encodes one avatar MP4 and one fallback JPG
# per variant, records ffprobe facts, and writes a preview page. Calls no Telegram API and reads no user state.
set -euo pipefail

BIN="${1:?usage: creature-encode.sh <VibeJump binary> <outdir>}"
OUT="${2:?usage: creature-encode.sh <VibeJump binary> <outdir>}"
FFMPEG="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"
FFPROBE="${FFPROBE:-/opt/homebrew/bin/ffprobe}"
FPS=12

# name | background | ink (RRGGBB or "state")
VARIANTS=(
  "A-indigo|2B3A8C|FFFFFF"
  "B-ember|B4532A|FFFFFF"
  "C-graphite-state|14161C|state"
)
# state:first-frame:count. Total must stay at or under 10 s (120 frames at 12 fps).
SEQUENCE=(idle:0:36 working:0:24 waiting:0:24 done:0:24)

total=0
for seg in "${SEQUENCE[@]}"; do total=$((total + ${seg##*:})); done
if ((total > 10 * FPS)); then echo "sequence is $total frames, over 10 s" >&2; exit 1; fi

mkdir -p "$OUT/mp4" "$OUT/jpg"
WORK="$OUT/.work"
rm -rf "$WORK"
mkdir -p "$WORK"
FACTS="$OUT/facts.tsv"
printf 'file\tcodec\tprofile\tpix_fmt\twidth\theight\tfps\tframes\tduration_s\tbytes\taudio_streams\n' > "$FACTS"

for spec in "${VARIANTS[@]}"; do
  IFS='|' read -r name bg ink <<< "$spec"
  frames="$WORK/$name/frames"
  seq="$WORK/$name/seq"
  mkdir -p "$seq"
  "$BIN" --render-creature "$frames" --bg "$bg" --ink "$ink" > /dev/null

  n=0
  for seg in "${SEQUENCE[@]}"; do
    IFS=: read -r state first count <<< "$seg"
    for ((i = 0; i < count; i++)); do
      ln -s "$frames/$state/$(printf 'frame-%04d.png' $((first + i)))" "$seq/$(printf '%04d.png' "$n")"
      n=$((n + 1))
    done
  done

  mp4="$OUT/mp4/creature-$name.mp4"
  "$FFMPEG" -v error -y -framerate "$FPS" -i "$seq/%04d.png" \
    -c:v libx264 -preset veryslow -tune animation -crf 20 -profile:v high -pix_fmt yuv420p \
    -r "$FPS" -g "$FPS" -movflags +faststart -an "$mp4"

  "$FFMPEG" -v error -y -i "$frames/working/frame-0006.png" -q:v 2 -update 1 "$OUT/jpg/creature-$name.jpg"

  v=$("$FFPROBE" -v error -select_streams v:0 -count_frames \
    -show_entries stream=codec_name,profile,pix_fmt,width,height,r_frame_rate,nb_read_frames -of csv=p=0 "$mp4")
  d=$("$FFPROBE" -v error -show_entries format=duration -of csv=p=0 "$mp4")
  a=$("$FFPROBE" -v error -select_streams a -show_entries stream=index -of csv=p=0 "$mp4" | wc -l | tr -d ' ')
  bytes=$(stat -f %z "$mp4")
  # ffprobe prints stream fields in its own order, not the order requested.
  IFS=, read -r codec profile w h pix rate nframes <<< "$v"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "mp4/creature-$name.mp4" "$codec" "$profile" "$pix" "$w" "$h" "$rate" "$nframes" "$d" "$bytes" "$a" >> "$FACTS"
  jb=$(stat -f %z "$OUT/jpg/creature-$name.jpg")
  jw=$("$FFPROBE" -v error -show_entries stream=codec_name,width,height -of csv=p=0 "$OUT/jpg/creature-$name.jpg")
  printf '%s\t%s\t\t\t\t\t\t\t\t%s\t\n' "jpg/creature-$name.jpg" "${jw%%,*}" "$jb" >> "$FACTS"
done

rows=""
cards=""
while IFS=$'\t' read -r file codec profile pix w h rate nframes dur bytes audio; do
  [ "$file" = file ] && continue
  rows+="<tr><td>$file</td><td>$codec</td><td>$profile</td><td>$pix</td><td>${w}x${h}</td><td>$rate</td><td>$nframes</td><td>$dur</td><td>$bytes</td><td>$audio</td></tr>"
done < "$FACTS"

for spec in "${VARIANTS[@]}"; do
  IFS='|' read -r name bg ink <<< "$spec"
  vid="<video src=\"mp4/creature-$name.mp4\" autoplay loop muted playsinline></video>"
  cards+="<section><h2>$name <small>#$bg, ink $ink</small></h2><div class=row>
    <figure class=sq>$vid<figcaption>MP4, square</figcaption></figure>
    <figure class=c160>$vid<figcaption>circle 160</figcaption></figure>
    <figure class=c64>$vid<figcaption>64</figcaption></figure>
    <figure class=c40>$vid<figcaption>40 (chat size)</figcaption></figure>
    <figure class=c160><img src=\"jpg/creature-$name.jpg\" alt=\"\"><figcaption>JPG fallback</figcaption></figure>
  </div></section>"
done

cat > "$OUT/index.html" <<HTML
<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>Creature avatar preview</title>
<style>
:root{color-scheme:light dark;--bg:#fff;--fg:#111;--line:#8884}
@media(prefers-color-scheme:dark){:root{--bg:#16181d;--fg:#eee}}
body{margin:0;padding:16px;background:var(--bg);color:var(--fg);font:14px/1.4 system-ui,sans-serif}
h1{font-size:20px}h2{font-size:16px;margin:24px 0 8px}small{opacity:.6;font-weight:400}
.row{display:flex;flex-wrap:wrap;gap:16px;align-items:flex-end}
figure{margin:0;text-align:center}figcaption{font-size:12px;opacity:.7;margin-top:4px}
figure video,figure img{display:block;image-rendering:pixelated}
.sq video{width:240px;height:240px}
.c160 video,.c160 img{width:160px;height:160px;border-radius:50%}
.c64 video{width:64px;height:64px;border-radius:50%}
.c40 video{width:40px;height:40px;border-radius:50%}
table{border-collapse:collapse;font-size:12px;display:block;overflow-x:auto}
td,th{border:1px solid var(--line);padding:3px 8px;text-align:left;white-space:nowrap}
p{max-width:60ch}
</style>
<h1>VibeJump creature as a Telegram avatar</h1>
<p>Each clip cycles idle, working, waiting, done (${total} frames, $((total / FPS)) s at ${FPS} fps), then loops. The round crops are what Telegram shows beside a bot's messages.</p>
$cards
<h2>ffprobe facts</h2>
<table><tr><th>file<th>codec<th>profile<th>pix_fmt<th>size<th>fps<th>frames<th>seconds<th>bytes<th>audio</tr>$rows</table>
HTML

if [ -z "${KEEP_FRAMES:-}" ]; then rm -rf "$WORK"; fi
echo "wrote $OUT/index.html"
cat "$FACTS"
