#!/bin/sh
#
# install-rtl-web.sh - Install the rtl_tcp web management page on Alpine Linux
#
# Run install-rtl-tcp.sh first. This adds a password-protected web page to:
#   - see whether rtl_tcp is running, which dongle is plugged in and who is connected
#   - change sample rate, gain, ppm, bias-tee, address, port and dongle
#   - start, stop and restart rtl_tcp, and turn start-at-boot on or off
#   - read and clear the rtl_tcp log
#
# Usage (as root):
#   sh install-rtl-web.sh [options]
#
# Options:
#   --port PORT         Web page port                   (default: 8080)
#   --address ADDR      Address the web page listens on (default: 0.0.0.0)
#   --user NAME         Login user name                 (default: admin)
#   --reset-password    Ask for a new password even if one is already set
#   --uninstall         Remove the web page and its service
#   -h, --help          Show this help
#
# Only Python 3 is installed (from apk); no other packages are needed.

set -eu

if grep -q "$(printf '\r')" "$0" 2>/dev/null; then
    echo "This file has Windows line endings. Fix it with:  sed -i 's/\r\$//' $0" >&2
    exit 1
fi

WEB_PORT="8080"
WEB_ADDR="0.0.0.0"
WEB_USER="admin"
RESET_PW=0
UNINSTALL=0

APP_DIR="/usr/local/lib/rtl-web"
APP_FILE="$APP_DIR/rtl_web.py"
AUTH_DIR="/etc/rtl-web"
INIT_FILE="/etc/init.d/rtl-web"
CONF_FILE="/etc/conf.d/rtl-web"

info() { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }
need_val() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
is_diskless() { awk '$2=="/" {print $3}' /proc/mounts | grep -q '^tmpfs$'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --port)           need_val "$@"; WEB_PORT="$2"; shift 2 ;;
        --address)        need_val "$@"; WEB_ADDR="$2"; shift 2 ;;
        --user)           need_val "$@"; WEB_USER="$2"; shift 2 ;;
        --reset-password) RESET_PW=1; shift ;;
        --uninstall)      UNINSTALL=1; shift ;;
        -h|--help)        usage ;;
        *)                die "Unknown option: $1 (use --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Please run as root (su, or: doas sh $0)"
case "$WEB_PORT" in ''|*[!0-9]*) die "Invalid port: $WEB_PORT" ;; esac
[ "$WEB_PORT" -ge 1 ] && [ "$WEB_PORT" -le 65535 ] || die "Invalid port: $WEB_PORT"
case "$WEB_ADDR" in *[!0-9a-fA-F.:]*|'') die "Invalid address: $WEB_ADDR" ;; esac
case "$WEB_USER" in *[!A-Za-z0-9_.-]*|'') die "User name may only contain letters, digits, . _ -" ;; esac

# ---------- uninstall ----------
if [ "$UNINSTALL" -eq 1 ]; then
    info "Removing rtl-web..."
    rc-service rtl-web stop 2>/dev/null || true
    rc-update del rtl-web default 2>/dev/null || true
    rm -rf "$APP_DIR" "$AUTH_DIR"
    rm -f "$INIT_FILE" "$CONF_FILE" /var/log/rtl-web.log
    if command -v lbu >/dev/null 2>&1; then
        lbu exclude "$APP_DIR" 2>/dev/null || true
        for f in "$INIT_FILE" "$CONF_FILE" "$AUTH_DIR"; do lbu delete "$f" 2>/dev/null || true; done
        is_diskless && lbu commit
    fi
    ok "rtl-web removed (rtl_tcp itself was not touched)"
    exit 0
fi

# ---------- checks ----------
[ -f /etc/alpine-release ] || warn "This doesn't look like Alpine Linux. Continuing anyway."
command -v rc-service >/dev/null 2>&1 || die "OpenRC (rc-service) not found."
if [ ! -f /etc/init.d/rtl_tcp ] || [ ! -f /etc/conf.d/rtl_tcp ]; then
    warn "rtl_tcp service not found. Run install-rtl-tcp.sh first, or the page will have nothing to manage."
fi
if [ -f /etc/conf.d/rtl_tcp ] && grep -q "^RTL_PORT=\"\{0,1\}${WEB_PORT}\"\{0,1\}\$" /etc/conf.d/rtl_tcp; then
    die "Port $WEB_PORT is already used by rtl_tcp. Pick another with --port."
fi

# ---------- 1. Python ----------
if ! command -v python3 >/dev/null 2>&1; then
    info "Installing Python 3..."
    apk update
    apk add python3
fi
ok "Python: $(python3 --version 2>&1)"

# ---------- 2. app ----------
info "Installing web app to $APP_FILE..."
mkdir -p "$APP_DIR"
cat > "$APP_FILE" <<'RTLWEB_PY_EOF'
#!/usr/bin/env python3
"""
rtl-web - small web management page for rtl_tcp on Alpine Linux (Raspberry Pi).

Uses only the Python 3 standard library.

  python3 rtl_web.py [--address 0.0.0.0] [--port 8080]   run the web server
  python3 rtl_web.py --set-password [USER]                 set the login password

It reads and writes /etc/conf.d/rtl_tcp and controls the OpenRC service
"rtl_tcp" with rc-service / rc-update, so it must run as root.
"""
import argparse
import base64
import getpass
import glob
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = "1.0"
CONF_FILE = os.environ.get("RTL_CONF", "/etc/conf.d/rtl_tcp")
AUTH_FILE = os.environ.get("RTL_WEB_AUTH", "/etc/rtl-web/auth")
LOG_FILE = os.environ.get("RTL_LOG", "/var/log/rtl_tcp.log")
SYSFS_USB = os.environ.get("RTL_SYSFS_USB", "/sys/bus/usb/devices")
SERVICE = "rtl_tcp"
PBKDF2_ITERATIONS = 200_000

# Known RTL2832U USB IDs (vendor, product)
RTL_IDS = {("0bda", "2832"), ("0bda", "2838")}

GAIN_STEPS = [0.9, 1.4, 2.7, 3.7, 7.7, 8.7, 12.5, 14.4, 15.7, 16.6, 19.7, 20.7,
              22.9, 25.4, 28.0, 29.7, 32.8, 33.8, 36.4, 37.2, 38.6, 40.2, 42.1,
              43.4, 43.9, 44.5, 48.0, 49.6]
SAMPLE_RATES = [250000, 1024000, 1536000, 1792000, 1920000, 2048000, 2160000,
                2400000, 2560000, 2880000, 3200000]
RESERVED_FLAGS = {"-a", "-p", "-g", "-P", "-s", "-d", "-T"}  # these have their own fields

_cmd_lock = threading.Lock()


# --------------------------------------------------------------------------- #
# Password handling
# --------------------------------------------------------------------------- #
def hash_password(password, salt=None, iterations=PBKDF2_ITERATIONS):
    salt = salt or secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    return "pbkdf2_sha256${}${}${}".format(
        iterations, base64.b64encode(salt).decode(), base64.b64encode(digest).decode())


def load_auth():
    try:
        with open(AUTH_FILE) as f:
            line = f.readline().strip()
        user, stored = line.split(":", 1)
        return user, stored
    except (OSError, ValueError):
        return None, None


def check_credentials(user, password):
    stored_user, stored = load_auth()
    if not stored_user:
        return False
    try:
        algo, iterations, salt_b64, _ = stored.split("$")
        if algo != "pbkdf2_sha256":
            return False
        candidate = hash_password(password, base64.b64decode(salt_b64), int(iterations))
    except (ValueError, TypeError):
        return False
    user_ok = hmac.compare_digest(user.encode(), stored_user.encode())
    pass_ok = hmac.compare_digest(candidate.encode(), stored.encode())
    return user_ok and pass_ok


def set_password(user):
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", user):
        sys.exit("User name may only contain letters, digits, . _ -")
    while True:
        p1 = getpass.getpass("New password for web user '{}': ".format(user))
        if len(p1) < 6:
            print("Use at least 6 characters.")
            continue
        p2 = getpass.getpass("Repeat password: ")
        if p1 != p2:
            print("Passwords don't match, try again.")
            continue
        break
    os.makedirs(os.path.dirname(AUTH_FILE), exist_ok=True)
    fd = os.open(AUTH_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("{}:{}\n".format(user, hash_password(p1)))
    os.chmod(AUTH_FILE, 0o600)
    print("Password saved to {}".format(AUTH_FILE))


# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
def run(cmd, timeout=30):
    """Run a command (list, no shell). Returns (returncode, combined output)."""
    try:
        with _cmd_lock:
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=timeout, text=True)
        return p.returncode, p.stdout.strip()
    except FileNotFoundError:
        return 127, "{}: command not found".format(cmd[0])
    except subprocess.TimeoutExpired:
        return 124, "{}: timed out".format(" ".join(cmd))


def read_file(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def is_diskless():
    try:
        with open("/proc/mounts") as f:
            for line in f:
                parts = line.split()
                if len(parts) > 2 and parts[1] == "/":
                    return parts[2] == "tmpfs"
    except OSError:
        pass
    return False


def lbu_commit():
    """Save /etc changes on diskless installs. Returns a message or None."""
    if not is_diskless():
        return None
    rc, out = run(["lbu", "commit"], timeout=60)
    return "Saved with lbu commit" if rc == 0 else "lbu commit failed: " + out


# --------------------------------------------------------------------------- #
# Settings file
# --------------------------------------------------------------------------- #
CONF_LINE = re.compile(r'^\s*([A-Z_][A-Z0-9_]*)=(?:"([^"]*)"|\'([^\']*)\'|(\S*))')


def read_conf():
    values = {}
    try:
        with open(CONF_FILE) as f:
            for line in f:
                m = CONF_LINE.match(line)
                if m:
                    values[m.group(1)] = next(g for g in m.groups()[1:] if g is not None)
    except OSError:
        pass
    return values


def settings_from_conf(conf):
    extra = conf.get("RTL_EXTRA_ARGS", "").split()
    bias = "-T" in extra
    extra = [a for a in extra if a != "-T"]
    return {
        "address": conf.get("RTL_ADDRESS", "0.0.0.0"),
        "port": conf.get("RTL_PORT", "1234"),
        "gain": conf.get("RTL_GAIN", "0"),
        "ppm": conf.get("RTL_PPM", "0"),
        "rate": conf.get("RTL_RATE", "2048000"),
        "device": conf.get("RTL_DEVICE", "0"),
        "bias_tee": bias,
        "extra_args": " ".join(extra),
    }


def _int(value, name, lo, hi):
    try:
        v = int(str(value).strip())
    except ValueError:
        raise ValueError("{} must be a whole number".format(name))
    if not lo <= v <= hi:
        raise ValueError("{} must be between {} and {}".format(name, lo, hi))
    return v


def validate_settings(data):
    """Return a clean settings dict, or raise ValueError with a readable message."""
    out = {}
    addr = str(data.get("address", "")).strip()
    try:
        ipaddress.ip_address(addr)
    except ValueError:
        raise ValueError("Listen address must be an IP address, e.g. 0.0.0.0")
    out["address"] = addr

    out["port"] = str(_int(data.get("port"), "Port", 1, 65535))

    try:
        gain = float(str(data.get("gain", "0")).strip())
    except ValueError:
        raise ValueError("Gain must be a number")
    if not 0 <= gain <= 60:
        raise ValueError("Gain must be between 0 and 60 dB (0 = auto)")
    out["gain"] = "0" if gain == 0 else "{:.1f}".format(gain)

    out["ppm"] = str(_int(data.get("ppm"), "PPM correction", -500, 500))

    rate = _int(data.get("rate"), "Sample rate", 225001, 3200000)
    if 300000 < rate <= 900000:
        raise ValueError("Sample rate must be 225001-300000 or 900001-3200000 Hz")
    out["rate"] = str(rate)

    device = str(data.get("device", "0")).strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", device):
        raise ValueError("Device must be an index (0, 1, ...) or a serial number")
    out["device"] = device

    out["bias_tee"] = bool(data.get("bias_tee"))

    extra = str(data.get("extra_args", "")).strip()
    if len(extra) > 128 or not re.fullmatch(r"[A-Za-z0-9 ._=:-]*", extra):
        raise ValueError("Extra arguments may only contain letters, digits, spaces and . _ = : -")
    clash = [a for a in extra.split() if a in RESERVED_FLAGS]
    if clash:
        raise ValueError("Set {} with the fields above, not in extra arguments".format(", ".join(clash)))
    out["extra_args"] = " ".join(extra.split())
    return out


def write_conf(s):
    conf = read_conf()
    rtl_bin = conf.get("RTL_BIN", "/usr/bin/rtl_tcp")
    if not re.fullmatch(r"/[A-Za-z0-9_./-]+", rtl_bin):
        rtl_bin = "/usr/bin/rtl_tcp"
    extra = " ".join(filter(None, ["-T" if s["bias_tee"] else "", s["extra_args"]]))
    text = """# rtl_tcp settings - edit, then: rc-service rtl_tcp restart
# (also edited by the rtl-web management page)

# Path to the rtl_tcp program
RTL_BIN="{bin}"

# Address to listen on (0.0.0.0 = all interfaces, or a specific LAN IP)
RTL_ADDRESS="{address}"

# TCP port clients connect to
RTL_PORT="{port}"

# Tuner gain in dB (0 = automatic)
RTL_GAIN="{gain}"

# Frequency correction in ppm
RTL_PPM="{ppm}"

# Sample rate in Hz (2048000 is a safe default; max stable is about 2400000)
RTL_RATE="{rate}"

# Dongle index (0 = first dongle) or serial number
RTL_DEVICE="{device}"

# Extra rtl_tcp arguments ("-T" enables bias-tee on the RTL-SDR Blog driver)
RTL_EXTRA_ARGS="{extra}"
""".format(bin=rtl_bin, extra=extra, **s)
    directory = os.path.dirname(CONF_FILE) or "."
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".rtl_tcp.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, CONF_FILE)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


# --------------------------------------------------------------------------- #
# Status
# --------------------------------------------------------------------------- #
def service_state():
    rc, out = run(["rc-service", SERVICE, "status"], timeout=10)
    if rc == 127:
        return "unavailable", out
    low = out.lower()
    for word in ("started", "crashed", "stopped", "starting", "stopping"):
        if "status: " + word in low or low.endswith(word):
            return word, out
    return ("started" if rc == 0 else "stopped"), out


def enabled_at_boot():
    rc, out = run(["rc-update", "show", "default"], timeout=10)
    return rc == 0 and any(line.split("|")[0].strip() == SERVICE for line in out.splitlines())


def find_dongles():
    dongles = []
    for path in sorted(glob.glob(os.path.join(SYSFS_USB, "*"))):
        vid = read_file(os.path.join(path, "idVendor"))
        pid = read_file(os.path.join(path, "idProduct"))
        if (vid, pid) not in RTL_IDS:
            continue
        dongles.append({
            "id": "{}:{}".format(vid, pid),
            "manufacturer": read_file(os.path.join(path, "manufacturer"), "Unknown"),
            "product": read_file(os.path.join(path, "product"), "RTL2832U"),
            "serial": read_file(os.path.join(path, "serial"), ""),
            "bus": read_file(os.path.join(path, "busnum")),
            "dev": read_file(os.path.join(path, "devnum")),
            "speed": read_file(os.path.join(path, "speed")),
        })
    return dongles


def tail_lines(path, n=200, max_bytes=256 * 1024):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            data = f.read().decode("utf-8", "replace")
    except OSError:
        return []
    lines = data.splitlines()
    if size > max_bytes and lines:
        lines = lines[1:]
    return lines[-n:]


def log_insights(lines):
    tuner, client, client_addr = None, "none", None
    for line in lines:
        m = re.search(r"Found (.+?) tuner", line)
        if m:
            tuner = m.group(1)
        low = line.lower()
        if "client accepted" in low:
            client = "connected"
            m = re.search(r"client accepted!?\s*(\S+)?", line, re.I)
            client_addr = m.group(1) if m and m.group(1) else None
        elif any(k in low for k in ("all threads dead", "comm recv bye", "listening",
                                    "signal caught", "worker cond timeout")):
            if client == "connected":
                client, client_addr = "disconnected", None
    return {"tuner": tuner, "client": client, "client_addr": client_addr}


def system_info():
    info = {"hostname": socket.gethostname()}
    temp = read_file("/sys/class/thermal/thermal_zone0/temp")
    info["cpu_temp_c"] = round(int(temp) / 1000, 1) if temp.isdigit() else None
    up = read_file("/proc/uptime").split()
    info["uptime_s"] = int(float(up[0])) if up else None
    load = read_file("/proc/loadavg").split()
    info["load"] = load[:3] if load else None
    mem = {}
    for line in read_file("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        if k in ("MemTotal", "MemAvailable"):
            mem[k] = int(v.split()[0]) // 1024
    info["mem_total_mb"] = mem.get("MemTotal")
    info["mem_avail_mb"] = mem.get("MemAvailable")
    info["model"] = read_file("/proc/device-tree/model").replace("\x00", "") or None
    info["alpine"] = read_file("/etc/alpine-release") or None
    info["ips"] = local_ips()
    return info


def local_ips():
    rc, out = run(["ip", "-4", "-o", "addr", "show", "scope", "global"], timeout=5)
    ips = re.findall(r"inet (\d+\.\d+\.\d+\.\d+)", out) if rc == 0 else []
    return ips


def full_status():
    state, raw = service_state()
    lines = tail_lines(LOG_FILE, 400)
    return {
        "version": VERSION,
        "service": {"state": state, "raw": raw, "boot": enabled_at_boot()},
        "settings": settings_from_conf(read_conf()),
        "dongles": find_dongles(),
        "log": log_insights(lines),
        "system": system_info(),
        "diskless": is_diskless(),
        "options": {"gains": GAIN_STEPS, "rates": SAMPLE_RATES},
    }


# --------------------------------------------------------------------------- #
# HTTP server
# --------------------------------------------------------------------------- #
_failed = {}


class Handler(BaseHTTPRequestHandler):
    server_version = "rtl-web/" + VERSION
    sys_version = ""

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.client_address[0], fmt % args))

    # ---- auth -------------------------------------------------------------
    def authorized(self):
        header = self.headers.get("Authorization", "")
        if header.startswith("Basic "):
            try:
                user, _, pw = base64.b64decode(header[6:]).decode().partition(":")
            except (ValueError, UnicodeDecodeError):
                user, pw = "", ""
            if check_credentials(user, pw):
                _failed.pop(self.client_address[0], None)
                return True
            # Slow down password guessing
            n = _failed.get(self.client_address[0], 0) + 1
            _failed[self.client_address[0]] = n
            time.sleep(min(n, 5))
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="rtl_tcp manager", charset="UTF-8"')
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(b"Login required\n")
        return False

    # ---- responses --------------------------------------------------------
    def common_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'")

    def send_body(self, code, body, ctype):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.common_headers()
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, code, obj):
        self.send_body(code, json.dumps(obj), "application/json")

    def read_json(self):
        # A custom header can't be sent cross-site without a CORS preflight,
        # which this server never approves, so this blocks CSRF.
        if self.headers.get("X-RTL-Web") != "1":
            raise PermissionError("Missing X-RTL-Web header")
        length = int(self.headers.get("Content-Length") or 0)
        if length > 16 * 1024:
            raise ValueError("Request too large")
        raw = self.rfile.read(length) if length else b"{}"
        data = json.loads(raw or b"{}")
        if not isinstance(data, dict):
            raise ValueError("Expected a JSON object")
        return data

    # ---- routes -----------------------------------------------------------
    def do_GET(self):
        if not self.authorized():
            return
        url = urlparse(self.path)
        if url.path == "/":
            self.send_body(200, INDEX_HTML, "text/html; charset=utf-8")
        elif url.path == "/app.css":
            self.send_body(200, APP_CSS, "text/css; charset=utf-8")
        elif url.path == "/app.js":
            self.send_body(200, APP_JS, "application/javascript; charset=utf-8")
        elif url.path == "/api/status":
            self.send_json(200, full_status())
        elif url.path == "/api/log":
            q = parse_qs(url.query)
            try:
                n = max(10, min(2000, int(q.get("lines", ["200"])[0])))
            except ValueError:
                n = 200
            self.send_json(200, {"lines": tail_lines(LOG_FILE, n), "file": LOG_FILE})
        else:
            self.send_json(404, {"error": "Not found"})

    def do_POST(self):
        if not self.authorized():
            return
        try:
            data = self.read_json()
        except PermissionError as e:
            return self.send_json(403, {"error": str(e)})
        except (ValueError, json.JSONDecodeError) as e:
            return self.send_json(400, {"error": "Bad request: {}".format(e)})

        path = urlparse(self.path).path
        try:
            if path == "/api/settings":
                return self.post_settings(data)
            if path == "/api/service":
                return self.post_service(data)
            if path == "/api/log/clear":
                return self.post_clear_log()
        except OSError as e:
            return self.send_json(500, {"error": "System error: {}".format(e)})
        self.send_json(404, {"error": "Not found"})

    def post_settings(self, data):
        try:
            s = validate_settings(data.get("settings") or {})
        except ValueError as e:
            return self.send_json(400, {"error": str(e)})
        write_conf(s)
        messages = ["Settings saved"]
        ok = True
        if data.get("apply"):
            rc, out = run(["rc-service", SERVICE, "restart"], timeout=45)
            ok = rc == 0
            messages.append("rtl_tcp restarted" if ok else "Restart failed: " + out)
        msg = lbu_commit()
        if msg:
            messages.append(msg)
        self.send_json(200 if ok else 500, {"ok": ok, "message": ". ".join(messages),
                                            "settings": settings_from_conf(read_conf())})

    def post_service(self, data):
        action = data.get("action")
        if action in ("start", "stop", "restart"):
            rc, out = run(["rc-service", SERVICE, action], timeout=45)
            label = {"start": "started", "stop": "stopped", "restart": "restarted"}[action]
            msg = "rtl_tcp " + label if rc == 0 else "Failed: " + out
        elif action in ("enable", "disable"):
            cmd = ["rc-update", "add" if action == "enable" else "del", SERVICE, "default"]
            rc, out = run(cmd, timeout=15)
            msg = ("Start at boot " + ("on" if action == "enable" else "off")) if rc == 0 else "Failed: " + out
            if rc == 0:
                extra = lbu_commit()
                if extra:
                    msg += ". " + extra
        else:
            return self.send_json(400, {"error": "Unknown action"})
        self.send_json(200 if rc == 0 else 500, {"ok": rc == 0, "message": msg})

    def post_clear_log(self):
        if os.path.exists(LOG_FILE):
            with open(LOG_FILE, "w"):
                pass
        self.send_json(200, {"ok": True, "message": "Log cleared"})


# --------------------------------------------------------------------------- #
# Front end (served as three files so the strict CSP can block inline script)
# --------------------------------------------------------------------------- #
INDEX_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>rtl_tcp manager</title>
<link rel="stylesheet" href="/app.css">
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='7' fill='%230f766e'/%3E%3Cpath d='M6 18c3-8 5-8 7 0s4 8 7 0 4-8 6-2' stroke='white' stroke-width='2.6' fill='none' stroke-linecap='round'/%3E%3C/svg%3E">
<script src="/app.js" defer></script>
</head>
<body>
<header class="top">
  <div class="brand">
    <svg viewBox="0 0 32 32" aria-hidden="true"><rect width="32" height="32" rx="7"/><path d="M6 18c3-8 5-8 7 0s4 8 7 0 4-8 6-2"/></svg>
    <div>
      <h1>rtl_tcp manager</h1>
      <p id="host" class="muted">Connecting…</p>
    </div>
  </div>
  <div id="state-pill" class="pill">…</div>
</header>

<main>
  <section class="card span-2" id="card-service">
    <div class="card-head">
      <h2>Server</h2>
      <label class="switch" title="Start rtl_tcp automatically when the Pi boots">
        <input type="checkbox" id="boot-toggle"><span></span> Start at boot
      </label>
    </div>
    <div class="connect">
      <span class="muted">Connect your SDR app to</span>
      <code id="connect-addr">—</code>
      <button class="ghost small" id="copy-addr" type="button">Copy</button>
    </div>
    <div class="stats">
      <div><span class="label">Client</span><span id="client" class="value">—</span><span id="client-addr" class="sub"></span></div>
      <div><span class="label">Tuner</span><span id="tuner" class="value">—</span></div>
      <div><span class="label">Sample rate</span><span id="rate-now" class="value">—</span></div>
      <div><span class="label">Gain</span><span id="gain-now" class="value">—</span></div>
    </div>
    <div class="actions">
      <button id="btn-start" data-action="start" type="button">Start</button>
      <button id="btn-restart" data-action="restart" class="secondary" type="button">Restart</button>
      <button id="btn-stop" data-action="stop" class="danger" type="button">Stop</button>
    </div>
  </section>

  <section class="card" id="card-system">
    <h2>Raspberry Pi</h2>
    <dl class="kv" id="sys"></dl>
  </section>

  <section class="card span-2" id="card-settings">
    <div class="card-head">
      <h2>Settings</h2>
      <span id="dirty" class="badge hidden">Unsaved changes</span>
    </div>
    <form id="settings" novalidate autocomplete="off">
      <div class="grid">
        <label>Sample rate
          <select name="rate" id="f-rate"></select>
          <small>2.048 MS/s is safe. Above 2.4 MS/s may drop samples.</small>
        </label>
        <label>Gain
          <select name="gain" id="f-gain"></select>
          <small>Auto lets the tuner decide. Lower it if strong signals overload.</small>
        </label>
        <label>Frequency correction (ppm)
          <input name="ppm" id="f-ppm" type="number" min="-500" max="500" step="1">
          <small>Most TCXO dongles need 0.</small>
        </label>
        <label>Dongle
          <input name="device" id="f-device" list="dongle-list">
          <datalist id="dongle-list"></datalist>
          <small>Index (0 = first) or serial number.</small>
        </label>
        <label>Listen address
          <input name="address" id="f-address" spellcheck="false">
          <small>0.0.0.0 listens on every network interface.</small>
        </label>
        <label>Port
          <input name="port" id="f-port" type="number" min="1" max="65535">
          <small>Default 1234.</small>
        </label>
        <label class="wide check">
          <input type="checkbox" name="bias_tee" id="f-bias">
          <span><strong>Bias-tee</strong> — powers an LNA or active antenna through the coax.
          Needs the RTL-SDR Blog driver. Don't turn on with a DC-shorted antenna.</span>
        </label>
        <label class="wide">Extra arguments
          <input name="extra_args" id="f-extra" spellcheck="false" placeholder="e.g. -b 16">
          <small>Passed straight to rtl_tcp. Letters, digits, spaces and . _ = : - only.</small>
        </label>
      </div>
      <p id="form-error" class="error hidden" role="alert"></p>
      <div class="actions">
        <button type="submit" id="btn-apply">Save &amp; restart</button>
        <button type="button" id="btn-save" class="secondary">Save only</button>
        <button type="button" id="btn-reset" class="ghost">Discard changes</button>
      </div>
    </form>
  </section>

  <section class="card" id="card-dongles">
    <h2>Dongles</h2>
    <div id="dongles"></div>
  </section>

  <section class="card span-3" id="card-log">
    <div class="card-head">
      <h2>Log</h2>
      <div class="row">
        <label class="switch"><input type="checkbox" id="log-follow" checked><span></span> Live</label>
        <button class="ghost small" id="btn-clear-log" type="button">Clear</button>
      </div>
    </div>
    <pre id="log" tabindex="0">Loading…</pre>
  </section>
</main>

<footer class="muted">rtl-web <span id="ver"></span> · rtl_tcp has no password: keep the port on your own network.</footer>
<div id="toast" role="status" aria-live="polite"></div>
</body>
</html>
"""

APP_CSS = r""":root{
  --bg:#f4f6f8;--card:#fff;--fg:#14202b;--muted:#5d6b78;--line:#e2e7ec;
  --accent:#0f766e;--accent-fg:#fff;--accent-soft:#e3f3f1;
  --ok:#15803d;--ok-soft:#e5f6ea;--warn:#b45309;--warn-soft:#fdf1e1;--bad:#b91c1c;--bad-soft:#fde8e8;
  --code:#0b1620;--code-fg:#cfe3ef;--radius:12px;
  font-family:system-ui,-apple-system,"Segoe UI",Roboto,Ubuntu,sans-serif;
}
@media (prefers-color-scheme:dark){:root{
  --bg:#0d1419;--card:#152029;--fg:#e4ecf1;--muted:#93a3b0;--line:#24323d;
  --accent:#2dd4bf;--accent-fg:#06221f;--accent-soft:#123a36;
  --ok:#4ade80;--ok-soft:#173726;--warn:#fbbf24;--warn-soft:#3a2d12;--bad:#f87171;--bad-soft:#3d1a1a;
  --code:#081016;--code-fg:#b8d3e3;
}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font-size:15px;line-height:1.45}
.top{display:flex;align-items:center;justify-content:space-between;gap:16px;
  padding:18px clamp(16px,4vw,40px);border-bottom:1px solid var(--line);background:var(--card)}
.brand{display:flex;align-items:center;gap:12px}
.brand svg{width:38px;height:38px;flex:none}
.brand rect{fill:var(--accent)}
.brand path{stroke:var(--accent-fg);stroke-width:2.6;fill:none;stroke-linecap:round}
h1{font-size:18px;margin:0}
h2{font-size:13px;margin:0 0 14px;text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}
.muted{color:var(--muted);margin:0;font-size:13px}
main{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:18px;
  padding:22px clamp(16px,4vw,40px);max-width:1280px;margin:0 auto}
.card{background:var(--card);border:1px solid var(--line);border-radius:var(--radius);padding:20px;min-width:0}
.span-2{grid-column:span 2}.span-3{grid-column:span 3}
@media (max-width:900px){main{grid-template-columns:1fr}.span-2,.span-3{grid-column:auto}}
.card-head{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:14px}
.card-head h2{margin:0}
.row{display:flex;align-items:center;gap:12px}
.pill{padding:6px 14px;border-radius:999px;font-weight:600;font-size:13px;background:var(--line);white-space:nowrap}
.pill::before{content:"";display:inline-block;width:8px;height:8px;border-radius:50%;background:currentColor;margin-right:8px;vertical-align:1px}
.pill.started{background:var(--ok-soft);color:var(--ok)}
.pill.stopped{background:var(--bad-soft);color:var(--bad)}
.pill.crashed,.pill.starting,.pill.stopping,.pill.unavailable{background:var(--warn-soft);color:var(--warn)}
.connect{display:flex;align-items:center;flex-wrap:wrap;gap:10px;padding:12px 14px;border-radius:10px;background:var(--accent-soft);margin-bottom:16px}
.connect code{font-size:17px;font-weight:600;color:var(--fg)}
.stats{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px;margin-bottom:18px}
@media (max-width:600px){.stats{grid-template-columns:repeat(2,1fr)}}
.stats>div{border:1px solid var(--line);border-radius:10px;padding:10px 12px;min-width:0}
.label{display:block;font-size:12px;color:var(--muted)}
.value{display:block;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.value.ok{color:var(--ok)}
.sub{display:block;font-size:12px;color:var(--muted);overflow-wrap:anywhere}
.actions{display:flex;flex-wrap:wrap;gap:10px}
button{font:inherit;font-weight:600;border:1px solid transparent;border-radius:9px;padding:9px 16px;cursor:pointer;
  background:var(--accent);color:var(--accent-fg)}
button.secondary{background:transparent;color:var(--accent);border-color:var(--accent)}
button.danger{background:transparent;color:var(--bad);border-color:var(--bad)}
button.ghost{background:transparent;color:var(--fg);border-color:var(--line)}
button.small{padding:4px 10px;font-size:13px}
button:disabled{opacity:.45;cursor:not-allowed}
button:focus-visible,input:focus-visible,select:focus-visible,pre:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px 18px}
@media (max-width:600px){.grid{grid-template-columns:1fr}}
.grid label{display:flex;flex-direction:column;gap:6px;font-weight:600;font-size:14px}
.grid label.wide{grid-column:1/-1}
.grid small{font-weight:400;color:var(--muted);font-size:12.5px}
input,select{font:inherit;padding:9px 11px;border-radius:9px;border:1px solid var(--line);background:var(--bg);color:var(--fg);width:100%}
input[aria-invalid=true]{border-color:var(--bad)}
label.check{flex-direction:row;align-items:flex-start;gap:10px;font-weight:400;padding:12px;border:1px solid var(--line);border-radius:10px}
label.check input{width:18px;height:18px;margin-top:2px;flex:none;accent-color:var(--accent)}
.switch{display:inline-flex;align-items:center;gap:8px;font-size:13px;cursor:pointer;user-select:none}
.switch input{position:absolute;opacity:0;width:1px;height:1px}
.switch span{width:36px;height:20px;border-radius:999px;background:var(--line);position:relative;transition:.15s}
.switch span::after{content:"";position:absolute;top:2px;left:2px;width:16px;height:16px;border-radius:50%;background:#fff;transition:.15s;box-shadow:0 1px 2px #0003}
.switch input:checked+span{background:var(--accent)}
.switch input:checked+span::after{left:18px}
.switch input:focus-visible+span{outline:2px solid var(--accent);outline-offset:2px}
.badge{font-size:12px;font-weight:600;padding:3px 10px;border-radius:999px;background:var(--warn-soft);color:var(--warn)}
.hidden{display:none!important}
.error{color:var(--bad);background:var(--bad-soft);padding:10px 12px;border-radius:9px;margin:16px 0 0}
#card-settings .actions{margin-top:18px}
.kv{display:grid;grid-template-columns:auto 1fr;gap:8px 14px;margin:0;font-size:14px}
.kv dt{color:var(--muted)}.kv dd{margin:0;font-weight:600;overflow-wrap:anywhere}
.dongle{border:1px solid var(--line);border-radius:10px;padding:12px;margin-bottom:10px}
.dongle:last-child{margin-bottom:0}
.dongle strong{display:block}
.dongle span{display:block;font-size:13px;color:var(--muted)}
.empty{color:var(--warn);background:var(--warn-soft);padding:12px;border-radius:10px;font-size:14px;margin:0}
pre#log{margin:0;background:var(--code);color:var(--code-fg);border-radius:10px;padding:14px;height:300px;overflow:auto;
  font:12.5px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;white-space:pre-wrap;overflow-wrap:anywhere}
footer{text-align:center;padding:8px 16px 28px}
#toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%) translateY(20px);opacity:0;pointer-events:none;
  background:var(--fg);color:var(--bg);padding:11px 18px;border-radius:10px;font-weight:600;transition:.2s;max-width:90vw}
#toast.show{opacity:1;transform:translateX(-50%) translateY(0)}
#toast.bad{background:var(--bad);color:#fff}
"""

APP_JS = r"""'use strict';
const $ = (id) => document.getElementById(id);
const state = { status: null, dirty: false, busy: false };

async function api(path, body) {
  const opts = { headers: { 'X-RTL-Web': '1' } };
  if (body !== undefined) {
    opts.method = 'POST';
    opts.headers['Content-Type'] = 'application/json';
    opts.body = JSON.stringify(body);
  }
  const res = await fetch(path, opts);
  let data = {};
  try { data = await res.json(); } catch (e) { /* not JSON */ }
  if (!res.ok) throw new Error(data.error || data.message || ('HTTP ' + res.status));
  return data;
}

let toastTimer;
function toast(msg, bad) {
  const t = $('toast');
  t.textContent = msg;
  t.className = 'show' + (bad ? ' bad' : '');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.className = ''; }, bad ? 6000 : 3000);
}

const fmtRate = (r) => (Number(r) / 1e6).toFixed(3).replace(/\.?0+$/, '') + ' MS/s';
const fmtGain = (g) => Number(g) === 0 ? 'Auto' : Number(g).toFixed(1) + ' dB';
function fmtUptime(s) {
  if (s == null) return '—';
  const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return (d ? d + 'd ' : '') + (h ? h + 'h ' : '') + m + 'm';
}

function fillSelect(sel, items, current, label) {
  const values = items.map(String);
  if (current !== undefined && !values.includes(String(current))) values.push(String(current));
  values.sort((a, b) => Number(a) - Number(b));
  sel.replaceChildren(...values.map((v) => new Option(label(v), v)));
  if (current !== undefined) sel.value = String(current);
}

function fillForm(s, opts) {
  fillSelect($('f-rate'), opts.rates, s.rate, fmtRate);
  fillSelect($('f-gain'), [0, ...opts.gains], s.gain === '0' ? '0' : String(Number(s.gain)), fmtGain);
  $('f-ppm').value = s.ppm;
  $('f-device').value = s.device;
  $('f-address').value = s.address;
  $('f-port').value = s.port;
  $('f-bias').checked = !!s.bias_tee;
  $('f-extra').value = s.extra_args;
  setDirty(false);
  showError('');
}

function readForm() {
  return {
    rate: $('f-rate').value, gain: $('f-gain').value, ppm: $('f-ppm').value,
    device: $('f-device').value.trim(), address: $('f-address').value.trim(),
    port: $('f-port').value, bias_tee: $('f-bias').checked, extra_args: $('f-extra').value.trim(),
  };
}

function setDirty(d) { state.dirty = d; $('dirty').classList.toggle('hidden', !d); }
function showError(msg) { const e = $('form-error'); e.textContent = msg; e.classList.toggle('hidden', !msg); }

function render(st) {
  state.status = st;
  const svc = st.service.state;
  const pill = $('state-pill');
  pill.className = 'pill ' + svc;
  pill.textContent = { started: 'Running', stopped: 'Stopped', crashed: 'Crashed', starting: 'Starting',
    stopping: 'Stopping', unavailable: 'OpenRC not found' }[svc] || svc;

  const running = svc === 'started';
  if (!state.busy) {
    $('btn-start').disabled = running;
    $('btn-stop').disabled = !running && svc !== 'crashed';
    $('btn-restart').disabled = false;
  }
  $('boot-toggle').checked = st.service.boot;

  const s = st.settings, sys = st.system;
  const ip = s.address !== '0.0.0.0' ? s.address : (sys.ips[0] || location.hostname);
  $('connect-addr').textContent = ip + ':' + s.port;
  $('host').textContent = sys.hostname + (sys.ips.length ? ' · ' + sys.ips.join(', ') : '');

  const client = $('client');
  $('client-addr').textContent = '';
  if (!running) { client.textContent = '—'; client.className = 'value'; }
  else if (st.log.client === 'connected') {
    client.textContent = 'Connected';
    client.className = 'value ok';
    $('client-addr').textContent = st.log.client_addr || '';
  } else { client.textContent = 'Waiting'; client.className = 'value'; }
  $('tuner').textContent = st.log.tuner || '—';
  $('rate-now').textContent = fmtRate(s.rate);
  $('gain-now').textContent = fmtGain(s.gain);

  const rows = [
    ['Model', sys.model || '—'], ['Alpine', sys.alpine || '—'],
    ['CPU temp', sys.cpu_temp_c != null ? sys.cpu_temp_c + ' °C' : '—'],
    ['Load', sys.load ? sys.load.join('  ') : '—'],
    ['Memory', sys.mem_total_mb ? (sys.mem_avail_mb + ' / ' + sys.mem_total_mb + ' MB free') : '—'],
    ['Uptime', fmtUptime(sys.uptime_s)],
    ['Storage', st.diskless ? 'Run from RAM (saved with lbu)' : 'Disk'],
  ];
  $('sys').replaceChildren(...rows.flatMap(([k, v]) => {
    const dt = document.createElement('dt'); dt.textContent = k;
    const dd = document.createElement('dd'); dd.textContent = v;
    return [dt, dd];
  }));

  const box = $('dongles');
  if (!st.dongles.length) {
    const p = document.createElement('p'); p.className = 'empty';
    p.textContent = 'No RTL-SDR dongle found. Check that it is plugged in.';
    box.replaceChildren(p);
  } else {
    box.replaceChildren(...st.dongles.map((d, i) => {
      const div = document.createElement('div'); div.className = 'dongle';
      const t = document.createElement('strong'); t.textContent = '#' + i + ' ' + d.product;
      const a = document.createElement('span'); a.textContent = d.manufacturer + ' · ' + d.id;
      const b = document.createElement('span');
      b.textContent = (d.serial ? 'Serial ' + d.serial + ' · ' : '') + 'USB bus ' + d.bus + ', device ' + d.dev +
        (d.speed ? ' · ' + d.speed + ' Mb/s' : '');
      div.append(t, a, b); return div;
    }));
  }
  $('dongle-list').replaceChildren(...st.dongles.flatMap((d, i) => {
    const opts = [new Option('#' + i + ' ' + d.product, String(i))];
    if (d.serial) opts.push(new Option('Serial of #' + i, d.serial));
    return opts;
  }));
  $('ver').textContent = st.version;
}

async function refresh(first) {
  try {
    const st = await api('/api/status');
    render(st);
    if (first || !state.dirty) fillForm(st.settings, st.options);
  } catch (e) {
    $('state-pill').className = 'pill unavailable';
    $('state-pill').textContent = 'Connection lost';
  }
}

async function refreshLog() {
  try {
    const data = await api('/api/log?lines=300');
    const pre = $('log');
    const atBottom = pre.scrollHeight - pre.scrollTop - pre.clientHeight < 40;
    pre.textContent = data.lines.length ? data.lines.join('\n') : '(log is empty)';
    if (atBottom) pre.scrollTop = pre.scrollHeight;
  } catch (e) { /* keep old text */ }
}

async function busy(fn) {
  state.busy = true;
  document.querySelectorAll('button').forEach((b) => { b.disabled = true; });
  try { await fn(); } finally {
    state.busy = false;
    document.querySelectorAll('button').forEach((b) => { b.disabled = false; });
    await refresh(); refreshLog();
  }
}

async function save(apply) {
  showError('');
  await busy(async () => {
    try {
      const r = await api('/api/settings', { settings: readForm(), apply });
      toast(r.message);
      setDirty(false);
      const st = state.status;
      if (st) fillForm(r.settings, st.options);
    } catch (e) { showError(e.message); toast('Not saved', true); }
  });
}

document.addEventListener('DOMContentLoaded', () => {
  $('settings').addEventListener('input', () => setDirty(true));
  $('settings').addEventListener('submit', (e) => { e.preventDefault(); save(true); });
  $('btn-save').addEventListener('click', () => save(false));
  $('btn-reset').addEventListener('click', () => { if (state.status) fillForm(state.status.settings, state.status.options); });

  document.querySelectorAll('[data-action]').forEach((btn) => btn.addEventListener('click', () => {
    const action = btn.dataset.action;
    if (action === 'stop' && !confirm('Stop rtl_tcp? Connected SDR apps will be disconnected.')) return;
    busy(async () => {
      try { toast((await api('/api/service', { action })).message); }
      catch (e) { toast(e.message, true); }
    });
  }));

  $('boot-toggle').addEventListener('change', (e) => {
    const action = e.target.checked ? 'enable' : 'disable';
    busy(async () => {
      try { toast((await api('/api/service', { action })).message); }
      catch (err) { toast(err.message, true); }
    });
  });

  $('btn-clear-log').addEventListener('click', () => busy(async () => {
    try { toast((await api('/api/log/clear', {})).message); } catch (e) { toast(e.message, true); }
  }));

  $('copy-addr').addEventListener('click', async () => {
    const text = $('connect-addr').textContent;
    try { await navigator.clipboard.writeText(text); toast('Copied ' + text); }
    catch (e) {
      const r = document.createRange(); r.selectNodeContents($('connect-addr'));
      const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
      toast('Press Ctrl+C to copy');
    }
  });

  refresh(true); refreshLog();
  setInterval(() => { if (!state.busy) refresh(); }, 5000);
  setInterval(() => { if ($('log-follow').checked && !state.busy) refreshLog(); }, 3000);
});
"""


# --------------------------------------------------------------------------- #
def main():
    ap = argparse.ArgumentParser(description="Web management page for rtl_tcp")
    ap.add_argument("--address", default=os.environ.get("RTL_WEB_ADDRESS", "0.0.0.0"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("RTL_WEB_PORT", "8080")))
    ap.add_argument("--set-password", nargs="?", const="admin", metavar="USER",
                    help="set the login user (default: admin) and password, then exit")
    args = ap.parse_args()

    if args.set_password:
        set_password(args.set_password)
        return

    if not load_auth()[0]:
        sys.exit("No login set. Run: python3 {} --set-password".format(sys.argv[0]))

    if os.geteuid() != 0:
        print("Warning: not running as root; saving settings and controlling the service will fail.",
              file=sys.stderr)

    family = socket.AF_INET6 if ":" in args.address else socket.AF_INET
    ThreadingHTTPServer.address_family = family
    ThreadingHTTPServer.daemon_threads = True
    httpd = ThreadingHTTPServer((args.address, args.port), Handler)
    print("rtl-web {} listening on http://{}:{}/".format(VERSION, args.address, args.port), flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
RTLWEB_PY_EOF
chmod 0755 "$APP_FILE"
python3 -m py_compile "$APP_FILE" || die "The web app file looks damaged. Copy the installer again."
ok "Web app installed"

# ---------- 3. login ----------
mkdir -p "$AUTH_DIR"
chmod 0700 "$AUTH_DIR"
if [ ! -s "$AUTH_DIR/auth" ] || [ "$RESET_PW" -eq 1 ]; then
    [ -t 0 ] || die "A password is needed. Run this script from a terminal so it can ask for one."
    info "Choose the password for the web page (user '$WEB_USER')."
    RTL_WEB_AUTH="$AUTH_DIR/auth" python3 "$APP_FILE" --set-password "$WEB_USER"
else
    ok "Keeping the existing login (use --reset-password to change it)"
fi

# ---------- 4. OpenRC service ----------
cat > "$CONF_FILE" <<EOF
# rtl-web settings - edit, then: rc-service rtl-web restart
RTL_WEB_ADDRESS="${WEB_ADDR}"
RTL_WEB_PORT="${WEB_PORT}"
EOF

cat > "$INIT_FILE" <<'EOF'
#!/sbin/openrc-run
# Web management page for rtl_tcp. Settings: /etc/conf.d/rtl-web

name="rtl-web"
description="Web management page for rtl_tcp"

: "${RTL_WEB_ADDRESS:=0.0.0.0}"
: "${RTL_WEB_PORT:=8080}"

command="/usr/bin/python3"
command_args="/usr/local/lib/rtl-web/rtl_web.py --address $RTL_WEB_ADDRESS --port $RTL_WEB_PORT"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
output_log="/var/log/rtl-web.log"
error_log="/var/log/rtl-web.log"

depend() {
    need net
    after firewall rtl_tcp
}
EOF
chmod 0755 "$INIT_FILE"
rc-update add rtl-web default >/dev/null
rc-service rtl-web restart >/dev/null 2>&1 || rc-service rtl-web start
sleep 2
if rc-service rtl-web status >/dev/null 2>&1; then
    ok "rtl-web is running and starts at boot"
else
    warn "rtl-web didn't start. Check: tail -n 30 /var/log/rtl-web.log"
fi

# ---------- 5. diskless save ----------
if is_diskless && command -v lbu >/dev/null 2>&1; then
    info "Diskless install: adding $APP_DIR to lbu and saving..."
    lbu include "$APP_DIR"
    lbu commit && ok "Saved with lbu commit"
fi

IP_ADDR="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
echo
echo "=============================================================="
echo " rtl_tcp web manager installed"
echo "--------------------------------------------------------------"
echo " Open in a browser:  http://${IP_ADDR:-<pi-ip-address>}:${WEB_PORT}/"
echo " Log in as:          ${WEB_USER}"
echo
echo " Status:   rc-service rtl-web status"
echo " Logs:     tail -f /var/log/rtl-web.log"
echo " Password: sh $0 --reset-password"
echo
echo " The page uses plain HTTP. Use it on your own network only."
echo "=============================================================="
