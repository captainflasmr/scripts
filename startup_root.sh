#!/bin/bash

# NAS mount watchdog (root, via cron @reboot; also safe to start by hand).
#
# Design notes:
# - Mountpoint is /mnt/nas, OUTSIDE $HOME; ~/nas is a symlink to it.
#   A dead NFS mount inside $HOME makes every $HOME listing (ls, Thunar,
#   file dialogs, find ~) block on stat() of the mountpoint. Outside $HOME
#   nothing touches it unless you deliberately go there.
# - Mount is SOFT (timeo=50 = 5s, retrans=2): a vanished NAS fails with
#   EIO in seconds instead of retrying forever (hard) and freezing the
#   calling app in uninterruptible sleep.
# - This loop never exits on success: it health-checks the mount and, on
#   failure, lazy-unmounts (umount -l never contacts the server) and
#   rediscovers. Discovery only runs while this host is actually on a NAS
#   subnet, so tether/cafe Wi-Fi just waits instead of sweeping forever.
# - NAS addresses are still discovered (explicit list, then /24 sweep)
#   because after a power cycle it can land on either subnet (see below).

# Configuration
MOUNT_POINT="/mnt/nas"
HOME_LINK="/home/jdyer/nas"
REMOTE_PATH="/volume1/Drive"
# NAS normally lives on the Atria mesh subnet (192.168.7.x). After a power
# cycle it can come back on the old 192.168.0.x network (DHCP lease from the
# old router), so known addresses on BOTH subnets are tried, then both /24s
# are swept until it answers.
TARGET_IPS=("192.168.7.101" "192.168.0.21" "192.168.0.10" "192.168.0.11" "192.168.7.103")
SUBNETS=("192.168.7" "192.168.0")
LOG="/var/log/nas-mount.log"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# One instance only (cron @reboot plus a manual start must not race).
LOCK_FILE="/run/nas-mount.lock"
[[ -w /run ]] || LOCK_FILE="/tmp/nas-mount.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || { log "another NAS mount watchdog already running; exiting"; exit 0; }

# Ensure the mount point exists — a fresh install won't have /mnt/nas yet,
# and NFS can't mount onto a missing directory. (Runs as root from cron;
# hand it back to the user so they can use ~/nas even while unmounted.)
mkdir -p "$MOUNT_POINT"
chown jdyer "$MOUNT_POINT" 2>/dev/null || true

# ~/nas -> /mnt/nas. A legacy real directory is only replaced when it is
# safe: not a mountpoint and empty (rmdir refuses non-empty dirs).
ensure_home_link() {
    if [[ -L "$HOME_LINK" ]]; then
        local target
        target=$(readlink "$HOME_LINK")
        [[ "$target" == "$MOUNT_POINT" ]] || \
            log "warning: $HOME_LINK symlink -> $target (expected $MOUNT_POINT); leaving as-is"
        return 0
    fi
    if [[ ! -e "$HOME_LINK" ]]; then
        ln -s "$MOUNT_POINT" "$HOME_LINK" && chown -h jdyer "$HOME_LINK" 2>/dev/null \
            && log "created $HOME_LINK -> $MOUNT_POINT"
        return 0
    fi
    if mountpoint -q "$HOME_LINK" 2>/dev/null; then
        log "warning: $HOME_LINK is still a legacy mountpoint; run: sudo umount -l $HOME_LINK"
        return 0
    fi
    if rmdir "$HOME_LINK" 2>/dev/null; then
        ln -s "$MOUNT_POINT" "$HOME_LINK" && chown -h jdyer "$HOME_LINK" 2>/dev/null \
            && log "converted legacy $HOME_LINK directory to symlink -> $MOUNT_POINT"
    else
        log "warning: $HOME_LINK is a non-empty directory; not replacing with symlink"
    fi
}

# True only while this host holds an address on a NAS subnet. On anything
# else (Android tether 192.168.43.x, cafe Wi-Fi) discovery would only sweep
# foreign LANs forever, so the watchdog just waits.
on_nas_subnet() {
    ip -4 -br addr show scope global 2>/dev/null | grep -Eq '192\.168\.(7|0)\.'
}

# Mountpoint present AND Home/ actually answers. The stat is SIGKILL-bounded
# so a dead (soft) mount can never wedge the watchdog itself; with soft
# mounts a dead server normally EIOs well before the timeout.
mounted_ok() {
    mountpoint -q "$MOUNT_POINT" 2>/dev/null || return 1
    timeout -s KILL 10 stat "$MOUNT_POINT/Home" >/dev/null 2>&1
}

# Only hosts that actually speak NFS are worth mounting: a device that
# merely answers ping (printers, phones, other PCs) would otherwise make
# mount.nfs block for minutes on its portmapper before timing out.
nfs_ports_open () {
    local ip="$1"
    # SIGKILL-bounded: a blackholed host leaves bash stuck in connect()
    # ignoring SIGTERM until the kernel gives up (~30s). Live LAN hosts
    # answer in milliseconds, so 2s per port is generous.
    timeout -s KILL 2 bash -c "echo >/dev/tcp/$ip/2049" 2>/dev/null && return 0
    timeout -s KILL 2 bash -c "echo >/dev/tcp/$ip/111"  2>/dev/null && return 0
    return 1
}

# Probe a list of IPs for open NFS ports IN PARALLEL (dead candidates cost
# seconds each; sequentially they dominated startup latency). Prints the
# open ones in input order.
probe_open_ips() {
    local tmpd i ip
    tmpd=$(mktemp -d /tmp/nas-probe.XXXXXX) || return 1
    local -a ips=("$@")
    for i in "${!ips[@]}"; do
        ip="${ips[$i]}"
        ( nfs_ports_open "$ip" && : > "$tmpd/$i" ) 2>/dev/null &
    done
    wait
    for i in "${!ips[@]}"; do
        [[ -e "$tmpd/$i" ]] && echo "${ips[$i]}"
    done
    rm -rf "$tmpd"
}

# Try to mount; success is verified by /mnt/nas/Home answering (mounted_ok).
# The mount itself is bounded with timeout so a flaky/filtering host can't
# stall the loop.
# rsize/wsize=1M: fewer RPCs per byte (client/server negotiate down if the
# NAS can't do 1M). noatime: no atime write traffic on the backup target.
# actimeo=60: stretch attribute caching to cut revalidation traffic.
# soft/timeo=50/retrans=2: fail with EIO in seconds when the NAS vanishes,
# instead of hanging every caller forever (see header).
MOUNTED_IP=""
# Last address that worked (from the persistent log) is tried first on the
# next discovery — after a reboot/switch the NAS is usually still there,
# so the common case mounts in seconds instead of probing the whole list.
LAST_IP=$(grep -Eo 'SUCCESS: mounted via [0-9.]+' "$LOG" 2>/dev/null | tail -n 1 | grep -Eo '[0-9.]+$' || true)
try_mount () {
    local ip="$1"
    nfs_ports_open "$ip" || { log "skip $ip (no NFS ports)"; return 1; }
    echo "Attempting to mount via $ip..."
    timeout 15 mount -t nfs \
        -o nfsvers=3,rsize=1048576,wsize=1048576,noatime,actimeo=60,soft,timeo=50,retrans=2 \
        "$ip:$REMOTE_PATH" "$MOUNT_POINT" &>/dev/null
    if mounted_ok; then
        MOUNTED_IP="$ip"
        LAST_IP="$ip"
        echo "Success! NAS is mounted via $ip"
        log "SUCCESS: mounted via $ip"
        return 0
    fi
    # Partial/bad mount: detach it so later access (or the next attempt)
    # doesn't pile up behind it.
    if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
        umount -l "$MOUNT_POINT" >/dev/null 2>&1 || true
    fi
    log "mount failed: $ip"
    return 1
}

echo "Starting NAS mount watchdog..."
log "NAS mount watchdog starting"

# NFS-over-TCP defaults to just 2 outstanding RPCs per connection
# (sunrpc.tcp_slot_table_entries=2). On a WiFi/mesh path (~4ms RTT) that caps
# both bulk throughput and metadata concurrency. Raise it before mounting so
# every new transport picks it up. Persistent copy lives in
# /etc/sysctl.d/90-nfs-slots.conf.
modprobe sunrpc 2>/dev/null || true
if [[ -w /proc/sys/sunrpc/tcp_slot_table_entries ]]; then
    echo 128 > /proc/sys/sunrpc/tcp_slot_table_entries
    log "set sunrpc.tcp_slot_table_entries=128"
fi

while true; do
    ensure_home_link

    if mounted_ok; then
        sleep 30
        continue
    fi

    # Mounted but not answering (network switch, NAS reboot...): detach it
    # locally right away — umount -l doesn't contact the server — then
    # fall through to rediscovery in this same iteration.
    if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
        log "NAS mount unhealthy (via ${MOUNTED_IP:-unknown}); lazy-unmounting"
        umount -l "$MOUNT_POINT" >/dev/null 2>&1 || true
        MOUNTED_IP=""
        sleep 2
    fi

    if ! on_nas_subnet; then
        # Poll fast: at boot this races Wi-Fi association/DHCP, and a 30s
        # sleep meant up to 30s of extra delay after the IP landed.
        sleep 5
        continue
    fi

    found=0

    # 1. Explicit list (known addresses on both subnets): last-known IP
    #    alone first (fast path), then the rest probed in parallel.
    #    Port-probing supersedes the old ping gate — pinging a dead
    #    same-subnet host costs ~1s of ARP wait each, sequentially.
    if [[ -n "$LAST_IP" ]] && nfs_ports_open "$LAST_IP" && try_mount "$LAST_IP"; then
        found=1
    else
        probe_order=()
        for ip in "${TARGET_IPS[@]}"; do
            [[ "$ip" != "$LAST_IP" ]] && probe_order+=("$ip")
        done
        [[ -n "$LAST_IP" ]] && probe_order+=("$LAST_IP")
        while IFS= read -r ip; do
            if try_mount "$ip"; then
                found=1
                break
            fi
        done < <(probe_open_ips "${probe_order[@]}")
    fi

    # 2. Fallback: sweep both subnets in parallel, try every responder
    if (( ! found )); then
        echo "Explicit list failed; sweeping subnets..."
        log "explicit list failed; sweeping subnets"
        for SUBNET in "${SUBNETS[@]}"; do
            SWEEP="/tmp/nas-sweep-$$.txt"
            seq 1 254 | xargs -P 64 -I{} sh -c \
                'ping -c 1 -W 1 '"$SUBNET"'.{} >/dev/null 2>&1 && echo '"$SUBNET"'.{}' \
                | sort -t. -k4 -n > "$SWEEP"
            responders=()
            while IFS= read -r ip; do
                responders+=("$ip")
            done < "$SWEEP"
            rm -f "$SWEEP"
            # Port-probe responders in parallel too, mount only NFS hosts.
            if (( ${#responders[@]} )); then
                while IFS= read -r ip; do
                    if try_mount "$ip"; then
                        found=1
                        break
                    fi
                done < <(probe_open_ips "${responders[@]}")
            fi
            (( found )) && break
        done
    fi

    if (( ! found )); then
        echo "NAS not found. Retrying in 10 seconds..."
        log "NAS not found; retrying in 10 seconds"
        sleep 10
    fi
done
