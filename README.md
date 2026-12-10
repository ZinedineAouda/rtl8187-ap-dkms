# rtl8187 — Master (AP) Mode & Packet Injection for Linux 7.x (Kali 2026.3+)

One-script builder and DKMS installer enabling **Master (AP) mode** (`hostapd`) and preserving **monitor-mode packet injection** on Realtek **RTL8187 / RTL8187L** USB Wi-Fi adapters for modern Linux **7.x** and **6.x** kernels (tested design target: **Kali Linux 2026.3 / Kernel 7.1+**).

---

## How This Method Works (Why No Old `backports` or GRUB Switching)

- **No legacy `backports-5.15` stack:** The original 2023 `backports-5.15.92-1` package only targeted Linux `5.x` (and early `6.1–6.2`) and cannot build cleanly on `7.x` kernels.
- **Keeps Kali's built-in `mac80211` / `cfg80211`:** Kali Linux already includes `kali-wifi-injection.patch` inside its kernel (`mac80211` and `cfg80211`). Replacing them with 2023 code is unnecessary and unsafe for newer drivers.
- **Builds only `rtl8187.ko` matched to your running kernel:** `build.sh` sparse-clones only `drivers/net/wireless/realtek/rtl818x` for your current kernel version (`uname -r`), applies:
  1. **Master / AP Mode** (`NL80211_IFTYPE_AP` in `rtl8187/dev.c`).
  2. **Monitor Fragmentation Injection Fix** (skips `RTL818X_TX_DESC_FLAG_MOREFRAG` in `rtl8187_tx` when in monitor mode, if not already present).
- **DKMS Auto-Rebuild:** Installing via DKMS automatically rebuilds `rtl8187.ko` whenever Kali updates your kernel during `apt upgrade`, so you **boot normally** and never need to select an older kernel in GRUB.

---

## Requirements

- Debian-based Linux (Kali Linux 2026.3+, Ubuntu, Debian) with Linux `5.x`, `6.x`, or `7.x`
- Internet access during build (only downloads the small `rtl818x` driver folder)
- **Secure Boot disabled** in BIOS/UEFI (or MOK-signed modules; unsigned out-of-tree modules are blocked by Secure Boot)
- Missing tools (`build-essential`, `git`, `python3`, `dkms`, `linux-headers-$(uname -r)`) are installed automatically by `build.sh` if absent

---

## Full Installation Method (Step by Step)

### 1. Prepare your system (recommended on Kali rolling)
If you just installed Kali Linux 2026.3, ensure your running kernel and kernel headers are in sync:

```sh
sudo apt update && sudo apt full-upgrade -y
sudo reboot
```

*(Skip reboot if your kernel did not upgrade.)*

### 2. Make the script executable and build + install

Open a terminal inside this folder and run:

```sh
chmod +x build.sh
sudo ./build.sh -bi
```

What `-bi` does automatically:
1. Checks/installs `build-essential`, `git`, `python3`, `dkms`, and `linux-headers-$(uname -r)`.
2. Fetches the `rtl818x` driver source matching `uname -r`.
3. Patches `rtl8187/dev.c` for AP mode and monitor-mode injection.
4. Compiles `rtl8187.ko` and installs it via **DKMS** into `/lib/modules/$(uname -r)/updates/dkms/`.
5. Reloads `rtl8187`.

*(Or run in two separate steps: `sudo ./build.sh -b` then `sudo ./build.sh -i`.)*

### 3. Replug your RTL8187 USB adapter and verify

Unplug your USB Wi-Fi adapter, plug it back in, and check:

```sh
modinfo -n rtl8187
iw list | grep -A8 "Supported interface modes"
```

Expected result:
- `modinfo -n rtl8187` prints a path under `/updates/` (not `/kernel/`).
- `iw list` includes `* AP` alongside `* IBSS`, `* managed`, and `* monitor`.

---

## Using Master (AP) Mode with `hostapd`

Before starting `hostapd`, stop NetworkManager from managing the RTL8187 interface (replace `wlan1` with your interface from `iw dev`):

```sh
sudo nmcli device set wlan1 managed no
```

Minimal `hostapd.conf` example for RTL8187 (`802.11g`):

```ini
interface=wlan1
driver=nl80211
ssid=TestAP
hw_mode=g
channel=6
wmm_enabled=0
auth_algs=1
wpa=2
wpa_passphrase=StrongPassword123
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
```

Start `hostapd`:

```sh
sudo hostapd hostapd.conf
```

> **Hardware note:** Realtek RTL8187 is a legacy `802.11b/g` (54 Mbps max) single-TX-queue adapter never officially designed as a hardware AP. Behavior with `hostapd` depends on your specific hardware revision and adapter stability.

---

## Using Monitor Mode & Packet Injection

On Kali Linux 2026.3:

```sh
sudo airmon-ng check kill
sudo airmon-ng start wlan1
sudo aireplay-ng --test wlan1mon
```

---

## Script Options Reference

| Flag | Action |
| :--- | :--- |
| `-b` | Download matching `rtl8187` source, patch `dev.c`, and build `rtl8187.ko` in `tmp/` |
| `-i` | Install patched driver via DKMS (or directly to `updates/` if `-n` is passed) |
| `-u` | Uninstall DKMS + any override modules and restore the stock kernel `rtl8187` driver |
| `-c` | Clean `tmp/` build directory |
| `-n` | Skip DKMS during `-i` and install directly to `/lib/modules/$(uname -r)/updates/` |
| `-h` | Show usage help |

Optional environment override if your distro uses a custom kernel release tag:

```sh
sudo KERNEL_TAG=v7.1 ./build.sh -bi
```

---

## Uninstall & Cleanup

To remove the patched driver and revert to the stock kernel driver:

```sh
sudo ./build.sh -u
```

To delete temporary build files (`tmp/`):

```sh
./build.sh -c
```

---

## Troubleshooting

- **`modprobe: ERROR: could not insert 'rtl8187': Key was rejected by service`**  
  Secure Boot is blocking the unsigned driver. Disable Secure Boot in BIOS/UEFI (or sign the module with a MOK key) and reboot.
- **`Unable to locate package linux-headers-...`**  
  Your booted kernel is older than Kali's rolling repository headers. Run `sudo apt update && sudo apt full-upgrade -y && sudo reboot`, then run `sudo ./build.sh -bi`.
- **No `* AP` in `iw list` after install**  
  Unplug and replug the USB adapter, or run `sudo modprobe -r rtl8187 && sudo modprobe rtl8187`, then verify `modinfo -n rtl8187` points to `/updates/`.

## License

Licensed under the [GNU General Public License v3](LICENSE).
