# Changelog

This file tracks user-visible changes in `yggdrasil`.

## Unreleased

- the graphical image builder (`yggdrasil-maker`) and its demo are removed.
  Images are built and deployed from the command line; the repository no
  longer ships any UI, so its design notes are gone with it.

- scripts/zfs-kernel-pin-check.sh reports whether the sid kernel pin can be
  retired: it compares sid's kernel series with the Linux-Maximum that sid's
  zfs-dkms supports (OpenZFS META). Every build prints the verdict. A
  REMOVABLE verdict means the pin and the snapshot base can be retired.

- builds no longer fail on the kernel/ZFS mismatch in current sid: its
  zfs-dkms 2.4.4 declares Linux-Maximum 7.2 and cannot configure against
  the 7.3 kernel sid now ships ("None of the expected iops->create()
  interfaces were detected"). scripts/mkconfig-core.sh builds the chroot from
  one fixed snapshot of sid (20261107T000000Z, where 7.2.15 is still the sid
  kernel), keeps the image on the live mirror, and pins the installed kernel
  to the 7.2.x series while blocking 7.3, so later upgrades cannot pull in a
  kernel ZFS cannot build against. Remove it once zfs-dkms in sid supports
  the kernel series sid ships.
- the KDE and yggclient profiles build end to end again: the base installs
  ca-certificates so the Helium HTTPS source verifies; the build-time expiry
  relaxation reaches the KDE hook's apt update and lb's apt options (the
  installed image keeps normal expiry checking); the yggclient hook reads the
  fleet proxy from uncommented apt directives only; the cert-sentinel hook
  no longer trips set -u when no endpoints are configured (it ships
  disabled); optional yggclient apps that the registry cannot serve are
  logged and skipped instead of failing the image.

- fixed the "localhost.localdomain" sudo-alert mail storm (root-caused
  2026-09-28): live-build 2025 leaves the image with an EMPTY /etc/hosts no
  matter what chroot hooks write (its chroot_hosts step runs after the
  hooks and again at binary prep; measured zero bytes in the built
  squashfs), so any host where sudo cannot resolve its hostname mailed one
  "*** SECURITY information for localhost.localdomain ***" alert per sudo
  call — hundreds of root mails a day on container-driving hosts. The
  image now bakes /etc/hostname from the `hostname` site value and ships
  ygg-hosts-ensure.service, a boot-time guard that re-asserts a
  127.0.1.1 entry for the running hostname on live AND installed systems.
  The ISO rootfs smoke check now verifies the guard ships.

- ventoy injection system: scripts/ventoy-inject.sh ships freshly built
  ISOs to the boot stick with a date-aware retention rule (the two
  last-working copies always come from a date before today, so a day of
  dev builds can never rotate the real fallback ISOs off the stick) and
  pins the Ventoy boot-menu default to the third-latest ISO. Run by
  ventoy.local.toml (gitignored), example tracked as
  ventoy.example.toml, spec in docs/ventoy-injection.md
- new persistent /var feature (SmartOS style): with
  var_persist_enable in the site toml the image emits a sysinit-stage
  service that mounts the site dataset (default zroot/var) over /var
  before journald. First boot populates the dataset from the live
  /var; every boot realigns /var/lib/dpkg with the running image so
  the package database always matches the ISO. Hand edited configs,
  custom scripts and the journal now survive reboots on a live system
- document the whole story in docs/persistent-var.md, and recompose
  the existing docs pages in the same voice without em dashes

- harden the server profile against the zfs 2.4.x block-clone txg wedge:
  ship a modprobe.d config with `zfs_bclone_enabled=0` so
  copy_file_range/reflink copies fall back to plain copies instead of
  being able to stall the whole pool; large image copies should use dd
- new ygg-txg-watchdog service+timer (1 min): logs a kern.crit entry
  and drops /run/ygg-txg-stuck when a pool stops committing txgs while
  txgs sit pending - the early-warning sign that preceded full hosts
  freezing under D-state load
- add apfs-dkms and qemu-utils to the server package list so hosts that
  mount apfs images or serve qcow devices keep that ability across
  reboots without hand-installing
- fix the kde profile: track the upstream helium-browser to helium-bin
  rename and stop pointing signed-by at an /etc/apt/keyrings/ path that
  live-build never creates (the key file lands in trusted.gpg.d); site
  tomls should set apt_proxy_bypass_host for hosts whose apt cache
  cannot pass through the helium https repo

- rebuild `yggdrasil-maker` as a libyggterm app: a CLI that takes over the
  yggterm viewport by declaring a web surface on its own PTY and serving its UI
  from loopback, and that degrades to printing its URL in a plain terminal
- `yggdrasil-maker` home view lists what the checkout really contains — profiles
  parsed from `mkconfig.sh`'s own usage block, every `ygg*.toml` and its knobs,
  package lists, hooks, built ISOs, and whether live-build is installed
- `yggdrasil-maker` plan view renders exactly what a build would run without
  running it, with each stage's real cost, the config delta against
  `ygg.example.toml`, and the environment resolved by really executing
  `scripts/toml-to-env.sh`
- `yggdrasil-maker` run view executes the config stage for real and streams its
  log with a true running/failed/done state and the real exit code
- remove the Rust/Dioxus desktop app and its release, packaging, container and
  installer machinery: it built only against a sibling checkout of the yggterm
  repo by relative path, so it could not be built from a clone of this
  repository at all
- remove the shell config wizard (`mkconfig-tui.sh` and its legacy shim), which
  duplicated `mkconfig.sh`'s flag surface in a second place that could drift
- rewrite the README front door and the `DESIGN.md` project overlay around the
  new app, and drop the absolute local paths the old README had leaked into a
  public repository
