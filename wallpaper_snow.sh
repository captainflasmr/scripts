#!/bin/bash
# Play a still wallpaper with a falling-snow overlay as an mpvpaper video.
#
#   wallpaper_snow.sh <still-image>
#
# The still is composited with procedurally generated snow (12s seamless
# loop, 1920x1080@24 to match ~/Videos/wallpaper-snow-loop.mp4) and cached
# by content hash under ~/Videos/wallpaper-snow/<md5>.mp4, so each wallpaper
# is only rendered once. Cache hits play immediately; misses generate in a
# detached worker (the static swaybg image stays up meanwhile) and play the
# result only if that still is still the current wallpaper. Playback goes
# through wallpaper_video.sh; the chosen file is recorded in
# ~/.wallpaper_snow_video for startup.sh.

set -u

SELF="$(readlink -f "$0")"
CACHE_DIR="$HOME/Videos/wallpaper-snow"
RECORD="$HOME/.wallpaper_snow_video"
WORKER_PIDFILE="$HOME/.wallpaper_snow_worker.pid"
FPS=24
FRAMES=288          # 12 seconds
W=1920
H=1080

still_is_current() {
    [ "$(cat "$HOME/.last_wallpaper_path" 2>/dev/null)" = "$1" ]
}

play() {
    "$HOME/bin/wallpaper_video.sh" start "$1" && echo "$1" > "$RECORD"
}

generate() {
    local still="$1" tmp="$2" key="$3"
    python3 - "$still" "$tmp" "$key" "$W" "$H" "$FPS" "$FRAMES" <<'PY'
import hashlib, math, os, random, subprocess, sys
from PIL import Image, ImageChops, ImageDraw, ImageFilter

still_path, tmp_path, key = sys.argv[1], sys.argv[2], sys.argv[3]
W, H, FPS, FRAMES = (int(a) for a in sys.argv[4:8])

rng = random.Random(int(key[:8], 16))

def flake(rmin, rmax, amin, amax, cycles):
    return {
        "x": rng.uniform(0, W),
        "y": rng.random(),
        "cycles": rng.choice(cycles),
        "r": rng.uniform(rmin, rmax),
        "alpha": rng.randint(amin, amax),
        "sway_amp": rng.uniform(0, 22),
        "sway_cyc": rng.choice([1, 2, 3]),
        "sway_ph": rng.uniform(0, 2 * math.pi),
    }

small = [flake(0.8, 3.4, 80, 255, [1, 1, 2, 2, 3, 4]) for _ in range(420)]
big = [flake(4.0, 8.0, 35, 85, [1, 2]) for _ in range(28)]

def draw_layer(flakes, phase):
    layer = Image.new("L", (W, H), 0)
    d = ImageDraw.Draw(layer)
    for f in flakes:
        y = ((f["y"] + f["cycles"] * phase) % 1.0) * H
        x = f["x"] + math.sin(2 * math.pi * f["sway_cyc"] * phase + f["sway_ph"]) * f["sway_amp"]
        r = f["r"]
        for dx in (-W, 0, W):
            cx = x + dx
            if -r < cx < W + r:
                d.ellipse([cx - r, y - r, cx + r, y + r], fill=f["alpha"])
    return layer

still = Image.open(still_path).convert("RGB").resize((W, H), Image.LANCZOS)

cmd = ["ffmpeg", "-y", "-v", "error",
       "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", str(FPS),
       "-i", "-", "-an", "-c:v", "libx264", "-preset", "medium", "-crf", "20",
       "-pix_fmt", "yuv420p", tmp_path]
proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
for i in range(FRAMES):
    phase = i / FRAMES
    frame = ImageChops.screen(still, draw_layer(small, phase).convert("RGB"))
    soft = draw_layer(big, phase).filter(ImageFilter.GaussianBlur(3))
    frame = ImageChops.screen(frame, soft.convert("RGB"))
    proc.stdin.write(frame.tobytes())
proc.stdin.close()
if proc.wait() != 0:
    sys.exit("ffmpeg failed")
PY
}

worker() {
    local still="$1" out="$2" key="$3"
    generate "$still" "$out.tmp.mp4" "$key" && mv -f "$out.tmp.mp4" "$out"
    rm -f "$WORKER_PIDFILE"
    # Play only if this still is still the current wallpaper; a newer switch
    # will have superseded it (and restarted us via a fresh worker).
    if [ -f "$out" ] && still_is_current "$still"; then
        play "$out"
    fi
}

case "${1:-}" in
    --worker)
        worker "$2" "$3" "$4"
        exit $?
        ;;
esac

STILL="${1:?usage: wallpaper_snow.sh <still-image>}"
[ -f "$STILL" ] || { echo "wallpaper_snow.sh: not found: $STILL" >&2; exit 1; }

mkdir -p "$CACHE_DIR"
KEY="$(md5sum -- "$STILL" | cut -d' ' -f1)"
OUT="$CACHE_DIR/$KEY.mp4"

if [ -f "$OUT" ]; then
    play "$OUT"
    exit 0
fi

# Cache miss: supersede any previous worker and generate detached.
if [ -f "$WORKER_PIDFILE" ]; then
    old="$(cat "$WORKER_PIDFILE" 2>/dev/null)"
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null \
        && grep -q "wallpaper_snow" "/proc/$old/cmdline" 2>/dev/null; then
        kill "$old" 2>/dev/null
    fi
    rm -f "$WORKER_PIDFILE"
fi
nohup "$SELF" --worker "$STILL" "$OUT" "$KEY" >/dev/null 2>&1 &
echo $! > "$WORKER_PIDFILE"
