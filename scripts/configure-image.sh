#!/usr/bin/env bash
# Preseed the first boot configuration of a Debian cloud (nocloud) or Ubuntu
# cloud raw image, so that it boots to a login prompt without manual setup.
#
# The nocloud image ships with a locked root account ("!unprovisioned") and
# runs systemd-firstboot on the first boot, which prompts for the keymap,
# timezone and root password when they are not configured. This script sets
# the root password and, if they are missing, the keymap and timezone, so
# systemd-firstboot has nothing to ask. /etc/machine-id is left alone, so the
# rest of the first boot setup still runs.
#
# The Ubuntu cloud image has a locked root account too, and runs cloud-init,
# which without a data source on the FVP waits for one and leaves the image
# unconfigured. On Ubuntu this script therefore also disables cloud-init
# (/etc/cloud/cloud-init.disabled), adds a netplan configuration (DHCP on the
# Ethernet interfaces, optional, so that the boot does not wait for a link),
# and masks the services that only slow down the FVP guest, which has no
# network: snapd, the apt and motd-news timers, unattended-upgrades and
# multipathd (UBUNTU_MASK).
#
# It also sets the GRUB menu timeout, 5 s in the Debian image, which the FVP counts
# far slower than real time: in /boot/grub/grub.cfg for the next boot, and in
# /etc/default/grub and its grub.d drop-ins, which override it, for the
# update-grub of install-rebuilt-kernel.sh. With timeout 0 the menu does not
# show; install-rebuilt-kernel.sh still picks the entry of one boot.
#
# No root needed: the image is edited with debugfs -w (an unclean root file
# system is recovered first, see lib-rootfs.sh). The FVP must not be running.
#
# Usage: configure-image.sh <image.raw>
# Env:
#   ROOT_PASSWORD=<pw>  root password (default "debian"; empty: leave it)
#   KEYMAP=<map>        console keymap if none is set (default "us")
#   TIMEZONE=<zone>     timezone if none is set (default "Etc/UTC")
#   GRUB_TIMEOUT=<s>    GRUB menu timeout (default 0; empty: leave it)
#   UBUNTU_MASK="..."   systemd units masked on Ubuntu (default: see above;
#                       empty: none)
#   CLOUD_INIT=disable|keep  Ubuntu: disable cloud-init (default) or keep it
set -euo pipefail

IMG=$(realpath "$1")
ROOT_PASSWORD=${ROOT_PASSWORD-debian}
KEYMAP=${KEYMAP:-us}
TIMEZONE=${TIMEZONE:-Etc/UTC}
GRUB_TIMEOUT=${GRUB_TIMEOUT-0}
UBUNTU_MASK=${UBUNTU_MASK-snapd.service snapd.socket snapd.seeded.service apt-daily.timer apt-daily-upgrade.timer motd-news.timer unattended-upgrades.service multipathd.service multipathd.socket}
CLOUD_INIT=${CLOUD_INIT:-disable}
export PATH=$PATH:/sbin:/usr/sbin

for t in debugfs sfdisk python3 openssl e2fsck; do
	command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
# shellcheck source=lib-rootfs.sh
. "$(dirname "$0")/lib-rootfs.sh"
if image_in_use "$IMG"; then
	exit 1
fi

rootfs_open "$IMG"
dfs() { debugfs -R "$1" "$ROOTFS" 2>/dev/null; }
exists() { dfs "stat $1" | grep '^Inode:' >/dev/null; }
# A separate /boot (Ubuntu): GRUB's grub.cfg is there, as /grub/grub.cfg
if bootfs_open "$IMG"; then
	bdfs() { debugfs -R "$1" "$BOOTFS" 2>/dev/null; }
else
	bdfs() { dfs "$@"; }
fi
# /etc/os-release is a symlink to /usr/lib/os-release, which debugfs does not
# follow
OS_ID=$(dfs "cat /usr/lib/os-release" | sed -n 's/^ID=//p' | tr -d '"')
[ -n "$OS_ID" ] || OS_ID=$(dfs "cat /etc/os-release" | sed -n 's/^ID=//p' | tr -d '"')

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
CMDS=$TMP/cmds

# write_file <host-file> <image-path> <mode> <uid> <gid>
write_file() {
	echo "rm $2"
	echo "write $1 $2"
	echo "sif $2 mode 0100$3"
	echo "sif $2 uid $4"
	echo "sif $2 gid $5"
}

BCMDS=$TMP/bcmds
: > "$CMDS"
: > "$BCMDS"
if [ -n "$ROOT_PASSWORD" ]; then
	dfs "dump /etc/shadow $TMP/shadow"
	[ -s "$TMP/shadow" ] || { echo "cannot read /etc/shadow" >&2; exit 1; }
	gid=$(dfs "stat /etc/shadow" | sed -n 's/.*Group: *\([0-9]*\).*/\1/p')
	hash=$(openssl passwd -6 -stdin <<<"$ROOT_PASSWORD")
	# Field 2 is the password hash, field 3 the last change (days since epoch)
	HASH=$hash python3 - "$TMP/shadow" <<'PY'
import os, sys, time
p = sys.argv[1]
lines = open(p).read().splitlines()
for i, l in enumerate(lines):
    f = l.split(':')
    if f[0] == 'root':
        f[1] = os.environ['HASH']
        f[2] = str(int(time.time() // 86400))
        lines[i] = ':'.join(f)
        break
else:
    sys.exit('no root entry in /etc/shadow')
open(p, 'w').write('\n'.join(lines) + '\n')
PY
	write_file "$TMP/shadow" /etc/shadow 640 0 "${gid:-42}" >> "$CMDS"
	echo "root password: set"
fi
if ! exists /etc/vconsole.conf; then
	echo "KEYMAP=$KEYMAP" > "$TMP/vconsole.conf"
	write_file "$TMP/vconsole.conf" /etc/vconsole.conf 644 0 0 >> "$CMDS"
	echo "keymap: $KEYMAP"
fi
if ! exists /etc/localtime; then
	exists "/usr/share/zoneinfo/$TIMEZONE" ||
		{ echo "no /usr/share/zoneinfo/$TIMEZONE in the image" >&2; exit 1; }
	echo "symlink /etc/localtime /usr/share/zoneinfo/$TIMEZONE" >> "$CMDS"
	echo "$TIMEZONE" > "$TMP/timezone"
	write_file "$TMP/timezone" /etc/timezone 644 0 0 >> "$CMDS"
	echo "timezone: $TIMEZONE"
fi
if [ -n "$GRUB_TIMEOUT" ]; then
	case $GRUB_TIMEOUT in
	*[!0-9]*) echo "GRUB_TIMEOUT must be a number of seconds" >&2; exit 1 ;;
	esac
	# grub.cfg, on /boot: edited in BCMDS, with bdfs
	if [ -n "$BOOTFS" ]; then cfg=/grub/grub.cfg; else cfg=/boot/grub/grub.cfg; fi
	if bdfs "stat $cfg" | grep -q '^Inode:'; then
		bdfs "dump $cfg $TMP/grub.cfg"
		mode=$(bdfs "stat $cfg" | sed -n 's/.*Mode: *0*\([0-7]\{3\}\).*/\1/p')
		# Every timeout of the 00_header block, recordfail's too
		sed -i "s/^\([[:space:]]*set timeout=\)[0-9]*[[:space:]]*$/\1$GRUB_TIMEOUT/" "$TMP/grub.cfg"
		write_file "$TMP/grub.cfg" "$cfg" "${mode:-644}" 0 0 >> "$BCMDS"
	fi
	grub_files="/etc/default/grub"
	for f in $(dfs "ls -p /etc/default/grub.d" | awk -F/ '$6 ~ /\.cfg$/ {print $6}'); do
		grub_files="$grub_files /etc/default/grub.d/$f"
	done
	for f in $grub_files; do
		exists "$f" || continue
		local_f=$TMP/$(echo "$f" | tr / _)
		dfs "dump $f $local_f"
		mode=$(dfs "stat $f" | sed -n 's/.*Mode: *0*\([0-7]\{3\}\).*/\1/p')
		sed -i "s/^\(GRUB_TIMEOUT\|GRUB_RECORDFAIL_TIMEOUT\)=.*/\1=$GRUB_TIMEOUT/" "$local_f"
		if [ "$f" = /etc/default/grub ]; then
			grep -q '^GRUB_TIMEOUT=' "$local_f" || echo "GRUB_TIMEOUT=$GRUB_TIMEOUT" >> "$local_f"
			grep -q '^GRUB_RECORDFAIL_TIMEOUT=' "$local_f" ||
				echo "GRUB_RECORDFAIL_TIMEOUT=$GRUB_TIMEOUT" >> "$local_f"
		fi
		write_file "$local_f" "$f" "${mode:-644}" 0 0 >> "$CMDS"
	done
	echo "GRUB timeout: $GRUB_TIMEOUT s"
fi

if [ "$OS_ID" = ubuntu ]; then
	if [ "$CLOUD_INIT" = disable ] && ! exists /etc/cloud/cloud-init.disabled; then
		echo "Disabled by drtm-poc configure-image.sh: no data source on the FVP" > "$TMP/cloud-init.disabled"
		write_file "$TMP/cloud-init.disabled" /etc/cloud/cloud-init.disabled 644 0 0 >> "$CMDS"
		echo "cloud-init: disabled"
	fi
	# What cloud-init would write: DHCP, without waiting for a link
	if ! exists /etc/netplan/90-drtm-poc.yaml; then
		cat > "$TMP/netplan.yaml" <<'YAML'
# drtm-poc configure-image.sh (cloud-init is disabled)
network:
  version: 2
  ethernets:
    all-eth:
      match:
        name: "e*"
      dhcp4: true
      optional: true
YAML
		write_file "$TMP/netplan.yaml" /etc/netplan/90-drtm-poc.yaml 600 0 0 >> "$CMDS"
		echo "netplan: DHCP on e*, optional"
	fi
	for u in $UBUNTU_MASK; do
		exists "/etc/systemd/system/$u" && continue
		echo "symlink /etc/systemd/system/$u /dev/null" >> "$CMDS"
	done
	[ -z "$UBUNTU_MASK" ] || echo "masked: $UBUNTU_MASK"
fi

# rm of a file that does not exist yet only prints an error
if [ -s "$CMDS" ]; then
	debugfs -w -f "$CMDS" "$ROOTFS" >/dev/null 2>"$TMP/log" || { cat "$TMP/log" >&2; exit 1; }
fi
if [ -s "$BCMDS" ]; then
	debugfs -w -f "$BCMDS" "${BOOTFS:-$ROOTFS}" >/dev/null 2>"$TMP/log" || { cat "$TMP/log" >&2; exit 1; }
fi
rootfs_check
echo "first boot configuration done: $IMG"
