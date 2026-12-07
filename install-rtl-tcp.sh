#!/bin/sh
#
# install-rtl-tcp.sh - Install and configure rtl_tcp on Alpine Linux (Raspberry Pi)
#
# What it does:
#   1. Enables the "community" apk repository if needed
#   2. Installs rtl-sdr with apk (or builds the RTL-SDR Blog driver with --source)
#   3. Blacklists the kernel DVB-T drivers that grab the dongle
#   4. Creates a dedicated "rtlsdr" system user in the "usb" group
#   5. Writes the settings file /etc/conf.d/rtl_tcp
#   6. Installs an OpenRC service (/etc/init.d/rtl_tcp) that starts at boot
#      and fixes the dongle's USB permissions each time it starts
#   7. On diskless (run-from-RAM) installs, saves everything with "lbu commit"
#
# Usage (as root, plain sh is fine; bash is not needed):
#   sh install-rtl-tcp.sh [options]
#
# Options:
#   --source            Build the RTL-SDR Blog driver from source (needed for RTL-SDR Blog V4)
#   --address ADDR      Address to listen on            (default: 0.0.0.0 = all interfaces)
#   --port PORT         TCP port                        (default: 1234)
#   --gain GAIN         Tuner gain in dB, 0 = auto      (default: 0)
#   --ppm PPM           Frequency correction in ppm     (default: 0)
#   --rate RATE         Sample rate in Hz               (default: 2048000)
#   --device INDEX      Dongle index if several plugged (default: 0)
#   --uninstall         Remove the service, user and settings
#   -h, --help          Show this help
#
# After installation, edit /etc/conf.d/rtl_tcp and run:
#   rc-service rtl_tcp restart

set -eu

# Stop with a clear message if the file has Windows (CRLF) line endings
if grep -q "$(printf '\r')" "$0" 2>/dev/null; then
    echo "This file has Windows line endings. Fix it with:  sed -i 's/\r\$//' $0" >&2
    exit 1
fi

# ---------- defaults ----------
BUILD_FROM_SOURCE=0
LISTEN_ADDR="0.0.0.0"
PORT="1234"
GAIN="0"
PPM="0"
RATE="2048000"
DEVICE="0"
UNINSTALL=0

SERVICE_USER="rtlsdr"
SERVICE_GROUP="usb"
INIT_FILE="/etc/init.d/rtl_tcp"
CONF_FILE="/etc/conf.d/rtl_tcp"
BLACKLIST_FILE="/etc/modprobe.d/blacklist-rtl-sdr-dvb.conf"
UDEV_FILE="/etc/udev/rules.d/20-rtl-sdr.rules"
SRC_REPO="https://github.com/rtlsdrblog/rtl-sdr-blog.git"
SRC_DIR="/usr/local/src/rtl-sdr-blog"

# ---------- helpers ----------
info() { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
is_int()  { case "$1" in -*) is_uint "${1#-}" ;; *) is_uint "$1" ;; esac; }
is_num()  { case "$1" in ''|*[!0-9.]*|*.*.*) return 1 ;; *) return 0 ;; esac; }

need_val() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }

is_diskless() { awk '$2=="/" {print $3}' /proc/mounts | grep -q '^tmpfs$'; }

find_dongles() {
    # Prints "sysfs_dir" for every RTL2832U dongle plugged in
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        [ "$(cat "$d/idVendor")" = "0bda" ] || continue
        case "$(cat "$d/idProduct")" in 2832|2838) echo "$d" ;; esac
    done
}

# ---------- parse arguments ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --source)    BUILD_FROM_SOURCE=1; shift ;;
        --address)   need_val "$@"; LISTEN_ADDR="$2"; shift 2 ;;
        --port)      need_val "$@"; PORT="$2"; shift 2 ;;
        --gain)      need_val "$@"; GAIN="$2"; shift 2 ;;
        --ppm)       need_val "$@"; PPM="$2"; shift 2 ;;
        --rate)      need_val "$@"; RATE="$2"; shift 2 ;;
        --device)    need_val "$@"; DEVICE="$2"; shift 2 ;;
        --uninstall) UNINSTALL=1; shift ;;
        -h|--help)   usage ;;
        *)           die "Unknown option: $1 (use --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Please run as root (su, or: doas sh $0)"

is_uint "$PORT" && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Invalid port: $PORT"
is_int  "$PPM"    || die "Invalid ppm: $PPM"
is_uint "$RATE"   || die "Invalid sample rate: $RATE"
is_uint "$DEVICE" || die "Invalid device index: $DEVICE"
is_num  "$GAIN"   || die "Invalid gain: $GAIN"

# ---------- uninstall ----------
if [ "$UNINSTALL" -eq 1 ]; then
    info "Uninstalling rtl_tcp service..."
    rc-service rtl_tcp stop 2>/dev/null || true
    rc-update del rtl_tcp default 2>/dev/null || true
    for f in "$INIT_FILE" "$CONF_FILE" "$BLACKLIST_FILE" "$UDEV_FILE"; do
        rm -f "$f"
        command -v lbu >/dev/null 2>&1 && lbu delete "$f" 2>/dev/null || true
    done
    if id "$SERVICE_USER" >/dev/null 2>&1; then deluser "$SERVICE_USER" 2>/dev/null || true; fi
    if is_diskless && command -v lbu >/dev/null 2>&1; then lbu commit; fi
    ok "Service, settings and user removed."
    info "The rtl-sdr package was left installed. Remove it with: apk del rtl-sdr"
    exit 0
fi

# ---------- sanity checks ----------
[ -f /etc/alpine-release ] || warn "This doesn't look like Alpine Linux. Continuing anyway."
[ -f /etc/alpine-release ] && info "Alpine version: $(cat /etc/alpine-release)"
command -v rc-service >/dev/null 2>&1 || die "OpenRC (rc-service) not found."
if [ -r /proc/device-tree/model ]; then
    info "Hardware: $(tr -d '\0' < /proc/device-tree/model)"
fi
if is_diskless; then
    warn "Diskless (run-from-RAM) install detected. Changes will be saved with 'lbu commit'."
fi

# ---------- 1. community repository ----------
if ! grep -q '^[^#].*/community' /etc/apk/repositories; then
    info "Enabling the community repository..."
    sed -i 's|^#[[:space:]]*\(http.*/community\)[[:space:]]*$|\1|' /etc/apk/repositories
    grep -q '^[^#].*/community' /etc/apk/repositories \
        || die "Couldn't enable 'community' in /etc/apk/repositories. Add it by hand (or run setup-apkrepos -c) and run this script again."
    ok "Community repository enabled"
fi

info "Updating package index..."
apk update

# ---------- 2. install rtl-sdr ----------
build_from_source() {
    info "Building RTL-SDR Blog driver from source..."
    apk del rtl-sdr librtlsdr 2>/dev/null || true
    apk add git cmake make build-base pkgconf libusb-dev linux-headers

    if [ -d "$SRC_DIR/.git" ]; then
        git -C "$SRC_DIR" pull --ff-only
    else
        rm -rf "$SRC_DIR"
        git clone --depth 1 "$SRC_REPO" "$SRC_DIR"
    fi
    rm -rf "$SRC_DIR/build"
    mkdir -p "$SRC_DIR/build"
    (
        cd "$SRC_DIR/build"
        cmake .. -DCMAKE_INSTALL_PREFIX=/usr/local -DDETACH_KERNEL_DRIVER=ON
        make -j"$(nproc)"
        make install
    )
    ok "Built and installed RTL-SDR Blog driver to /usr/local"
    if is_diskless; then
        warn "On a diskless install, /usr/local is NOT kept after reboot."
        warn "Use the apk package (run without --source) or a 'sys' (disk) install for a source build."
    fi
}

apk add libusb
if [ "$BUILD_FROM_SOURCE" -eq 1 ]; then
    build_from_source
else
    info "Installing rtl-sdr with apk..."
    if apk add rtl-sdr; then
        ok "rtl-sdr installed"
    else
        warn "apk package 'rtl-sdr' not available, falling back to building from source."
        build_from_source
    fi
fi

RTL_TCP_BIN="$(command -v rtl_tcp || true)"
[ -n "$RTL_TCP_BIN" ] || die "rtl_tcp not found after install"
ok "rtl_tcp binary: $RTL_TCP_BIN"

# ---------- 3. blacklist DVB-T kernel drivers ----------
info "Blacklisting DVB-T kernel drivers..."
mkdir -p /etc/modprobe.d
cat > "$BLACKLIST_FILE" <<'EOF'
# Prevent the kernel DVB-T driver from claiming RTL2832U dongles,
# so rtl_tcp / librtlsdr can use them as SDRs.
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2832_sdr
blacklist rtl2830
EOF
NEED_REBOOT=0
for mod in rtl2832_sdr dvb_usb_rtl28xxu rtl2832 rtl2830; do
    if lsmod 2>/dev/null | grep -q "^${mod} "; then
        modprobe -r "$mod" 2>/dev/null || NEED_REBOOT=1
    fi
done
ok "DVB-T drivers blacklisted"

# ---------- 4. service user ----------
grep -q "^${SERVICE_GROUP}:" /etc/group || addgroup -S "$SERVICE_GROUP"
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    info "Creating system user '$SERVICE_USER'..."
    adduser -S -D -H -h /var/empty -s /sbin/nologin -G "$SERVICE_GROUP" "$SERVICE_USER"
else
    addgroup "$SERVICE_USER" "$SERVICE_GROUP" 2>/dev/null || true
fi
ok "User '$SERVICE_USER' ready (group '$SERVICE_GROUP')"

# udev rule, only if this system uses eudev instead of mdev
if [ -d /etc/udev ] && command -v udevadm >/dev/null 2>&1; then
    mkdir -p /etc/udev/rules.d
    cat > "$UDEV_FILE" <<EOF
SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2832", GROUP="${SERVICE_GROUP}", MODE="0660"
SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2838", GROUP="${SERVICE_GROUP}", MODE="0660"
EOF
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger 2>/dev/null || true
    ok "udev rule installed"
fi

# ---------- 5. settings file ----------
if [ -f "$CONF_FILE" ]; then
    cp "$CONF_FILE" "${CONF_FILE}.bak"
    warn "Existing settings backed up to ${CONF_FILE}.bak"
fi
info "Writing $CONF_FILE..."
cat > "$CONF_FILE" <<EOF
# rtl_tcp settings - edit, then: rc-service rtl_tcp restart

# Path to the rtl_tcp program
RTL_BIN="${RTL_TCP_BIN}"

# Address to listen on (0.0.0.0 = all interfaces, or a specific LAN IP)
RTL_ADDRESS="${LISTEN_ADDR}"

# TCP port clients connect to
RTL_PORT="${PORT}"

# Tuner gain in dB (0 = automatic)
RTL_GAIN="${GAIN}"

# Frequency correction in ppm
RTL_PPM="${PPM}"

# Sample rate in Hz (2048000 is a safe default; max stable is about 2400000)
RTL_RATE="${RATE}"

# Dongle index (0 = first dongle)
RTL_DEVICE="${DEVICE}"

# Any extra rtl_tcp arguments, e.g. "-T" to enable bias-tee (RTL-SDR Blog driver)
RTL_EXTRA_ARGS=""
EOF
ok "Settings written"

# ---------- 6. OpenRC service ----------
info "Installing OpenRC service..."
cat > "$INIT_FILE" <<'EOF'
#!/sbin/openrc-run
# OpenRC service for rtl_tcp. Settings live in /etc/conf.d/rtl_tcp

name="rtl_tcp"
description="RTL-SDR TCP server"

: "${RTL_BIN:=/usr/bin/rtl_tcp}"
: "${RTL_ADDRESS:=0.0.0.0}"
: "${RTL_PORT:=1234}"
: "${RTL_GAIN:=0}"
: "${RTL_PPM:=0}"
: "${RTL_RATE:=2048000}"
: "${RTL_DEVICE:=0}"
: "${RTL_EXTRA_ARGS:=}"

command="$RTL_BIN"
command_args="-a $RTL_ADDRESS -p $RTL_PORT -g $RTL_GAIN -P $RTL_PPM -s $RTL_RATE -d $RTL_DEVICE $RTL_EXTRA_ARGS"
command_user="rtlsdr:usb"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
output_log="/var/log/rtl_tcp.log"
error_log="/var/log/rtl_tcp.log"

depend() {
    need net
    after firewall
}

# Give the "usb" group access to every RTL2832U dongle that is plugged in.
# Works with mdev, mdevd or eudev, and creates the device node if it's missing.
fix_usb_permissions() {
    found=0
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        [ "$(cat "$d/idVendor")" = "0bda" ] || continue
        case "$(cat "$d/idProduct")" in 2832|2838) ;; *) continue ;; esac
        bus=$(cat "$d/busnum"); dev=$(cat "$d/devnum")
        node=$(printf '/dev/bus/usb/%03d/%03d' "$bus" "$dev")
        if [ ! -e "$node" ]; then
            mkdir -p "${node%/*}"
            mknod "$node" c 189 $(( (bus - 1) * 128 + dev - 1 ))
        fi
        chgrp usb "$node"
        chmod 0660 "$node"
        found=1
    done
    [ "$found" -eq 1 ] || ewarn "No RTL-SDR dongle found on USB"
}

start_pre() {
    checkpath -f -o rtlsdr:usb -m 0644 /var/log/rtl_tcp.log
    fix_usb_permissions
}
EOF
chmod 0755 "$INIT_FILE"
rc-update add rtl_tcp default >/dev/null
ok "Service installed and enabled at boot"

# ---------- 7. save on diskless installs ----------
if is_diskless && command -v lbu >/dev/null 2>&1; then
    info "Saving configuration with lbu commit..."
    lbu commit && ok "Configuration saved"
    if ! ls /etc/apk/cache/ >/dev/null 2>&1 || [ -z "$(ls -A /etc/apk/cache/ 2>/dev/null)" ]; then
        warn "No apk cache found. Packages may not reinstall after reboot without internet."
        warn "Set one up with: setup-apkcache   (then run: apk cache sync && lbu commit)"
    fi
fi

# ---------- start / check ----------
DONGLE_FOUND=0
if [ -n "$(find_dongles)" ]; then
    DONGLE_FOUND=1
    ok "RTL-SDR dongle detected"
else
    warn "No RTL-SDR dongle detected on USB. Plug it in and run: rc-service rtl_tcp restart"
fi

if [ "$NEED_REBOOT" -eq 1 ]; then
    warn "A DVB-T driver is still in use. Reboot before using rtl_tcp: reboot"
elif [ "$DONGLE_FOUND" -eq 1 ]; then
    rc-service rtl_tcp restart || true
    sleep 3
    if rc-service rtl_tcp status >/dev/null 2>&1; then
        ok "rtl_tcp is running"
    else
        warn "rtl_tcp failed to start. Check: tail -n 50 /var/log/rtl_tcp.log"
    fi
fi

IP_ADDR="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
echo
echo "=============================================================="
echo " rtl_tcp installation complete"
echo "--------------------------------------------------------------"
echo " Connect your SDR client (SDR++, SDR#, GQRX, SDRangel) to:"
echo "     ${IP_ADDR:-<pi-ip-address>}:${PORT}"
echo
echo " Settings: $CONF_FILE"
echo " Status:   rc-service rtl_tcp status"
echo " Logs:     tail -f /var/log/rtl_tcp.log"
echo " Restart:  rc-service rtl_tcp restart"
if is_diskless; then
echo " Diskless: run 'lbu commit' after editing settings"
fi
echo
echo " NOTE: rtl_tcp has no authentication. Only expose it on a"
echo "       trusted network; don't forward the port to the internet."
echo "=============================================================="
