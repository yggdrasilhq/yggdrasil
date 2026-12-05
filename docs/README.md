# yggdrasil documentation

These pages explain how the yggdrasil image is built, how it is carried to machines on a USB stick,
and how the features that protect a running machine work. The [project README](../README.md) is
the short introduction and the place to start if you have not built an image yet.

## Using it

- [Shipping images to the Ventoy stick](ventoy-injection.md): how the injector copies ISOs to the
  stick, which ones it keeps, which one boots by default, and every setting. For anyone booting
  machines from a stick.
- [A /var that survives the reboot](persistent-var.md): why a live system loses logs and small
  fixes, and how to keep them on the pool. For anyone running on a ZFS pool.
- [Backing up data to the recovery stick](data-snapshot-export.md): exporting datasets as stream
  files that travel with the ISO, and restoring them. For anyone who wants to rebuild a machine
  from the stick alone.
- [Sharing an Intel Arc GPU with virtual machines](intel-arc-sriov-live-host.md): the optional
  SR-IOV build path and how to check it after boot. For people experimenting with GPU
  virtualization.
- [The ZFS block-clone hang](zfs-block-clone-wedge.md): a ZFS 2.4.x failure, what the image does
  to prevent and detect it, and what to do when it happens.

## How it works

- [How the image build works](build-system.md): what the build produces, how to run it, how the
  scripts are layered, and how kernel parameters reach a ZFSBootMenu machine.
- [The ZFSBootMenu recovery image](../zbm/README.md).

## Working on it

- [Rules for changing the build](build-system.md#rules-for-changing-the-build): read before
  editing `scripts/mkconfig-core.sh` or `scripts/build-profile.sh`.
- [CONTRIBUTING.md](../CONTRIBUTING.md) and [CHANGELOG.md](../CHANGELOG.md).

## Project notes

- `index.html` and `site/` in this folder are the source of the project website, not
  documentation pages.
