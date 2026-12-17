#!/usr/bin/env bash
# Add tpm2-tools and the current PoC guest scripts to a Debian or Ubuntu raw
# disk image offline, for the FVP guest that has no network.
#
#   1. read the dpkg status and the release of the image (debugfs)
#   2. in a container of that release (debian:<codename>, ubuntu:<version>),
#      let apt resolve tpm2-tools (and the device TCTI) for arm64 against
#      that status and download only the missing packages (Ubuntu: from
#      ports.ubuntu.com, main and universe, with -updates and -security)
#   3. write the guest scripts (guest/*.sh) to /root/drtm-poc in the image
#      (debugfs -w)
#   4. install the packages with guest/install-debs.sh (apt-get, no network)
#      in a chroot of the image root file system, from a privileged
#      container (loop mount). The arm64 maintainer
#      scripts run through the qemu-aarch64 binfmt handler of the host (with
#      the F flag, as qemu-user-static / qemu-user-binfmt register it), or
#      natively on an arm64 host. Services are not started (policy-rc.d).
#      Without arm64 support, or with INSTALL_DEBS=0, the packages go to
#      /root/drtm-poc/debs instead; in the guest:
#        /root/drtm-poc/install-debs.sh
#
# No root needed (docker is). The FVP must not be running.
#
# Usage: add-guest-tools.sh <image.raw>
# Env:
#   PACKAGES="..."   packages to add (default: tpm2-tools libtss2-tcti-device0t64
#                    xxd, which OSFV's FIRME attestation tests use)
#   SCRIPTS_ONLY=1   only update the guest scripts
#   INSTALL_DEBS=auto|1|0  install the packages into the image (default auto:
#                    when the host can run arm64 binaries)
set -euo pipefail

IMG=$(realpath "$1")
POC=$(cd "$(dirname "$0")/.." && pwd)
PACKAGES=${PACKAGES:-tpm2-tools libtss2-tcti-device0t64 xxd}
SCRIPTS_ONLY=${SCRIPTS_ONLY:-0}
INSTALL_DEBS=${INSTALL_DEBS:-auto}
export PATH=$PATH:/sbin:/usr/sbin

# Whether the host runs arm64 binaries inside a chroot: natively, or through
# a qemu binfmt handler opened at registration (F flag), so that the
# interpreter need not exist in the chroot
host_runs_arm64() {
	local h=/proc/sys/fs/binfmt_misc/qemu-aarch64
	[ "$(uname -m)" = aarch64 ] && return 0
	[ -r "$h" ] && grep -qx enabled "$h" && grep -q '^flags:.*F' "$h"
}
if [ "$INSTALL_DEBS" = auto ]; then
	if host_runs_arm64; then
		INSTALL_DEBS=1
	else
		INSTALL_DEBS=0
		echo "== The host cannot run arm64 binaries (no qemu-aarch64 binfmt" \
		     "handler with the F flag): the packages are only copied to the image"
	fi
fi

tools="debugfs sfdisk python3 e2fsck"
[ "$SCRIPTS_ONLY" = 1 ] || tools="$tools docker"
for t in $tools; do
	command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
# shellcheck source=lib-rootfs.sh
. "$(dirname "$0")/lib-rootfs.sh"
if image_in_use "$IMG"; then
	exit 1
fi

rootfs_open "$IMG"
dfs() { debugfs -R "$1" "$ROOTFS" 2>/dev/null; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/debs"

# The release of the image; /etc/os-release is a symlink, which debugfs does
# not follow
dfs "cat /usr/lib/os-release" > "$WORK/os-release"
[ -s "$WORK/os-release" ] || dfs "cat /etc/os-release" > "$WORK/os-release"
osr() { sed -n "s/^$1=//p" "$WORK/os-release" | tr -d '"'; }
OS_ID=$(osr ID)
case "$OS_ID" in
debian)	CTR=debian:$(osr VERSION_CODENAME) ;;
ubuntu)	CTR=ubuntu:$(osr VERSION_ID)
	# The arm64 packages are on the ports mirror
	CODENAME=$(osr VERSION_CODENAME)
	for s in "$CODENAME" "$CODENAME-updates" "$CODENAME-security"; do
		echo "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports $s main universe"
	done > "$WORK/sources.list" ;;
*)	echo "unsupported distribution in $IMG: ${OS_ID:-none}" >&2; exit 1 ;;
esac

if [ "$SCRIPTS_ONLY" != 1 ]; then
	echo "== Packages for the image ($CTR): $PACKAGES"
	dfs "cat /var/lib/dpkg/status" > "$WORK/status"
	grep -q '^Package: ' "$WORK/status" ||
		{ echo "no dpkg status in $IMG" >&2; exit 1; }

	# apt resolves against the dpkg status of the image, for arm64 only,
	# and downloads what is missing into /out
	docker run --rm -v "$WORK:/w" -e PACKAGES="$PACKAGES" \
		-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" "$CTR" sh -euc '
		# Also on failure, so that the host can remove the work directory
		trap "chown -R \$HOST_UID:\$HOST_GID /w" EXIT
		mkdir -p /w/apt/lists/partial /w/apt/archives/partial
		APT="-o APT::Architecture=arm64 -o APT::Architectures=arm64
		     -o Dir::State::status=/w/status -o Dir::State::Lists=/w/apt/lists
		     -o Dir::Cache::Archives=/w/apt/archives
		     -o APT::Install-Recommends=false -o Debug::NoLocking=true"
		if [ -f /w/sources.list ]; then
			APT="$APT -o Dir::Etc::SourceList=/w/sources.list
			     -o Dir::Etc::SourceParts=/nonexistent"
		fi
		apt-get $APT -qq update
		# First what completes an earlier dpkg -i in the guest that left
		# packages unconfigured (apt only repairs with no packages named), then
		# the packages, with the repair named so that apt accepts the status
		apt-get $APT -y --download-only --fix-broken install
		FIX=$(for d in /w/apt/archives/*.deb; do
			[ ! -e "$d" ] || dpkg-deb -f "$d" Package; done)
		apt-get $APT -y --download-only install $PACKAGES $FIX
		cp /w/apt/archives/*.deb /w/debs/ 2>/dev/null || true'
	n=$(find "$WORK/debs" -name '*.deb' | wc -l)
	echo "== $n package(s) to add"
	ls "$WORK/debs"
fi

echo "== Writing to /root/drtm-poc"
CMDS=$WORK/inject.debugfs
{
	add_dir() {	# add_dir <image-path>; debugfs mkdir of an existing
		# directory leaves an unconnected inode behind
		dfs "stat $1" | grep -q '^Inode:' && return 0
		echo "mkdir $1"
		echo "sif $1 mode 040755"
		echo "sif $1 uid 0"
		echo "sif $1 gid 0"
	}
	add() {	# add <host-file> <image-path> <mode>
		echo "rm $2"
		echo "write $1 $2"
		echo "sif $2 mode 0100$3"
		echo "sif $2 uid 0"
		echo "sif $2 gid 0"
	}
	add_dir /root/drtm-poc
	for g in "$POC"/guest/*.sh; do
		add "$g" "/root/drtm-poc/$(basename "$g")" 755
	done
	if [ "$SCRIPTS_ONLY" != 1 ] && [ "$INSTALL_DEBS" != 1 ]; then
		add_dir /root/drtm-poc/debs
		for d in "$WORK"/debs/*.deb; do
			[ -e "$d" ] || continue
			add "$d" "/root/drtm-poc/debs/$(basename "$d")" 644
		done
	fi
} > "$CMDS"
# rm of a missing file only prints an error
debugfs -w -f "$CMDS" "$ROOTFS" >/dev/null 2>"$WORK/inject.log" ||
	{ cat "$WORK/inject.log"; exit 1; }
grep -v 'File not found by ext2_lookup\|while trying to resolve filename\|^debugfs ' \
	"$WORK/inject.log" || true

if [ "$SCRIPTS_ONLY" != 1 ] && [ "$INSTALL_DEBS" = 1 ] &&
   [ -n "$(find "$WORK/debs" -name '*.deb')" ]; then
	echo "== Installing the packages into the image (apt-get in a chroot)"
	# Packages copied by an earlier run, for an install in the guest, go
	docker run --rm --privileged -v "$IMG:/img" -v "$WORK/debs:/debs:ro" \
		-e OFF="$ROOTFS_OFFSET" -e SIZE="$ROOTFS_SIZE" "$CTR" sh -euc '
		# /dev of the container only has the loop devices that existed when
		# it started: add the nodes losetup may pick
		for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
			[ -e /dev/loop$i ] || mknod /dev/loop$i b 7 $i
		done
		L=$(losetup -f --show -o $OFF --sizelimit $SIZE /img)
		R=/mnt/root
		mkdir $R
		cleanup() {
			if mountpoint -q $R; then
				rm -rf $R/tmp/drtm-poc-debs
				[ ! -e /mnt/policy-rc.d.ours ] || rm -f $R/usr/sbin/policy-rc.d
				! mountpoint -q $R/proc || umount $R/proc
				umount $R
			fi
			losetup -d $L
		}
		trap cleanup EXIT
		mount -t ext4 $L $R
		mount -t proc proc $R/proc
		# No service starts in the chroot
		if [ ! -e $R/usr/sbin/policy-rc.d ]; then
			printf "#!/bin/sh\nexit 101\n" > $R/usr/sbin/policy-rc.d
			chmod 755 $R/usr/sbin/policy-rc.d
			touch /mnt/policy-rc.d.ours
		fi
		mkdir $R/tmp/drtm-poc-debs
		cp /debs/*.deb $R/tmp/drtm-poc-debs/
		# The guest script, written to the image above
		chroot $R env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 \
			/root/drtm-poc/install-debs.sh /tmp/drtm-poc-debs
		rm -rf $R/root/drtm-poc/debs'
fi
rootfs_check
dfs "ls -l /root/drtm-poc"
if [ "$SCRIPTS_ONLY" = 1 ]; then
	echo; echo "Done."
elif [ "$INSTALL_DEBS" = 1 ]; then
	echo; echo "Done. The packages are installed in the image."
else
	dfs "ls -l /root/drtm-poc/debs"
	echo; echo "Done. In the guest: /root/drtm-poc/install-debs.sh"
fi
