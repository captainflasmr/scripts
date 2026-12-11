#!/bin/bash

wallpaper_dir="$HOME/wallpaper/wallpaper-christmas"

# Exclude the currently active wallpaper so two consecutive changes never pick
# the same image. Fall back to the full list if it is the only file available.
current_wallpaper=""
[ -f ~/.last_wallpaper_path ] && current_wallpaper="$(cat ~/.last_wallpaper_path)"

find_args=("$wallpaper_dir" -type f)
[ -n "$current_wallpaper" ] && find_args+=(! -path "$current_wallpaper")
wallpaper_path="$(find "${find_args[@]}" | shuf -n 1)"
if [ -z "$wallpaper_path" ]; then
    wallpaper_path="$(find "$wallpaper_dir" -type f | shuf -n 1)"
fi

# Save current wallpaper as previous before overwriting
if [ -f ~/.last_wallpaper_path ]; then
    cp ~/.last_wallpaper_path ~/.previous_wallpaper_path
fi

echo $wallpaper_path > ~/.last_wallpaper_path
cp -f $wallpaper_path ~/.last_wallpaper.jpg
chmod 644 ~/.last_wallpaper.jpg

if [[ $XDG_SESSION_TYPE == "wayland" ]]; then
    pkill -x mpvpaper-holder 2>/dev/null; pkill -x mpvpaper 2>/dev/null; rm -f ~/.wallpaper_video_enabled
    pkill swaybg
    # --- scaling mode variants (uncomment one) ---
    # Fill entire output, cropping to maintain aspect ratio
    # swaybg -i "$wallpaper_path" -m fill &
    # Scale to fit while maintaining aspect ratio, may leave bars
    # swaybg -i "$wallpaper_path" -m fit &
    # Stretch without preserving aspect ratio (may distort)
    swaybg -i "$wallpaper_path" -m stretch &
    # Place unscaled at the center
    # swaybg -i "$wallpaper_path" -m center &
    # Tile the image
    # swaybg -i "$wallpaper_path" -m tile &
    # Use solid color (ignores image, needs -c)
    # swaybg -c "#1e1e2e" -m solid_color &
    # --- per-output usage (target a specific monitor, e.g. eDP-1) ---
    # swaybg -o eDP-1 -i "$wallpaper_path" -m fill &
fi

# lets run pywal for colour scheme generation.
# -s skips blasting OSC colour sequences at open terminals, so nothing gets
# recoloured live. Cache files (colours.json etc.) are still generated for the
# templated consumers below.
wal -c
wal -i ~/.last_wallpaper.jpg -q -n -s

# Give foot and kitty only a gentle tint of the pywal palette (mostly their own
# base). Each reloads on SIGUSR1 to pick up the regenerated theme file.
#   foot/theme.ini, kitty/theme.conf
# Alacritty is not updated here: theme-switch (Mod4+F3) owns its palette, so it
# keeps matching the selected GTK theme and the blur/opacity look.
python3 ~/bin/terminal_pywal_tint.py
pkill -SIGUSR1 -x foot 2>/dev/null || true
pkill -SIGUSR1 -x kitty 2>/dev/null || true

# Load colors from pywal
colors=$(cat ~/.cache/wal/colors.json)

fg=$(echo $colors | jq -r '.special.foreground')
bg=$(echo $colors | jq -r '.special.background')
c1=$(echo $colors | jq -r '.colors.color1')
c4=$(echo $colors | jq -r '.colors.color4')
c5=$(echo $colors | jq -r '.colors.color5')
c6=$(echo $colors | jq -r '.colors.color6')
c8=$(echo $colors | jq -r '.colors.color8')

# Update sway window decorations, unless a static theme selected with
# Mod4+F3 owns the border colours.
theme_active="$HOME/.config/sway/theme-active"
if [ ! -s "$theme_active" ] || [ "$(cat "$theme_active")" = "pywal" ]; then
    swaymsg client.focused          "$fg" "$bg" "$fg" "$c5" "$c6"
    swaymsg client.focused_inactive "#666666" "#2a2a2a" "#888888" "#666666" "#666666"
    swaymsg client.unfocused         "#555555" "#222222" "#777777" "#555555" "#555555"
    swaymsg client.urgent            "$c1" "$c1" "$bg" "$fg" "$c1"

    # Keep Waybar's pywal accents (including the current workspace) in sync
    # with the newly generated wallpaper palette.  Update the CSS without
    # restarting the bar, then ask Waybar to reload it.
    ~/.config/sway/scripts/theme-switch --pywal-waybar --no-restart >/dev/null 2>&1 || true
    pkill -SIGUSR2 -x waybar 2>/dev/null || true
fi

# This script only ever picks from wallpaper-christmas, so always follow up
# with the snow-overlay video version (cached per wallpaper; on a cache miss
# the static swaybg image above stays up until generation finishes).
if [[ $XDG_SESSION_TYPE == "wayland" ]]; then
    ~/bin/wallpaper_snow.sh "$wallpaper_path"
fi
