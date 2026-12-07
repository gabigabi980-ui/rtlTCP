#!/usr/bin/env bash
#
# install-rtl-tcp.sh — Install and configure rtl_tcp on Raspberry Pi OS (Raspbian)
#
# What it does:
#   1. Installs the RTL-SDR tools (from apt, or built from source with --source)
#   2. Blacklists the kernel DVB-T drivers that grab the dongle
#   3. Adds udev rules so a non-root user can open the dongle
#   4. Creates a dedicated "rtlsdr" system user
#   5. Writes a config file at /etc/default/rtl_tcp
#   6. Installs and starts a systemd service (rtl_tcp.service) that runs at boot
#   7. Opens the TCP port in ufw if ufw is active
#
# Usage:
#   sudo bash install-rtl-tcp.sh [options]
#
# Options:
#   --source            Build the RTL-SDR Blog driver from source (required for RTL-SDR Blog V4)
#   --address ADDR      Address to listen on            (default: 0.0.0.0 = all interfaces)
#   --port PORT         TCP port                        (default: 1234)
#   --gain GAIN         Tuner gain in dB, 0 = auto      (default: 0)
#   --ppm PPM           Frequency correction in ppm     (default: 0)
#   --rate RATE         Sample rate in Hz               (default: 2048000)
#   --device INDEX      Dongle index if several plugged (default: 0)
#   --uninstall         Remove the service, user, config and udev/blacklist files
#   -h, --help          Show this help
#
# After installation, edit /etc/default/rtl_tcp and run:
#   sudo systemctl restart rtl_tcp
#
set -euo pipefail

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
SERVICE_FILE="/etc/systemd/system/rtl_tcp.service"
CONFIG_FILE="/etc/default/rtl_tcp"
BLACKLIST_FILE="/etc/modprobe.d/blacklist-rtl-sdr-dvb.conf"
UDEV_FILE="/etc/udev/rules.d/20-rtl-sdr.rules"
SRC_REPO="https://github.com/rtlsdrblog/rtl-sdr-blog.git"
SRC_DIR="/usr/local/src/rtl-sdr-blog"

# ---------- helpers ----------
info()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m  %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
die()   { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0; }

is_int() { [[ "$1" =~ ^-?[0-9]+$ ]]; }

# ---------- parse arguments ----------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --source)    BUILD_FROM_SOURCE=1; shift ;;
        --address)   LISTEN_ADDR="${2:?--address needs a value}"; shift 2 ;;
        --port)      PORT="${2:?--port needs a value}"; shift 2 ;;
        --gain)      GAIN="${2:?--gain needs a value}"; shift 2 ;;
        --ppm)       PPM="${2:?--ppm needs a value}"; shift 2 ;;
        --rate)      RATE="${2:?--rate needs a value}"; shift 2 ;;
        --device)    DEVICE="${2:?--device needs a value}"; shift 2 ;;
        --uninstall) UNINSTALL=1; shift ;;
        -h|--help)   usage ;;
        *)           die "Unknown option: $1 (use --help)" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "Please run as root: sudo bash $0"

is_int "$PORT" && (( PORT >= 1 && PORT <= 65535 )) || die "Invalid port: $PORT"
is_int "$PPM"    || die "Invalid ppm: $PPM"
is_int "$RATE"   || die "Invalid sample rate: $RATE"
is_int "$DEVICE" || die "Invalid device index: $DEVICE"
[[ "$GAIN" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "Invalid gain: $GAIN"

# ---------- uninstall ----------
if (( UNINSTALL )); then
    info "Uninstalling rtl_tcp service..."
    systemctl disable --now rtl_tcp.service 2>/dev/null || true
    rm -f "$SERVICE_FILE" "$CONFIG_FILE" "$BLACKLIST_FILE" "$UDEV_FILE"
    systemctl daemon-reload
    udevadm control --reload-rules || true
    if id "$SERVICE_USER" &>/dev/null; then userdel "$SERVICE_USER" || true; fi
    ok "Service, config, udev rule and blacklist removed."
    info "The rtl-sdr packages were left installed. Remove them with: sudo apt remove rtl-sdr"
    exit 0
fi

# ---------- sanity checks ----------
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    info "Detected OS: ${PRETTY_NAME:-unknown}"
    case "${ID:-}${ID_LIKE:-}" in
        *debian*|*raspbian*) ;;
        *) warn "This script targets Raspberry Pi OS / Debian. Continuing anyway." ;;
    esac
fi
if grep -qi 'raspberry pi' /proc/device-tree/model 2>/dev/null; then
    info "Hardware: $(tr -d '\0' < /proc/device-tree/model)"
else
    warn "This doesn't look like a Raspberry Pi. Continuing anyway."
fi

# ---------- 1. install rtl-sdr ----------
info "Updating package lists..."
apt-get update -y

if (( BUILD_FROM_SOURCE )); then
    info "Building RTL-SDR Blog driver from source..."
    # Remove distro packages so the old library doesn't shadow the new one
    apt-get purge -y '^librtlsdr' rtl-sdr 2>/dev/null || true
    apt-get install -y git cmake build-essential pkg-config libusb-1.0-0-dev

    if [[ -d "$SRC_DIR/.git" ]]; then
        git -C "$SRC_DIR" pull --ff-only
    else
        rm -rf "$SRC_DIR"
        git clone --depth 1 "$SRC_REPO" "$SRC_DIR"
    fi

    rm -rf "$SRC_DIR/build"
    mkdir -p "$SRC_DIR/build"
    (
        cd "$SRC_DIR/build"
        cmake .. -DINSTALL_UDEV_RULES=ON -DDETACH_KERNEL_DRIVER=ON
        make -j"$(nproc)"
        make install
    )
    ldconfig
    ok "Built and installed RTL-SDR Blog driver to /usr/local"
else
    info "Installing rtl-sdr from apt..."
    apt-get install -y rtl-sdr
    ok "rtl-sdr installed"
fi

RTL_TCP_BIN="$(command -v rtl_tcp || true)"
[[ -n "$RTL_TCP_BIN" ]] || die "rtl_tcp not found after install"
ok "rtl_tcp binary: $RTL_TCP_BIN"

# ---------- 2. blacklist DVB-T kernel drivers ----------
info "Blacklisting DVB-T kernel drivers..."
cat > "$BLACKLIST_FILE" <<'EOF'
# Prevent the kernel DVB-T driver from claiming RTL2832U dongles,
# so rtl_tcp / librtlsdr can use them as SDRs.
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2832_sdr
blacklist rtl2830
blacklist dvb_usb_v2
EOF
NEED_REBOOT=0
for mod in rtl2832_sdr dvb_usb_rtl28xxu rtl2832 rtl2830; do
    if lsmod | grep -q "^${mod} "; then
        modprobe -r "$mod" 2>/dev/null || NEED_REBOOT=1
    fi
done
ok "DVB-T drivers blacklisted"

# ---------- 3. udev rules ----------
info "Installing udev rules..."
cat > "$UDEV_FILE" <<'EOF'
# RTL2832U-based SDR dongles: allow members of plugdev to access them
SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2832", GROUP="plugdev", MODE="0660"
SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2838", GROUP="plugdev", MODE="0660"
EOF
udevadm control --reload-rules
udevadm trigger
ok "udev rules installed"

# ---------- 4. service user ----------
if ! id "$SERVICE_USER" &>/dev/null; then
    info "Creating system user '$SERVICE_USER'..."
    useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi
getent group plugdev >/dev/null || groupadd --system plugdev
usermod -aG plugdev "$SERVICE_USER"
ok "User '$SERVICE_USER' ready (member of plugdev)"

# ---------- 5. config file ----------
if [[ -f "$CONFIG_FILE" ]]; then
    cp "$CONFIG_FILE" "${CONFIG_FILE}.bak"
    warn "Existing config backed up to ${CONFIG_FILE}.bak"
fi
info "Writing $CONFIG_FILE..."
cat > "$CONFIG_FILE" <<EOF
# rtl_tcp configuration — edit, then: sudo systemctl restart rtl_tcp

# Address to listen on (0.0.0.0 = all interfaces, or a specific LAN IP)
RTL_ADDRESS=${LISTEN_ADDR}

# TCP port clients connect to
RTL_PORT=${PORT}

# Tuner gain in dB (0 = automatic)
RTL_GAIN=${GAIN}

# Frequency correction in ppm
RTL_PPM=${PPM}

# Sample rate in Hz (2048000 is a safe default; max stable is about 2400000)
RTL_RATE=${RATE}

# Dongle index (0 = first dongle)
RTL_DEVICE=${DEVICE}

# Any extra rtl_tcp arguments, e.g. "-T" to enable bias-tee (RTL-SDR Blog driver)
RTL_EXTRA_ARGS=""
EOF
ok "Config written"

# ---------- 6. systemd service ----------
info "Installing systemd service..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=RTL-SDR TCP server (rtl_tcp)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=plugdev
EnvironmentFile=${CONFIG_FILE}
ExecStart=${RTL_TCP_BIN} -a \${RTL_ADDRESS} -p \${RTL_PORT} -g \${RTL_GAIN} -P \${RTL_PPM} -s \${RTL_RATE} -d \${RTL_DEVICE} \$RTL_EXTRA_ARGS
Restart=always
RestartSec=5

# Hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable rtl_tcp.service >/dev/null
ok "Service installed and enabled at boot"

# ---------- 7. firewall ----------
if command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
    info "ufw is active, allowing TCP port $PORT..."
    ufw allow "${PORT}/tcp" comment 'rtl_tcp'
    ok "Firewall rule added"
fi

# ---------- start / check ----------
DONGLE_FOUND=0
if command -v lsusb &>/dev/null && lsusb | grep -qiE '0bda:283[28]'; then
    DONGLE_FOUND=1
    ok "RTL-SDR dongle detected: $(lsusb | grep -iE '0bda:283[28]' | head -n1)"
else
    warn "No RTL-SDR dongle detected on USB. Plug it in and run: sudo systemctl restart rtl_tcp"
fi

if (( NEED_REBOOT )); then
    warn "A DVB-T driver is still in use. Reboot before using rtl_tcp: sudo reboot"
elif (( DONGLE_FOUND )); then
    systemctl restart rtl_tcp.service
    sleep 3
    if systemctl is-active --quiet rtl_tcp.service; then
        ok "rtl_tcp is running"
    else
        warn "rtl_tcp failed to start. Check: journalctl -u rtl_tcp -n 50"
    fi
fi

IP_ADDR="$(hostname -I 2>/dev/null | awk '{print $1}')"
echo
echo "=============================================================="
echo " rtl_tcp installation complete"
echo "--------------------------------------------------------------"
echo " Connect your SDR client (SDR++, SDR#, GQRX, SDRangel) to:"
echo "     ${IP_ADDR:-<pi-ip-address>}:${PORT}"
echo
echo " Config:   $CONFIG_FILE"
echo " Status:   sudo systemctl status rtl_tcp"
echo " Logs:     journalctl -u rtl_tcp -f"
echo " Restart:  sudo systemctl restart rtl_tcp"
echo " Test:     rtl_test -t   (stop the service first)"
echo
echo " NOTE: rtl_tcp has no authentication. Only expose it on a"
echo "       trusted network; don't forward the port to the internet."
echo "=============================================================="
