# Helpers for editing the ext4 root (and /boot) file systems of a Debian or
# Ubuntu cloud raw image
# with debugfs, without root, and the check that nothing uses the image.
# Sourced by the scripts that edit the image.
#
# debugfs ignores the ext4 journal. If the image was not shut down cleanly
# (e.g. the FVP was killed), the journal holds changes that the kernel replays
# on the next mount, over the debugfs edits, which corrupts the file system
# ("deleted inode referenced"). rootfs_open therefore recovers the journal
# first. e2fsck cannot recover a journal through debugfs' "?offset=" syntax,
# so the partition is checked in a temporary copy and written back.

# Partition type GUIDs: root (arm64) and XBOOTLDR, the separate /boot of the
# Ubuntu cloud image
ROOTFS_TYPE=B921B045-1DF0-41C3-AF44-4C6F280D3FAE
BOOTFS_TYPE=BC13C2FF-59E6-4262-A352-B275FD6F7172

# part_find <image> <type-guid>: prints "<offset> <size>" in bytes of the
# first partition of that type, nothing if there is none
part_find() {
	sfdisk -J "$1" | python3 -c '
import json, sys
t = json.load(sys.stdin)["partitiontable"]
s = t.get("sectorsize", 512)
p = [p for p in t["partitions"] if p["type"].upper() == sys.argv[1]]
if p:
    print(p[0]["start"] * s, p[0]["size"] * s)' "$2"
}

# rootfs_open <image>: sets ROOTFS ("<image>?offset=<bytes>"), ROOTFS_IMG,
# ROOTFS_OFFSET and ROOTFS_SIZE, and makes sure the file system is clean
rootfs_open() {
	local part
	part=$(part_find "$1" "$ROOTFS_TYPE")
	[ -n "$part" ] || { echo "no arm64 root partition in $1" >&2; exit 1; }
	ROOTFS_IMG=$1
	ROOTFS_OFFSET=${part% *}
	ROOTFS_SIZE=${part#* }
	ROOTFS="$1?offset=$ROOTFS_OFFSET"
	fs_recover "$ROOTFS_IMG" "$ROOTFS_OFFSET" "$ROOTFS_SIZE" root
}

# bootfs_open <image>: the same for a separate /boot partition (BOOTFS...).
# Returns 1, with BOOTFS empty, when /boot is on the root file system.
bootfs_open() {
	local part
	BOOTFS=
	part=$(part_find "$1" "$BOOTFS_TYPE")
	[ -n "$part" ] || return 1
	BOOTFS_IMG=$1
	BOOTFS_OFFSET=${part% *}
	BOOTFS_SIZE=${part#* }
	BOOTFS="$1?offset=$BOOTFS_OFFSET"
	fs_recover "$BOOTFS_IMG" "$BOOTFS_OFFSET" "$BOOTFS_SIZE" /boot
}

rootfs_stats() { debugfs -R stats "$ROOTFS" 2>/dev/null; }

# fs_dirty <debugfs-spec>
fs_dirty() {
	local s
	s=$(debugfs -R stats "$1" 2>/dev/null)
	grep -q '^Filesystem features:.*needs_recovery' <<<"$s" ||
		! grep -q '^Filesystem state: *clean$' <<<"$s"
}
rootfs_dirty() { fs_dirty "$ROOTFS"; }

# fs_recover <image> <offset> <size> <name>: recover the journal and fix what
# e2fsck -p (preen) can fix safely; abort for anything else
fs_recover() {
	local img=$1 off=$2 size=$3 name=$4 tmp rc=0
	fs_dirty "$img?offset=$off" || return 0
	echo "$name file system was not cleanly unmounted: recovering the journal"
	# Next to the image: the partition copy needs up to its full size
	tmp=$(mktemp -d "$(dirname "$img")/.rootfs.XXXXXX")
	dd if="$img" of="$tmp/fs.img" bs=4M skip="$off" count="$size" \
	   iflag=skip_bytes,count_bytes,fullblock conv=sparse status=none
	e2fsck -fp "$tmp/fs.img" || rc=$?
	if [ $rc -gt 1 ]; then
		rm -rf "$tmp"
		echo "e2fsck could not repair the $name file system (rc $rc), the image" \
		     "was not changed. Run 'e2fsck -f' on it by hand or use a fresh image." >&2
		exit 1
	fi
	# Not sparse: blocks that became zero must be written too
	dd if="$tmp/fs.img" of="$img" bs=4M seek="$off" \
	   oflag=seek_bytes conv=notrunc status=none
	rm -rf "$tmp"
	if fs_dirty "$img?offset=$off"; then
		echo "$name file system still not clean after e2fsck" >&2
		exit 1
	fi
}

# Check the result of the debugfs edits (root, and /boot if opened)
rootfs_check() {
	local fs
	for fs in "$ROOTFS" ${BOOTFS:+"$BOOTFS"}; do
		if fs_dirty "$fs" || ! e2fsck -fn "$fs" >/dev/null 2>&1; then
			echo "e2fsck reports errors on $fs" >&2
			exit 1
		fi
	done
}

# image_in_use <image>: whether a process, such as the FVP, has the image
# open, and if so tells which ones. virtiofsd does not count: when the work
# directory is shared into a VM through virtio-fs, the host's virtiofsd keeps
# a handle of every file the VM looked up, without using it.
# IMAGE_IN_USE_IGNORE, an extended regular expression of process names, sets
# what does not count (default: ^virtiofsd$).
image_in_use() {
	local img=$1 pid comm users=()
	command -v fuser >/dev/null || return 1
	for pid in $(fuser "$img" 2>/dev/null); do
		pid=${pid//[!0-9]/}
		[ -n "$pid" ] || continue
		comm=$(cat "/proc/$pid/comm" 2>/dev/null) || continue
		[[ $comm =~ ${IMAGE_IN_USE_IGNORE-^virtiofsd$} ]] && continue
		users+=("$pid")
	done
	[ "${#users[@]}" -gt 0 ] || return 1
	echo "$img is in use, stop the FVP first:" >&2
	ps -o pid=,args= -p "$(IFS=,; echo "${users[*]}")" >&2 || true
	return 0
}
