# rtl_tcp server for Raspberry Pi (Alpine Linux)

Turn a Raspberry Pi running Alpine Linux and an RTL-SDR USB dongle into a network SDR receiver. One install script sets up `rtl_tcp` as a service that starts at boot and adds a web page where you can manage it from any browser.

Then you can connect from SDR++, SDR#, GQRX, SDRangel or any other app that supports `rtl_tcp`.

![Web management page](screenshots/overview-light.png)

## Screenshots

| | |
|---|---|
| ![Dark mode](screenshots/overview-dark.png) **Dark mode** follows your system setting | ![Phone](screenshots/mobile.png) **Phone layout** |
| ![Settings](screenshots/settings.png) **Settings**, with an unsaved change | ![Wi-Fi](screenshots/wifi.png) **Wi-Fi**: saved networks and scan results |
| ![Log](screenshots/log.png) **Live log** from rtl_tcp | ![Restart](screenshots/restart.png) **Restarting the Pi**: the page reloads by itself |

*Screenshots use example data.*

## Features

**rtl_tcp server**
- Installs the RTL-SDR tools from Alpine's `community` repository, or builds the RTL-SDR Blog driver from source (needed for the RTL-SDR Blog V4)
- Stops the kernel's DVB-T TV driver from claiming the dongle
- Runs as an OpenRC service under its own `rtlsdr` user, restarts itself if it crashes and starts at boot
- Sets the dongle's USB permissions each time it starts, so it works with `mdev`, `mdevd` or `eudev`
- Saves changes with `lbu commit` on diskless (run-from-RAM) installs

**Web management page**
- Shows the server status, the address to give your SDR app, whether a client is connected (and its IP), and the tuner type
- Changes sample rate, gain, frequency correction (ppm), dongle, listen address, port, bias-tee and extra arguments
- Starts, stops and restarts rtl_tcp, and turns start-at-boot on or off
- Lists plugged-in dongles with model, serial number and USB details
- Shows the Pi's CPU temperature, load, memory, uptime and storage type
- Shows the rtl_tcp log as it updates, and can clear it
- Manages Wi-Fi: scans for networks, adds, edits, removes and switches between saved networks, and sets the country code
- Restarts or shuts down the Pi
- Password login, light and dark themes, works on phones
- Needs only Python 3 (standard library); nothing else is downloaded

## Requirements

- Raspberry Pi with **Alpine Linux** (diskless/run-from-RAM or installed to disk)
- An RTL2832U-based dongle (USB ID `0bda:2832` or `0bda:2838`), e.g. RTL-SDR Blog V3/V4 or a generic DVB-T stick
- Root access
- Internet access during installation

## Quick start

1. Copy `install-rtl-sdr.sh` to the Pi. From another computer:
   ```sh
   scp install-rtl-sdr.sh root@<pi-ip>:~
   ```
2. On the Pi, as root:
   ```sh
   sh install-rtl-sdr.sh
   ```
   If you have an **RTL-SDR Blog V4**, add `--source`:
   ```sh
   sh install-rtl-sdr.sh --source
   ```
3. Choose a password for the web page when asked.
4. Open the web page at `http://<pi-ip>:8080/` and log in as `admin`.
5. In your SDR app, choose the **RTL-TCP** source and connect to `<pi-ip>:1234`.

If the script says a DVB-T driver is still in use, reboot the Pi once.

## Options

```
sh install-rtl-sdr.sh [options]
```

| Option | Default | What it does |
|---|---|---|
| `--source` | off | Build the RTL-SDR Blog driver from source (needed for the V4) |
| `--address ADDR` | `0.0.0.0` | Address rtl_tcp listens on (`0.0.0.0` = all interfaces) |
| `--port PORT` | `1234` | rtl_tcp port |
| `--gain GAIN` | `0` | Tuner gain in dB, `0` = automatic |
| `--ppm PPM` | `0` | Frequency correction in ppm |
| `--rate RATE` | `2048000` | Sample rate in Hz |
| `--device INDEX` | `0` | Which dongle to use if several are plugged in |
| `--web-port PORT` | `8080` | Web page port |
| `--web-address ADDR` | `0.0.0.0` | Address the web page listens on |
| `--web-user NAME` | `admin` | Web login user name |
| `--reset-password` | off | Ask for a new web password even if one is set |
| `--no-wifi` | off | Don't set up Wi-Fi management |
| `--no-web` | off | Install rtl_tcp only, without the web page |
| `--uninstall` | | Remove the web page and the rtl_tcp service |
| `-h`, `--help` | | Show help |

Examples:

```sh
# RTL-SDR Blog V4, web page on port 9000
sh install-rtl-sdr.sh --source --web-port 9000

# Fixed gain and frequency correction, no web page
sh install-rtl-sdr.sh --gain 28 --ppm -2 --no-web
```

Running the script again is safe. It updates the install and keeps your password. Your rtl_tcp settings are reset to the options you give, and the old file is saved as `/etc/conf.d/rtl_tcp.bak`.

## Using the web page

Open `http://<pi-ip>:8080/` and log in.

- **Server**: the status badge in the top right shows whether rtl_tcp is running. Copy the address shown and paste it into your SDR app.
- **Settings**: change values and press **Save & restart** to apply them now, or **Save only** to apply them at the next restart. Restarting disconnects any SDR app that is connected.
- **Wi-Fi**: press **Scan**, then **Add** next to a network and enter its password. Use **Connect** to switch to a saved network. Set your two-letter **Country** code (e.g. `US`, `PR`) so the Pi can use every channel allowed where you are.
- **Restart Pi / Shut down**: in the Raspberry Pi card. After a restart, the page reloads by itself when the Pi is back.

## Managing from the command line

| Task | Command |
|---|---|
| rtl_tcp status | `rc-service rtl_tcp status` |
| Restart rtl_tcp | `rc-service rtl_tcp restart` |
| Edit rtl_tcp settings | `vi /etc/conf.d/rtl_tcp`, then restart |
| rtl_tcp log | `tail -f /var/log/rtl_tcp.log` |
| Web page status | `rc-service rtl-web status` |
| Web page log | `tail -f /var/log/rtl-web.log` |
| Change web password | `sh install-rtl-sdr.sh --reset-password` |
| Turn start-at-boot off | `rc-update del rtl_tcp default` |

On a **diskless** install, run `lbu commit` after changing anything by hand, or the change is lost at the next reboot. The web page does this for you.

## Files installed

| Path | Purpose |
|---|---|
| `/etc/init.d/rtl_tcp` | rtl_tcp OpenRC service |
| `/etc/conf.d/rtl_tcp` | rtl_tcp settings |
| `/etc/modprobe.d/blacklist-rtl-sdr-dvb.conf` | Blocks the DVB-T TV driver |
| `/etc/udev/rules.d/20-rtl-sdr.rules` | USB permissions (only if eudev is used) |
| `/var/log/rtl_tcp.log` | rtl_tcp log |
| `/usr/local/lib/rtl-web/rtl_web.py` | Web page app |
| `/etc/init.d/rtl-web`, `/etc/conf.d/rtl-web` | Web page service and its port and address |
| `/etc/rtl-web/auth` | Web login (password stored as a PBKDF2 hash) |
| `/var/log/rtl-web.log` | Web page log |
| `/etc/wpa_supplicant/wpa_supplicant.conf` | Wi-Fi networks (managed by the web page) |
| `/usr/local/src/rtl-sdr-blog` | Driver source (only with `--source`) |

## Diskless (run-from-RAM) installs

Alpine on a Pi usually runs from RAM and keeps changes only when they are saved with `lbu`. The installer and the web page save their changes for you, and the web app folder is added with `lbu include`.

Two things to know:

- **Packages** are reinstalled from the network at each boot unless you have a local package cache. Set one up so the Pi also boots without internet:
  ```sh
  setup-apkcache
  apk cache sync && lbu commit
  ```
- **`--source` builds** go to `/usr/local`, which isn't kept after a reboot on diskless installs. Use the apk package (no `--source`) or install Alpine to disk if you need the Blog V4 driver.

## Wi-Fi notes

- Supported: open networks and WPA/WPA2 personal (password) networks, including WPA2/WPA3 mixed mode.
- Not supported: WPA3-only, WEP and enterprise (username and password) networks. Enterprise networks you add by hand are kept.
- If you use the web page over Wi-Fi, switching or removing the current network can disconnect you, and the Pi may get a new IP address. Keep an Ethernet cable at hand the first time.

## Security

- **rtl_tcp has no password.** Anyone who can reach its port can use your receiver. Keep it on your own network and don't forward the port on your router.
- The web page uses a password but plain HTTP (no encryption). Use it only on a network you trust.
- The web page runs as root so it can change settings and Wi-Fi and restart the Pi. Every value is checked before it's saved, no commands go through a shell, and other websites can't send changes through your browser.
- Repeated wrong passwords are slowed down.

## Troubleshooting

**`syntax error near unexpected token 'newline'`**
The file on the Pi is a web page, not the script. This happens when a download link is fetched with `wget` or `curl`. Check with `head -n 3 install-rtl-sdr.sh`; the first line must be `#!/bin/sh`. Download the file on your computer and copy it with `scp`.

**"This file has Windows line endings"**
The file was saved on Windows. Fix it with:
```sh
sed -i 's/\r$//' install-rtl-sdr.sh
```

**`apt-get: command not found`**
You're running an older version written for Raspberry Pi OS. Use `install-rtl-sdr.sh`.

**`usb_claim_interface error -6`** in the rtl_tcp log
The DVB-T driver still has the dongle. Reboot the Pi.

**No dongle found**
Check that it's plugged in, then look for it with `grep -H . /sys/bus/usb/devices/*/idProduct | grep 283`; you should see a line ending in `2832` or `2838`. Restart the service after plugging it in: `rc-service rtl_tcp restart`.

**RTL-SDR Blog V4 doesn't tune correctly or is not detected**
Reinstall with `--source` to use the RTL-SDR Blog driver.

**Dropped samples or choppy audio**
Lower the sample rate (2.048 MS/s or less) and use Ethernet instead of Wi-Fi.

**Web page doesn't load**
Check `rc-service rtl-web status` and `tail -n 30 /var/log/rtl-web.log`. If you use a firewall (awall/iptables), allow TCP ports 1234 and 8080.

## Uninstall

```sh
sh install-rtl-sdr.sh --uninstall
```

This removes both services, their settings, the web login and the `rtlsdr` user. Installed packages and your Wi-Fi settings stay. To remove the packages too:

```sh
apk del rtl-sdr python3
```
