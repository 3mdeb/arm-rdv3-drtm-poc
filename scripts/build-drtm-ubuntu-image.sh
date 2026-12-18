#!/usr/bin/env bash
# Build an Ubuntu 26.04 server cloud arm64 disk image with a DRTM-capable
# kernel:
#
#   1. download the Ubuntu cloud image (checksum verified), convert it from
#      qcow2 to raw and grow it (IMAGE_SIZE), with its root file system
#   2. read the installed kernel from /boot (a separate partition in the
#      Ubuntu image): release, config, vmlinuz, Ubuntu source version
#   3. rebuild the kernel Image from the Ubuntu source package with the
#      patches (default: kernel/drtm-patches-7.0) in an ubuntu container
#      (build-ubuntu-kernel.sh); the Image is a plain one (EFI_ZBOOT off)
#   4. check that the exported symbol CRCs match Ubuntu's Module.symvers (in
#      the image, linux-headers-<release>), so the installed modules and
#      initrd keep working
#   5. inject the kernel and the guest scripts into the image
#   6. INSTALL=default: the drivers built in (FF-A, TPM CRB over FF-A, the
#      configfs-tsm reports) are modules in Ubuntu: their modules move to
#      /root/drtm-poc/ubuntu-modules-built-in, modules.builtin is the rebuilt
#      kernel's, and depmod runs, so that modprobe takes them as built in
#   7. preseed the first boot (configure-image.sh): root password, no
#      cloud-init, netplan DHCP, services that slow the FVP down masked
#
# Then add tpm2-tools with add-guest-tools.sh.
#
# Needs: curl, python3, sfdisk, debugfs (e2fsprogs), openssl, docker; steps 1
# and 6 run a privileged container (loop device) for resize2fs and depmod.
# No root.
#
# Usage: build-drtm-ubuntu-image.sh [work-dir]      (default: ./drtm-image-ubuntu)
# Env:
#   UBUNTU_RELEASE=<r>  Ubuntu release (default 26.04)
#   IMAGE_BUILD=<b>     cloud image build directory (default release-20261212,
#                       kernel 7.0.0-48-generic, which kernel/drtm-patches-7.0
#                       is for; "release" is the latest)
#   IMAGE=<file>        use this image instead of downloading one: qcow2 (as
#                       downloaded; converted to <work-dir>/<name>.raw) or raw
#                       (modified in place)
#   IMAGE_SIZE=<size>   grow the raw image and its root file system to this
#                       size (default 8G; empty: leave it)
#   PATCHES=<dir>       patch directory (default: <poc>/kernel/drtm-patches-7.0),
#                       PATCHES= (empty) for a plain rebuild
#   EXTRA_CONFIG="..."  options on top of the Ubuntu config (default: plain
#                       Image, DRTM, the FIRME attestation driver, FF-A and
#                       the TPM CRB over FF-A built in, and the Ubuntu
#                       modules loaded without their BTF, which describes
#                       the types of the Ubuntu vmlinux)
#   OUT_SUFFIX=<s>      kernel image suffix (default .drtm)
#   INSTALL=default|poc
#       default (default) replace /boot/vmlinuz-<krel>, so the image boots
#               the rebuilt kernel; the Ubuntu one is kept as
#               /boot/vmlinuz-<krel>.ubuntu. An Ubuntu kernel package update
#               overwrites it again.
#       poc     only copy the kernel to /root/drtm-poc; in the guest
#               /root/drtm-poc/install-rebuilt-kernel.sh \
#                   /root/drtm-poc/vmlinuz-<krel><suffix> drtm
#               boots it once (the built-in drivers' modules then fail to
#               load, harmlessly)
#   JOBS=<n>            build parallelism (default nproc)
#   SKIP_BUILD=1        skip step 3, use the kernel of an earlier run in
#                       <work-dir>/ubuntu-kernel (e.g. for a fresh image)
#   SKIP_CRC_CHECK=1    skip step 4
#   ROOT_PASSWORD=<pw>  root password set in step 7 (default "ubuntu")
#   KEYMAP, TIMEZONE, UBUNTU_MASK, CLOUD_INIT  see configure-image.sh
set -euo pipefail

POC=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(realpath -m "${1:-drtm-image-ubuntu}")
UBUNTU_RELEASE=${UBUNTU_RELEASE:-26.04}
IMAGE_BUILD=${IMAGE_BUILD:-release-20261212}
IMAGE_SIZE=${IMAGE_SIZE-8G}
PATCHES=${PATCHES-$POC/kernel/drtm-patches-7.0}
EXTRA_CONFIG=${EXTRA_CONFIG-EFI_ZBOOT=n ARM64_DRTM=y EFI_STUB_DRTM_DEFAULT_OFF=n EFI_STUB_DRTM_DEFAULT_AUTO=y ARM_FIRME_ATTEST=y ARM_FFA_TRANSPORT=y TCG_ARM_CRB_FFA=y MODULE_ALLOW_BTF_MISMATCH=y}
OUT_SUFFIX=${OUT_SUFFIX-.drtm}
INSTALL=${INSTALL:-default}
export ROOT_PASSWORD=${ROOT_PASSWORD-ubuntu}
KDIR=$WORK/ubuntu-kernel
CTR=ubuntu:$UBUNTU_RELEASE

case "$INSTALL" in poc|default) ;; *) echo "INSTALL must be poc or default" >&2; exit 1 ;; esac
for t in curl python3 sfdisk debugfs openssl docker; do
	command -v "$t" >/dev/null || PATH=$PATH:/sbin:/usr/sbin command -v "$t" >/dev/null ||
		{ echo "missing tool: $t" >&2; exit 1; }
done
export PATH=$PATH:/sbin:/usr/sbin
mkdir -p "$WORK" "$KDIR"

step() { printf '\n=== %s\n' "$*"; }

# privileged <script> [docker options...]: run a shell script as root in a
# privileged container, the image at /img, with loop device nodes
privileged() {
	local script=$1; shift
	docker run --rm --privileged -v "$IMG:/img" -e DEBIAN_FRONTEND=noninteractive \
		"$@" "$CTR" sh -euc '
		for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
			[ -e /dev/loop$i ] || mknod /dev/loop$i b 7 $i
		done
		'"$script"
}

# ---------------------------------------------------------------------------
step "1. Ubuntu $UBUNTU_RELEASE server cloud arm64 image ($IMAGE_BUILD)"
NAME=ubuntu-$UBUNTU_RELEASE-server-cloudimg-arm64
if [ -n "${IMAGE:-}" ]; then
	SRCIMG=$(realpath "$IMAGE")
else
	SRCIMG=$WORK/$NAME.img
	BASE=https://cloud-images.ubuntu.com/releases/$UBUNTU_RELEASE/$IMAGE_BUILD
	if [ ! -f "$WORK/$NAME.raw" ] && [ ! -f "$SRCIMG" ]; then
		curl -fSL -o "$SRCIMG.part" -C - "$BASE/$NAME.img"
		curl -fsSL -o "$WORK/SHA256SUMS" "$BASE/SHA256SUMS"
		(cd "$WORK" && mv "$NAME.img.part" "$NAME.img" &&
		 grep " \*\?$NAME.img\$" SHA256SUMS | sha256sum -c -)
	fi
fi
if [ -f "$SRCIMG" ] && [ "$(head -c 4 "$SRCIMG" | od -An -tx1 | tr -d ' \n')" = 514649fb ]; then
	# qcow2: converted once
	IMG=$WORK/$(basename "${SRCIMG%.*}").raw
	if [ ! -f "$IMG" ]; then
		echo "converting $SRCIMG to $IMG"
		docker run --rm -v "$(dirname "$SRCIMG"):/in:ro" -v "$WORK:/out" \
			-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" "$CTR" sh -euc '
			trap "chown \$HOST_UID:\$HOST_GID /out/*.raw.part 2>/dev/null || true" EXIT
			apt-get update -qq && apt-get install -y -qq qemu-utils >/dev/null
			qemu-img convert -O raw "/in/$1" "/out/$2.part"' sh \
			"$(basename "$SRCIMG")" "$(basename "$IMG")"
		mv "$IMG.part" "$IMG"
	fi
elif [ -n "${IMAGE:-}" ]; then
	IMG=$SRCIMG
else
	IMG=$WORK/$NAME.raw
fi
[ -f "$IMG" ] || { echo "no image $IMG" >&2; exit 1; }
# shellcheck source=lib-rootfs.sh
. "$POC/scripts/lib-rootfs.sh"
if image_in_use "$IMG"; then
	exit 1
fi
echo "image: $IMG"

if [ -n "$IMAGE_SIZE" ]; then
	want=$(numfmt --from=iec "$IMAGE_SIZE")
	if [ "$(stat -c %s "$IMG")" -lt "$want" ]; then
		echo "growing the image and its root file system to $IMAGE_SIZE"
		truncate -s "$want" "$IMG"
		sfdisk -q --relocate gpt-bak-std "$IMG"
		# The root partition must be the last one on the disk
		read -r rootnum last <<<"$(sfdisk -J "$IMG" | python3 -c '
import json, re, sys
t = json.load(sys.stdin)["partitiontable"]
ps = t["partitions"]
r = [p for p in ps if p["type"].upper() == sys.argv[1]][0]
print(re.search(r"(\d+)$", r["node"]).group(1),
      int(r["start"] == max(p["start"] for p in ps)))' "$ROOTFS_TYPE")"
		[ "$last" = 1 ] || { echo "the root partition is not the last one" >&2; exit 1; }
		echo ", +" | sfdisk -q --no-reread --no-tell-kernel -N "$rootnum" "$IMG"
		part=$(part_find "$IMG" "$ROOTFS_TYPE")
		privileged '
			L=$(losetup -f --show -o '"${part% *}"' --sizelimit '"${part#* }"' /img)
			trap "losetup -d $L" EXIT
			command -v resize2fs >/dev/null || {
				apt-get update -qq >/dev/null; apt-get install -y -qq e2fsprogs >/dev/null; }
			e2fsck -fy $L >/dev/null || [ $? -le 1 ]
			resize2fs $L'
	fi
fi

# Root and /boot file systems, journals recovered if the image was not shut
# down cleanly
rootfs_open "$IMG"
dfs() { debugfs -R "$1" "$ROOTFS" 2>/dev/null; }
if bootfs_open "$IMG"; then
	bdfs() { debugfs -R "$1" "$BOOTFS" 2>/dev/null; }
	BOOT=
else
	bdfs() { dfs "$@"; }
	BOOTFS=$ROOTFS
	BOOT=/boot
fi
bexists() { bdfs "stat $1" | grep -q '^Inode:'; }
exists() { dfs "stat $1" | grep -q '^Inode:'; }

# ---------------------------------------------------------------------------
step "2. Installed kernel"
KREL=$(bdfs "ls $BOOT/" | tr -s ' \t' '\n' | sed -n 's/^config-//p' | sort -V | tail -1)
[ -n "$KREL" ] || { echo "no config-* in /boot of the image" >&2; exit 1; }
UBU_VER=$(dfs "cat /var/lib/dpkg/status" | awk -v p="linux-modules-$KREL" \
	'$1 == "Package:" { cur = $2 } cur == p && $1 == "Version:" && v == "" { v = $2 } END { print v }')
[ -n "$UBU_VER" ] || { echo "linux-modules-$KREL not found in dpkg status" >&2; exit 1; }
echo "kernel release $KREL, Ubuntu source linux $UBU_VER"
bdfs "dump $BOOT/config-$KREL $KDIR/config-$KREL.ubuntu"
# After an INSTALL=default run, /boot/vmlinuz-$KREL is the rebuilt kernel and
# the Ubuntu one is kept next to it
if bexists "$BOOT/vmlinuz-$KREL.ubuntu"; then
	bdfs "dump $BOOT/vmlinuz-$KREL.ubuntu $KDIR/vmlinuz-$KREL.ubuntu"
else
	bdfs "dump $BOOT/vmlinuz-$KREL $KDIR/vmlinuz-$KREL.ubuntu"
fi
[ -s "$KDIR/config-$KREL.ubuntu" ] && [ -s "$KDIR/vmlinuz-$KREL.ubuntu" ]
echo "install mode: $INSTALL"

# ---------------------------------------------------------------------------
KIMG=$KDIR/vmlinuz-$KREL$OUT_SUFFIX
if [ "${SKIP_BUILD:-0}" = 1 ]; then
	step "3. Rebuild skipped, using $KIMG"
	for f in "$KIMG" "$KDIR/vmlinux$OUT_SUFFIX.symvers" "$KDIR/modules.builtin$OUT_SUFFIX" \
		 "$KDIR/modules.builtin.modinfo$OUT_SUFFIX" "$KDIR/linux-version$OUT_SUFFIX.txt"; do
		[ -s "$f" ] || { echo "missing $f of an earlier build" >&2; exit 1; }
	done
else
	step "3. Rebuild ${PATCHES:+with $(ls "$PATCHES"/*.patch | wc -l) patches from $PATCHES}"
	SRC=linux-$UBU_VER${OUT_SUFFIX:-.rebuilt} UBU_VER=$UBU_VER KREL=$KREL \
		UBUNTU_RELEASE=$UBUNTU_RELEASE EXTRA_CONFIG=$EXTRA_CONFIG OUT_SUFFIX=$OUT_SUFFIX \
		JOBS=${JOBS:-} "$POC/scripts/build-ubuntu-kernel.sh" "$KDIR" \
		"$KDIR/config-$KREL.ubuntu" "$KDIR/vmlinuz-$KREL.ubuntu" ${PATCHES:+"$PATCHES"}
fi

# ---------------------------------------------------------------------------
if [ "${SKIP_CRC_CHECK:-0}" != 1 ]; then
	step "4. Symbol CRCs against Ubuntu's Module.symvers"
	SYMVERS=/usr/src/linux-headers-$KREL/Module.symvers
	exists "$SYMVERS" ||
		{ echo "no $SYMVERS in the image (linux-headers-$KREL); SKIP_CRC_CHECK=1 to go on" >&2; exit 1; }
	dfs "dump $SYMVERS $KDIR/Module.symvers.ubuntu"
	python3 - "$KDIR/Module.symvers.ubuntu" "$KDIR/vmlinux$OUT_SUFFIX.symvers" <<'PY'
import sys
def load(path, only_vmlinux):
    r = {}
    for l in open(path):
        f = l.rstrip('\n').split('\t')
        if len(f) >= 3 and (not only_vmlinux or f[2] == 'vmlinux'):
            r[f[1]] = f[0]
    return r
ubuntu = load(sys.argv[1], True)
ours = load(sys.argv[2], False)
bad = sorted(s for s in ubuntu if s in ours and ours[s] != ubuntu[s])
missing = sorted(set(ubuntu) - set(ours))
print(f"Ubuntu vmlinux exports: {len(ubuntu)}, rebuilt: {len(ours)}, "
      f"CRC mismatches: {len(bad)}, missing: {len(missing)}")
if bad or missing:
    print("mismatch:", bad[:10], "missing:", missing[:10])
    sys.exit("the installed Ubuntu modules would not load with this kernel")
PY
else
	step "4. Symbol CRC check skipped"
fi

# ---------------------------------------------------------------------------
step "5. Inject into $IMG (INSTALL=$INSTALL)"
add() {	# add <host-file> <image-path> <mode>
	echo "rm $2"
	echo "write $1 $2"
	echo "sif $2 mode 0100$3"
	echo "sif $2 uid 0"
	echo "sif $2 gid 0"
}
# inject <debugfs-spec> <commands>; rm of a file that does not exist yet
# only prints an error
inject() {
	debugfs -w -f "$2" "$1" >/dev/null 2>"$KDIR/inject.log" || { cat "$KDIR/inject.log"; exit 1; }
	grep -v 'File not found by ext2_lookup\|while trying to resolve filename\|^debugfs ' \
		"$KDIR/inject.log" || true
}
CMDS=$KDIR/inject.debugfs
{
	# debugfs mkdir of an existing directory leaves an unconnected inode
	if ! exists /root/drtm-poc; then
		echo "mkdir /root/drtm-poc"
		echo "sif /root/drtm-poc mode 040755"
		echo "sif /root/drtm-poc uid 0"
		echo "sif /root/drtm-poc gid 0"
	fi
	[ "$INSTALL" = default ] || add "$KIMG" "/root/drtm-poc/$(basename "$KIMG")" 644
	for g in "$POC"/guest/*.sh; do
		add "$g" "/root/drtm-poc/$(basename "$g")" 755
	done
} > "$CMDS"
inject "$ROOTFS" "$CMDS"
if [ "$INSTALL" = default ]; then
	{
		# Keep the Ubuntu kernel once, even when run again
		bexists "$BOOT/vmlinuz-$KREL.ubuntu" ||
			add "$KDIR/vmlinuz-$KREL.ubuntu" "$BOOT/vmlinuz-$KREL.ubuntu" 600
		add "$KIMG" "$BOOT/vmlinuz-$KREL" 600
	} > "$CMDS"
	inject "$BOOTFS" "$CMDS"
	bdfs "ls -l $BOOT/" | grep vmlinuz
fi
rootfs_check

# ---------------------------------------------------------------------------
if [ "$INSTALL" = default ]; then
	step "6. Modules of the drivers built in, depmod"
	cp "$KDIR/modules.builtin$OUT_SUFFIX" "$KDIR/modules.builtin.new"
	cp "$KDIR/modules.builtin.modinfo$OUT_SUFFIX" "$KDIR/modules.builtin.modinfo.new"
	privileged '
		L=$(losetup -f --show -o '"$ROOTFS_OFFSET"' --sizelimit '"$ROOTFS_SIZE"' /img)
		R=/mnt/root
		mkdir $R
		cleanup() { ! mountpoint -q $R || umount $R; losetup -d $L; }
		trap cleanup EXIT
		mount -t ext4 $L $R
		M=$R/lib/modules/'"$KREL"'
		B=$R/root/drtm-poc/ubuntu-modules-built-in
		# Ubuntu'"'"'s list, kept once
		[ -e $M/modules.builtin.ubuntu ] || cp -p $M/modules.builtin $M/modules.builtin.ubuntu
		[ -e $M/modules.builtin.modinfo.ubuntu ] ||
			cp -p $M/modules.builtin.modinfo $M/modules.builtin.modinfo.ubuntu
		# Modules of drivers that are built in now: kept aside, so that
		# modprobe does not load them over the built-in driver
		n=0
		for k in $(grep -vxF -f $M/modules.builtin.ubuntu /k/modules.builtin.new); do
			for f in $M/$k $M/$k.zst $M/$k.xz $M/$k.gz; do
				[ -e $f ] || continue
				mkdir -p $B/$(dirname $k)
				mv $f $B/$(dirname $k)/
				echo "built in now: $k"
				n=$((n + 1))
			done
		done
		cp /k/modules.builtin.new $M/modules.builtin
		cp /k/modules.builtin.modinfo.new $M/modules.builtin.modinfo
		apt-get update -qq >/dev/null && apt-get install -y -qq kmod >/dev/null
		depmod -b $R '"$KREL"'
		echo "$n module(s) set aside, depmod done"' -v "$KDIR:/k:ro"
	rm -f "$KDIR/modules.builtin.new" "$KDIR/modules.builtin.modinfo.new"
	rootfs_check
else
	step "6. Built-in drivers: nothing to do for INSTALL=poc"
fi

# ---------------------------------------------------------------------------
step "7. First boot configuration"
"$POC/scripts/configure-image.sh" "$IMG"

cat <<EOF

Done: $IMG
  kernel: $KREL ($(cat "$KDIR/linux-version$OUT_SUFFIX.txt"))
EOF
[ -n "$ROOT_PASSWORD" ] && echo "  login: root / $ROOT_PASSWORD"
if [ "$INSTALL" = poc ]; then
	echo "  in the guest: /root/drtm-poc/install-rebuilt-kernel.sh /root/drtm-poc/$(basename "$KIMG") ${OUT_SUFFIX#.}"
else
	echo "  the image boots the rebuilt kernel by default (Ubuntu kernel: /boot/vmlinuz-$KREL.ubuntu)"
fi
echo "  next: scripts/add-guest-tools.sh $IMG"
