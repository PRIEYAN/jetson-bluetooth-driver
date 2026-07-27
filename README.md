# Jetson Nano Bluetooth fix — TP-Link 2357:0604 (Realtek RTL8761BU)

## Symptom

TP-Link USB Bluetooth adapter (USB ID `2357:0604`, MAC `6C:4C:BC:B5:41:84`) enumerated
fine on the Jetson Nano (Ubuntu 18.04 Bionic, BlueZ 5.48, kernel `4.9.337-tegra`,
L4T/JetPack R32.7.6), `hci0` came up, HCI commands (power on, inquiry, LE scan enable)
all completed with `Status: Success` — but `bluetoothctl scan on` / `hcitool lescan` /
`hcitool inq` never reported a single device, on any PHY. Same dongle found 10+ devices
immediately on a laptop.

## Root cause

Three separate gaps in this old (pre-2020-era) `btusb`/`btrtl` kernel driver, all now
fixed upstream but never backported to L4T R32.7.6's frozen kernel source:

1. **No USB ID table entry for `2357:0604`.** The dongle only matched a generic
   Bluetooth-class wildcard rule in `btusb_table[]`, so `BTUSB_REALTEK` was never set
   and Realtek firmware-patch loading never even started. The chip ran in bare
   ROM/bootloader mode the whole time: it correctly answers generic HCI commands
   (which is why everything looked "clean") but its radio RX path / advertising-report
   / inquiry-result generation lives only in the vendor firmware patch, which was never
   uploaded.

2. **No `hci_rev`-based chip disambiguation.** This exact chip is a **RTL8761BU**
   (confirmed via `hci_ver=0x0a hci_rev=0x000b`), which shares `lmp_subver=0x8761` with
   the older RTL8761A but is different silicon needing its own firmware/config pair
   (`rtl8761bu_fw.bin` / `rtl8761bu_config.bin`, not the `a` versions). This old driver's
   `btrtl_setup_realtek()` keyed only off `lmp_subver`, so it always loaded the wrong
   (`a`) firmware file for this chip.

3. **Missing firmware-embedded "project ID" mapping.** Realtek firmware blobs embed a
   project ID byte identifying which chip they're for. RTL8761BU's `rtl8761bu_fw.bin`
   embeds project ID `14`, which wasn't in this old driver's
   `project_id_to_lmp_subver[]` validation table (it only knew IDs 0, 1, 2, 3, 8),
   so even after fixing (1) and (2), firmware parsing failed with
   `unknown project id 14`.

Fixing all three in sequence got the chip to actually complete Realtek firmware
upload (`lmp_subver` changed from `0x8761` → `0xd922`, confirming the patch loaded and
the chip rebooted into patched-firmware mode), after which scanning immediately started
finding real devices (12 found, matching what the laptop saw).

## Files in this folder

- `btusb.patch` — adds the `2357:0604` USB ID match (placed *before* the generic
  wildcard entry it would otherwise lose to in the linear id-table scan).
- `btrtl.patch` — adds `hci_rev`-based routing to the RTL8761BU firmware/config pair,
  and the missing project-ID-14 table entry.
- `rtl8761bu_fw.bin` / `rtl8761bu_config.bin` — firmware/config blobs (NOT included
  here as binary; see "Firmware files" below for the source URL — do not commit
  binary firmware blobs to this git repo).
- `build_and_install.sh` — rebuilds just the two affected modules against a matching
  L4T R32.7.6 kernel source tree and installs them, with a stock-module backup.

## Applying on a fresh Jetson

Prerequisites already true on the affected board, re-verify on a new one:

```bash
uname -r                                   # 4.9.337-tegra
dpkg -l | grep nvidia-l4t-kernel           # confirms exact L4T version (32.7.6 here)
ls /usr/src/ | grep linux-headers          # NVIDIA headers stub present (not enough alone)
```

1. Get matching kernel source (adjust version to match `nvidia-l4t-kernel`'s installed
   version if different from R32.7.6):
   ```bash
   wget https://developer.download.nvidia.com/embedded/L4T/r32_Release_v7.6/sources/T210/public_sources.tbz2
   tar xjf public_sources.tbz2 Linux_for_Tegra/source/public/kernel_src.tbz2
   mkdir kernel_src && tar xjf Linux_for_Tegra/source/public/kernel_src.tbz2 -C kernel_src
   cd kernel_src/kernel/kernel-4.9
   ```
2. Apply the patches:
   ```bash
   patch -p1 < btusb.patch
   patch -p1 < btrtl.patch
   ```
3. Configure the source tree to match the running kernel exactly:
   ```bash
   zcat /proc/config.gz > .config
   sed -i 's/CONFIG_LOCALVERSION=""/CONFIG_LOCALVERSION="-tegra"/' .config
   cp /usr/src/linux-headers-$(uname -r)-ubuntu18.04_aarch64/kernel-4.9/Module.symvers .
   make -j4 ARCH=arm64 olddefconfig
   make -j4 ARCH=arm64 modules_prepare
   ```
4. Build just the Bluetooth modules:
   ```bash
   make -j4 ARCH=arm64 M=$(pwd)/drivers/bluetooth btusb.ko drivers/bluetooth/btrtl.ko
   ```
5. Verify vermagic matches the running kernel before installing (critical — a
   mismatch means `insmod`/`modprobe` will refuse to load it):
   ```bash
   modinfo drivers/bluetooth/btusb.ko | grep vermagic
   uname -r
   # These must match exactly, including the "-tegra" suffix.
   ```
6. Get the firmware files (see "Firmware files" below), then install everything:
   ```bash
   sudo cp /lib/modules/$(uname -r)/kernel/drivers/bluetooth/btusb.ko /path/to/backup/btusb.ko.stock.bak
   sudo cp drivers/bluetooth/btusb.ko drivers/bluetooth/btrtl.ko /lib/modules/$(uname -r)/kernel/drivers/bluetooth/
   sudo cp rtl8761bu_fw.bin rtl8761bu_config.bin /lib/firmware/rtl_bt/
   sudo depmod -a
   sudo rmmod btusb btrtl 2>/dev/null
   sudo modprobe btusb
   ```
7. **Physically unplug and replug the dongle.** This is required — a `modprobe`
   reload alone does not force the USB core to re-run driver matching against an
   already-enumerated device. Only a real (or `authorized`-sysfs-forced) re-enumeration
   triggers a fresh `btusb_probe()` against the patched ID table.
8. Confirm the fix:
   ```bash
   dmesg | grep -i rtl
   # Expect:
   #   Bluetooth: hci0: rtl: examining hci_ver=0a hci_rev=000b lmp_ver=0a lmp_subver=8761
   #   Bluetooth: hci0: rtl: loading rtl_bt/rtl8761bu_config.bin
   #   Bluetooth: hci0: rtl: loading rtl_bt/rtl8761bu_fw.bin
   #   Bluetooth: hci0: rom_version status=0 version=1
   #   Bluetooth: hci0: rtl: examining hci_ver=0a hci_rev=dfc6 lmp_ver=0a lmp_subver=d922
   #   Bluetooth: rtl: assuming no firmware upload needed.
   # The lmp_subver change (8761 -> d922 or similar) confirms the patch loaded.

   bluetoothctl
   scan on
   # wait ~10s, should see [NEW] Device lines appear
   ```

## Firmware files

Not committed here as binaries. Download from the upstream kernel.org linux-firmware
mirror:

```bash
wget https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/rtl_bt/rtl8761bu_fw.bin
wget https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/rtl_bt/rtl8761bu_config.bin
```
Expected sizes: `rtl8761bu_fw.bin` ~44484 bytes, `rtl8761bu_config.bin` 6 bytes.

## Persistence across reboot

The above only patches the *currently loaded* modules in `/lib/modules/$(uname -r)/...`
and firmware in `/lib/firmware/rtl_bt/`. Both of those locations are normal system
paths that survive a reboot as long as they aren't on a filesystem that gets reset/
reflashed — this was NOT verified with an actual reboot test before the Jetson was
disconnected. **Re-verify after next reboot** that `dmesg | grep rtl` still shows the
BU firmware loading; if JetPack's OTA/flash process ever regenerates `/lib/modules`
from a stock package, this fix will need reapplying.

## Rollback

```bash
sudo cp /path/to/backup/btusb.ko.stock.bak /lib/modules/$(uname -r)/kernel/drivers/bluetooth/btusb.ko
sudo depmod -a
sudo rmmod btusb btrtl
sudo modprobe btusb
```
