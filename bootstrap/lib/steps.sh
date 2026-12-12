#!/usr/bin/env bash
# steps.sh - discrete, idempotent install steps. Sourced after common.sh+pkg.sh.
# Each step is safe to re-run. SRC_DIR points at the USB payload root.

# --- restore home (dotfiles + bin + plain dotfiles) -----------------------
# Mirrors $SRC_DIR/home/ into $HOME, excluding caches and anything that should
# never be blindly overwritten. Secrets and bulk data are handled separately.
step_restore_home() {
    section "Restoring home (dotfiles, bin, config)"
    [[ -d $SRC_DIR/home ]] || { warn "no home/ payload on stick, skipping"; return 0; }
    rsync -rlptP --human-readable \
        --exclude '.cache/' \
        --exclude '.local/share/Trash/' \
        --exclude '.gnupg/' --exclude '.ssh/' \
        --exclude '.authinfo' --exclude '.authinfo.gpg' \
        --exclude '.mbsyncpass*' \
        --exclude '.config/syncthing/' \
        "$SRC_DIR/home/" "$HOME/"
}

# --- restore secrets (gpg symmetric archive) ------------------------------
step_restore_secrets() {
    section "Restoring secrets (.ssh / .gnupg / .authinfo)"
    local enc="$SRC_DIR/secrets.tar.gz.gpg"
    [[ -f $enc ]] || { warn "no secrets archive on stick, skipping"; return 0; }
    require_cmd gpg "Install gnupg first."
    # Read the passphrase and decrypt via loopback (no agent/pinentry needed —
    # a fresh minimal install often has no GUI pinentry running).
    local _pp; read -rs -p "Passphrase for secrets archive: " _pp; echo
    if gpg --batch --pinentry-mode loopback --passphrase-fd 3 --decrypt "$enc" 3<<<"$_pp" \
        | tar -xz -C "$HOME"; then
        unset _pp
    else
        unset _pp; die "secrets decryption/extract failed (wrong passphrase?)"
    fi
    # lock down permissions
    [[ -d $HOME/.gnupg ]] && { find "$HOME/.gnupg" -type d -exec chmod 700 {} \; ; find "$HOME/.gnupg" -type f -exec chmod 600 {} \; ; }
    [[ -d $HOME/.ssh ]]   && { find "$HOME/.ssh"   -type d -exec chmod 700 {} \; ; find "$HOME/.ssh"   -type f -exec chmod 600 {} \; ; }
    info "secrets restored and permissions tightened"
}

# --- bulk data (DCIM / source / wallpaper) --------------------------------
step_restore_data() {
    section "Restoring bulk data"
    [[ -d $SRC_DIR/data ]] || { warn "no data/ payload on stick, skipping"; return 0; }
    local d
    for d in "$SRC_DIR"/data/*/; do
        [[ -d $d ]] || continue
        local name; name=$(basename "$d")
        info "rsync $name -> ~/$name"
        rsync -rlptP --human-readable "$d" "$HOME/$name/"
    done
}

# --- VS Code extensions (pinned list -> Marketplace) ---------------------
step_vscode_extensions() {
    section "Installing VS Code extensions"
    pkg_install_vscode_extensions vscode-extensions.txt
}

# --- default shell -> fish ------------------------------------------------
step_set_shell() {
    section "Default shell"
    command -v fish &>/dev/null || { warn "fish not installed, skipping shell change"; return 0; }
    local current; current=$(getent passwd "$USER" | cut -d: -f7)
    if [[ $current == "$(command -v fish)" ]]; then
        info "fish already the default shell"
    else
        info "switching default shell to fish"
        chsh -s "$(command -v fish)" || warn "chsh failed (set manually later)"
    fi
}

# --- user groups ----------------------------------------------------------
step_groups() {
    section "User groups"
    local g
    for g in input audio video; do
        if groups "$USER" | tr ' ' '\n' | grep -qx "$g"; then
            info "already in group: $g"
        else
            info "adding $USER to group: $g"; sudo usermod -aG "$g" "$USER" || warn "usermod $g failed"
        fi
    done
}

# --- GitHub CLI (gh) + git credential helper ------------------------------
# Ensures `gh` is installed and wires git to use it as the HTTPS credential
# helper for github.com (gh auth setup-git). Without this, `git push` from
# inside Emacs (or any headless shell) falls back to credential.helper=store
# + an askpass prompt that can't open without a TTY — i.e. exactly the auth
# failure that prompted this step. The OAuth token gh/git use lives at
# ~/.config/gh/hosts.yml; it rides in the unencrypted home payload (under
# .config, in payload.sh HOME_INCLUDE) and is restored by step_restore_home,
# so a fresh box can push without an interactive login — provided the token
# is still valid (gh auth status checks; if expired, one 'gh auth login'
# fixes it).
#   • Arch: gh is in arch-pacman.txt; this step just runs setup-git.
#   • Mint: gh has no stock apt package — the github-cli apt repo + signing
#     key need enabling (a .txt list can't do that), which is what the
#     commented-out gh line in mint-apt.txt was deferring to here.
step_gh_setup() {
    section "GitHub CLI (gh) + git credential helper"

    # Mint: enable github's own apt repo (signing key + sources.list), then install.
    if [[ $DISTRO == mint ]] && ! command -v gh &>/dev/null; then
        if ! command -v curl &>/dev/null; then
            info "installing curl (needed to fetch the github-cli signing key)"
            "${APT[@]}" install -y curl || { warn "could not install curl — skipping gh setup"; return 0; }
        fi
        local keyring=/usr/share/keyrings/githubcli-archive-keyring.gpg
        local list=/etc/apt/sources.list.d/github-cli.list
        local need_update=0
        if [[ ! -f $keyring ]]; then
            info "fetching github-cli signing key"
            curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
                | sudo dd of="$keyring" status=none \
                && sudo chmod go+r "$keyring" \
                || { warn "could not fetch github-cli key — skipping gh setup"; return 0; }
            need_update=1
        else
            info "github-cli keyring already present: $keyring"
        fi
        if [[ ! -f $list ]] || ! grep -q 'cli.github.com/packages' "$list"; then
            echo "deb [arch=amd64 signed-by=$keyring] https://cli.github.com/packages stable main" \
                | sudo tee "$list" >/dev/null
            info "enabled github-cli apt repo: $list"
            need_update=1
        else
            info "github-cli apt repo already enabled: $list"
        fi
        (( need_update )) && { info "apt update (for github-cli repo)"; "${APT[@]}" update || warn "apt update had errors"; }
        info "apt: gh"
        "${APT[@]}" install -y gh || { warn "could not install gh — git push to GitHub will need manual 'gh auth login'"; return 0; }
    fi

    # Arch: gh already installed via arch-pacman.txt — nothing to install here.

    if ! command -v gh &>/dev/null; then
        warn "gh not installed — 'git push' to GitHub from Emacs will need manual 'gh auth login'"
        return 0
    fi

    # Wire git to use gh as its HTTPS credential helper for github.com.
    # Idempotent — just ensures the helper line is present in ~/.gitconfig.
    info "gh auth setup-git (git -> gh credential helper)"
    gh auth setup-git 2>/dev/null || warn "gh auth setup-git failed"

    # If the restored token (from ~/.config/gh/hosts.yml) is still valid we're
    # done; if it's missing/expired the user just logs in once on this box.
    if gh auth status &>/dev/null; then
        info "gh authenticated — 'git push' to GitHub ready"
    else
        warn "gh not authenticated — run 'gh auth login' to enable git push to GitHub"
    fi

    # Belt-and-braces: lock down the restored token (it's a credential).
    [[ -f $HOME/.config/gh/hosts.yml ]] && chmod 600 "$HOME/.config/gh/hosts.yml"
}

# --- empty the default GNOME keyring password ------------------------------
# A no-PAM sway box (greetd/nwg-hello, or Garuda's sway session) never unlocks
# the GNOME keyring at login, so any Default*/login keyring carrying a
# password triggers an "enter password to unlock" dialog at every login; the
# first caller is usually gcr-ssh-agent (via systemd/user/ssh-add-key.service).
#
# Deleting the keyrings makes gnome-keyring recreate the default keyring with
# an empty password on first use -> no unlock prompt. The catch: a no-PAM box
# runs TWO daemons that race over the Secret Service name -- the systemd
# socket-activated one (--foreground) and a D-Bus-activated --start one (from
# /usr/share/dbus-1/services/org.freedesktop.secrets.service). `systemctl
# restart` only touches the systemd daemon; the --start one keeps the deleted
# files open in memory and writes them back passworded. So we kill EVERY
# gnome-keyring-daemon process before deleting, then bring the systemd unit
# back as the sole daemon. (See DCIM/content/linux.org, "Killing the GNOME
# keyring..." for the full saga.)
#
# A SECOND dialog can remain: gcr-ssh-agent prompting for the SSH key
# passphrase because it won't read its own stored item back on a no-PAM box.
# The robust cure for that one is an empty passphrase on the key itself
# (ssh-keygen -p -N "" -f ~/.ssh/id_ed25519); with a passphrase-less key
# gcr-ssh-agent never touches the keyring at login, so neither dialog fires.
# The bootstrap can't do that non-interactively (needs the old passphrase), so
# remove it once on a working box and refresh-usb.sh carries the key.
#
# Backs up first; no-op when no *.keyring files exist. Safe on Mint too: PAM
# recreates+unlocks the login keyring there, so deleting a stray Default*
# (restored from the stick's home payload) only removes a spurious prompt.
step_keyring_empty() {
    section "Emptying default GNOME keyring password"
    local keys="$HOME/.local/share/keyrings"
    [[ -d $keys ]] || { info "no keyrings directory, nothing to do"; return 0; }

    local had_any=0 f
    shopt -s nullglob
    for f in "$keys"/*.keyring; do had_any=1; break; done
    shopt -u nullglob
    [[ $had_any == 0 ]] && { info "no *.keyring files present, nothing to do"; return 0; }

    local bak="$keys.bak.$(date +%Y%m%d)"
    cp -a "$keys" "$bak"
    info "backed up keyrings -> $bak"

    # stop the systemd unit AND kill any D-Bus-activated --start daemon so none
    # holds the to-be-deleted files open and rewrites them back passworded.
    systemctl --user stop gnome-keyring-daemon.socket gnome-keyring-daemon.service 2>/dev/null || true
    pkill -u "$USER" -f /usr/bin/gnome-keyring-daemon 2>/dev/null || true
    sleep 1
    rm -f "$keys/default" "$keys"/*.keyring   # keep user.keystore (pkcs11)
    # restart the systemd unit as the sole daemon; it recreates the default
    # keyring with an empty password on first use, no prompt.
    systemctl --user start gnome-keyring-daemon.socket gnome-keyring-daemon.service 2>/dev/null || true
    info "keyrings deleted; default keyring will be recreated with an empty password (no unlock prompt)"
}

# --- Kiwix offline reference ----------------------------------------------
# The ZIM is ~49 GiB, so it is deliberately not part of the USB payload.
# This step installs a stable systemd user service plus a wrapper that serves
# every readable *.zim in ~/zim, and enables it when at least one ZIM is
# already present. If no ZIM exists yet, the unit is written but left
# disabled until the user downloads one and enables it manually.
step_kiwix() {
    section "Kiwix offline reference"

    local serve_bin
    serve_bin=$(command -v kiwix-serve 2>/dev/null || true)
    if [[ -z $serve_bin && -x $HOME/.local/bin/kiwix-serve ]]; then
        serve_bin="$HOME/.local/bin/kiwix-serve"
    fi
    if [[ -z $serve_bin ]]; then
        warn "kiwix-serve not found (install 'kiwix-tools'); skipping Kiwix setup"
        return 0
    fi
    info "kiwix-serve: $serve_bin"

    local helper="$HOME/.local/bin/kiwix-serve-start"
    local helper_src="$BOOTSTRAP_DIR/lib/kiwix-serve-start"
    [[ -f $helper_src ]] || { warn "helper not found: $helper_src — skipping Kiwix setup"; return 0; }
    mkdir -p "$(dirname "$helper")"
    install -m 0755 "$helper_src" "$helper" \
        || { warn "could not install $helper — skipping Kiwix setup"; return 0; }
    info "installed $helper"

    local unit_dir="$HOME/.config/systemd/user"
    local unit="$unit_dir/kiwix-serve.service"
    mkdir -p "$unit_dir"
    cat > "$unit" <<'EOF'
[Unit]
Description=Kiwix offline reference server
Documentation=https://kiwix.org
StartLimitIntervalSec=60
StartLimitBurst=3

[Service]
Type=simple
ExecStart=%h/.local/bin/kiwix-serve-start
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF
    info "wrote $unit"

    local zim_count
    zim_count=$(find "$HOME/zim" -maxdepth 1 -type f -name '*.zim' -readable 2>/dev/null \
                | wc -l)
    if (( zim_count == 0 )); then
        warn "no readable *.zim files in $HOME/zim"
        warn "unit installed but not enabled; download one or more ZIMs, then run:"
        warn "  systemctl --user enable --now kiwix-serve"
        return 0
    fi
    info "serving $zim_count ZIM file(s) from $HOME/zim"

    # Enable offline (works even if the user manager is not running yet),
    # then reload/start if a user systemd manager is available.
    mkdir -p "$unit_dir/default.target.wants"
    ln -sf ../kiwix-serve.service "$unit_dir/default.target.wants/kiwix-serve.service"
    if systemctl --user daemon-reload 2>/dev/null; then
        systemctl --user restart kiwix-serve.service 2>/dev/null \
            || warn "could not start kiwix-serve now; it will start at next login"
        info "enabled and started: kiwix-serve.service"
    else
        info "enabled for next login (no user systemd manager running)"
    fi
}

# --- Icedrive offsite backup ----------------------------------------------
# Icedrive is a vendor AppImage (no Arch/Mint package), so - like Kiwix's
# ZIMs - it is not carried on the stick: this step downloads the pinned
# AppImage into ~/Applications when none is there yet, extracts its icon,
# and writes a rofi launcher (drun reads ~/.local/share/applications).
# The backup script itself (~/bin/icedrive-backup) rides along with the
# restored ~/bin (step_restore_home / sync-from-nas) and mirrors the shared
# home-include set to ~/Icedrive/Mount/Backup/home; the app mounts the
# virtual drive at ~/Icedrive/Mount once logged in. Bump ICEDRIVE_VERSION
# (and the URL) here when upstream ships a new AppImage; an existing
# AppImage in ~/Applications is reused as-is, never re-downloaded.
step_icedrive() {
    section "Icedrive offsite backup"

    local apps_dir="$HOME/Applications"
    local url="https://cdn.icedrive.net/static/apps/linux/Icedrive_4.0.8_amd64.AppImage"
    mkdir -p "$apps_dir" "$HOME/Icedrive/Mount" \
             "$HOME/.local/share/applications" \
             "$HOME/.local/share/icons/hicolor/128x128/apps"

    local appimage
    appimage=$(ls -t "$apps_dir"/Icedrive_*_amd64.AppImage 2>/dev/null | head -n 1)
    if [[ -n $appimage && -x $appimage ]]; then
        info "found $appimage"
    else
        appimage="$apps_dir/$(basename "$url")"
        command -v curl &>/dev/null || { warn "curl not found - cannot download Icedrive, skipping"; return 0; }
        info "downloading Icedrive AppImage -> $appimage"
        if curl -L --fail --progress-bar -o "$appimage.tmp" "$url" \
                && mv "$appimage.tmp" "$appimage" && chmod +x "$appimage"; then
            info "downloaded $appimage"
        else
            rm -f "$appimage.tmp"
            warn "Icedrive download failed (offline?) - skipping; re-run with: install.sh --step step_icedrive"
            return 0
        fi
    fi

    # Icon: extract just the bundled PNG from the AppImage (no GUI needed).
    local tmpd icon_src icon_dst
    tmpd=$(mktemp -d)
    ( cd "$tmpd" && "$appimage" --appimage-extract \
        'usr/share/icons/hicolor/128x128/apps/Icedrive.png' >/dev/null 2>&1 ) || true
    icon_src="$tmpd/squashfs-root/usr/share/icons/hicolor/128x128/apps/Icedrive.png"
    icon_dst="$HOME/.local/share/icons/hicolor/128x128/apps/Icedrive.png"
    if [[ -f $icon_src ]]; then
        install -m 0644 "$icon_src" "$icon_dst" && info "installed icon: $icon_dst"
    else
        warn "could not extract Icedrive icon (launcher will use a generic icon)"
    fi
    rm -rf "$tmpd"

    # Launcher for rofi drun / desktop menus.
    local launcher="$HOME/.local/share/applications/icedrive.desktop"
    cat > "$launcher" <<EOF
[Desktop Entry]
Type=Application
Name=Icedrive
Comment=Secure cloud storage for your desktop.
Exec=$appimage
Icon=Icedrive
Terminal=false
Categories=Network;FileTools;
StartupWMClass=Icedrive
EOF
    info "wrote launcher: $launcher"
    command -v update-desktop-database &>/dev/null && \
        update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true

    [[ -x $HOME/bin/icedrive-backup ]] \
        || warn "~/bin/icedrive-backup not found - it rides along with the ~/bin restore; restore home or run sync-from-nas.sh, then re-run this step"
    info "next: launch Icedrive (rofi: 'ice'), log in, enable the virtual drive (mounts at ~/Icedrive/Mount), then run: icedrive-backup"
}

# --- cron + NAS auto-mount on reboot --------------------------------------
# Optional: only useful on machines that live on your LAN with the NAS.
# Layout (mirrors ~/bin/startup_root.sh, which does the actual mounting as
# a watchdog): mountpoint /mnt/nas OUTSIDE $HOME, ~/nas a symlink to it.
# A dead NFS mount inside $HOME blocks every $HOME listing (ls/Thunar/
# find ~) on stat; outside, nothing touches it unless you go there. The
# mount itself is soft/timeout-bounded in startup_root.sh.
step_cron_nasmount() {
    section "Cron / NAS auto-mount"
    # NFS can't mount onto a missing dir; create both now so the first
    # @reboot mount (and a manual sync-from-nas.sh) works without
    # hand-creating anything. startup_root.sh re-ensures both at runtime.
    sudo mkdir -p /mnt/nas
    sudo chown "$USER" /mnt/nas 2>/dev/null || true
    if [[ -L "$HOME/nas" ]]; then
        info "nas link ready: $HOME/nas -> $(readlink "$HOME/nas")"
    elif [[ -d "$HOME/nas" ]] && ! mountpoint -q "$HOME/nas" 2>/dev/null \
            && rmdir "$HOME/nas" 2>/dev/null; then
        ln -s /mnt/nas "$HOME/nas"
        info "mount point ready: /mnt/nas (linked as $HOME/nas)"
    elif [[ ! -e "$HOME/nas" ]]; then
        ln -s /mnt/nas "$HOME/nas"
        info "mount point ready: /mnt/nas (linked as $HOME/nas)"
    else
        warn "$HOME/nas exists and is not a symlink/empty dir; leaving it as-is"
    fi
    # Thunar/GTK sidebar bookmark for the mount (plain NFS mounts don't
    # show up as devices); idempotent.
    touch "$HOME/.gtk-bookmarks"
    grep -Fxq 'file:///mnt/nas NAS' "$HOME/.gtk-bookmarks" 2>/dev/null \
        || echo 'file:///mnt/nas NAS' >> "$HOME/.gtk-bookmarks"
    case "$DISTRO" in
        arch) sudo pacman -S --needed --noconfirm cronie >/dev/null 2>&1
              sudo systemctl enable --now cronie ;;
        mint) "${APT[@]}" install -y cron >/dev/null 2>&1
              sudo systemctl enable --now cron ;;
    esac
    local job="@reboot $HOME/bin/startup_root.sh"
    if sudo crontab -l 2>/dev/null | grep -Fxq "$job"; then
        info "reboot NAS-mount cron already present"
    else
        ( sudo crontab -l 2>/dev/null; echo "$job" ) | sudo crontab -
        info "added reboot NAS-mount cron"
    fi
}

# --- disable display manager (greetd / sddm / gdm / lightdm) -------------
# Arch only: that box launches its Wayland compositor from the shell, so a DM
# would just get in the way. Mint (Cinnamon/X11) needs its login manager, so we
# leave it well alone there.
step_disable_display_manager() {
    section "Display manager"
    if [[ $DISTRO != arch ]]; then
        info "keeping the display/login manager on $DISTRO (only disabled on Arch)"
        return 0
    fi
    local dm
    for dm in greetd sddm gdm lightdm lxdm; do
        if systemctl cat "$dm.service" &>/dev/null; then
            info "disabling and masking $dm"
            sudo systemctl disable --now "$dm" 2>/dev/null || true
            sudo systemctl mask "$dm"
            return 0
        fi
    done
    info "no display manager service found — nothing to disable"
}

# --- distro / hardware quirks --------------------------------------------
# Samsung laptops: brightness keys need a kernel param. Opt-in, since it
# rewrites GRUB config.
step_quirk_samsung_backlight() {
    confirm "Apply Samsung Galaxy Book i915 backlight fix?" || { info "skipped"; return 0; }
    local grub=/etc/default/grub
    [[ -f $grub ]] || { warn "$grub not found"; return 0; }
    local changed=0
    for param in "acpi_backlight=native" "i915.enable_dpcd_backlight=3"; do
        if grep -q "$param" "$grub"; then
            info "already present: $param"
        else
            sudo sed -i -E "s/(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*)/\1 $param/" "$grub"
            info "added: $param"
            changed=1
        fi
    done
    local udev=/etc/udev/rules.d/90-backlight.rules
    if [[ ! -f $udev ]]; then
        echo 'ACTION=="add", SUBSYSTEM=="backlight", RUN+="/bin/chgrp video /sys/class/backlight/%k/brightness", RUN+="/bin/chmod g+w /sys/class/backlight/%k/brightness"' \
            | sudo tee "$udev" >/dev/null
        info "udev backlight rule created"
        changed=1
    else
        info "udev backlight rule already present"
    fi
    if [[ $changed == 1 ]]; then
        if [[ -f /boot/grub/grub.cfg ]]; then sudo grub-mkconfig -o /boot/grub/grub.cfg
        elif command -v update-grub &>/dev/null; then sudo update-grub; fi
        info "GRUB rebuilt — reboot to apply brightness fix"
    fi
}

# --- USB quirk: JMicron 152d:a578 bridge (external Backup HDD) -------------
# This USB-SATA bridge (my external Backup drive's enclosure) has buggy UAS
# firmware that intermittently drops the link (uas_eh_device_reset /
# DID_NO_CONNECT / USB disconnect), causing slow or failed mounts and, worse,
# ext4 corruption that flips the filesystem read-only. Forcing plain BOT
# instead of UAS via a usb-storage quirk makes it rock solid. Distro-agnostic
# (/etc/modprobe.d is read by modprobe on both Arch and Debian/Mint). We do NOT
# reload the module here: during a USB-stick install, usb-storage is in use by
# the install medium itself — the quirk applies next time the module loads.
step_quirk_usb_uas() {
    confirm "Apply JMicron USB-SATA UAS quirk (external Backup drive fix)?" || { info "skipped"; return 0; }
    local conf=/etc/modprobe.d/usb-quirks.conf
    local id='152d:a578:u'
    if [[ -f $conf ]] && grep -qF "$id" "$conf"; then
        info "USB UAS quirk already present in $conf"
        return 0
    fi
    if [[ -f $conf ]] && grep -q '^options usb-storage quirks=' "$conf"; then
        # append our id to the existing comma-separated quirks list
        sudo sed -i -E "s/^(options usb-storage quirks=[^[:space:]]+)/\1,$id/" "$conf"
        info "appended $id to existing quirks line in $conf"
    else
        echo "options usb-storage quirks=$id" | sudo tee -a "$conf" >/dev/null
        info "wrote $conf (options usb-storage quirks=$id)"
    fi
    info "Takes effect next time usb-storage loads — replug the drive or reboot."
    info "Verify: dmesg | grep -i uas  -> expect 'UAS is ignored ... using usb-storage'"
}

# --- Dell keyboard backlight idle timeout ---------------------------------
# Many Dell laptops fade the keyboard backlight after an idle timeout (10s by
# default) and expose it as /sys/class/leds/dell::kbd_backlight/stop_timeout.
# A zero/never timeout is often rejected by the BIOS through sysfs, so use the
# longest accepted value (12h on the test machine). The installed helper
# remembers the chosen value, and a udev rule reapplies it at boot and on
# AC/battery changes (many Dells keep separate timeouts per power source).
# Opt-in, and self-skips on non-Dell systems.
step_quirk_dell_kbd_backlight() {
    section "Dell keyboard backlight timeout"
    local vendor; vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
    if [[ $vendor != *Dell* ]]; then
        info "not a Dell (${vendor:-unknown vendor}) — skipping"
        return 0
    fi

    local led=/sys/class/leds/dell::kbd_backlight
    if [[ ! -e $led/stop_timeout ]]; then
        info "loading dell-laptop module"
        sudo modprobe dell-laptop 2>/dev/null || true
    fi
    if [[ ! -e $led/stop_timeout ]]; then
        warn "Dell keyboard backlight not exposed — skipping"
        return 0
    fi

    confirm "Apply Dell keyboard backlight timeout fix (default 12h)?" || { info "skipped"; return 0; }

    local src="$BOOTSTRAP_DIR/lib/kbd-backlight"
    [[ -f $src ]] || { warn "helper not found: $src — skipping"; return 0; }
    sudo install -m 0755 -o root -g root "$src" /usr/local/bin/kbd-backlight \
        || { warn "could not install helper — skipping"; return 0; }
    info "installed /usr/local/bin/kbd-backlight"

    local conf=/etc/kbd-backlight.conf
    if [[ ! -f $conf ]]; then
        sudo tee "$conf" >/dev/null <<'EOF'
# Dell keyboard backlight idle timeout. Managed by kbd-backlight.
# 0/never = always on (only if the BIOS supports it); otherwise e.g. 30s, 5m, 12h.
KBD_TIMEOUT=12h
EOF
        sudo chmod 0644 "$conf"
        info "created $conf (12h)"
    else
        info "keeping existing $conf"
    fi

    local rule=/etc/udev/rules.d/99-dell-kbd-backlight.rules
    if [[ -f $rule ]] && grep -q 'kbd-backlight --apply' "$rule"; then
        info "udev rule already present: $rule"
    else
        sudo tee "$rule" >/dev/null <<'EOF'
# Reapply the Dell keyboard backlight timeout at boot and when the power
# source changes (the timeout is stored separately for AC and battery).
ACTION=="add", SUBSYSTEM=="leds", KERNEL=="dell::kbd_backlight", RUN+="/usr/local/bin/kbd-backlight --apply"
ACTION=="change", SUBSYSTEM=="power_supply", ATTR{type}=="Mains", RUN+="/usr/local/bin/kbd-backlight --apply"
EOF
        sudo chmod 0644 "$rule"
        info "created $rule"
    fi

    sudo udevadm control --reload-rules 2>/dev/null || true
    sudo /usr/local/bin/kbd-backlight --apply
    info "current timeout: $(cat "$led/stop_timeout")  (change with: kbd-backlight 30s|5m|12h)"
}

# --- X11 keyboard: custom xkb keymap (Mint/Cinnamon) ----------------------
# Sway (Arch) loads this via the input `xkb_file` setting; X11 has no equivalent
# persistent config, so we compile the keymap into the running server at every
# login through an autostart entry. The .xkb file carries the sticky modifiers
# and the Caps/Right-Alt -> Ctrl remaps. No-op on Arch (sway handles it).
step_mint_keymap() {
    [[ $DISTRO == mint ]] || { info "xkb keymap: sway handles this on Arch — skipping"; return 0; }
    section "X11 keyboard keymap (sticky modifiers)"
    local keymap="$HOME/.emacs.d/Emacs-vanilla/keymap/keymap_with_sticky_modifiers.xkb"
    [[ -f $keymap ]] || { warn "keymap not found: $keymap (restore home first) — skipping"; return 0; }
    # xkbcomp ships in x11-xkb-utils on Debian/Mint.
    if ! command -v xkbcomp &>/dev/null; then
        info "installing x11-xkb-utils (provides xkbcomp)"
        "${APT[@]}" install -y x11-xkb-utils || warn "could not install x11-xkb-utils"
    fi
    # Autostart entry — re-applies on every login. The short sleep lets the
    # desktop's input daemon settle first so it doesn't clobber the keymap.
    local dir="$HOME/.config/autostart"; mkdir -p "$dir"
    local desktop="$dir/xkb-sticky-keymap.desktop"
    cat > "$desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Custom XKB keymap (sticky modifiers)
Comment=Compile keymap_with_sticky_modifiers.xkb into the X server at login
Exec=sh -c 'sleep 2; xkbcomp -w0 "\$HOME/.emacs.d/Emacs-vanilla/keymap/keymap_with_sticky_modifiers.xkb" "\$DISPLAY"'
OnlyShowIn=X-Cinnamon;XFCE;MATE;GNOME;
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
    info "autostart written: $desktop"
    # Apply immediately if we're in an X11 session right now.
    if [[ -n ${DISPLAY:-} ]] && command -v xkbcomp &>/dev/null; then
        if xkbcomp -w0 "$keymap" "$DISPLAY" 2>/dev/null; then
            info "keymap applied to current display $DISPLAY"
        else
            warn "could not apply to $DISPLAY now (will apply at next login)"
        fi
    else
        info "no X11 display in this shell — will apply at next login"
    fi
}

# --- Cinnamon keybindings (Mint) ------------------------------------------
# Bespoke shortcuts via gsettings (persisted in dconf, so no autostart needed).
# Additive: appends our combo to whatever Cinnamon already binds, so the stock
# Ctrl+Alt+Arrow shortcuts keep working. No-op on Arch (sway has its own binds).
# Add more rows to the `binds` table below — "<schema-key> <accelerator>".
# Append an accelerator to a built-in WM action (additive, idempotent).
_kb_add() {  # _kb_add <schema> <key> <accelerator>
    local schema="$1" key="$2" combo="$3" cur
    cur=$(gsettings get "$schema" "$key" 2>/dev/null) || { warn "no such key: $key"; return 0; }
    if [[ $cur == *"'$combo'"* ]]; then info "$key already has $combo"; return 0; fi
    local newval
    if [[ $cur == "@as []" || $cur == "[]" ]]; then newval="['$combo']"
    else newval="${cur%]}, '$combo']"; fi
    if gsettings set "$schema" "$key" "$newval" 2>/dev/null; then info "$key += $combo"
    else warn "failed to set $key"; fi
}
# Define a Cinnamon custom keybinding that runs a command (idempotent: keyed by
# a stable slug, so re-running just updates it rather than duplicating).
_kb_custom() {  # _kb_custom <slug> <accelerator> <command> <friendly-name>
    local slug="$1" accel="$2" cmd="$3" name="$4"
    local base="org.cinnamon.desktop.keybindings"
    local ck="org.cinnamon.desktop.keybindings.custom-keybinding"
    local path="/org/cinnamon/desktop/keybindings/custom-keybindings/$slug/"
    gsettings set "$ck:$path" name    "$name" 2>/dev/null || { warn "custom $slug: set failed"; return 0; }
    gsettings set "$ck:$path" command "$cmd"   2>/dev/null
    gsettings set "$ck:$path" binding "['$accel']" 2>/dev/null
    local cur; cur=$(gsettings get "$base" custom-list 2>/dev/null)
    if [[ $cur != *"'$slug'"* ]]; then
        local newval
        if [[ $cur == "@as []" || $cur == "[]" ]]; then newval="['$slug']"
        else newval="${cur%]}, '$slug']"; fi
        gsettings set "$base" custom-list "$newval" 2>/dev/null
    fi
    info "custom: $accel -> $cmd"
}
step_mint_keybindings() {
    [[ $DISTRO == mint ]] || { info "keybindings: Cinnamon-only — skipping (sway has its own)"; return 0; }
    section "Cinnamon keybindings"
    command -v gsettings &>/dev/null || { warn "gsettings not found — skipping"; return 0; }
    local wm="org.cinnamon.desktop.keybindings.wm"
    if ! gsettings list-schemas 2>/dev/null | grep -qx "$wm"; then
        warn "$wm not available (not a Cinnamon session?) — skipping"; return 0
    fi

    # --- window-manager actions (ported from sway config.d/default) -------
    local -a binds=(
        "switch-to-workspace-left  <Super>u"          # sway: $mod+u workspace prev
        "switch-to-workspace-right <Super>i"          # sway: $mod+i workspace next
        "close                     <Super>q"          # sway: $mod+q kill
        "toggle-fullscreen         <Super>m"          # sway: $mod+m fullscreen
    )
    local n
    for n in 1 2 3 4 5 6 7 8; do                      # sway: $mod+N / $mod+Shift+N
        binds+=("switch-to-workspace-$n <Super>$n")
        binds+=("move-to-workspace-$n <Super><Shift>$n")
    done
    local row key combo
    for row in "${binds[@]}"; do
        read -r key combo <<< "$row"
        _kb_add "$wm" "$key" "$combo"
    done

    # --- application launchers (sway 'exec' binds -> Cinnamon customs) -----
    # Commands adapted for Mint/X11 (kitty not alacritty; no Wayland env vars).
    _kb_custom bs-term     "<Super>Return"   "kitty"                            "Terminal"
    _kb_custom bs-term-t   "<Super>t"        "kitty"                            "Terminal (t)"
    _kb_custom bs-firefox  "<Super>b"        "firefox"                          "Firefox"
    _kb_custom bs-files    "<Super>e"        "thunar $HOME/DCIM/Camera"         "Files (DCIM/Camera)"
    _kb_custom bs-mail     "<Super>n"        "thunderbird"                      "Thunderbird"
    _kb_custom bs-emacs    "<Super>x"        "emacsclient -c -a emacs"          "Emacs"
    _kb_custom bs-thanos   "<Super>z"        "emacsclient --eval '(thanos/type)'" "Emacs thanos/type"
    _kb_custom bs-shot     "<Super><Shift>s" "$HOME/bin/screenshot.sh"          "Screenshot"
    _kb_custom bs-rofi     "<Super>slash"    "rofi -matching regex -show drun"  "Rofi (app launcher)"
}

# --- touchpad gestures (Mint/Cinnamon) ------------------------------------
# libinput-gestures is not in the Mint apt repos, so we clone upstream and
# install it. Maps 4-finger swipes to Cinnamon's workspace-switch shortcuts
# (ctrl+alt+Left/Right), leaving Cinnamon's built-in 3-finger gestures alone.
# No-op on Arch (sway has its own gesture bindings).
step_mint_touchpad_gestures() {
    [[ $DISTRO == mint ]] || { info "touchpad gestures: sway handles this on Arch — skipping"; return 0; }
    section "Touchpad gestures (libinput-gestures)"
    # Deps should already be in mint-apt.txt, but install defensively (the keymap
    # step does the same for x11-xkb-utils).
    local -a deps=( libinput-tools xdotool wmctrl )
    local d
    for d in "${deps[@]}"; do
        if ! dpkg -s "$d" &>/dev/null; then
            info "installing $d"
            "${APT[@]}" install -y "$d" || warn "could not install $d"
        fi
    done

    # Install libinput-gestures from upstream if the command is missing.
    if ! command -v libinput-gestures &>/dev/null; then
        local tmp; tmp=$(mktemp -d)
        info "cloning libinput-gestures -> $tmp"
        git clone --depth 1 https://github.com/bulletmark/libinput-gestures.git "$tmp/libinput-gestures" \
            || { warn "clone failed — skipping gesture setup"; rm -rf "$tmp"; return 0; }
        ( cd "$tmp/libinput-gestures" && sudo ./libinput-gestures-setup install ) \
            || { warn "libinput-gestures-setup install failed"; rm -rf "$tmp"; return 0; }
        rm -rf "$tmp"
    else
        info "libinput-gestures already installed"
    fi

    # Write the config if missing (don't clobber user customisations on re-run).
    local cfg_dir="$HOME/.config"; mkdir -p "$cfg_dir"
    local cfg="$cfg_dir/libinput-gestures.conf"
    if [[ ! -f $cfg ]]; then
        cat > "$cfg" <<'EOF'
gesture swipe left 4  xdotool key ctrl+alt+Right
gesture swipe right 4 xdotool key ctrl+alt+Left
EOF
        info "config written: $cfg"
    else
        info "config already present: $cfg"
    fi

    # Enable now + on login. Idempotent.
    if command -v libinput-gestures-setup &>/dev/null; then
        libinput-gestures-setup autostart start || warn "autostart start failed"
        info "libinput-gestures enabled (autostart + running)"
    else
        warn "libinput-gestures-setup not on PATH — log out/in or re-run this step"
    fi
}

# --- mu / mu4e email index ------------------------------------------------
# Reads personal addresses from .mbsyncrc so nothing is hardcoded here.
step_mu_init() {
    section "mu / mu4e email index"
    command -v mu &>/dev/null || { warn "mu not installed, skipping"; return 0; }
    local maildir="$HOME/Maildir"
    [[ -d $maildir ]] || { warn "$maildir not found — run mbsync first, then re-run this step"; return 0; }
    [[ -f $HOME/.mbsyncrc ]] || { warn "no .mbsyncrc found — restore secrets first"; return 0; }
    local -a addrs=()
    while IFS= read -r addr; do
        addrs+=("--my-address=$addr")
    done < <(grep -i "^User " "$HOME/.mbsyncrc" | awk '{print $2}')
    [[ ${#addrs[@]} -eq 0 ]] && { warn "no User entries found in .mbsyncrc, skipping"; return 0; }
    if mu info &>/dev/null; then
        info "mu database already initialised"
    else
        info "initialising mu database (maildir=$maildir)"
        mu init --maildir="$maildir" "${addrs[@]}"
    fi
    info "indexing mail"
    mu index
}

# --- final notes ----------------------------------------------------------
step_done() {
    section "Done"
    cat <<EOF
Install finished. Worth checking / doing manually:
  • Reboot if shell, groups, or a backlight fix changed.
  • ~/.emacs.d and ~/.config are restored as git repos — 'git status' in each to confirm.
  • Verify ssh: ssh -T git@github.com
  • Verify gh/git push: gh auth status  (then 'gh auth login' if not authenticated)
  • Syncthing is opt-in: install/configure it here if wanted, then run
    'touch ~/.config/syncthing/autostart' to start it at login.
  • Icedrive: launch it from rofi ('ice'), log in and enable the virtual
    drive (~/Icedrive/Mount), then run 'icedrive-backup' for the offsite mirror.
  • Email: ensure .mbsyncpass-{james,jimbob,captainflasmr} are in the secrets archive.
  • Run 'mbsync -a' to fetch new mail, then 'mu index' to update the search index.
EOF
}
