#!/bin/bash

# wayland
touch_wayland="1267:16491:ELAN902C:00_04F3:406B"

# lets make sure everything is killed
KILL_LIST="fusuma \
gammastep-indicator toggle_wlr_keyboard.sh launch_waybar waybar \
polkit-gnome-authentication-agent-1 kmonad \
ydotoold syncthing dunst autotiling udiskctrl wvkbd-mobintl battery-monitor.sh"

killall -q $KILL_LIST

if [[ $XDG_SESSION_TYPE == "wayland" ]]; then
    toggle_wlr_keyboard.sh
    sway-audio-idle-inhibit &
    if [ -f ~/.wallpaper_video_enabled ]; then
        snow_video=$(cat ~/.wallpaper_snow_video 2>/dev/null)
        if [ -n "$snow_video" ] && [ -f "$snow_video" ]; then
            wallpaper_video.sh start "$snow_video"
        else
            wallpaper_video.sh start
        fi
    else
        swaybg -i ~/.last_wallpaper.jpg &
    fi
    dunst &
fi

kdeconnectd &
kdeconnect-indicator &
nm-applet --indicator &
/usr/lib/polkit-gnome/polkit-gnome-authentication-agent-1 &
ydotoold --socket-perm 0777 --socket-path=/run/user/1000/.ydotool_socket &

# Syncthing is opt-in per machine: only autostart where sync has been set up
# and explicitly enabled. ~/.config/syncthing is machine-local and excluded
# from backups, so every laptop keeps its own device identity and folders.
if [[ -f $HOME/.config/syncthing/autostart ]]; then
    syncthing --no-browser --home="$HOME/.config/syncthing" &
fi

autotiling &

# Start the bar after the session services above are up, and give Sway's
# output setup (scale changes, etc.) a moment to settle first.
( sleep 1; launch_waybar ) &

sleep 2
udisksctl mount -b /dev/mmcblk0p1 # SD Card
# udisksctl mount -b /dev/sda1
# Hopefully now handled by fstab
# UUID=7FBD-D459                            /mnt/local     exfat   rw,nofail,noatime,exec,uid=1000,gid=1000 0 0
udisksctl mount -b /dev/sdb1
battery-monitor.sh &

NUMPAD_CONNECTED=0
KEYBOARD_CONNECTED=0

ollama serve &

# OpenCode v2 shared background server (client/server model). Started from the
# session startup script rather than systemd; local clients discover it via the
# service registry. Idempotent - a healthy server already running is left alone.
opencode service start &>/dev/null &

while :
do
   if [[ -L "/dev/input/by-id/usb-SEMICO_USB_Gaming_Keyboard-event-kbd" ]]; then
      if [[ $KEYBOARD_CONNECTED == 0 ]]; then
         KEYBOARD_CONNECTED=1
         # notify-send -t 3000 "KEYBOARD CONNECTED!"
         swaymsg input 1:1:AT_Translated_Set_2_keyboard events disabled
      fi
   else
      if [[ $KEYBOARD_CONNECTED == 1 ]]; then
         KEYBOARD_CONNECTED=0
         # notify-send -t 3000 "KEYBOARD DISCONNECTED!"
         swaymsg input 1:1:AT_Translated_Set_2_keyboard events enabled
      fi
   fi

   # if [[ -L "/dev/input/by-id/usb-13ba_0001-event-kbd" ]]; then
   if [[ -L "/dev/input/by-id/usb-CX_2.4G_Wireless_Receiver-event-kbd" ]]; then
      if [[ $NUMPAD_CONNECTED == 0 ]]; then
         setxkbmap gb
         NUMPAD_CONNECTED=1
         # notify-send -t 3000 "NUMPAD CONNECTED!"
         swaymsg input "$touch_wayland" events disabled
         kmonad ~/.config/kmonad/numpad.kbd &
      fi
   else
      if [[ $NUMPAD_CONNECTED == 1 ]]; then
         keymap-load.sh
         NUMPAD_CONNECTED=0
         # notify-send -t 3000 "NUMPAD DISCONNECTED!"
         swaymsg input "$touch_wayland" events enabled
         killall -q kmonad
      fi
   fi
   sleep 2
done
