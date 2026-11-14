#!/usr/bin/env bash
# zfs-kernel-pin-check.sh - is the sid kernel pin in scripts/mkconfig-core.sh
# still needed?
#
# The pin exists because sid's zfs-dkms declares the highest Linux kernel
# series it supports (the OpenZFS META field "Linux-Maximum"), and sid's own
# kernel can move past that. This script reads both sides and reports whether
# the image may follow sid's kernel again.
#
# Read-only. Needs network access to the Debian mirror and to GitHub.
#
# Verdicts (exit status in brackets):
#   NEEDED     [0]   sid's kernel series is newer than sid's zfs-dkms supports:
#                    keep the pin.
#   REMOVABLE  [10]  sid's zfs-dkms supports sid's kernel series: retire the pin.
#   UNKNOWN    [2]   a source could not be read: keep the pin, re-run later.
#
# Environment:
#   SID_MIRROR     Debian mirror, default http://deb.debian.org/debian
#   CHECK_TIMEOUT  seconds per network fetch, default 60

set -uo pipefail

SID_MIRROR="${SID_MIRROR:-http://deb.debian.org/debian}"
CHECK_TIMEOUT="${CHECK_TIMEOUT:-60}"
HERE="$(cd "$(dirname "$0")" && pwd)"

unknown() {
  echo "verdict: UNKNOWN - $1"
  echo "keep the pin; re-run this check later"
  exit 2
}

# Version of one binary package in sid's Packages index.
sid_version() { # $1 = component (main|contrib), $2 = package
  curl -fsSL -m "$CHECK_TIMEOUT" "$SID_MIRROR/dists/sid/$1/binary-amd64/Packages.xz" 2>/dev/null \
    | xz -dc 2>/dev/null \
    | awk -v pkg="$2" '$1=="Package:"{f=($2==pkg)} f && $1=="Version:"{print $2; exit}'
}

K_FULL="$(sid_version main linux-image-amd64)"
[ -n "$K_FULL" ] || unknown "no linux-image-amd64 in sid main"
Z_FULL="$(sid_version contrib zfs-dkms)"
[ -n "$Z_FULL" ] || unknown "no zfs-dkms in sid contrib"

K_UP="${K_FULL%%-*}"                       # 7.3.4-1 -> 7.3.4
K_MM="$(echo "$K_UP" | cut -d. -f1,2)"     # 7.3.4   -> 7.3
Z_UP="${Z_FULL%%-*}"                       # 2.4.4-1 -> 2.4.4

META="$(curl -fsSL -m "$CHECK_TIMEOUT" "https://raw.githubusercontent.com/openzfs/zfs/zfs-$Z_UP/META" 2>/dev/null)" \
  || unknown "no OpenZFS META for zfs-$Z_UP"
ZMAX="$(printf '%s\n' "$META" | awk -F': *' '$1=="Linux-Maximum"{print $2; exit}')"
[ -n "$ZMAX" ] || unknown "OpenZFS META for zfs-$Z_UP has no Linux-Maximum"

echo "sid linux-image-amd64 : $K_FULL (series $K_MM)"
echo "sid zfs-dkms          : $Z_FULL (upstream $Z_UP, Linux-Maximum $ZMAX)"
if [ -f "$HERE/mkconfig-core.sh" ] && grep -q 'ZFS_KERNEL_SNAPSHOT=' "$HERE/mkconfig-core.sh"; then
  echo "pin in mkconfig-core  : present"
else
  echo "pin in mkconfig-core  : absent"
fi

LOWEST="$(printf '%s\n%s\n' "$K_MM" "$ZMAX" | sort -V | head -1)"
if [ "$LOWEST" = "$K_MM" ]; then
  echo "verdict: REMOVABLE - sid's zfs-dkms supports sid's kernel series $K_MM"
  echo "retire the pin in scripts/mkconfig-core.sh:"
  echo "  - delete the ZFS_KERNEL_SNAPSHOT block and its SID_BUILD_MIRROR_ARGS"
  echo "  - delete BUILD_APT_OPTIONS and the --apt-options argument"
  echo "  - delete the 7.2/7.3 kernel-zfs preference written in the sid branch"
  echo "  - delete the build-time sed lines for 9200 and 9202"
  echo "  - then rebuild both profiles and run the smoke gate; record the run"
  exit 10
fi
echo "verdict: NEEDED - sid's kernel series $K_MM is newer than zfs supports ($ZMAX); keep the pin"
exit 0
