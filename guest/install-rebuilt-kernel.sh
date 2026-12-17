#!/bin/bash
# Run as root inside the guest (Ubuntu 26.04 or Debian 13). Installs a kernel
# image rebuilt from the distribution's kernel source (same config, same
# symbol CRCs) next to the distribution's one and makes it the default for
# the next boot only (grub-reboot), so a plain reboot afterwards falls back
# to the distribution kernel.
#
# The rebuilt kernel reports the same release (uname -r), so it uses the
# installed modules in /lib/modules/<release> and the existing initrd.
#
# Usage: install-rebuilt-kernel.sh [image] [suffix]
#   image: default /root/drtm-poc/vmlinuz-<release of the running kernel>.drtm
# Env:
#   KREL=<release>  the kernel release of the image (default: uname -r)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
KREL=${KREL:-$(uname -r)}
IMAGE=${1:-$HERE/vmlinuz-$KREL.drtm}
SUFFIX=${2:-rebuilt}
NAME=$KREL.$SUFFIX

install -m 0644 "$IMAGE" /boot/vmlinuz-$NAME
ln -sf initrd.img-$KREL /boot/initrd.img-$NAME
update-grub

submenu=$(grep -o "submenu .*[$]menuentry_id_option '[^']*'" /boot/grub/grub.cfg | head -1 | sed "s/.*'\(.*\)'/\1/")
entry=$(grep -o "menuentry .*$NAME'.*[$]menuentry_id_option '[^']*'" /boot/grub/grub.cfg | grep -v recovery | head -1 | sed "s/.*'\(.*\)'/\1/")
if [ -z "$entry" ]; then
	echo "Could not find GRUB entry for $NAME" >&2
	exit 1
fi

# One-shot: needs GRUB_DEFAULT=saved
if ! grep -q '^GRUB_DEFAULT=saved' /etc/default/grub; then
	sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
	grep -q '^GRUB_DEFAULT=' /etc/default/grub || echo 'GRUB_DEFAULT=saved' >> /etc/default/grub
	update-grub
	grub-set-default 0
fi
grub-reboot "${submenu:+$submenu>}$entry"
grub-editenv list
echo "Next boot: $NAME. Check with: cat /proc/version; dmesg | grep -i taint"
