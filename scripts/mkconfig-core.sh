#!/bin/bash
# =============================================================================
# Yggdrasil Build Configuration
# =============================================================================
# Purpose: Generate a custom Debian USB build with ZFS, LXC, and optional hypervisors
#
# Usage: ./mkconfig.sh [options]
#
# Environment Variables:
#    PASSWD           ignored. root/pi passwords are fixed to "yggdrasil".
#
# Options:
#   --with-xen        Include Xen hypervisor (default: off)
#   --with-kvm        Include KVM support (default: on)
#   --without-nvidia  Exclude NVIDIA support (default: on)
#   --with-lts        Use the compatibility-pinned kernel path (default: off)
#   --with-kde        KDE laptop profile (broad firmware, NVIDIA disabled, hostname yggdrasil)
#
# Boot Process Notes:
# - GRUB is used as bootloader for both BIOS and UEFI
# - When Xen is enabled, it's properly integrated into GRUB config
# - ZFS pools are not force-imported on first boot
#
# References:
# 1. https://live-team.pages.debian.net/live-manual/html/live-manual/index.en.html
# 2. man lb config
# 3. man lb build
# 4. man lb clean
# 5. man lb live-build

# =============================================================================
# Command Line Argument Processing
# =============================================================================

WITH_XEN=false
WITH_KVM=false
WITH_NVIDIA=true
WITH_LTS=false
WITH_KDE=false
KDE_PROFILE=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --with-xen)
            WITH_XEN=true
            shift
            ;;
        --with-kvm)
            WITH_KVM=true
            shift
            ;;
        --without-nvidia)
            WITH_NVIDIA=false
            shift
            ;;
        --with-lts)
            WITH_LTS=true
            shift
            ;;
        --with-kde)
            WITH_KDE=true
            KDE_PROFILE=true
            shift
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

if [[ "$KDE_PROFILE" == "true" ]]; then
    WITH_KDE=true
    WITH_NVIDIA=false
fi

BUILD_TIMESTAMP="$(date +"%Y%m%d%H%M")"
BUILD_DAY="$(date +"%Y%m%d")"
IMAGE_SUFFIX=""
if [[ "$WITH_KDE" == "true" ]]; then
    IMAGE_SUFFIX="-kde"
fi
IMAGE_NAME="yggdrasil-${BUILD_TIMESTAMP}${IMAGE_SUFFIX}"
MOK_WORKDIR=".build/secureboot"
MOK_KEY="${MOK_WORKDIR}/ygg-local-mok.key"
MOK_CERT_PEM="${MOK_WORKDIR}/ygg-local-mok.crt"
MOK_CERT_DER="${MOK_WORKDIR}/ygg-local-mok.cer"

# =============================================================================
# Environment Initialization
# =============================================================================

echo "Initializing Yggdrasil build environment..."
echo "Configuration Matrix:"
echo "  → Xen Support: $WITH_XEN"
echo "  → KVM Support: $WITH_KVM"
echo "  → NVIDIA Integration: $WITH_NVIDIA"
echo "  → LTS Kernel Path: $WITH_LTS"
echo "  → KDE Integration: $WITH_KDE"
echo "  → KDE Profile: $KDE_PROFILE"
echo "  → Intel Arc SR-IOV: ${YGG_ENABLE_INTEL_ARC_SRIOV:-false}"
echo "  → Intel Arc SR-IOV VF Count: ${YGG_INTEL_ARC_SRIOV_VF_COUNT:-7}"
echo "  → Intel Arc SR-IOV Bind Mode: ${YGG_INTEL_ARC_SRIOV_BIND_VFS:-vfio-pci}"

# =============================================================================
# Initial Cleanup
# =============================================================================

lb clean --purge
rm -fr config/

# =============================================================================
# Error Handling
# =============================================================================

set -euo pipefail

# Function framework for error management
HOST_APT_PROXY_BACKUP=""
HOST_FORCE_IPV4_CONF=""
WGETRC_TEMP=""

restore_host_apt_proxy() {
    if [[ -n "${HOST_APT_PROXY_BACKUP:-}" && -f "$HOST_APT_PROXY_BACKUP" ]]; then
        mv -f "$HOST_APT_PROXY_BACKUP" "$APT_PROXY_CONF"
    fi
    if [[ -n "${HOST_FORCE_IPV4_CONF:-}" && -f "$HOST_FORCE_IPV4_CONF" ]]; then
        rm -f "$HOST_FORCE_IPV4_CONF"
    fi
    if [[ -n "${WGETRC_TEMP:-}" && -f "$WGETRC_TEMP" ]]; then
        rm -f "$WGETRC_TEMP"
    fi
}

handle_error() {
    local exit_code=$?
    restore_host_apt_proxy
    echo "Error occurred in build process (exit code: $exit_code)"
    # Cleanup logic here
    exit $exit_code
}
trap handle_error ERR
trap restore_host_apt_proxy EXIT

mkdir -p "$MOK_WORKDIR"
if [[ ! -f "$MOK_KEY" || ! -f "$MOK_CERT_PEM" || ! -f "$MOK_CERT_DER" ]]; then
    echo "Generating local Secure Boot MOK keypair in ${MOK_WORKDIR}..."
    openssl req -new -x509 -newkey rsa:4096 \
        -keyout "$MOK_KEY" \
        -out "$MOK_CERT_PEM" \
        -nodes \
        -sha256 \
        -days 3650 \
        -subj "/CN=Yggdrasil Local MOK/"
    openssl x509 -outform DER -in "$MOK_CERT_PEM" -out "$MOK_CERT_DER"
fi

prune_iso_builds() {
    local cutoff_epoch
    cutoff_epoch=$(date -d '3 days ago' +%s)

    prune_iso_group() {
        local group_name="$1"
        shift
        local files=("$@")

        if [[ ${#files[@]} -eq 0 ]]; then
            return 0
        fi

        local recent_files=()
        local old_files=()
        local f mtime
        for f in "${files[@]}"; do
            mtime=$(stat -c %Y "$f")
            if [[ "$mtime" -ge "$cutoff_epoch" ]]; then
                recent_files+=("$f")
            else
                old_files+=("$f")
            fi
        done

        declare -A keep=()
        if [[ ${#recent_files[@]} -gt 0 ]]; then
            keep["${recent_files[0]}"]=1
        fi
        if [[ ${#old_files[@]} -gt 0 ]]; then
            keep["${old_files[0]}"]=1
        fi
        if [[ ${#old_files[@]} -gt 1 ]]; then
            keep["${old_files[1]}"]=1
        fi

        for f in "${files[@]}"; do
            if [[ -z "${keep[$f]+x}" ]]; then
                echo "Pruning old ${group_name} ISO artifact: $f"
                rm -f -- "$f"
            fi
        done
    }

    mapfile -t server_iso_files < <(ls -1t yggdrasil-*-amd64.hybrid.iso 2>/dev/null | rg -v -- '-kde-amd64\.hybrid\.iso$' || true)
    mapfile -t kde_iso_files < <(ls -1t yggdrasil-*-kde-amd64.hybrid.iso 2>/dev/null || true)

    prune_iso_group "server" "${server_iso_files[@]}"
    prune_iso_group "kde" "${kde_iso_files[@]}"
}

# =============================================================================
# Base Configuration
# =============================================================================
# Setting up base configuration for live-build
# Notes:
# - Uses minbase variant for minimal footprint
# - Sets up for both UEFI and BIOS boot
# - Configures systemd init system
# - Disables firmware packages by default for faster build

APT_PROXY_CONF="/etc/apt/apt.conf.d/02proxy"
APT_CACHE_TUNING_CONF="/etc/apt/apt.conf.d/03cache-tuning"

extract_proxy_value() {
    local key="$1" file="$2"
    awk -F'"' -v key="$key" '$0 ~ key {print $2; exit}' "$file"
}

APT_HTTP_PROXY="${YGG_APT_HTTP_PROXY:-}"
APT_HTTPS_PROXY="${YGG_APT_HTTPS_PROXY:-}"
APT_PROXY_BYPASS_HOST="${YGG_APT_PROXY_BYPASS_HOST:-}"
VAR_PERSIST_ENABLE="${YGG_VAR_PERSIST_ENABLE:-false}"
VAR_PERSIST_DATASET="${YGG_VAR_PERSIST_DATASET:-zroot/var}"
APT_PROXY_MODE="${YGG_APT_PROXY_MODE:-off}"
INFISICAL_BOOT_MODE="${YGG_INFISICAL_BOOT_MODE:-disabled}"
CERT_SENTINEL_ENDPOINTS="${YGG_CERT_SENTINEL_ENDPOINTS:-}"
INFISICAL_CONTAINER_NAME="${YGG_INFISICAL_CONTAINER_NAME:-infisical}"
ENABLE_INTEL_ARC_SRIOV="${YGG_ENABLE_INTEL_ARC_SRIOV:-false}"
INTEL_ARC_SRIOV_RELEASE="${YGG_INTEL_ARC_SRIOV_RELEASE:-2026.03.05}"
INTEL_ARC_SRIOV_VF_COUNT="${YGG_INTEL_ARC_SRIOV_VF_COUNT:-7}"
INTEL_ARC_SRIOV_PF_PCI="${YGG_INTEL_ARC_SRIOV_PF_PCI:-}"
INTEL_ARC_SRIOV_DEVICE_ID="${YGG_INTEL_ARC_SRIOV_DEVICE_ID:-0x56a0}"
INTEL_ARC_SRIOV_BIND_VFS="${YGG_INTEL_ARC_SRIOV_BIND_VFS:-vfio-pci}"

if [[ "$APT_PROXY_MODE" != "host" && -f "$APT_PROXY_CONF" ]]; then
    HOST_APT_PROXY_BACKUP="$(mktemp /tmp/ygg-host-apt-proxy-XXXXXX.conf)"
    mv "$APT_PROXY_CONF" "$HOST_APT_PROXY_BACKUP"
fi

if [[ "$APT_PROXY_MODE" == "host" && -z "$APT_HTTP_PROXY" && -f "$APT_PROXY_CONF" ]]; then
    APT_HTTP_PROXY=$(extract_proxy_value "Acquire::http::Proxy" "$APT_PROXY_CONF" || true)
fi
if [[ "$APT_PROXY_MODE" == "host" && -z "$APT_HTTPS_PROXY" && -f "$APT_PROXY_CONF" ]]; then
    APT_HTTPS_PROXY=$(extract_proxy_value "Acquire::https::Proxy" "$APT_PROXY_CONF" || true)
fi
if [[ -z "$APT_HTTPS_PROXY" ]]; then
    APT_HTTPS_PROXY="$APT_HTTP_PROXY"
fi

if [[ "${YGG_FORCE_IPV4_DOWNLOADS:-false}" == "true" ]]; then
    HOST_FORCE_IPV4_CONF="/etc/apt/apt.conf.d/99ygg-force-ipv4"
    echo 'Acquire::ForceIPv4 "true";' > "$HOST_FORCE_IPV4_CONF"
    WGETRC_TEMP="$(mktemp /tmp/ygg-wgetrc-XXXXXX.conf)"
    cat <<'EOF' > "$WGETRC_TEMP"
inet4_only = on
prefer-family = IPv4
EOF
    export WGETRC="$WGETRC_TEMP"
fi

if ! [[ "$INTEL_ARC_SRIOV_VF_COUNT" =~ ^[0-9]+$ ]]; then
    echo "YGG_INTEL_ARC_SRIOV_VF_COUNT must be an integer" >&2
    exit 1
fi

if [[ "$INTEL_ARC_SRIOV_BIND_VFS" != "vfio-pci" && "$INTEL_ARC_SRIOV_BIND_VFS" != "none" ]]; then
    echo "YGG_INTEL_ARC_SRIOV_BIND_VFS must be vfio-pci or none" >&2
    exit 1
fi

LB_APT_PROXY_FLAGS=()
if [[ -n "$APT_HTTP_PROXY" ]]; then
    LB_APT_PROXY_FLAGS+=(--apt-http-proxy "$APT_HTTP_PROXY")
fi

LIVE_HOSTNAME="yggdrasil.local"
if [[ "$KDE_PROFILE" == "true" ]]; then
    LIVE_HOSTNAME="yggdrasil"
fi
if [[ -n "${YGG_HOSTNAME:-}" ]]; then
    LIVE_HOSTNAME="$YGG_HOSTNAME"
fi

BOOTAPPEND_LIVE="boot=live edd=off noautologin components locales=en_US.UTF-8 keyboard-layouts=us hostname=${LIVE_HOSTNAME} timezone=Asia/Kolkata i915.enable_guc=3"
if [[ "$ENABLE_INTEL_ARC_SRIOV" == "true" ]]; then
    BOOTAPPEND_LIVE+=" intel_iommu=on iommu=pt i915.max_vfs=${INTEL_ARC_SRIOV_VF_COUNT} module_blacklist=xe"
fi

rm -f config/hooks/normal/9190-install-intel-arc-sriov-dkms.hook.chroot

# Sid kernel/ZFS compatibility (sid only; the LTS build keeps its own kernel).
# zfs-dkms 2.4.4 declares Linux-Maximum 7.2 and cannot configure its DKMS
# module against the 7.3 kernel sid ships ("None of the expected
# iops->create() interfaces were detected"). The build chroot therefore comes
# from one fixed snapshot of sid, taken while 7.2.15 was still sid's kernel.
# Mixing that snapshot with the live mirror produces unsatisfiable
# dependencies, so the whole build base comes from the snapshot. The image
# keeps the live sid mirror; the pin in the image's apt config (below) keeps
# its kernel on the 7.2 series. Remove all of this once sid's zfs-dkms supports
# the kernel series sid ships.
if [[ "$WITH_LTS" != "true" ]]; then
    ZFS_KERNEL_SNAPSHOT="20261107T000000Z"
    # Operator reminder, read-only and non-fatal: says whether this pin can be
    # retired now that sid may have caught up. A REMOVABLE verdict means the
    # build can follow sid again; see scripts/zfs-kernel-pin-check.sh.
    CHECK_TIMEOUT=20 scripts/zfs-kernel-pin-check.sh || true
    SID_BUILD_MIRROR_ARGS=(
      --mirror-bootstrap "http://snapshot.debian.org/archive/debian/${ZFS_KERNEL_SNAPSHOT}/"
      --mirror-chroot "http://snapshot.debian.org/archive/debian/${ZFS_KERNEL_SNAPSHOT}/"
      --mirror-binary "http://deb.debian.org/debian/"
    )
else
    SID_BUILD_MIRROR_ARGS=()
fi

# lb config freezes its apt options into config/common, so the build-time
# relaxation must reach it here, not via an export later. The snapshot's
# Release files are past Valid-Until; this applies to build-time apt only, and
# the installed image keeps normal expiry checking. The DPkg hook is not
# repeated here: 99ygg-zfs-dkms.conf already applies it.
BUILD_APT_OPTIONS="${APT_OPTIONS:-"--yes -o Acquire::Retries=5"}"
if [[ "$WITH_LTS" != "true" ]]; then
    BUILD_APT_OPTIONS+=" -o Acquire::Check-Valid-Until=false"
fi

lb config \
  --apt apt \
  --apt-recommends false \
  --apt-indices false \
  --apt-source-archives false \
  --architecture amd64 \
  --archive-areas "main contrib non-free non-free-firmware" \
  --backports false \
  --binary-filesystem fat32 \
  --binary-image iso-hybrid \
  --bootappend-live "$BOOTAPPEND_LIVE" \
  --bootloaders "grub-efi grub-pc" \
  --build-with-chroot true \
  --cache true \
  --cache-indices true \
  --cache-packages true \
  --chroot-filesystem squashfs \
  --chroot-squashfs-compression-type zstd \
  --chroot-squashfs-compression-level 15 \
  --clean \
  --color \
  --compression gzip \
  --conffile yggdrasil.config \
  --debian-installer none \
  --debootstrap-options "--variant=minbase --include=ca-certificates" \
  --distribution unstable \
  "${SID_BUILD_MIRROR_ARGS[@]}" \
  --apt-options "$BUILD_APT_OPTIONS" \
  --firmware-binary false \
  --firmware-chroot false \
  --ignore-system-defaults \
  --image-name "$IMAGE_NAME" \
  --initramfs live-boot \
  --initsystem systemd \
  --interactive false \
  --iso-application "$IMAGE_NAME" \
  --linux-flavours "amd64" \
  --linux-packages "linux-image linux-headers" \
  --memtest none \
  --parent-distribution unstable \
  --parent-distribution-binary unstable \
  --parent-distribution-chroot unstable \
  --security true \
  --uefi-secure-boot disable \
  --updates false \
  "${LB_APT_PROXY_FLAGS[@]}"

#  --linux-packages "linux-image linux-headers" \
#  --linux-packages "none" \

# Keep bundled SSH host keys; live-build's default hook removes them.

# Generate en_US.UTF-8 in the image: live-build 2025 dropped native locale
# handling (no LB_LOCALES, no locale-gen anywhere), while LB_BOOTAPPEND_LIVE
# promises locales=en_US.UTF-8. Needs the locales package (ygg.list.chroot).
tee config/hooks/normal/1030-generate-locales.hook.chroot <<'YGGEOF'
#!/bin/sh

set -e

if command -v locale-gen >/dev/null 2>&1; then
    touch /etc/locale.gen
    grep -qE '^en_US\.UTF-8 UTF-8$' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' >>/etc/locale.gen
    locale-gen >/dev/null
fi
YGGEOF
chmod +755 config/hooks/normal/1030-generate-locales.hook.chroot

# /etc/hostname + /etc/hosts + a boot-time hosts guard, all rendered into
# hook 1040.
#
# live-build 20250814 does not keep a sane /etc/hosts in the image: its
# chroot_hosts step runs AFTER all chroot hooks (and again via binary-stage
# chroot_prep), overwrites the file, and the built squashfs measured EMPTY
# /etc/hosts on 2026-09-28. There is no live-build hook point after the
# last stomp, so baking the file is best-effort only; the durable
# guarantee is ygg-hosts-ensure.service, which re-asserts at every boot
# that the running hostname resolves. Without a resolvable hostname, every
# sudo(8) invocation logs an alert — and with the msmtp relay configured
# (hook 9110) sudo MAILS one alert per call: the "localhost.localdomain"
# mail storm root-caused 2026-09-28 (board infra/kolkata ACK-5d0fadc09d).
# BOOTAPPEND_LIVE already promises hostname=${LIVE_HOSTNAME}; the guard
# makes that promise self-healing on live AND installed systems.
HOSTS_HOST_ALIASES="${LIVE_HOSTNAME}"
if [[ "$LIVE_HOSTNAME" == *.* ]]; then
    HOSTS_HOST_ALIASES="$HOSTS_HOST_ALIASES ${LIVE_HOSTNAME%%.*}"
fi
tee config/hooks/normal/1040-etchosts-hostname.hook.chroot <<YGGEOF
#!/bin/sh

set -e

printf '%s\n' '${LIVE_HOSTNAME}' > /etc/hostname
cat > /etc/hosts <<YGGHOSTSEOF
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
fe00::0 ip6-localnet
ff00::0 ip6-mcastprefix
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters

127.0.1.1 ${HOSTS_HOST_ALIASES}
YGGHOSTSEOF

cat > /usr/local/sbin/ygg-hosts-ensure <<'YGGSCRIPTEOF'
#!/bin/sh
# Ensure /etc/hosts resolves the CURRENT hostname. Idempotent; runs every
# boot (ygg-hosts-ensure.service) and heals live and installed systems.
hn="\$(cat /etc/hostname 2>/dev/null || hostname 2>/dev/null)"
[ -n "\$hn" ] || exit 0
touch /etc/hosts
if grep -Eq "(^|[[:space:]])\$hn([[:space:]]|\$)" /etc/hosts; then
	exit 0
fi
short=\${hn%%.*}
if [ "\$short" != "\$hn" ]; then
	echo "127.0.1.1 \$hn \$short" >> /etc/hosts
else
	echo "127.0.1.1 \$hn" >> /etc/hosts
fi
YGGSCRIPTEOF
chmod 0755 /usr/local/sbin/ygg-hosts-ensure

mkdir -p /etc/systemd/system
cat > /etc/systemd/system/ygg-hosts-ensure.service <<YGGUNITEOF
[Unit]
Description=Yggdrasil /etc/hosts hostname-resolution guard
DefaultDependencies=no
After=local-fs.target systemd-remount-fs.service
Before=basic.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-hosts-ensure

[Install]
WantedBy=basic.target
YGGUNITEOF
systemctl enable ygg-hosts-ensure.service >/dev/null 2>&1 || true
YGGEOF
chmod +755 config/hooks/normal/1040-etchosts-hostname.hook.chroot
chmod +755 config/hooks/normal/1040-etchosts-hostname.hook.chroot


rm -f config/hooks/normal/8050-remove-openssh-server-host-keys.hook.chroot

# =============================================================================
# Package Lists Configuration
# =============================================================================
# Notes:
# - Firmware packages are minimal by default
# - Additional firmware can be enabled with flags
# - Base system uses minbase variant
# - Package selection focuses on server use case

# --- Firmware Integration Matrix ---
# Notes:
# - Server baseline remains conservative by default.
# - Optional KDE profile adds broader laptop firmware coverage.

cat <<'EOF' > config/package-lists/firmware.list.chroot

# AMD Platform Essentials
amd64-microcode
firmware-linux-free

# Intel GPU / Arc
firmware-intel-graphics
firmware-intel-misc
firmware-misc-nonfree

# BMC Integration
firmware-ast

# Wired network stack
firmware-bnx2
firmware-bnx2x
# firmware-tg3
EOF

if [[ "$KDE_PROFILE" == "true" ]]; then
   cat <<'EOF' >> config/package-lists/firmware.list.chroot
# KDE profile: broad laptop graphics/wifi firmware
firmware-linux
firmware-linux-nonfree
firmware-amd-graphics
firmware-iwlwifi
firmware-atheros
firmware-mediatek
firmware-realtek
firmware-brcm80211
firmware-libertas
firmware-ti-connectivity
EOF
fi

# Since, we will compile nvidia open source kernel modules, the gsp package
# is not needed. If a future decision to not include them is taken, then
# noveau will require them for NVK.

# if [[ "$WITH_NVIDIA" == "true" ]]; then
#     cat <<'EOF' >> config/package-lists/firmware.list.chroot
# firmware-nvidia-gsp
# EOF
# fi

# --- Base System Packages ---
cat <<'EOF' > config/package-lists/live.list.chroot
live-boot
live-config
live-config-systemd
systemd-sysv
EOF

# --- Core System Packages ---
cat <<'EOF' > config/package-lists/ygg.list.chroot
# Locale generation set (1030-generate-locales.hook.chroot runs locale-gen)
locales

# Security and certificates
ca-certificates
ssl-cert

# Core networking
chrony
network-manager
wpasupplicant
wireless-regdb
iw
rfkill
iputils-ping

# Essential utilities
coreutils
bash
cpio
gpg
gpg-agent
gpm
ripgrep
openssh-server
squashfs-tools
gdisk
zstd
dmsetup
libdevmapper1.02.1
exfat-fuse
exfatprogs
fuse3
lxc
distrobuilder
apcupsd
apparmor
apparmor-utils
# unattended-upgrades # has a lot of dependencies including python

# Disk health monitoring + alert delivery.
# All three are required for a smartd alert to actually leave the machine:
# smartmontools raises it, msmtp-mta provides /usr/sbin/sendmail, and
# bsd-mailx provides /usr/bin/mail -- which is what Debian's
# /etc/smartmontools/run.d/10mail actually invokes. Drop bsd-mailx and smartd
# fails with "does not have /usr/bin/mail" and mails nothing.
smartmontools
msmtp
msmtp-mta
bsd-mailx

# Intel media stack for Arc/VAAPI
intel-media-va-driver
libigdgmm12
libva2
vainfo

# System monitoring
htop
ipmitool
lm-sensors
nvtop

# zfs
zfsutils-linux
zfs-dkms

# cross-platform image work on the host (apfs mount for guests, qemu-nbd)
apfs-dkms
qemu-utils

# minimal userland
# cockpit
curl
less
git
vim
sudo
bash-completion
mokutil

EOF

# Add KVM packages if enabled
if [[ "$WITH_KVM" == "true" ]]; then
   cat <<'EOF' >> config/package-lists/ygg.list.chroot
# KVM packages for Android Studio development
qemu-system-x86
qemu-utils
ovmf
bridge-utils
cpu-checker
libvirt-daemon-system
libvirt-clients
EOF
fi

if [[ "$ENABLE_INTEL_ARC_SRIOV" == "true" ]]; then
   cat <<'EOF' >> config/package-lists/ygg.list.chroot
# Intel Arc SR-IOV host support
build-essential
pciutils
sysfsutils
EOF
fi

# Add Xen packages if enabled
if [[ "$WITH_XEN" == "true" ]]; then
   cat <<'EOF' >> config/package-lists/ygg.list.chroot
# Xen packages
xen-hypervisor
xen-tools
xen-utils
qemu-system-xen
qemu-utils
ovmf
seabios
EOF
fi

# Add KDE packages if enabled
if [[ "$WITH_KDE" == "true" ]]; then
   cat <<'EOF' >> config/package-lists/ygg.list.chroot
# KDE packages
tasksel
virt-manager
chromium
helium-bin
plasma-nm
EOF

   # Helium browser apt archive (yggclient image)
   mkdir -p config/archives
   cat > config/archives/helium.list.chroot <<'EOF'
deb [arch=amd64] https://pkg.helium.computer/deb stable main
EOF
   echo 'xjMEaOqhEBYJKwYBBAHaRw8BAQdA+0OK9OgI98hQGR0ZI5aVuXxdeDU+6eyLiKhH4pwAaH7NQEhlbGl1bSBzaWduaW5nIGtleSAoaHR0cHM6Ly9oZWxpdW0uY29tcHV0ZXIvKSA8aGVsaXVtQGltcHV0Lm5ldD7CmQQTFgoAQRYhBL5nfBmJ016rLF8myTUWAa0B1jeOBQJo6qEQAhsDBQkFo5qABQsJCAcCAiICBhUKCQgLAgQWAgMBAh4HAheAAAoJEDUWAa0B1jeO31AA/0w52qczu5T4w0miS3up03c4uIJtdw2MfHFLIEAQN7T2AP9ZI9ozR7C2/isB0GLeQM6o10DGiXGNA0T2kmNEJqIXC844BGjqoRASCisGAQQBl1UBBQEBB0AoNTUK0xOCCMLTWO1Nvhe9el/bNuyTyMmincD7hXu5JwMBCAfCfgQYFgoAJhYhBL5nfBmJ016rLF8myTUWAa0B1jeOBQJo6qEQAhsMBQkFo5qAAAoJEDUWAa0B1jeOLYEA/ReQcxHx9axm3rYYad+1XeQQyiIPCjclCVMyeAXqS5XOAP0RBc9/md8JlXqOCGwmHuOk3VVkR5EjCgm2KJ8hqdhwBA==' | base64 -d > config/archives/helium.key.chroot
fi

# =============================================================================
# Bootloader Configuration
# =============================================================================
# Notes:
# - Uses GRUB for both BIOS and UEFI
# - Xen integration is handled through GRUB when enabled
# - Custom timeout and theme settings
# - Includes sound support for accessibility
# References:
# - https://www.gnu.org/software/grub/manual/grub/html_node/
# - https://xenbits.xen.org/docs/unstable/misc/xen-command-line.html

# --- Xen Boot Parameters ---
# Only set if Xen is enabled
if [[ "$WITH_XEN" == "true" ]]; then
   export xen_append_live="dom0_mem=max:8192M "
fi

# --- GRUB Configuration ---
xen_append_live=${xen_append_live:-""}
mkdir -p config/bootloaders/grub-pc
cat <<'EOF' | sed "s/@APPEND_XEN@/$xen_append_live/g" > config/bootloaders/grub-pc/grub.cfg
# Theme and Font Configuration
if loadfont /boot/grub/unicode.pf2 ; then
   set gfxmode=auto
   set gfxpayload=keep
   insmod video_bochs
   insmod video_cirrus
   insmod all_video
fi

insmod gfxterm
insmod png
terminal_output gfxterm

# Audio feedback for accessibility
insmod play
play 960 440 1 0 4 440 1

# Color scheme configuration
# Reference: GNU GRUB manual
set color_normal=black/white
set color_highlight=brown/white
set menu_color_normal=black/white
set menu_color_highlight=brown/white

# Core GRUB modules
insmod gzio
insmod part_gpt
insmod ext2

# Menu Configuration
set default="0"
set timeout=5

EOF

# Add Xen menu entry if enabled
if [[ "$WITH_XEN" == "true" ]]; then
   cat <<'EOF' >> config/bootloaders/grub-pc/grub.cfg
menuentry "Live system with Xen" {
   multiboot2 /live/xen.gz @APPEND_XEN@
   module2 @KERNEL_LIVE@ @APPEND_LIVE@
   module2 @INITRD_LIVE@
}
EOF
fi

# Add standard boot entries
cat <<'EOF' >> config/bootloaders/grub-pc/grub.cfg
# Standard Live Boot
@LINUX_LIVE@

# Memtest (if available)
if @ENABLE_MEMTEST@; then
   source /boot/grub/memtest.cfg
fi

# UEFI Firmware Setup Option
if [ "${grub_platform}" = "efi" ]; then
   menuentry "UEFI Firmware Settings" {
       fwsetup
   }
fi
EOF

# --- Xen Kernel Copy Hook ---
# Only create if Xen is enabled
if [[ "$WITH_XEN" == "true" ]]; then
   tee config/hooks/normal/9030-copy-xen-to-live.hook.binary <<'EOF'
#!/bin/bash
# Copy Xen kernel to /live for boot
source_file=$(find ../chroot/boot/ -name 'xen*.gz' -type f -print -quit)
cp -a "$source_file" live/xen.gz
EOF
   chmod +777 config/hooks/normal/9030-copy-xen-to-live.hook.binary
fi

# =============================================================================
# System Configuration Hooks
# =============================================================================
# Notes:
# - Sets up root environment and SSH keys
# - Configures static networking and LXC bridge
# - Creates persistent /var on ZFS
# - SSH host keys are preserved across boots

PASSWD="yggdrasil"
export PASSWD
echo "Using fixed default password for root/pi users."
tee config/hooks/normal/9100-set-root.hook.chroot <<EOF
#!/bin/bash

# Root password setup
# Note: Change this password in production
echo "root:$PASSWD" | chpasswd

# Bash aliases and configuration
tee /root/.bashrc <<'EOL'
source /usr/share/bash-completion/bash_completion
alias ls='ls --color=auto'
alias ll='ls -alhF'
alias ls='ls --color=auto'
alias ll='ls -alhF --color=auto'
alias l='lxc-ls -f'
alias s='lxc-start -n'
alias x='lxc-stop -n'
alias a='lxc-attach -n'
alias c='lxc-copy -B zfs -s -n'
alias deb='c deb -N'
alias dock='c docker -N'
alias arch='c arch -N'
alias smb='c smb -N'
alias cvx='c convexdb -N'
EOL

systemctl enable ssh
EOF
chmod +777 config/hooks/normal/9100-set-root.hook.chroot

if [[ "$WITH_KDE" != "true" ]]; then
tee config/hooks/normal/9108-setup-nas-users.hook.chroot <<EOF
#!/bin/bash

# --- Step 1: Create the group if it doesn't exist ---
if ! getent group datashare >/dev/null; then
  groupadd --gid 3000 --system datashare
  echo "Group 'datashare' created."
else
  echo "Group 'datashare' already exists."
fi

# --- Step 2: Create the user with adduser ---
# --disabled-password -> Guarantees no password prompt.
# --disabled-login    -> Sets shell to /usr/sbin/nologin, a good security practice.
if ! getent passwd datauser >/dev/null; then
  adduser \
    --uid 3001 \
    --system \
    --no-create-home \
    --ingroup datashare \
    --disabled-password \
    --disabled-login \
    datauser
  echo "User 'datauser' created."
else
  echo "User 'datauser' already exists."
fi

EOF
chmod +777 config/hooks/normal/9108-setup-nas-users.hook.chroot
fi

# --- Time Synchronisation ---
#
# `chrony` is already in ygg.list.chroot, but the package alone is not enough:
# the image shipped no /etc/chrony/chrony.conf and never enabled the unit, so a
# booted host ran with NO time daemon at all (`timedatectl` → "NTP service:
# n/a"). Measured on a test host 2026-07-31: the clock was 72 s slow, and because its
# LXCs share the host's CLOCK_REALTIME, that one wrong clock made every TOTP on
# the fleet impossible — 72 s is 2.4 TOTP windows and servers accept at most ±1.
# A live image cannot keep a fix made at runtime, so both the config and the
# enablement have to be baked here.

YGG_NTP_SERVERS="${YGG_NTP_SERVERS:-time.cloudflare.com time.google.com}"
YGG_NTP_ALLOW="${YGG_NTP_ALLOW:-192.168.0.0/22 10.0.3.0/24}"

mkdir -p config/includes.chroot/etc/chrony
{
    cat <<'EOF'
# Managed by yggdrasil mkconfig — edit scripts/mkconfig-core.sh, not this file.

pool 2.debian.pool.ntp.org iburst
EOF
    for ntp_server in $YGG_NTP_SERVERS; do
        echo "server ${ntp_server} iburst"
    done
    cat <<'EOF'

driftfile /var/lib/chrony/chrony.drift
logdir /var/log/chrony
ntsdumpdir /var/lib/chrony

# STEP, do not slew, and keep doing so.
#
# The default `makestep 1.0 3` steps only during the first three updates. A live
# image boots every time with an unsynced clock, and any drift appearing after
# those three updates is then slewed at chrony's ~83 ppm ceiling — a 72 s offset
# would take ~10 days to close. Unbounded stepping is the correct trade here.
makestep 1.0 -1

# Keep the RTC aligned so a boot before the network is up starts close.
rtcsync
EOF
    if [[ -n "${YGG_NTP_ALLOW// /}" ]]; then
        echo ""
        echo "# Serve time to the LAN and the LXC bridge."
        for ntp_allow in $YGG_NTP_ALLOW; do
            echo "allow ${ntp_allow}"
        done
    fi
} > config/includes.chroot/etc/chrony/chrony.conf

# =============================================================================
# ZFS hardening: block-clone kill switch + txg-stall watchdog
# (regenerated every run — lb clean --purge wipes includes.chroot)
# =============================================================================
mkdir -p config/includes.chroot/etc/modprobe.d \
         config/includes.chroot/usr/local/sbin \
         config/includes.chroot/etc/systemd/system/timers.target.wants

cat > config/includes.chroot/etc/modprobe.d/zfs-bclone.conf <<'EOF'
# Disable ZFS block cloning: on zfs 2.4.x the clone path can park a txg
# in quiesced-never-syncs and stall every write on the pool until a
# forced reboot. Drop this when upstream fixes the quiesce path.
options zfs zfs_bclone_enabled=0
EOF

cat > config/includes.chroot/usr/local/sbin/ygg-txg-watchdog <<'WDEOF'
#!/bin/sh
# Detect a stuck ZFS txg early: highest committed (C) txg not advancing
# for STALL_SECS while a pending (Q/S) txg exists. Logs kern.crit and
# touches /run/ygg-txg-stuck. Detection only.
STATE=/run/ygg-txg-stuck
HISTORY=/run/ygg-txg-watchdog.history
STALL_SECS="${STALL_SECS:-900}"
mkdir -p /run
now=$(cut -d" " -f1 /proc/uptime)
now=${now%.*}
tmp="$HISTORY.new"
: > "$tmp"
stuck=""
for kstat in /proc/spl/kstat/zfs/*/txgs; do
	[ -r "$kstat" ] || continue
	pool=${kstat#/proc/spl/kstat/zfs/}
	pool=${pool%/txgs}
	committed=$(awk '"'"'$3=="C" && $1+0>m {m=$1+0} END{print m+0}'"'"' "$kstat")
	pending=$(awk '"'"'($3=="Q" || $3=="S") && $1+0>c {c=$1+0} END{print c+0}'"'"' "$kstat")
	prev=$(grep "^$pool " "$HISTORY" 2>/dev/null | tail -1)
	prev_committed=${prev#* }
	prev_epoch=${prev_committed#* }
	prev_committed=${prev_committed%% *}
	if [ "$committed" != "$prev_committed" ] || [ -z "$prev_epoch" ]; then
		epoch=$now
	else
		epoch=$prev_epoch
	fi
	echo "$pool $committed $epoch" >> "$tmp"
	if [ "$pending" -gt 0 ] && [ "$pending" -gt "$committed" ]; then
		age=$((now - epoch))
		if [ "$age" -ge "$STALL_SECS" ]; then
			stuck="$stuck $pool(${age}s)"
		fi
	fi
done
mv "$tmp" "$HISTORY"
if [ -n "$stuck" ]; then
	if [ ! -f "$STATE" ]; then
		: > "$STATE"
		logger -p kern.crit -t ygg-txg-watchdog "ZFS txgs stuck >=${STALL_SECS}s:$stuck - writes will stall pool-wide; inspect /proc/spl/kstat/zfs/*/txgs now"
	fi
else
	rm -f "$STATE"
fi
WDEOF
chmod 755 config/includes.chroot/usr/local/sbin/ygg-txg-watchdog

cat > config/includes.chroot/etc/systemd/system/ygg-txg-watchdog.service <<'EOF'
[Unit]
Description=Yggdrasil ZFS txg-stall watchdog
After=zfs-import.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-txg-watchdog
EOF

cat > config/includes.chroot/etc/systemd/system/ygg-txg-watchdog.timer <<'EOF'
[Unit]
Description=Run the ZFS txg-stall watchdog every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF

ln -sf ../ygg-txg-watchdog.timer \
   config/includes.chroot/etc/systemd/system/timers.target.wants/ygg-txg-watchdog.timer

# =============================================================================
# Persistent /var (SmartOS style): dataset mounted over /var before journald
# =============================================================================
if [[ "$VAR_PERSIST_ENABLE" == "true" ]]; then
    mkdir -p config/includes.chroot/usr/local/sbin \
             config/includes.chroot/etc/ygg \
             config/includes.chroot/etc/systemd/system/sysinit.target.wants

    cat > config/includes.chroot/etc/ygg/var-persist.conf <<VCONF
DATASET="${VAR_PERSIST_DATASET}"
VCONF

    cat > config/includes.chroot/usr/local/sbin/ygg-var-persist <<'VPEOF'
#!/bin/sh
# Mount a ZFS dataset over /var (SmartOS style). Reads DATASET from
# /etc/ygg/var-persist.conf. First boot populates the dataset from the
# live /var. Every boot realigns the package database with the running
# image afterwards: /var/lib/dpkg belongs to the ISO, not to the pool.
CONF=/etc/ygg/var-persist.conf
[ -r "$CONF" ] || exit 0
DATASET=""
[ -f "$CONF" ] && . "$CONF"
[ -n "$DATASET" ] || exit 0
POOL=${DATASET%%/*}

i=0
while [ "$i" -lt 5 ]; do
    zpool list -H -o name "$POOL" >/dev/null 2>&1 && break
    zpool import "$POOL" 2>/dev/null && break
    i=$((i + 1))
    sleep 2
done
zpool list -H -o name "$POOL" >/dev/null 2>&1 || { logger -p kern.warning -t ygg-var-persist "pool $POOL not importable; /var stays on the live root"; exit 0; }
zfs list -H -o name "$DATASET" >/dev/null 2>&1 || { logger -p kern.warning -t ygg-var-persist "dataset $DATASET missing; /var stays on the live root"; exit 0; }

USED=$(zfs get -H -o value used "$DATASET")

# first boot: the dataset is empty, fill it from the live /var
if [ "$USED" = "0B" ] || [ "$USED" = "0" ]; then
    zfs set mountpoint=/mnt/ygg-var "$DATASET"
    zfs mount "$DATASET" 2>/dev/null
    if mountpoint -q /mnt/ygg-var; then
        rsync -a /var/ /mnt/ygg-var/ 2>/dev/null
        zfs unmount "$DATASET" 2>/dev/null || true
    fi
fi

# the image's package database: belongs to the running ISO
rm -rf /run/ygg-dpkg-image
rsync -a /var/lib/dpkg/ /run/ygg-dpkg-image/ 2>/dev/null

zfs set mountpoint=/var "$DATASET"
if ! zfs mount -O "$DATASET" 2>/dev/null; then
    logger -p kern.warning -t ygg-var-persist "could not mount $DATASET over /var; /var stays on the live root"
    exit 0
fi

# realign: dpkg answers for THIS image, always
rsync -a --delete /run/ygg-dpkg-image/ /var/lib/dpkg/ 2>/dev/null

logger -t ygg-var-persist "$DATASET mounted over /var"
VPEOF
    chmod 755 config/includes.chroot/usr/local/sbin/ygg-var-persist

    cat > config/includes.chroot/etc/systemd/system/ygg-var-persist.service <<'VUEOF'
[Unit]
Description=Yggdrasil persistent /var (SmartOS style)
DefaultDependencies=no
After=systemd-udevd-control.socket systemd-udevd-kernel.socket
Before=sysinit.target systemd-journald.service
ConditionPathExists=/etc/ygg/var-persist.conf

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-var-persist

[Install]
WantedBy=sysinit.target
VUEOF

    ln -sf ../ygg-var-persist.service \
       config/includes.chroot/etc/systemd/system/sysinit.target.wants/ygg-var-persist.service
fi


tee config/hooks/normal/9109-enable-chrony.hook.chroot <<'EOF'
#!/bin/bash
# The package ships the unit disabled; without this the image boots with no time
# daemon and nothing ever corrects the clock.
systemctl enable chrony
EOF
chmod +777 config/hooks/normal/9109-enable-chrony.hook.chroot

# --- Enhanced SSH Server Configuration ---

# 1. Configure sshd_config for key-based root login
tee config/hooks/normal/9107-sshd-permitrootlogin.hook.chroot <<'EOF'
#!/bin/bash
SSHD_CONFIG="/etc/ssh/sshd_config"
sed -i 's|^#PermitRootLogin prohibit-password|PermitRootLogin prohibit-password|' "${SSHD_CONFIG}"
if ! grep -q "^PermitRootLogin prohibit-password" "${SSHD_CONFIG}"; then
    echo "Warning: Could not configure PermitRootLogin in ${SSHD_CONFIG}"
fi
EOF
chmod +777 config/hooks/normal/9107-sshd-permitrootlogin.hook.chroot

# 2. SSH host keys management

DEFAULT_SSH_KEY_DIR="./assets/ssh"
LEGACY_SSH_KEY_DIR="./ssh"

if [[ -n "${YGG_SSH_HOST_KEYS_DIR:-}" ]]; then
    ssh_host_keys_dir="$YGG_SSH_HOST_KEYS_DIR"
    mkdir -p "$ssh_host_keys_dir"
elif [[ -d "$DEFAULT_SSH_KEY_DIR" ]]; then
    ssh_host_keys_dir="$DEFAULT_SSH_KEY_DIR"
elif [[ -d "$LEGACY_SSH_KEY_DIR" ]]; then
    ssh_host_keys_dir="$LEGACY_SSH_KEY_DIR"
else
    ssh_host_keys_dir="$DEFAULT_SSH_KEY_DIR"
    mkdir -p "$ssh_host_keys_dir"
fi

if [ ! -f "$ssh_host_keys_dir/ssh_host_rsa_key" ] || \
   [ ! -f "$ssh_host_keys_dir/ssh_host_ed25519_key" ] || \
   [ ! -f "$ssh_host_keys_dir/ssh_host_ecdsa_key" ]; then
    echo "Generating persistent SSH host keys in $ssh_host_keys_dir"
    ssh-keygen -t rsa -f "$ssh_host_keys_dir/ssh_host_rsa_key" -N ''
    ssh-keygen -t ed25519 -f "$ssh_host_keys_dir/ssh_host_ed25519_key" -N ''
    ssh-keygen -t ecdsa -f "$ssh_host_keys_dir/ssh_host_ecdsa_key" -N ''
fi

if [ ! -f "$ssh_host_keys_dir/hostid" ]; then
    hostid > "$ssh_host_keys_dir/hostid"
fi

# Copy SSH host keys to the build
target_ssh_config_dir="config/includes.chroot/etc/ssh"
mkdir -p "$target_ssh_config_dir"
cp "$ssh_host_keys_dir/ssh_host_"* "$target_ssh_config_dir/"
# Copy the hostid to the correct system location for ZFS
cp "$ssh_host_keys_dir/hostid" "config/includes.chroot/etc/hostid"

if [[ "$WITH_LTS" == "true" ]]; then
    # Ensure Debian trixie repo is available for kernel/headers while the rest stays on unstable.
    mkdir -p config/archives
    cat <<'EOF' > config/archives/debian-trixie.list.chroot
deb http://deb.debian.org/debian trixie main contrib non-free non-free-firmware
EOF

    # Also ensure the generated system keeps this repo definition.
    mkdir -p "config/includes.chroot/etc/apt/sources.list.d" "config/includes.chroot_before_packages/etc/apt/sources.list.d"
    cat <<'EOF' > "config/includes.chroot/etc/apt/sources.list.d/debian-trixie.list"
deb http://deb.debian.org/debian trixie main contrib non-free non-free-firmware
EOF
    cp "config/includes.chroot/etc/apt/sources.list.d/debian-trixie.list" \
       "config/includes.chroot_before_packages/etc/apt/sources.list.d/debian-trixie.list"

    # Strong pin so kernels/headers/kbuild stick to trixie.
    cat <<'EOF' > config/archives/kernel-trixie.pref
Package: linux-image-amd64 linux-image-* linux-headers-amd64 linux-headers-* linux-kbuild-*
Pin: release n=trixie
Pin-Priority: 1001

Package: linux-image-amd64 linux-image-* linux-headers-amd64 linux-headers-* linux-kbuild-*
Pin: release n=unstable
Pin-Priority: 100
EOF
    mkdir -p "config/includes.chroot/etc/apt/preferences.d" "config/includes.chroot_before_packages/etc/apt/preferences.d"
    cp config/archives/kernel-trixie.pref "config/includes.chroot/etc/apt/preferences.d/kernel-trixie.pref"
    cp config/archives/kernel-trixie.pref "config/includes.chroot_before_packages/etc/apt/preferences.d/kernel-trixie.pref"
else
    echo "Using default unstable (sid) kernel packages."

    # Installed image: keep the kernel on the 7.2 series that zfs-dkms 2.4.4
    # supports, and refuse 7.3 so a later apt upgrade cannot pull in a kernel
    # that ZFS cannot build against. Remove with the snapshot block above.
    mkdir -p "config/includes.chroot/etc/apt/preferences.d"
    cat <<'EOF' > "config/includes.chroot/etc/apt/preferences.d/kernel-zfs-7.2.pref"
Package: linux-image-amd64 linux-image-* linux-headers-amd64 linux-headers-* linux-kbuild-*
Pin: version 7.2.*
Pin-Priority: 1001

Package: linux-image-amd64 linux-image-* linux-headers-amd64 linux-headers-* linux-kbuild-*
Pin: version 7.3.*
Pin-Priority: -1
EOF
fi

if [[ "$WITH_NVIDIA" == "true" && "$WITH_LTS" != "true" ]]; then
    echo "WARN: NVIDIA enabled without --with-lts; sid kernel ABI may break NVIDIA or DKMS builds."
fi

# Pre-apt hook to patch zfs-dkms so it allows experimental kernels
mkdir -p "config/includes.chroot/opt/ygg" "config/includes.chroot_before_packages/opt/ygg"
cat <<'EOF' > "config/includes.chroot/opt/ygg/patch-zfs-dkms.sh"
#!/bin/bash
set -euo pipefail

cache_dir="/var/cache/apt/archives"
needs_patch=0

if ! [ -t 0 ]; then
    while read -r pkg; do
        if [[ "$pkg" == zfs-dkms* ]]; then
            needs_patch=1
            break
        fi
    done
fi

if [[ $needs_patch -eq 0 ]]; then
    exit 0
fi

shopt -s nullglob
for deb in "$cache_dir"/zfs-dkms_*.deb; do
    tmpdir=$(mktemp -d)
    dpkg-deb -R "$deb" "$tmpdir"
    srcdir=$(find "$tmpdir/usr/src" -maxdepth 1 -mindepth 1 -type d -name 'zfs-*' | head -n1 || true)
    if [[ -z "$srcdir" ]]; then
        rm -rf "$tmpdir"
        continue
    fi

    dkms_conf="$srcdir/dkms.conf"
    if grep -q -- '--enable-linux-experimental' "$dkms_conf"; then
        rm -rf "$tmpdir"
        continue
    fi

    echo "[ygg] Patching $(basename "$deb") for experimental kernel support"
    perl -0pi -e 's/(--with-linux-obj="\$\{kernel_source_dir\}"\n)/$1  --enable-linux-experimental\n/' "$dkms_conf"
    dpkg-deb -b "$tmpdir" "${deb}.patched" >/dev/null
    mv "${deb}.patched" "$deb"
    rm -rf "$tmpdir"
done
shopt -u nullglob
EOF
chmod +x "config/includes.chroot/opt/ygg/patch-zfs-dkms.sh"
cp "config/includes.chroot/opt/ygg/patch-zfs-dkms.sh" "config/includes.chroot_before_packages/opt/ygg/patch-zfs-dkms.sh"

# Inject Secure Boot signing material for build-time module signing.
# Late hooks will remove private keys before the image is finalized.
mkdir -p "config/includes.chroot/root/.secureboot" "config/includes.chroot_before_packages/root/.secureboot"
cp "$MOK_KEY" "config/includes.chroot/root/.secureboot/MOK.key"
cp "$MOK_CERT_PEM" "config/includes.chroot/root/.secureboot/MOK.crt"
cp "$MOK_KEY" "config/includes.chroot_before_packages/root/.secureboot/MOK.key"
cp "$MOK_CERT_PEM" "config/includes.chroot_before_packages/root/.secureboot/MOK.crt"

mkdir -p "config/includes.chroot/root" "config/includes.chroot_before_packages/root"
cp "$MOK_CERT_DER" "config/includes.chroot/root/ygg-local-mok.cer"
cp "$MOK_CERT_DER" "config/includes.chroot_before_packages/root/ygg-local-mok.cer"

# Stop Debian live-config from regenerating host keys every boot so SSH fingerprints stay stable.
mkdir -p "config/includes.chroot/etc/live/config.conf.d" \
         "config/includes.chroot_before_packages/etc/live/config.conf.d"
cat <<'EOF' > "config/includes.chroot/etc/live/config.conf.d/ssh-hostkeys.conf"
LIVE_GENERATE_HOSTKEYS=false
EOF
cp "config/includes.chroot/etc/live/config.conf.d/ssh-hostkeys.conf" \
   "config/includes.chroot_before_packages/etc/live/config.conf.d/ssh-hostkeys.conf"

# Site pool list for ygg-import-zpool-at-boot (private values via YGG_EXTRA_POOLS)
mkdir -p "config/includes.chroot/etc/default"
cat > "config/includes.chroot/etc/default/ygg-import-zpool" <<YGGPOOL
EXTRA_POOLS="${YGG_EXTRA_POOLS:-}"
YGGPOOL


mkdir -p "config/includes.chroot/etc/apt/apt.conf.d" "config/includes.chroot_before_packages/etc/apt/apt.conf.d"
if [[ -n "$APT_HTTP_PROXY" ]]; then
    {
        echo "Acquire::http::Proxy \"$APT_HTTP_PROXY\";"
        echo "Acquire::https::Proxy \"$APT_HTTPS_PROXY\";"
        if [[ -n "$APT_PROXY_BYPASS_HOST" ]]; then
            echo "Acquire::http::Proxy::$APT_PROXY_BYPASS_HOST \"DIRECT\";"
            echo "Acquire::https::Proxy::$APT_PROXY_BYPASS_HOST \"DIRECT\";"
        fi
    } > "config/includes.chroot/etc/apt/apt.conf.d/02proxy"
    cp "config/includes.chroot/etc/apt/apt.conf.d/02proxy" \
       "config/includes.chroot_before_packages/etc/apt/apt.conf.d/02proxy"
else
    cat <<'EOF' > "config/includes.chroot/etc/apt/apt.conf.d/02proxy"
// Optional APT proxy override.
// Example:
// Acquire::http::Proxy "http://apt-proxy.local:3142";
// Acquire::https::Proxy "http://apt-proxy.local:3142";
EOF
    cp "config/includes.chroot/etc/apt/apt.conf.d/02proxy" \
       "config/includes.chroot_before_packages/etc/apt/apt.conf.d/02proxy"
fi

if [[ -f "$APT_CACHE_TUNING_CONF" ]]; then
    cp "$APT_CACHE_TUNING_CONF" "config/includes.chroot/etc/apt/apt.conf.d/03cache-tuning"
    cp "$APT_CACHE_TUNING_CONF" "config/includes.chroot_before_packages/etc/apt/apt.conf.d/03cache-tuning"
else
    echo "WARN: $APT_CACHE_TUNING_CONF not found; apt cache tuning defaults will be skipped."
fi

cat <<'EOF' > "config/includes.chroot/etc/apt/apt.conf.d/99ygg-zfs-dkms.conf"
DPkg::Pre-Install-Pkgs::=/opt/ygg/patch-zfs-dkms.sh;
EOF
cp "config/includes.chroot/etc/apt/apt.conf.d/99ygg-zfs-dkms.conf" \
   "config/includes.chroot_before_packages/etc/apt/apt.conf.d/99ygg-zfs-dkms.conf"

# 3. Copy authorized_keys for root user if present
AUTHORIZED_KEYS_SOURCE="${YGG_SSH_AUTHORIZED_KEYS_FILE:-$ssh_host_keys_dir/authorized_keys}"
AUTHORIZED_KEYS_TARGET_DIR="config/includes.chroot/root/.ssh"
YGG_EMBED_SSH_KEYS="${YGG_EMBED_SSH_KEYS:-true}"

if [[ "$YGG_EMBED_SSH_KEYS" == "true" ]] && [ -f "$AUTHORIZED_KEYS_SOURCE" ]; then
    echo "Copying authorized_keys for root from $AUTHORIZED_KEYS_SOURCE..."
    mkdir -p "$AUTHORIZED_KEYS_TARGET_DIR"
    chmod 700 "$AUTHORIZED_KEYS_TARGET_DIR"
    cp "$AUTHORIZED_KEYS_SOURCE" "$AUTHORIZED_KEYS_TARGET_DIR/authorized_keys"
    chmod 600 "$AUTHORIZED_KEYS_TARGET_DIR/authorized_keys"
elif [[ "$YGG_EMBED_SSH_KEYS" != "true" ]]; then
    echo "Skipping authorized_keys embedding by configuration (YGG_EMBED_SSH_KEYS=$YGG_EMBED_SSH_KEYS)."
else
    echo "Warning: No authorized_keys found at $AUTHORIZED_KEYS_SOURCE. Root SSH key auth will be unavailable."
fi

# --- End of Enhanced SSH Server Configuration ---

# --- Bundle local helper binaries ---
mkdir -p "config/includes.chroot/usr/local/bin"
EDIT_BIN_PATH="${YGG_EDIT_BIN:-}"

if [[ -z "$EDIT_BIN_PATH" ]]; then
    EDIT_BIN_PATH=$(command -v edit || true)
fi

if [[ -z "$EDIT_BIN_PATH" || ! -x "$EDIT_BIN_PATH" ]]; then
    echo "ERROR: 'edit' binary not found on host; install it before running mkconfig." >&2
    exit 1
fi

install -m 0755 "$EDIT_BIN_PATH" "config/includes.chroot/usr/local/bin/edit"

# --- Network Configuration ---
LXC_PARENT_IF="${YGG_LXC_PARENT_IF:-eno1}"
MACVLAN_CIDR="${YGG_MACVLAN_CIDR:-198.51.100.250/24}"
MACVLAN_ROUTE="${YGG_MACVLAN_ROUTE:-198.51.100.0/24}"
HOST_NET_MODE="${YGG_NET_MODE:-dhcp}"
HOST_STATIC_IFACE="${YGG_STATIC_IFACE:-$LXC_PARENT_IF}"
HOST_STATIC_IP="${YGG_STATIC_IP:-}"
HOST_STATIC_GATEWAY="${YGG_STATIC_GATEWAY:-}"
HOST_STATIC_DNS="${YGG_STATIC_DNS:-}"

tee config/hooks/normal/9103-set-networking.hook.chroot <<EOF
#!/bin/bash

# LXC macvlan configuration
tee <<'EOL' /etc/lxc/default.conf
lxc.net.0.type = macvlan
lxc.net.0.macvlan.mode = bridge
lxc.net.0.link = ${LXC_PARENT_IF}
lxc.net.0.flags = up
lxc.net.0.name = eth0

lxc.apparmor.profile = generated
lxc.apparmor.allow_nesting = 1
EOL

systemctl disable lxc-net.service

# Host macvlan interface so the host can reach LXC macvlan guests
cat <<'EOL' >/usr/local/sbin/ygg-setup-mac0
#!/bin/bash
set -euo pipefail

PARENT_IF="${LXC_PARENT_IF}"
MACVLAN_IF="mac0"
MACVLAN_CIDR="${MACVLAN_CIDR}"
MACVLAN_ROUTE="${MACVLAN_ROUTE}"

if ! ip link show "\$PARENT_IF" >/dev/null 2>&1; then
    echo "[ygg-mac0] Parent interface \$PARENT_IF not found; skipping macvlan setup."
    exit 0
fi

ip link delete "\$MACVLAN_IF" 2>/dev/null || true
ip link add "\$MACVLAN_IF" link "\$PARENT_IF" type macvlan mode bridge
ip addr flush dev "\$MACVLAN_IF" || true
ip addr add "\$MACVLAN_CIDR" dev "\$MACVLAN_IF"
ip link set "\$MACVLAN_IF" up
ip route replace "\$MACVLAN_ROUTE" dev "\$MACVLAN_IF"
EOL
chmod +x /usr/local/sbin/ygg-setup-mac0

cat <<'EOL' >/etc/systemd/system/ygg-macvlan-mac0.service
[Unit]
Description=Yggdrasil macvlan interface for host access to LXC guests
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-setup-mac0
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-macvlan-mac0.service
EOF

if [[ "$HOST_NET_MODE" == "static" && -n "$HOST_STATIC_IP" ]]; then
    tee -a config/hooks/normal/9103-set-networking.hook.chroot <<EOF
cat <<'EOL' >/usr/local/sbin/ygg-apply-static-ip
#!/bin/bash
set -euo pipefail

IFACE="${HOST_STATIC_IFACE}"
ADDR="${HOST_STATIC_IP}"
GW="${HOST_STATIC_GATEWAY}"
DNS="${HOST_STATIC_DNS}"

if ! ip link show "\$IFACE" >/dev/null 2>&1; then
    echo "[ygg-net] interface \$IFACE not found; skipping static config"
    exit 0
fi

ip addr flush dev "\$IFACE" || true
ip addr add "\$ADDR" dev "\$IFACE"
ip link set "\$IFACE" up

if [[ -n "\$GW" ]]; then
    ip route replace default via "\$GW" dev "\$IFACE"
fi

if [[ -n "\$DNS" ]]; then
    install -d -m 0755 /etc/systemd/resolved.conf.d
    {
        echo "[Resolve]"
        echo "DNS=\$DNS"
    } >/etc/systemd/resolved.conf.d/ygg-static-dns.conf
    systemctl restart systemd-resolved.service || true
fi
EOL
chmod +x /usr/local/sbin/ygg-apply-static-ip

cat <<'EOL' >/etc/systemd/system/ygg-static-ip.service
[Unit]
Description=Apply static host networking for Yggdrasil
After=network.target
Wants=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-apply-static-ip
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-static-ip.service
EOF
fi
chmod +777 config/hooks/normal/9103-set-networking.hook.chroot

# --- ZFS Configuration ---
tee config/hooks/normal/9102-set-zpool-import.hook.chroot <<'EOF'
#!/bin/bash

mkdir -p /opt/ygg

tee <<'EOL' /opt/ygg/import-zpool-at-boot
#!/bin/bash

# change to maybe 'zones' or 'zroot'
POOL_NAME="zroot"

# Site pools rendered into /etc/default/ygg-import-zpool (YGG_EXTRA_POOLS)
[ -f /etc/default/ygg-import-zpool ] && . /etc/default/ygg-import-zpool

# Check if the named pool exists
if ! zpool list "$POOL_NAME" >/dev/null 2>&1; then
   # Try importing without force
   zpool import "$POOL_NAME" || {
       echo "Pool $POOL_NAME not found or cannot be imported"
       exit 0
   }
fi

# Set mountpoint only if pool is imported
if zpool list "$POOL_NAME" >/dev/null 2>&1; then
   current_mount=$(zfs get -H -o value mountpoint "$POOL_NAME" 2>/dev/null || echo "")
   if [ "$current_mount" != "/$POOL_NAME" ]; then
       zfs set mountpoint="/$POOL_NAME" "$POOL_NAME"
   fi

   # Handle /var dataset if it exists
   if zfs list -H -o name | grep -q "^$POOL_NAME/var$"; then
       current_var_mount=$(zfs get -H -o value mountpoint "$POOL_NAME/var" 2>/dev/null || echo "")
       if [ "$current_var_mount" != "/var" ]; then
           zfs set mountpoint=/var "$POOL_NAME/var"
       fi
   fi
fi
# Extra site pools (EXTRA_POOLS from /etc/default/ygg-import-zpool):
# e.g. data pools cross-mounted into /zroot/data. Best-effort import so a
# missing disk never blocks lxc-autostart (which Requires= this service).
for extra_pool in ${EXTRA_POOLS:-}; do
    if ! zpool list "$extra_pool" >/dev/null 2>&1; then
        zpool import "$extra_pool" 2>/dev/null || echo "$extra_pool not present at boot; skipping"
    fi
done
EOL
chmod +777 /opt/ygg/import-zpool-at-boot

# --- ZFS Service Configuration ---
tee <<'EOL' /etc/systemd/system/ygg-import-zpool-at-boot.service
[Unit]
Description=Import the main zfs zpool after boot

[Service]
Type=oneshot
ExecStart=/opt/ygg/import-zpool-at-boot
RemainAfterExit=yes
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-import-zpool-at-boot.service
EOF
chmod +777 config/hooks/normal/9102-set-zpool-import.hook.chroot

# --- Disk Health Alerts + Jewel Backup ---
ALERT_EMAIL="${YGG_ALERT_EMAIL:-}"
SMTP_RELAY_HOST="${YGG_SMTP_RELAY_HOST:-}"
SMTP_RELAY_PORT="${YGG_SMTP_RELAY_PORT:-25}"
MAIL_FROM="${YGG_MAIL_FROM:-root@yggdrasil.example}"
MAIL_EHLO_DOMAIN="${YGG_MAIL_EHLO_DOMAIN:-yggdrasil.example}"
JEWEL_ENABLE="${YGG_JEWEL_BACKUP_ENABLE:-false}"
JEWEL_DEST="${YGG_JEWEL_BACKUP_DEST:-}"
JEWEL_DATASETS="${YGG_JEWEL_BACKUP_DATASETS:-}"
JEWEL_STRIP_PREFIX="${YGG_JEWEL_BACKUP_SRC_STRIP_PREFIX:-}"
JEWEL_ONCALENDAR="${YGG_JEWEL_BACKUP_ONCALENDAR:-*-*-* 04:30:00 UTC}"
JEWEL_KEEP_SRC="${YGG_JEWEL_BACKUP_KEEP_SRC:-3}"
JEWEL_KEEP_DST="${YGG_JEWEL_BACKUP_KEEP_DST:-30}"

# Pass 1 writes the build-time values. Pass 2 appends the body inside a QUOTED
# heredoc so the embedded scripts keep their own $variables verbatim.
tee config/hooks/normal/9110-storage-alerts.hook.chroot <<EOF
#!/bin/bash
# Generated by mkconfig-core.sh. Disk health alerting + jewel backup.

ALERT_EMAIL="${ALERT_EMAIL}"
SMTP_RELAY_HOST="${SMTP_RELAY_HOST}"
SMTP_RELAY_PORT="${SMTP_RELAY_PORT}"
MAIL_FROM="${MAIL_FROM}"
MAIL_EHLO_DOMAIN="${MAIL_EHLO_DOMAIN}"
JEWEL_ENABLE="${JEWEL_ENABLE}"
JEWEL_DEST="${JEWEL_DEST}"
JEWEL_DATASETS="${JEWEL_DATASETS}"
JEWEL_STRIP_PREFIX="${JEWEL_STRIP_PREFIX}"
JEWEL_ONCALENDAR="${JEWEL_ONCALENDAR}"
JEWEL_KEEP_SRC="${JEWEL_KEEP_SRC}"
JEWEL_KEEP_DST="${JEWEL_KEEP_DST}"
EOF

cat >> config/hooks/normal/9110-storage-alerts.hook.chroot <<'EOF'

# ---------------------------------------------------------------------------
# Mail relay. The image ships no local MTA, so smartd alerts are relayed to a
# smarthost via msmtp. Debian's /etc/smartmontools/run.d/10mail calls
# /usr/bin/mail (bsd-mailx), NOT /usr/sbin/sendmail -- both packages are
# installed, or smartd raises alerts that go nowhere.
# ---------------------------------------------------------------------------
mkdir -p /etc/systemd/system

if [ -n "$ALERT_EMAIL" ] && [ -n "$SMTP_RELAY_HOST" ]; then
  cat > /etc/msmtprc <<MSMTPEOF
defaults
auth off
tls off
logfile /var/log/msmtp.log
# EHLO must be an FQDN. A bare hostname is rejected by strict MTAs with
# "550 Invalid EHLO domain" and every alert is lost silently.
domain ${MAIL_EHLO_DOMAIN}

account smarthost
host ${SMTP_RELAY_HOST}
port ${SMTP_RELAY_PORT}
from ${MAIL_FROM}

account default : smarthost
aliases /etc/aliases
MSMTPEOF
  chmod 0644 /etc/msmtprc

  touch /etc/aliases
  if ! grep -q '^root:' /etc/aliases; then
    printf 'root: %s\ndefault: %s\n' "$ALERT_EMAIL" "$ALERT_EMAIL" >> /etc/aliases
  fi

  # Generic failure notifier, wired via OnFailure= on scheduled units.
  cat > /usr/local/sbin/systemd-email <<'MAILEREOF'
#!/bin/bash
# Emails a systemd unit failure. Used via OnFailure=status-email@%n.service.
to="$1"; unit="$2"
/usr/bin/mail -s "[$(hostname -s)] systemd unit FAILED: ${unit}" "$to" <<MSG
Unit: ${unit}
Host: $(hostname -f 2>/dev/null || hostname)
Time: $(date -u +%FT%TZ)

$(systemctl status --full --no-pager "${unit}" 2>&1 | head -30)

--- last 30 log lines ---
$(journalctl -u "${unit}" -n 30 --no-pager 2>&1)
MSG
MAILEREOF
  chmod 0755 /usr/local/sbin/systemd-email

  cat > /etc/systemd/system/status-email@.service <<STATUSEOF
[Unit]
Description=Email systemd unit failure for %i

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/systemd-email ${ALERT_EMAIL} %i
User=root
STATUSEOF
fi

# ---------------------------------------------------------------------------
# smartd. DEVICESCAN applies one directive set to every detected disk, so the
# image stays hardware independent.
#   -R 5/197/198  mail when reallocated / pending / offline-uncorrectable RAW
#                 counts GROW. Growth is the early warning; waiting for the
#                 normalized value to cross its threshold is far too late.
#   -R 199        mail when UDMA CRC errors grow -- that is a SATA cable, not
#                 the platter. A static historical count is harmless.
#   -I 194 -I 190 drop temperature attributes from change tracking (noise);
#                 -W gives explicit thresholds instead and only mails at 60C.
#   -n standby,q  never spin a sleeping disk up just to poll it.
# ---------------------------------------------------------------------------
if [ -n "$ALERT_EMAIL" ]; then
  SMART_MAIL="-m $ALERT_EMAIL -M exec /usr/share/smartmontools/smartd-runner"
else
  SMART_MAIL=""
fi
cat > /etc/smartd.conf <<SMARTEOF
# Managed by yggdrasil (hook 9110). Local edits are overwritten on rebuild.
DEVICESCAN -a -o on -S on -n standby,q -R 5 -R 197 -R 198 -R 199 -I 194 -I 190 -W 4,50,60 -s (S/../.././02|L/../01/./03) ${SMART_MAIL}
SMARTEOF
systemctl enable smartmontools.service >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# Jewel backup: incremental ZFS replication to a second pool.
# ---------------------------------------------------------------------------
mkdir -p /etc/yggdrasil
cat > /etc/yggdrasil/jewel-backup.conf <<JCONFEOF
# Consumed by /usr/local/sbin/jewel-backup.sh
DESTROOT="${JEWEL_DEST}"
JEWEL_DATASETS="${JEWEL_DATASETS}"
SRC_STRIP_PREFIX="${JEWEL_STRIP_PREFIX}"
KEEP_SRC="${JEWEL_KEEP_SRC}"
KEEP_DST="${JEWEL_KEEP_DST}"
JCONFEOF

cat > /usr/local/sbin/jewel-backup.sh <<'JEWELEOF'
#!/bin/bash
# Incremental ZFS replication of irreplaceable datasets onto a second pool.
# Full `zfs send -R` on the first run per dataset, `-I` incrementals after.
# Received copies inherit mountpoint=none and readonly=on from the destination
# root, so a backup can never shadow or be mistaken for the live dataset.
set -uo pipefail

CONF=/etc/yggdrasil/jewel-backup.conf
if [ ! -r "$CONF" ]; then
  echo "jewel-backup: missing config $CONF" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "$CONF"

DESTROOT="${DESTROOT:-}"
STRIP_PREFIX="${SRC_STRIP_PREFIX:-}"
KEEP_SRC="${KEEP_SRC:-3}"
KEEP_DST="${KEEP_DST:-30}"
LOG=/var/log/jewel-backup.log

log(){ echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG"; }

if [ -z "$DESTROOT" ]; then
  echo "jewel-backup: DESTROOT not set in $CONF" >&2
  exit 1
fi

read -r -a JEWELS <<< "${JEWEL_DATASETS:-}"
# Explicit dataset arguments override the configured list (used to retry one).
if [ "$#" -ge 1 ]; then JEWELS=("$@"); fi
if [ "${#JEWELS[@]}" -eq 0 ]; then
  echo "jewel-backup: no datasets configured" >&2
  exit 0
fi

if ! zfs list -H -o name "$DESTROOT" >/dev/null 2>&1; then
  log "ERR destination root $DESTROOT does not exist"
  exit 1
fi

SNAP="jewel-$(date -u +%Y%m%d-%H%M%SZ)"
fail=0

for SRC in "${JEWELS[@]}"; do
  if ! zfs list -H -o name "$SRC" >/dev/null 2>&1; then
    log "ERR $SRC does not exist (renamed or destroyed? fix the dataset list)"; fail=1
    continue
  fi
  DST="$DESTROOT/${SRC#$STRIP_PREFIX}"

  # zfs recv does NOT create intermediate parents: a nested source such as
  # pool/data/lxcfs/immich needs <dest>/lxcfs to exist before the receive.
  DSTPARENT="${DST%/*}"
  if ! zfs list -H -o name "$DSTPARENT" >/dev/null 2>&1; then
    log "create intermediate parent $DSTPARENT"
    if ! zfs create -p -o mountpoint=none "$DSTPARENT"; then
      log "ERR create parent $DSTPARENT"; fail=1; continue
    fi
  fi

  log "snapshot -r $SRC@$SNAP"
  if ! zfs snapshot -r "$SRC@$SNAP"; then
    log "ERR snapshot $SRC"; fail=1; continue
  fi

  if zfs list -H -o name "$DST" >/dev/null 2>&1; then
    # Newest jewel snapshot present on BOTH parents is the incremental base.
    PREV="$(comm -12 \
      <(zfs list -H -o name -t snapshot -r "$SRC" | grep -E "^${SRC}@jewel-" | sed "s#^${SRC}@##" | sort) \
      <(zfs list -H -o name -t snapshot -r "$DST" | grep -E "^${DST}@jewel-" | sed "s#^${DST}@##" | sort) \
      | grep -vx "$SNAP" | tail -1)"
    if [ -z "$PREV" ]; then
      log "ERR no common base snapshot for $SRC -> $DST (needs a manual reseed)"
      fail=1; continue
    fi
    log "incremental $SRC @$PREV..@$SNAP -> $DST"
    if ! zfs send -R -I "@$PREV" "$SRC@$SNAP" | zfs recv -F -u -x mountpoint -x readonly "$DST"; then
      log "ERR incremental recv $SRC -> $DST"; fail=1; continue
    fi
  else
    log "FULL $SRC@$SNAP -> $DST"
    if ! zfs send -R "$SRC@$SNAP" | zfs recv -u -x mountpoint -x readonly "$DST"; then
      log "ERR full recv $SRC -> $DST"; fail=1; continue
    fi
  fi

  # Keep the newest N recursive jewel snapshots on each side; drop the rest.
  zfs list -H -o name -t snapshot -r "$SRC" | grep -E "^${SRC}@jewel-" | sort \
    | head -n "-${KEEP_SRC}" | while read -r s; do zfs destroy -r "$s" 2>>"$LOG"; done
  zfs list -H -o name -t snapshot -r "$DST" | grep -E "^${DST}@jewel-" | sort \
    | head -n "-${KEEP_DST}" | while read -r s; do zfs destroy -r "$s" 2>>"$LOG"; done
done

log "jewel-backup run complete (fail=$fail)"
exit "$fail"
JEWELEOF
chmod 0755 /usr/local/sbin/jewel-backup.sh

cat > /etc/systemd/system/jewel-backup.service <<JSVCEOF
[Unit]
Description=Jewel backup: incremental ZFS replication to a second pool
After=zfs.target
Wants=zfs.target
OnFailure=status-email@%n.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/jewel-backup.sh
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
TimeoutStartSec=infinity
JSVCEOF

cat > /etc/systemd/system/jewel-backup.timer <<JTIMEREOF
[Unit]
Description=Daily jewel backup

[Timer]
OnCalendar=${JEWEL_ONCALENDAR}
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
JTIMEREOF

systemctl daemon-reload >/dev/null 2>&1 || true
if [ "$JEWEL_ENABLE" = "true" ]; then
  systemctl enable jewel-backup.timer >/dev/null 2>&1 || true
fi
EOF
chmod +777 config/hooks/normal/9110-storage-alerts.hook.chroot

# --- LXC path Configuration ---
tee config/hooks/normal/9104-set-lxc-path.hook.chroot <<'EOF'
#!/bin/bash

tee <<'EOL' /etc/lxc/lxc.conf
lxc.lxcpath=/zroot/lxc
EOL

EOF
chmod +777 config/hooks/normal/9104-set-lxc-path.hook.chroot

tee config/hooks/normal/9105-set-lxc-autostart.hook.chroot <<'EOF'
#!/bin/bash

tee <<'EOL' /usr/local/sbin/ygg-lxc-autostart
#!/bin/bash
set -euo pipefail

# No container roots/configs yet is a valid first-boot state.
if [[ ! -d /zroot/lxc ]]; then
    exit 0
fi

if ! find /zroot/lxc -mindepth 2 -maxdepth 2 -type f -name config | grep -q .; then
    exit 0
fi

if /usr/bin/systemctl is-active --quiet ygg-lxc-autostart-worker.service; then
    exit 0
fi

exec /usr/bin/systemd-run \
    --unit=ygg-lxc-autostart-worker.service \
    --no-block \
    --collect \
    --property=Type=exec \
    --property=IOSchedulingClass=idle \
    --property=Nice=19 \
    /usr/local/sbin/ygg-lxc-autostart-worker
EOL
chmod +x /usr/local/sbin/ygg-lxc-autostart

tee <<'EOL' /usr/local/sbin/ygg-lxc-autostart-worker
#!/bin/bash
set -euo pipefail

if command -v ionice >/dev/null 2>&1; then
    exec /usr/bin/ionice -c3 /usr/bin/nice -n 19 /usr/bin/lxc-autostart
fi

exec /usr/bin/nice -n 19 /usr/bin/lxc-autostart
EOL
chmod +x /usr/local/sbin/ygg-lxc-autostart-worker

tee <<'EOL' /usr/local/sbin/ygg-lxc-autostop
#!/bin/bash
set -euo pipefail

if [[ ! -d /zroot/lxc ]]; then
    exit 0
fi

mapfile -t names < <(/usr/bin/lxc-autostart -L 2>/dev/null | awk 'NF { print $1 }')

if [[ ${#names[@]} -eq 0 ]]; then
    exit 0
fi

/usr/bin/lxc-autostart -s -a -t 8 || true

for name in "${names[@]}"; do
    state="$(/usr/bin/lxc-info -sH -n "$name" 2>/dev/null || true)"
    if [[ "$state" == "RUNNING" ]]; then
        /usr/bin/lxc-stop -n "$name" -k || true
    fi
done
EOL
chmod +x /usr/local/sbin/ygg-lxc-autostop

tee <<'EOL' /etc/systemd/system/ygg-lxc-autostart.service
[Unit]
Description=Yggdrasil LXC Autostart
Documentation=man:lxc-autostart(1)

# CAVEAT 1: This is the most important part for you.
# It ensures this service runs only AFTER your ZFS pool is imported AND its filesystems are mounted.
# If the ZFS pool import fails, this service will not be started.
Requires=ygg-import-zpool-at-boot.service zfs-mount.service

# Pull in networking and LXC early but don't block on the slow network-online target.
Wants=lxc.service network-online.target
After=ygg-import-zpool-at-boot.service zfs-mount.service lxc.service network.target

[Service]
Type=oneshot
RemainAfterExit=yes

# Dispatch autostart into a transient worker so boot does not block on every
# container reaching its runtime state before graphical and remote services.
ExecStart=/usr/local/sbin/ygg-lxc-autostart

# CAVEAT 2: Define a clean shutdown command.
# This will be executed on host shutdown/reboot.
# -s tells it to honor stop order and delays.
# -a tells it to stop all autostarted containers.
# -t tells it to wait before hard-stopping.
ExecStop=/usr/local/sbin/ygg-lxc-autostop

# CAVEAT 3: Keep a generous but finite timeout so broken autostarts do not
# stall boot forever.
TimeoutSec=10min

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-lxc-autostart.service
EOF
chmod +777 config/hooks/normal/9105-set-lxc-autostart.hook.chroot

tee config/hooks/normal/9106-boot-telemetry.hook.chroot <<'EOF'
#!/bin/bash

install -d -m 0755 /etc/ygg /usr/local/sbin /var/log

tee <<'EOL' /usr/local/sbin/ygg-boot-telemetry-mark
#!/bin/bash
set -euo pipefail

install -d -m 0755 /run/ygg
date +%s > /run/ygg/boot-telemetry-start.epoch
date --iso-8601=seconds > /run/ygg/boot-telemetry-start.wall
EOL
chmod +x /usr/local/sbin/ygg-boot-telemetry-mark

tee <<'EOL' /usr/local/sbin/ygg-boot-telemetry-report
#!/bin/bash
set -euo pipefail

out=/var/log/ygg-boot-telemetry.log
start_epoch=""
if [[ -f /run/ygg/boot-telemetry-start.epoch ]]; then
    start_epoch="$(cat /run/ygg/boot-telemetry-start.epoch 2>/dev/null || true)"
fi
now_epoch="$(date +%s)"

{
    printf '=== ygg boot telemetry %s ===\n' "$(date --iso-8601=seconds)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'kernel=%s\n' "$(uname -r)"
    printf 'boot_id=%s\n' "$(cat /proc/sys/kernel/random/boot_id)"
    if [[ -n "$start_epoch" ]] && [[ "$start_epoch" =~ ^[0-9]+$ ]]; then
        printf 'elapsed_since_marker_sec=%s\n' "$(( now_epoch - start_epoch ))"
    fi
    printf '\n-- systemd-analyze time --\n'
    systemd-analyze time || true
    printf '\n-- systemd-analyze blame (top 30) --\n'
    systemd-analyze blame | head -n 30 || true
    printf '\n-- systemd-analyze critical-chain --\n'
    systemd-analyze critical-chain || true
    printf '\n-- failed units --\n'
    systemctl --failed --no-pager || true
    printf '\n-- ygg-lxc-autostart logs --\n'
    journalctl -u ygg-lxc-autostart.service -b --no-pager -n 200 || true
    printf '\n-- active containers --\n'
    lxc-ls --active 2>/dev/null || true
    printf '\n-- autostart configs --\n'
    for c in /zroot/lxc/*/config; do
        [[ -f "$c" ]] || continue
        n="$(basename "$(dirname "$c")")"
        a="$(sed -n 's/^[[:space:]]*lxc.start.auto[[:space:]]*=[[:space:]]*//p' "$c" | tail -n1)"
        o="$(sed -n 's/^[[:space:]]*lxc.start.order[[:space:]]*=[[:space:]]*//p' "$c" | tail -n1)"
        d="$(sed -n 's/^[[:space:]]*lxc.start.delay[[:space:]]*=[[:space:]]*//p' "$c" | tail -n1)"
        printf '%s auto=%s order=%s delay=%s\n' "$n" "${a:-0}" "${o:-}" "${d:-}"
    done | sort
    printf '\n'
} >> "$out"
EOL
chmod +x /usr/local/sbin/ygg-boot-telemetry-report

tee <<'EOL' /etc/systemd/system/ygg-boot-telemetry-mark.service
[Unit]
Description=Yggdrasil boot telemetry early marker
DefaultDependencies=no
After=local-fs.target
Before=basic.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-boot-telemetry-mark

[Install]
WantedBy=basic.target
EOL

tee <<'EOL' /etc/systemd/system/ygg-boot-telemetry-report.service
[Unit]
Description=Yggdrasil boot telemetry report
After=ygg-lxc-autostart.service network.target
Wants=ygg-lxc-autostart.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ygg-boot-telemetry-report
TimeoutSec=45s

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-boot-telemetry-mark.service ygg-boot-telemetry-report.service
EOF
chmod +777 config/hooks/normal/9106-boot-telemetry.hook.chroot

# --- Ensure Infisical and dependent containers are ready ---
tee config/hooks/normal/9107-ensure-infisical.hook.chroot <<'EOF'
#!/bin/bash

mkdir -p /etc/ygg

tee <<'EOL' /etc/default/ygg-infisical-ensure
# Optional site-local boot tuning for ygg-infisical-ensure.service.
YGG_INFISICAL_BOOT_MODE=__YGG_INFISICAL_BOOT_MODE__
YGG_INFISICAL_CONTAINER=__YGG_INFISICAL_CONTAINER__
YGG_INFISICAL_WAIT_TRIES=30
YGG_INFISICAL_WAIT_DELAY_SEC=2
# YGG_DEPENDENT_CONTAINERS_FILE=/etc/ygg/infisical-dependent-containers
# YGG_RUN_POST_BOOT_HOOK=0
# YGG_POST_BOOT_HOOK=/usr/local/sbin/ygg-infisical-post-boot
EOL

tee <<'EOL' /usr/local/sbin/ygg-ensure-infisical
#!/bin/bash
set -euo pipefail

DEFAULTS_FILE="/etc/default/ygg-infisical-ensure"
if [[ -r "$DEFAULTS_FILE" ]]; then
    # shellcheck disable=SC1091
    . "$DEFAULTS_FILE"
fi

INFISICAL_BOOT_MODE="${YGG_INFISICAL_BOOT_MODE:-disabled}"
INFISICAL_CONTAINER="${YGG_INFISICAL_CONTAINER:-infisical}"
WAIT_TRIES="${YGG_INFISICAL_WAIT_TRIES:-30}"
WAIT_DELAY="${YGG_INFISICAL_WAIT_DELAY_SEC:-2}"
DEPENDENT_CONTAINERS_FILE="${YGG_DEPENDENT_CONTAINERS_FILE:-/etc/ygg/infisical-dependent-containers}"
RUN_POST_BOOT_HOOK="${YGG_RUN_POST_BOOT_HOOK:-0}"
POST_BOOT_HOOK="${YGG_POST_BOOT_HOOK:-}"

log() {
    echo "[ygg-infisical] $*"
}

container_exists() {
    local name="$1"
    lxc-ls -1 2>/dev/null | grep -qx "$name"
}

container_state() {
    lxc-info -n "$1" -sH 2>/dev/null || echo "UNKNOWN"
}

ensure_running() {
    local name="$1"
    if ! container_exists "$name"; then
        log "container $name not found; skipping"
        return 1
    fi
    local state
    state="$(container_state "$name")"
    if [ "$state" != "RUNNING" ]; then
        log "starting container $name (state: $state)"
        lxc-start -n "$name" -d
        sleep 2
    fi
}

wait_for_infisical() {
    local i
    for i in $(seq 1 "$WAIT_TRIES"); do
        if lxc-attach -n "$INFISICAL_CONTAINER" -- infisical-ctl status >/dev/null 2>&1; then
            log "$INFISICAL_CONTAINER reports ready"
            return 0
        fi
        sleep "$WAIT_DELAY"
    done
    log "$INFISICAL_CONTAINER not ready after $((WAIT_TRIES * WAIT_DELAY))s; continuing"
    return 1
}

start_dependent_containers() {
    local raw name

    if [[ ! -r "$DEPENDENT_CONTAINERS_FILE" ]]; then
        return 0
    fi

    while IFS= read -r raw || [[ -n "$raw" ]]; do
        name="$(printf '%s' "$raw" | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//')"
        if [[ -z "$name" ]]; then
            continue
        fi
        ensure_running "$name" || true
    done < "$DEPENDENT_CONTAINERS_FILE"
}

run_post_boot_hook() {
    if [[ "$RUN_POST_BOOT_HOOK" != "1" ]]; then
        return 0
    fi

    if [[ -z "$POST_BOOT_HOOK" ]]; then
        log "post-boot hook requested but YGG_POST_BOOT_HOOK is empty; skipping"
        return 0
    fi

    if [[ ! -x "$POST_BOOT_HOOK" ]]; then
        log "post-boot hook $POST_BOOT_HOOK is not executable; skipping"
        return 0
    fi

    log "running site-local post-boot hook $POST_BOOT_HOOK"
    "$POST_BOOT_HOOK" || log "post-boot hook failed"
}

main() {
    case "$INFISICAL_BOOT_MODE" in
        disabled|off|none)
            log "infisical boot mode disabled; skipping"
            exit 0
            ;;
        container)
            ;;
        *)
            log "unsupported infisical boot mode: $INFISICAL_BOOT_MODE"
            exit 0
            ;;
    esac

    if ! container_exists "$INFISICAL_CONTAINER"; then
        log "$INFISICAL_CONTAINER container missing; nothing to do"
        exit 0
    fi

    ensure_running "$INFISICAL_CONTAINER" || true

    if ! lxc-attach -n "$INFISICAL_CONTAINER" -- infisical-ctl start >/dev/null 2>&1; then
        log "infisical-ctl start failed (may already be running)"
    fi

    wait_for_infisical || true
    start_dependent_containers
    run_post_boot_hook
}

main "$@"
EOL

chmod +x /usr/local/sbin/ygg-ensure-infisical

tee <<'EOL' /etc/systemd/system/ygg-infisical-ensure.service
[Unit]
Description=Ensure Infisical and dependent containers are ready
After=ygg-lxc-autostart.service lxc.service network.target
Requires=ygg-lxc-autostart.service

[Service]
Type=oneshot
EnvironmentFile=-/etc/default/ygg-infisical-ensure
ExecStart=/usr/local/sbin/ygg-ensure-infisical
TimeoutSec=2min

[Install]
WantedBy=multi-user.target
EOL

systemctl daemon-reload
systemctl enable ygg-infisical-ensure.service
EOF
sed -i \
    -e "s|__YGG_INFISICAL_BOOT_MODE__|${INFISICAL_BOOT_MODE}|g" \
    -e "s|__YGG_INFISICAL_CONTAINER__|${INFISICAL_CONTAINER_NAME}|g" \
    config/hooks/normal/9107-ensure-infisical.hook.chroot
chmod +777 config/hooks/normal/9107-ensure-infisical.hook.chroot

# --- Setup for Unprivileged LXC ---
tee config/hooks/normal/9106-unprivileged-lxc-setup.hook.chroot <<'EOF'
#!/bin/bash

# Create the lxc-runtime user for running unprivileged containers
# This user will own the UID/GID maps for unprivileged containers
# --system: create a system user
# --no-create-home: no home directory needed for this service-like user
# --shell /usr/sbin/nologin: prevent direct login
if ! id -u lxc-runtime >/dev/null 2>&1; then
    useradd --system --shell /usr/sbin/nologin --no-create-home lxc-runtime
    echo "lxc-runtime user created."
else
    echo "lxc-runtime user already exists."
fi

# Configure subuid and subgid for the lxc-runtime user
# This grants lxc-runtime a range of 65536 UIDs and GIDs starting from 200000
# These ranges will be mapped to UIDs/GIDs inside unprivileged containers
# (e.g., container root (UID 0) becomes host UID 200000)
if ! grep -q "^lxc-runtime:" /etc/subuid; then
    echo "lxc-runtime:200000:65536" >> /etc/subuid
    echo "SubUID range added for lxc-runtime."
else
    echo "SubUID range for lxc-runtime already exists."
fi

if ! grep -q "^lxc-runtime:" /etc/subgid; then
    echo "lxc-runtime:200000:65536" >> /etc/subgid
    echo "SubGID range added for lxc-runtime."
else
    echo "SubGID range for lxc-runtime already exists."
fi

# Configure lxc-usernet to allow lxc-runtime to create network interfaces
# This allows the lxc-runtime user to create a certain number of veth pairs
# for its unprivileged containers.
# The 'lxcbr0' is a common default bridge name; even if you disable the
# lxc-net service and use macvlan, this permission is still useful for
# the veth interface type. You can adjust the count (e.g., 10) as needed.
# This file might not exist by default, so create it if necessary.
LXC_USERNET_CONF="/etc/lxc/lxc-usernet"
if ! grep -q "^lxc-runtime veth" "$LXC_USERNET_CONF" && \
   ! grep -q "^lxc-runtime veth" "${LXC_USERNET_CONF}.d/"* 2>/dev/null; then
    mkdir -p "$(dirname "$LXC_USERNET_CONF")"
    echo "lxc-runtime veth lxcbr0 10" >> "$LXC_USERNET_CONF"
    echo "lxc-usernet permissions added for lxc-runtime."
else
    echo "lxc-usernet permissions for lxc-runtime likely already exist."
fi

# Ensure LXC default configuration directory exists if not already
mkdir -p /etc/lxc

# Optional: Set up a default configuration for unprivileged containers
# This could specify the lxc-runtime user's idmap.
# However, this is often better handled in profiles or per-container configs.
# If you want a system-wide default for *all* unprivileged containers not
# otherwise specified:
#
# mkdir -p /etc/lxc/
# tee /etc/lxc/default.conf <<EODEF
# lxc.include = /usr/share/lxc/config/common.conf
# lxc.idmap = u 0 200000 65536
# lxc.idmap = g 0 200000 65536
# # Add other unprivileged defaults if desired
# EODEF
# echo "LXC default.conf updated for unprivileged containers."

echo "Unprivileged LXC setup for lxc-runtime completed."

EOF

# --- NVIDIA container toolkit ---
# References:
# - https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html

if [[ "$WITH_NVIDIA" == "true" ]]; then
   tee config/hooks/normal/9152-nvidia-container-toolkit.hook.chroot <<'EOF'
#!/bin/bash

# Add NVIDIA repository and GPG key
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
   gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
   sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
   tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

# Uncomment below to enable experimental packages
#sed -i -e '/experimental/ s/^#//g' /etc/apt/sources.list.d/nvidia-container-toolkit.list

# Install NVIDIA container toolkit
apt-get update
apt-get install -y nvidia-container-toolkit

# Basic NVIDIA configuration
tee /etc/nvidia-container-runtime/config.toml <<'EOL'
disable-require = false
#swarm-resource = "DOCKER_RESOURCE_GPU"

[nvidia-container-cli]
#root = "/run/nvidia/driver"
#path = "/usr/bin/nvidia-container-cli"
environment = []
#debug = "/var/log/nvidia-container-toolkit.log"
#ldcache = "/etc/ld.so.cache"
load-kmods = true
no-cgroups = false
#user = "root:video"
ldconfig = "@/sbin/ldconfig.real"

[nvidia-container-runtime]
#debug = "/var/log/nvidia-container-runtime.log"
EOL
EOF

   chmod +777 config/hooks/normal/9152-nvidia-container-toolkit.hook.chroot

tee config/hooks/normal/9151-nvidia-setup.hook.chroot <<'EOF'
#!/bin/bash

# Install NVIDIA drivers from Debian repositories.
# Avoid adding CUDA repositories here because their signing/key rotation
# can break unattended image builds.
apt-get update
apt-get install -y nvidia-driver

# Install keylase NVENC patch
mkdir -p /opt/ygg
cd /tmp
git clone https://github.com/keylase/nvidia-patch.git
cd nvidia-patch
# Store patch for first boot application
cp ./patch.sh /opt/ygg/
cp ./patch-fbc.sh /opt/ygg/

# LXC GPU Access Configuration
mkdir -p /etc/lxc/lxc.conf.d
tee /etc/lxc/lxc.conf.d/nvidia.conf <<'EOL'
# GPU device access
lxc.cgroup2.devices.allow = c 195:* rwm
lxc.cgroup2.devices.allow = c 196:* rwm
lxc.cgroup2.devices.allow = c 236:* rwm
lxc.cgroup2.devices.allow = c 238:* rwm
lxc.cgroup2.devices.allow = c 239:* rwm

# Mount NVIDIA driver components
lxc.mount.entry = /dev/nvidia0 dev/nvidia0 none bind,optional,create=file
lxc.mount.entry = /dev/nvidiactl dev/nvidiactl none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-modeset dev/nvidia-modeset none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-uvm dev/nvidia-uvm none bind,optional,create=file
lxc.mount.entry = /dev/nvidia-uvm-tools dev/nvidia-uvm-tools none bind,optional,create=file
EOL

# Create first-boot NVIDIA service
tee /etc/systemd/system/nvidia-firstboot.service <<'EOL'
[Unit]
Description=First boot NVIDIA setup
After=network.target

[Service]
Type=oneshot
ExecStart=/opt/ygg/nvidia-firstboot.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOL

# Create first-boot script
tee /opt/ygg/nvidia-firstboot.sh <<'EOL'
#!/bin/bash

# Apply NVENC patch
cd /opt/ygg
./patch.sh || echo "Warning: NVENC patch application failed but continuing..."
./patch-fbc.sh || echo "Warning: FBC patch application failed but continuing..."

# Update NVIDIA container configuration
nvidia-ctk runtime configure --runtime=runc || echo "Warning: NVIDIA runtime configuration failed but continuing..."

# Remove self
systemctl disable nvidia-firstboot
exit 0
EOL
chmod +x /opt/ygg/nvidia-firstboot.sh

# Enable first-boot service
systemctl enable nvidia-firstboot

EOF

    chmod +777 config/hooks/normal/9151-nvidia-setup.hook.chroot

fi

# --- Intel Arc SR-IOV support ---
if [[ "$ENABLE_INTEL_ARC_SRIOV" == "true" ]]; then
tee config/hooks/normal/9190-install-intel-arc-sriov-dkms.hook.chroot <<EOF
#!/bin/bash
set -euo pipefail

tmpdir=\$(mktemp -d)
trap 'rm -rf "\$tmpdir"' EXIT

deb_url="https://github.com/strongtz/i915-sriov-dkms/releases/download/${INTEL_ARC_SRIOV_RELEASE}/i915-sriov-dkms_${INTEL_ARC_SRIOV_RELEASE}_amd64.deb"
deb_path="\$tmpdir/i915-sriov-dkms.deb"

curl -fsSL "\$deb_url" -o "\$deb_path"
dpkg -i "\$deb_path" || apt-get -f install -y
update-initramfs -u
EOF
chmod +777 config/hooks/normal/9190-install-intel-arc-sriov-dkms.hook.chroot

tee config/hooks/normal/9191-configure-intel-arc-sriov.hook.chroot <<EOF
#!/bin/bash
set -euo pipefail

install -d -m 0755 /etc/default /usr/local/sbin /etc/systemd/system
cat > /etc/default/ygg-intel-arc-sriov <<'EOCFG'
ENABLE_INTEL_ARC_SRIOV=true
INTEL_ARC_SRIOV_PF_PCI="${INTEL_ARC_SRIOV_PF_PCI}"
INTEL_ARC_SRIOV_DEVICE_ID="${INTEL_ARC_SRIOV_DEVICE_ID}"
INTEL_ARC_SRIOV_VF_COUNT="${INTEL_ARC_SRIOV_VF_COUNT}"
INTEL_ARC_SRIOV_BIND_VFS="${INTEL_ARC_SRIOV_BIND_VFS}"
EOCFG

cat > /usr/local/sbin/ygg-intel-arc-sriov <<'EOSCRIPT'
#!/bin/bash
set -euo pipefail

CONFIG_FILE="/etc/default/ygg-intel-arc-sriov"
if [[ -f "\$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1091
    source "\$CONFIG_FILE"
fi

ENABLE_INTEL_ARC_SRIOV="\${ENABLE_INTEL_ARC_SRIOV:-false}"
INTEL_ARC_SRIOV_PF_PCI="\${INTEL_ARC_SRIOV_PF_PCI:-}"
INTEL_ARC_SRIOV_DEVICE_ID="\${INTEL_ARC_SRIOV_DEVICE_ID:-0x56a0}"
INTEL_ARC_SRIOV_VF_COUNT="\${INTEL_ARC_SRIOV_VF_COUNT:-7}"
INTEL_ARC_SRIOV_BIND_VFS="\${INTEL_ARC_SRIOV_BIND_VFS:-vfio-pci}"

if [[ "\$ENABLE_INTEL_ARC_SRIOV" != "true" ]]; then
    exit 0
fi

log() {
    printf '[ygg-intel-arc-sriov] %s\n' "\$*"
}

dump_pf_diagnostics() {
    local short_pf="\${1#0000:}"
    log "expected BIOS/platform prerequisites: Above 4G Decoding, Re-Size BAR, SR-IOV, and IOMMU"
    if command -v lspci >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ -n "\$line" ]] || continue
            log "\$line"
        done < <(lspci -s "\$short_pf" -vv 2>/dev/null | sed -n '/LnkSta:/p;/Physical Resizable BAR/p;/Single Root I\\/O Virtualization/p;/BAR 2:/p')
    fi
}

find_pf() {
    local dev class vendor device sriov_total
    for dev in /sys/bus/pci/devices/*; do
        [[ -e "\$dev/vendor" ]] || continue
        [[ -e "\$dev/device" ]] || continue
        [[ -e "\$dev/class" ]] || continue
        [[ -e "\$dev/sriov_totalvfs" ]] || continue
        vendor=\$(<"\$dev/vendor")
        device=\$(<"\$dev/device")
        class=\$(<"\$dev/class")
        sriov_total=\$(<"\$dev/sriov_totalvfs")
        [[ "\$vendor" == "0x8086" ]] || continue
        [[ "\$device" == "\$INTEL_ARC_SRIOV_DEVICE_ID" ]] || continue
        [[ "\$class" == "0x030000" || "\$class" == "0x038000" ]] || continue
        [[ "\$sriov_total" =~ ^[1-9][0-9]*$ ]] || continue
        basename "\$dev"
        return 0
    done
    return 1
}

bind_vfs_to_vfio() {
    local pf_dev="\$1"
    local vf symlink vf_pci
    modprobe vfio-pci
    for vf in "\$pf_dev"/virtfn*; do
        [[ -L "\$vf" ]] || continue
        vf_pci=\$(basename "\$(readlink -f "\$vf")")
        echo vfio-pci > "/sys/bus/pci/devices/\$vf_pci/driver_override"
        if [[ -L "/sys/bus/pci/devices/\$vf_pci/driver" ]]; then
            echo "\$vf_pci" > "/sys/bus/pci/devices/\$vf_pci/driver/unbind"
        fi
        echo "\$vf_pci" > /sys/bus/pci/drivers_probe
        log "bound VF \$vf_pci to vfio-pci"
    done
}

if ! [[ "\$INTEL_ARC_SRIOV_VF_COUNT" =~ ^[0-9]+$ ]]; then
    log "invalid VF count: \$INTEL_ARC_SRIOV_VF_COUNT"
    exit 1
fi

pf="\$INTEL_ARC_SRIOV_PF_PCI"
if [[ -n "\$pf" && ! -d "/sys/bus/pci/devices/\$pf" ]]; then
    log "configured PF \$pf not found; falling back to autodiscovery"
    pf=""
fi
if [[ -z "\$pf" ]]; then
    pf=\$(find_pf) || {
        log "no matching Intel SR-IOV PF found"
        exit 1
    }
fi

pf_dev="/sys/bus/pci/devices/\$pf"
log "using PF \$pf"

if [[ -e "\$pf_dev/sriov_numvfs" ]]; then
    current=\$(<"\$pf_dev/sriov_numvfs")
    if [[ "\$current" != "0" ]]; then
        echo 0 > "\$pf_dev/sriov_numvfs"
    fi
    echo "\$INTEL_ARC_SRIOV_VF_COUNT" > "\$pf_dev/sriov_numvfs"
else
    log "PF \$pf does not expose sriov_numvfs"
    dump_pf_diagnostics "\$pf"
    log "if Resizable BAR is active but no SR-IOV capability appears, this GPU/slot/platform path is still not exposing SR-IOV to Linux"
    exit 1
fi

if [[ "\$INTEL_ARC_SRIOV_BIND_VFS" == "vfio-pci" ]]; then
    bind_vfs_to_vfio "\$pf_dev"
fi
EOSCRIPT
chmod 0755 /usr/local/sbin/ygg-intel-arc-sriov

cat > /etc/systemd/system/ygg-intel-arc-sriov.service <<'EOUNIT'
[Unit]
Description=Configure Intel Arc SR-IOV VFs for virtualization
After=systemd-modules-load.service local-fs.target
Before=libvirtd.service lxc.service graphical.target multi-user.target

[Service]
Type=oneshot
EnvironmentFile=-/etc/default/ygg-intel-arc-sriov
ExecStart=/usr/local/sbin/ygg-intel-arc-sriov
TimeoutSec=2min
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOUNIT

if [[ "${INTEL_ARC_SRIOV_BIND_VFS}" == "vfio-pci" ]]; then
    install -d -m 0755 /etc/modules-load.d
    cat > /etc/modules-load.d/vfio.conf <<'EOFMOD'
vfio-pci
EOFMOD
fi

systemctl enable ygg-intel-arc-sriov.service
EOF
chmod +777 config/hooks/normal/9191-configure-intel-arc-sriov.hook.chroot
fi

# --- Secure Boot: sign DKMS modules with local MOK ---
tee config/hooks/normal/9198-sign-dkms-modules.hook.chroot <<'EOF'
#!/bin/bash
set -euo pipefail

KEY="/root/.secureboot/MOK.key"
CERT="/root/.secureboot/MOK.crt"
ENROLL_HELPER="/usr/local/sbin/ygg-enroll-mok"

if [[ ! -f "$KEY" || ! -f "$CERT" ]]; then
    echo "[ygg-mok] Signing material missing; skipping DKMS signing."
    exit 0
fi

find_sign_file() {
    local kernel_release="$1"
    local candidate

    candidate="/lib/modules/${kernel_release}/build/scripts/sign-file"
    if [[ -x "$candidate" ]]; then
        echo "$candidate"
        return 0
    fi

    candidate=$(find /usr/lib -type f -path '*/scripts/sign-file' 2>/dev/null | head -n1 || true)
    if [[ -n "$candidate" && -x "$candidate" ]]; then
        echo "$candidate"
        return 0
    fi

    return 1
}

signed_count=0
sign_module_file() {
    local sign_file="$1"
    local module="$2"
    local tmpdir tmp_ko target

    case "$module" in
        *.ko)
            "$sign_file" sha256 "$KEY" "$CERT" "$module"
            ;;
        *.ko.zst)
            tmpdir=$(mktemp -d)
            tmp_ko="${tmpdir}/module.ko"
            zstd -d -q -c "$module" > "$tmp_ko"
            "$sign_file" sha256 "$KEY" "$CERT" "$tmp_ko"
            target="${module%.zst}"
            install -m 0644 "$tmp_ko" "$target"
            rm -f "$module"
            rm -rf "$tmpdir"
            ;;
        *.ko.xz)
            tmpdir=$(mktemp -d)
            tmp_ko="${tmpdir}/module.ko"
            xz -d -c "$module" > "$tmp_ko"
            "$sign_file" sha256 "$KEY" "$CERT" "$tmp_ko"
            target="${module%.xz}"
            install -m 0644 "$tmp_ko" "$target"
            rm -f "$module"
            rm -rf "$tmpdir"
            ;;
        *)
            return 1
            ;;
    esac
}

while IFS= read -r module; do
    kernel_release=$(echo "$module" | cut -d/ -f4)
    if ! sign_file=$(find_sign_file "$kernel_release"); then
        echo "[ygg-mok] sign-file not found for ${kernel_release}; skipping ${module}"
        continue
    fi
    sign_module_file "$sign_file" "$module" || continue
    signed_count=$((signed_count + 1))
done < <(find /lib/modules -type f \( -path '*/updates/dkms/*.ko' -o -path '*/updates/dkms/*.ko.zst' -o -path '*/updates/dkms/*.ko.xz' \) 2>/dev/null | sort)

if [[ "$signed_count" -gt 0 ]]; then
    echo "[ygg-mok] Signed ${signed_count} DKMS modules."
    for kr in /lib/modules/*; do
        [[ -d "$kr" ]] || continue
        depmod -a "$(basename "$kr")" || true
    done
else
    echo "[ygg-mok] No DKMS modules found to sign."
fi

cat <<'EOL' > "$ENROLL_HELPER"
#!/bin/bash
set -euo pipefail

CERT="/root/ygg-local-mok.cer"
if [[ ! -f "$CERT" ]]; then
    echo "MOK certificate not found at $CERT"
    exit 1
fi

echo "Importing MOK cert: $CERT"
echo "Set a one-time enrollment password when prompted."
mokutil --import "$CERT"
echo "Reboot and complete enrollment in MokManager."
EOL
chmod 0755 "$ENROLL_HELPER"

rm -f /root/.secureboot/MOK.key /root/.secureboot/MOK.crt
rmdir /root/.secureboot 2>/dev/null || true
EOF
chmod +777 config/hooks/normal/9198-sign-dkms-modules.hook.chroot

# --- KDE installation ---
if [[ "$WITH_KDE" == "true" ]]; then
    tee config/hooks/normal/9200-kde.hook.chroot <<'EOF'
#!/bin/bash
set -euo pipefail
apt-get __KDE_UPDATE_OPTS__update
DEBIAN_FRONTEND=noninteractive apt-get -y -o APT::Install-Recommends=true install \
  task-kde-desktop \
  sddm \
  plasma-discover \
  konsole \
  systemsettings
EOF
    # Build-time only (this hook runs inside the build chroot): on the sid
    # snapshot base the Release files are past Valid-Until, so the update
    # needs the same relaxation as BUILD_APT_OPTIONS. LTS builds keep the
    # normal check.
    if [[ "$WITH_LTS" != "true" ]]; then
        sed -i 's|__KDE_UPDATE_OPTS__|-o Acquire::Check-Valid-Until=false |' config/hooks/normal/9200-kde.hook.chroot
    else
        sed -i 's|__KDE_UPDATE_OPTS__||' config/hooks/normal/9200-kde.hook.chroot
    fi

    chmod +777 config/hooks/normal/9200-kde.hook.chroot

# Ensure old browser hooks are removed if present from previous runs.
rm -f config/hooks/normal/9201-brave.hook.chroot config/hooks/normal/9201-chromium.hook.chroot

# Yggclient apps: latest yggterm release (github) + ynpm user apps.
echo 'IyEvYmluL2Jhc2gKc2V0IC1ldW8gcGlwZWZhaWwKCiMgTGF0ZXN0IHlnZ3Rlcm0gcmVsZWFzZSAoZ2l0aHViKSDigJQgc3lzdGVtIGJpbmFyaWVzIGluY2wuIHlucG0KY2QgL3RtcApERUJfVVJMPSIkKGN1cmwgLWZzU0wgaHR0cHM6Ly9hcGkuZ2l0aHViLmNvbS9yZXBvcy95Z2dkcmFzaWxocS95Z2d0ZXJtL3JlbGVhc2VzL2xhdGVzdCB8IGdyZXAgLW9FICciYnJvd3Nlcl9kb3dubG9hZF91cmwiOiAqIlteIl0qeWdndGVybV9bXiJdKl9hbWQ2NFsuXWRlYiInIHwgaGVhZCAtMSB8IGN1dCAtZCciJyAtZjQpIgpbIC1uICIkREVCX1VSTCIgXSB8fCB7IGVjaG8gIm5vIHlnZ3Rlcm0gYW1kNjQgZGViIGZvdW5kIGluIGxhdGVzdCByZWxlYXNlIjsgZXhpdCAxOyB9CmN1cmwgLWZzU0wgLW8gL3RtcC95Z2d0ZXJtLmRlYiAiJERFQl9VUkwiCmRwa2cgLWkgL3RtcC95Z2d0ZXJtLmRlYiB8fCBhcHQtZ2V0IC1mIGluc3RhbGwgLXkKCiMgRmxlZXQgYXB0IHByb3h5IChyZW5kZXJlZCBpbmNsdWRlKSBmb3IgdXNlci1zcGFjZSBmZXRjaGVzCmV4cG9ydCBodHRwc19wcm94eT0iJChhd2sgLUYnIicgJy9odHRwczo6UHJveHkve3ByaW50ICQyOyBleGl0fScgL2V0Yy9hcHQvYXB0LmNvbmYuZC8wMnByb3h5IDI+L2Rldi9udWxsIHx8IHRydWUpIgpleHBvcnQgaHR0cF9wcm94eT0iJChhd2sgLUYnIicgJy9odHRwOjpQcm94eS97cHJpbnQgJDI7IGV4aXR9JyAvZXRjL2FwdC9hcHQuY29uZi5kLzAycHJveHkgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCgojIHlucG0gYXBwcyBmb3IgdGhlIHByb3Zpc2lvbmVkIHVzZXIgKHBlci11c2VyIGluc3RhbGxzLCBub3Qgcm9vdCkKcnVudXNlciAtdSBwaSAtLSAvdXNyL2Jpbi95bnBtIGluc3RhbGwgQHlnZ2hxL3llZGl0IEB5Z2docS95Y2hyb21lIEB5Z2docS95bWFjcyBAeWdnaHEveWRlc2lnbgpybSAtZiAvdG1wL3lnZ3Rlcm0uZGViCg==' | base64 -d > config/hooks/normal/9202-yggclient-apps.hook.chroot
# The hook reads the fleet proxy from the installed apt conf. Anchor the match to
# uncommented directives: the shipped 02proxy carries commented examples, and an
# unanchored match exports a placeholder host that does not resolve in the chroot.
sed -i -e 's|/https::Proxy/|/^[[:space:]]*Acquire::https::Proxy/|' \
       -e 's|/http::Proxy/|/^[[:space:]]*Acquire::http::Proxy/|' \
       config/hooks/normal/9202-yggclient-apps.hook.chroot
# The user apps are optional: an app missing from the registry (or failing its
# own install) must not stop the image. ynpm's failures stay visible in the log.
sed -i -e 's|^\(runuser -u pi -- /usr/bin/ynpm install .*\)$|\1 \|\| echo "yggclient: some ynpm apps did not install; image continues (see the ynpm lines above)"|' \
       config/hooks/normal/9202-yggclient-apps.hook.chroot
chmod +755 config/hooks/normal/9202-yggclient-apps.hook.chroot

tee config/hooks/normal/9201-set-users.hook.chroot <<EOF
#!/bin/bash
set -euo pipefail

useradd -m -s /bin/bash pi
echo "pi:$PASSWD" | chpasswd
usermod -aG sudo pi
install -d -m 0750 /etc/sudoers.d
echo 'pi ALL=(ALL:ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-pi-nopasswd
chmod 0440 /etc/sudoers.d/90-pi-nopasswd

# Vim configuration
echo 'set nocp' > /home/pi/.vimrc

cat <<'EOL' >> /home/pi/.bashrc
alias ls='ls --color=auto'
alias ll='ls -alhF'
EOL

EOF

    chmod +777 config/hooks/normal/9201-set-users.hook.chroot

fi

# =============================================================================
# Build Execution
# =============================================================================
# Notes:
# - Final step to build the ISO
# - Check build logs in case of failure
# - ISO will be in current directory named yggdrasil.iso

echo "Starting Yggdrasil ISO build..."
echo "Configuration:"
echo "  - Xen support: $WITH_XEN"
echo "  - KVM support: $WITH_KVM"
echo "  - NVIDIA support: $WITH_NVIDIA"
echo "  - LTS kernel path: $WITH_LTS"
echo "  - KDE support: $WITH_KDE"

DEFAULT_APT_OPTIONS="${APT_OPTIONS:-"--yes -o Acquire::Retries=5"}"
APT_OPTIONS="${DEFAULT_APT_OPTIONS} -o DPkg::Pre-Install-Pkgs::=/opt/ygg/patch-zfs-dkms.sh"
export APT_OPTIONS
echo "Using APT options: $APT_OPTIONS"

env APT_OPTIONS="$APT_OPTIONS" lb build

prune_iso_builds

echo "Build complete. Check for ${IMAGE_NAME}-amd64.hybrid.iso in current directory."

# ---------------------------------------------------------------------------
# Certificate wire sentinel (ygg-cert-sentinel, baked 2026-09-11). Probes the
# TLS certificate each endpoint actually SERVES (not the file on disk) daily
# at 07:20 and fails the unit under CERT_SENTINEL_MIN_DAYS remaining, so a
# missed reload surfaces in `systemctl --failed` instead of at expiry.
#
# Site endpoints come from ygg.local.toml:
#   cert_sentinel_endpoints = "host[:port][:starttls] ..."   → YGG_CERT_SENTINEL_ENDPOINTS
# and are baked into /etc/ygg/cert-sentinel.env at image build time (they
# must not enter the GIT repo; the built image is site-specific anyway).
# Without the key the monitor ships installed but DISABLED — the sentinel
# script itself refuses to exit 0 with an empty endpoint list.
# ---------------------------------------------------------------------------
{
  echo '#!/bin/sh'
  echo 'set -e'
  echo 'mkdir -p /etc/ygg /usr/local/sbin'
  echo "cat > /usr/local/sbin/cert-sentinel.sh <<'SCRIPTBODYEOF'"
  cat scripts/assets/cert-sentinel.sh
  echo 'SCRIPTBODYEOF'
  echo 'chmod 0755 /usr/local/sbin/cert-sentinel.sh'
  echo "cat > /etc/systemd/system/ygg-cert-sentinel.service <<'UNITBODYEOF'"
  cat scripts/assets/ygg-cert-sentinel.service
  echo 'UNITBODYEOF'
  echo "cat > /etc/systemd/system/ygg-cert-sentinel.timer <<'TIMERBODYEOF'"
  cat scripts/assets/ygg-cert-sentinel.timer
  echo 'TIMERBODYEOF'
  echo 'if [ -n "'"${YGG_CERT_SENTINEL_ENDPOINTS:-}"'" ]; then'
  echo '  cat > /etc/ygg/cert-sentinel.env <<ENVEOF'
  echo 'CERT_SENTINEL_ENDPOINTS="'"${YGG_CERT_SENTINEL_ENDPOINTS:-}"'"'
  echo 'CERT_SENTINEL_MIN_DAYS='"${YGG_CERT_SENTINEL_MIN_DAYS:-10}"
  echo 'ENVEOF'
  echo '  chmod 0644 /etc/ygg/cert-sentinel.env'
  echo '  systemctl enable ygg-cert-sentinel.timer 2>/dev/null || true'
  echo '  echo "cert-sentinel: enabled with site endpoints"'
  echo 'else'
  echo '  echo "cert-sentinel: YGG_CERT_SENTINEL_ENDPOINTS not set in site config - installed DISABLED"'
  echo 'fi'
} > config/hooks/normal/9120-cert-sentinel.hook.chroot
chmod 0755 config/hooks/normal/9120-cert-sentinel.hook.chroot
