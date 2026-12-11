#!/bin/bash
# Toggle the mpvpaper video wallpaper (~/Videos/wallpaper-snow-loop.mp4).
#   wallpaper_video.sh          toggle (default)
#   wallpaper_video.sh start    start video, remember to autostart it
#   wallpaper_video.sh stop     stop video, restore static ~/.last_wallpaper.jpg
# Any other video file can be used:  wallpaper_video.sh start ~/Videos/x.webm

VIDEO="${2:-$HOME/Videos/wallpaper-snow-loop.mp4}"
FLAG="$HOME/.wallpaper_video_enabled"
OUTPUT="eDP-1"

stop_video() {
    pkill -x mpvpaper-holder 2>/dev/null
    pkill -x mpvpaper 2>/dev/null
    sleep 0.3
    rm -f "$FLAG"
}

start_video() {
    [ -f "$VIDEO" ] || { echo "Video not found: $VIDEO" >&2; exit 1; }
    stop_video
    pkill -x swaybg 2>/dev/null
    touch "$FLAG"
    # A manually started different video supersedes the recorded snow
    # composite, so startup.sh falls back to the default loop.
    if [ "$VIDEO" != "$(cat "$HOME/.wallpaper_snow_video" 2>/dev/null)" ]; then
        rm -f "$HOME/.wallpaper_snow_video"
    fi
    # -p auto-pauses mpv when the wallpaper is covered by windows (saves CPU/battery)
    # Prefer the packaged mpvpaper (pacman, see bootstrap packages); fall back to local build.
    local bin; bin="$(command -v mpvpaper || echo "$HOME/.local/bin/mpvpaper")"
    "$bin" -f -p -o "no-audio --loop --hwdec=auto-safe" "$OUTPUT" "$VIDEO"
}

case "${1:-toggle}" in
    start) start_video ;;
    stop)
        stop_video
        swaybg -i "$HOME/.last_wallpaper.jpg" -m stretch &
        ;;
    toggle)
        if pgrep -x mpvpaper >/dev/null; then
            "$0" stop
        else
            start_video
        fi
        ;;
    *) echo "Usage: $0 [toggle|start [video]|stop]" >&2; exit 2 ;;
esac
