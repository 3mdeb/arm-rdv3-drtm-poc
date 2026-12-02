#!/usr/bin/env bash
# Add tpm2-tools and the current PoC guest scripts to a Debian raw disk image
# offline, for the FVP guest that has no network.
#
#   1. read the dpkg status of the image (debugfs)
#   2. in a debian:trixie container, let apt resolve tpm2-tools (and the
#      device TCTI) for arm64 against that status and download only the
#      missing packages
#   3. write the packages to /root/drtm-poc/debs and the guest scripts
#      (guest/*.sh) to /root/drtm-poc in the image (debugfs -w)
#
# In the guest:  dpkg -i /root/drtm-poc/debs/*.deb
#
# No root needed. The FVP must not be running.
#
# Usage: add-guest-tools.sh <image.raw>
# Env:
#   PACKAGES="..."   packages to add (default: tpm2-tools libtss2-tcti-device0t64)
#   SCRIPTS_ONLY=1   only update the guest scripts
set -euo pipefail

IMG=$(realpath "$1")
POC=$(cd "$(dirname "$0")/.." && pwd)
PACKAGES=${PACKAGES:-tpm2-tools libtss2-tcti-device0t64}
SCRIPTS_ONLY=${SCRIPTS_ONLY:-0}
export PATH=$PATH:/sbin:/usr/sbin

tools="debugfs sfdisk python3 e2fsck"
[ "$SCRIPTS_ONLY" = 1 ] || tools="$tools docker"
for t in $tools; do
	command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
if command -v fuser >/dev/null && fuser "$IMG" >/dev/null 2>&1; then
	echo "$IMG is in use, stop the FVP first:" >&2
	fuser -v "$IMG" >&2 || true
	exit 1
fi

# shellcheck source=lib-rootfs.sh
. "$(dirname "$0")/lib-rootfs.sh"
rootfs_open "$IMG"
dfs() { debugfs -R "$1" "$ROOTFS" 2>/dev/null; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/debs"

if [ "$SCRIPTS_ONLY" != 1 ]; then
	echo "== Packages for the image: $PACKAGES"
	dfs "cat /var/lib/dpkg/status" > "$WORK/status"
	grep -q '^Package: ' "$WORK/status" ||
		{ echo "no dpkg status in $IMG" >&2; exit 1; }

	# apt resolves against the dpkg status of the image, for arm64 only,
	# and downloads what is missing into /out
	docker run --rm -v "$WORK:/w" -e PACKAGES="$PACKAGES" \
		-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" debian:trixie sh -euc '
		mkdir -p /w/apt/lists/partial /w/apt/archives/partial
		APT="-o APT::Architecture=arm64 -o APT::Architectures=arm64
		     -o Dir::State::status=/w/status -o Dir::State::Lists=/w/apt/lists
		     -o Dir::Cache::Archives=/w/apt/archives
		     -o APT::Install-Recommends=false -o Debug::NoLocking=true"
		apt-get $APT -qq update
		apt-get $APT -y --download-only install $PACKAGES
		cp /w/apt/archives/*.deb /w/debs/ 2>/dev/null || true
		chown -R "$HOST_UID:$HOST_GID" /w'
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
	if [ "$SCRIPTS_ONLY" != 1 ]; then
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
rootfs_check
dfs "ls -l /root/drtm-poc"
[ "$SCRIPTS_ONLY" = 1 ] || dfs "ls -l /root/drtm-poc/debs"

echo
echo "Done. In the guest: dpkg -i /root/drtm-poc/debs/*.deb"
