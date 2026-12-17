#!/bin/sh
# Install the .deb files of a directory, without network: what
# scripts/add-guest-tools.sh adds to the image. It runs this script in a chroot
# of the image when the host can run arm64 binaries; otherwise run it in the
# guest.
#
# apt-get, not dpkg -i: the packages may upgrade installed ones (e.g. xxd pulls
# the vim security update), and dpkg -i cannot order those (vim-runtime Breaks
# the vim-tiny of the image).
#
# Usage: install-debs.sh [dir]   (default /root/drtm-poc/debs)
set -eu

DIR=${1:-/root/drtm-poc/debs}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/lists/partial" "$T/debs"

# apt takes the %3a (epoch colon) of the downloaded file names for an URI
# escape
n=0
for d in "$DIR"/*.deb; do
	[ -e "$d" ] || continue
	cp "$d" "$T/debs/$(basename "$d" | sed 's/%3a/_/g')"
	n=$((n + 1))
done
[ "$n" -gt 0 ] || { echo "no .deb files in $DIR" >&2; exit 1; }

# Empty package lists: only the .deb files are candidates, not the repository
# versions the image knows of, which apt would try to download. --fix-broken
# completes what an earlier dpkg -i of the same files left unconfigured.
# NEEDRESTART_SUSPEND: Ubuntu's needrestart has nothing to restart offline
DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -y --fix-broken --no-install-recommends \
	-o Dir::State::Lists="$T/lists" -o Dpkg::Use-Pty=0 \
	install "$T"/debs/*.deb
