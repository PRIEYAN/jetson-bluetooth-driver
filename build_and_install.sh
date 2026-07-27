#!/bin/bash
# Rebuilds btusb.ko + btrtl.ko with the RTL8761BU fix and installs them.
# Run this ON THE JETSON. Requires sudo for the install step.
#
# Prereqs:
#   - btusb.patch and btrtl.patch (this folder) already applied to a matching
#     L4T kernel source tree (see README.md "Applying on a fresh Jetson").
#   - rtl8761bu_fw.bin / rtl8761bu_config.bin downloaded (see README.md).
#
# Usage:
#   ./build_and_install.sh /path/to/kernel_src/kernel/kernel-4.9 /path/to/firmware/dir

set -euo pipefail

KDIR="${1:?Usage: $0 <kernel-4.9 source dir> <firmware dir containing rtl8761bu_*.bin>}"
FWDIR="${2:?Usage: $0 <kernel-4.9 source dir> <firmware dir containing rtl8761bu_*.bin>}"

cd "$KDIR"

echo "--- Configuring source tree to match running kernel ($(uname -r)) ---"
zcat /proc/config.gz > .config
sed -i 's/CONFIG_LOCALVERSION=""/CONFIG_LOCALVERSION="-tegra"/' .config
cp "/usr/src/linux-headers-$(uname -r)-ubuntu18.04_aarch64/kernel-4.9/Module.symvers" . \
  || echo "WARNING: matching Module.symvers not found at expected path — adjust manually"

make -j4 ARCH=arm64 olddefconfig
make -j4 ARCH=arm64 modules_prepare

echo "--- Building btusb.ko and btrtl.ko ---"
rm -f drivers/bluetooth/btusb.o drivers/bluetooth/btusb.ko drivers/bluetooth/.btusb.*.cmd
rm -f drivers/bluetooth/btrtl.o drivers/bluetooth/btrtl.ko drivers/bluetooth/.btrtl.*.cmd
make -j1 ARCH=arm64 M="$(pwd)/drivers/bluetooth" btusb.ko
make -j1 ARCH=arm64 M="$(pwd)/drivers/bluetooth" btrtl.ko

echo "--- Verifying vermagic matches running kernel ---"
BUILT_VERMAGIC=$(modinfo drivers/bluetooth/btusb.ko | grep vermagic)
RUNNING_VERMAGIC=$(modinfo "/lib/modules/$(uname -r)/kernel/drivers/bluetooth/btusb.ko" | grep vermagic)
echo "Built:   $BUILT_VERMAGIC"
echo "Running: $RUNNING_VERMAGIC"
if [ "$BUILT_VERMAGIC" != "$RUNNING_VERMAGIC" ]; then
	echo "ERROR: vermagic mismatch — do not install, module will fail to load." >&2
	exit 1
fi

echo "--- Verifying the fix compiled in ---"
modinfo drivers/bluetooth/btusb.ko | grep -q 'v2357p0604' \
	&& echo "OK: 2357:0604 USB ID present in btusb.ko" \
	|| { echo "ERROR: 2357:0604 alias missing from built module" >&2; exit 1; }

echo ""
echo "Build verified. To install (requires sudo), run:"
echo ""
echo "  sudo cp /lib/modules/\$(uname -r)/kernel/drivers/bluetooth/btusb.ko /mnt/sd/weeb/btusb.ko.stock.bak"
echo "  sudo cp $KDIR/drivers/bluetooth/btusb.ko $KDIR/drivers/bluetooth/btrtl.ko /lib/modules/\$(uname -r)/kernel/drivers/bluetooth/"
echo "  sudo cp $FWDIR/rtl8761bu_fw.bin $FWDIR/rtl8761bu_config.bin /lib/firmware/rtl_bt/"
echo "  sudo depmod -a"
echo "  sudo rmmod btusb btrtl 2>/dev/null; sudo modprobe btusb"
echo ""
echo "Then PHYSICALLY UNPLUG AND REPLUG the dongle — required to force re-enumeration"
echo "against the patched USB ID table. A modprobe reload alone is not sufficient."
