# yggdrasil

A tool that builds a bootable Debian image for a home server, from one settings file.

A home server usually becomes a pile of hand-made changes that nobody can rebuild after
a failed disk or a bad update. yggdrasil takes a different approach. The operating system
is a live image that runs from memory and starts fresh on every boot, while everything
worth keeping lives on ZFS storage pools on the disks. Your services run in LXC containers
on those pools. Because the image is built from this repository plus one private settings
file, rebuilding the server means building the image again and booting it.

On machines that boot through ZFSBootMenu, a kernel that fails to boot can be worked
around by picking an older kernel or boot environment from its menu, if one is still on
the pool. The recovery menu can optionally include wifi and SSH, so you can repair the
machine from another room. Your
site-specific values (network, keys, pools, proxy) live in `ygg.local.toml`, which is never
committed. The repository holds only the machinery.

## Try it

Images are built from the command line on a Debian machine, as root, because the build
creates a full system in a chroot.

```bash
git clone https://github.com/yggdrasilhq/yggdrasil && cd yggdrasil
cp ygg.example.toml ygg.local.toml        # fill in your site values
sudo ./mkconfig.sh --profile both         # builds the server and KDE desktop images
./tests/smoke/run.sh                      # checks the result before you use it
```

To copy the images onto a [Ventoy](https://www.ventoy.net) USB stick:

```bash
cp ventoy.example.toml ventoy.local.toml  # where the stick is mounted
./scripts/ventoy-inject.sh
```

The script keeps older images on the stick alongside new ones and makes the third-latest
image the default boot entry (the rank is configurable), so a fresh build is not the first
thing the machine boots.

## What works and what does not yet

- Two image profiles: `server` (headless) and `kde` (with a desktop).
- ZFS pools, LXC containers, optional NVIDIA drivers and Intel Arc GPU sharing.
- An optional `/var` that survives reboots, stored on the pool.
- The build follows Debian unstable. Its kernel can move ahead of what ZFS supports, so
  the build currently pins a kernel series. See [CHANGELOG.md](CHANGELOG.md).
- A full build takes a long time and needs root. Expect to read the build notes before
  changing the build scripts.

## More

- [docs/build-system.md](docs/build-system.md): how the build works and the mistakes it guards against
- [docs/ventoy-injection.md](docs/ventoy-injection.md): how images are kept on the boot stick
- [docs/persistent-var.md](docs/persistent-var.md): why and how `/var` persists
- [zbm/](zbm/): the ZFSBootMenu recovery image
- [yggdrasilhq.github.io/yggdrasil](https://yggdrasilhq.github.io/yggdrasil/): the project site
- [CHANGELOG.md](CHANGELOG.md), [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md)

## Licence

GPL-3.0. See [LICENSE](LICENSE).
