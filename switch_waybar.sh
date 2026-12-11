#!/bin/bash

# Cycle through ALL Waybar variants: every ~/.config/waybar* directory that
# has a config and style.css (waybar, waybar_christmas, waybar_custom,
# waybar_garuda, waybar_jdyer, ...). New variants are picked up automatically.
# Bound to Mod+Shift+space in sway/config.d/default.

CONFIG_DIR="$HOME/.config"
CONFIG_FILE="$CONFIG_DIR/waybar_active"   # Stores the current config path

CONFIGS=()
for dir in "$CONFIG_DIR"/waybar*/; do
    dir="${dir%/}"
    [[ -f "$dir/config" && -f "$dir/style.css" ]] || continue
    CONFIGS+=("$dir")
done

if (( ${#CONFIGS[@]} == 0 )); then
    echo "switch_waybar.sh: no waybar variants found under $CONFIG_DIR" >&2
    exit 1
fi

# Initialize CONFIG_FILE if it doesn't exist
if [[ ! -f $CONFIG_FILE ]]; then
    echo "${CONFIGS[0]}" > "$CONFIG_FILE"
fi

CURRENT_CONFIG=$(cat "$CONFIG_FILE")

# Find current index in array
CURRENT_INDEX=-1
for i in "${!CONFIGS[@]}"; do
    if [[ "${CONFIGS[$i]}" == "$CURRENT_CONFIG" ]]; then
        CURRENT_INDEX=$i
        break
    fi
done

# Compute next config index (cycle); unknown current starts at the first config
NEXT_INDEX=$(( (CURRENT_INDEX + 1) % ${#CONFIGS[@]} ))
NEW_CONFIG="${CONFIGS[$NEXT_INDEX]}"
echo "$NEW_CONFIG" > "$CONFIG_FILE"

# Restart waybar with the new config (launch_waybar handles theme CSS,
# waiting for the old instance to exit and logging).
if [[ -x "$HOME/bin/launch_waybar" ]]; then
    "$HOME/bin/launch_waybar"
else
    CSS="$NEW_CONFIG/style.css"
    [[ -f "$NEW_CONFIG/style.theme.css" ]] && CSS="$NEW_CONFIG/style.theme.css"
    killall waybar 2>/dev/null
    waybar -c "$NEW_CONFIG/config" -s "$CSS" &
fi

echo "Switched to $(basename "$NEW_CONFIG") (${#CONFIGS[@]} variants)"
