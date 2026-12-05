# How the image build works, and the mistakes it guards against

This page explains what the yggdrasil build produces, how to run it, how its scripts fit
together, and the rules for changing them. It is for anyone building an image for the first time
and for anyone about to edit `scripts/mkconfig-core.sh` or `scripts/build-profile.sh`. Each rule
below exists because breaking it once cost a full build, which takes around 40 minutes, so read
the reasons before deciding a rule does not apply to you. The notes date from September 2026.

## What the build produces

yggdrasil builds a live ISO that turns a bare machine into a working server: a ZFS root, LXC
containers, your services and a way to recover. If the machine dies, the boot stick can rebuild
it, because everything the running machine needs to know is either in this repository or in your
private settings file.

Three ideas shape the design:

- **Recovery comes first.** Machines boot through ZFSBootMenu, and the boot image can optionally
  include wifi and SSH. If a new kernel fails, you can pick an older kernel or boot environment from
  the menu, if one is still on the pool, and repair the machine from another room.
- **Your values stay private; the machinery is public.** One file, `ygg.local.toml`, holds your
  proxy, keys, pools and network settings. It is gitignored. The repository holds only the
  machinery and never your values.
- **An automated agent can run it end to end.** Anything with shell access, including an AI
  coding agent, can build, test and ship the ISO. The instructions it needs are in
  [`.agents/skills/yggdrasil-iso/`](../.agents/skills/yggdrasil-iso/SKILL.md).

## Building and shipping an image

The build runs on a Debian machine, as root, because it creates a full system in a chroot and
apt inside that chroot needs root. Start from the example settings and fill in your site values:

```bash
git clone https://github.com/yggdrasilhq/yggdrasil && cd yggdrasil
cp ygg.example.toml ygg.local.toml        # fill in your site values
sudo ./mkconfig.sh --profile both         # builds the server and KDE images
./tests/smoke/run.sh                      # checks the result before you use it
```

`mkconfig.sh` runs the smoke tests itself after a build, so the last line is for checking an
existing build again. Its options are:

| Option | Meaning |
| --- | --- |
| `--profile server\|kde\|both` | Which image to build. The default is `both`. |
| `--config PATH` | Settings file, either `.toml` or an env file of `YGG_*` variables. The default is `./ygg.local.toml`. |
| `--skip-smoke` | Skip the post-build smoke tests. Not recommended. |
| `--dry-run` | Print what would run without building. |

Finished ISOs land in the repository root with a timestamp in their name. To put them on a
Ventoy USB stick, describe the stick once and run the injector:

```bash
cp ventoy.example.toml ventoy.local.toml  # where the stick is mounted
./scripts/ventoy-inject.sh
```

The injector keeps the stick's last working copies under a date-aware rule, so a day of fresh
development builds can never rotate them off, and it makes the third-latest ISO the boot menu
default. [Shipping images to the Ventoy stick](ventoy-injection.md) explains both rules.

## How the build scripts are layered

Three scripts share the work, and knowing which one owns what tells you where a change belongs.

- `mkconfig.sh` is the front door. It parses the profile and arguments, renders nothing itself,
  and delegates.
- `scripts/mkconfig-core.sh` is both the generator and the builder. It renders the entire
  `config/` tree (hooks, package lists, includes and live-build arguments) from blocks of text
  embedded in the script plus your site values, then drives live-build.
- `scripts/build-profile.sh` assembles the core invocation for each profile and owns the
  **export allowlist**: the explicit list of `YGG_*` variables passed through to the generator.
  Anything else in the environment is invisible to the render.

Each key in `ygg.local.toml` becomes an environment variable named `YGG_` plus the key in
capitals, so `var_persist_enable` becomes `YGG_VAR_PERSIST_ENABLE`.

## Rules for changing the build

1. **Never fix behaviour by editing `config/`.** The render wipes and regenerates hooks, package
   lists and includes on every run. A file you add under `config/` silently disappears at the
   next render, and the build then runs without your fix with no warning. Emit the file from
   `mkconfig-core.sh` instead. The `1030-` hook and the locales line in `ygg.list.chroot` show the
   pattern.

2. **A new site setting needs three pieces.** It needs the code that uses it in
   `mkconfig-core.sh` (usually an emitted block that expands `${YGG_X:-}`), the key in your
   private `ygg.local.toml`, and the variable in the allowlist in `build-profile.sh`. Forget the
   third and the setting renders empty, with no error anywhere.

3. **Heredoc terminators collide.** The core script writes hook files with heredocs. An inner
   `<<EOF` and `EOF` pair inside that body ends the outer heredoc early, and the remaining lines
   then run on the build machine with its permissions. Use unique terminators such as `YGGPOOL`
   or `YGGEOF`, and prefer emitting content as files under `config/includes.chroot/...` over
   changing the build machine with commands like `tee /etc/...`.

4. **Builds must run as root, and leave root-owned files behind.** `sudo ./mkconfig.sh` is
   required because the apt phase inside the chroot needs it. It leaves `config/`, `.build/`,
   `cache/`, `artifacts/` and `chroot/` owned by root, so give them back to your build user after
   a build, or the next build run as that user fails on permission errors:

   ```bash
   sudo chown -R builder:builder config .build cache artifacts chroot
   ```

5. **Never run `pkill -f mkconfig` from a shell whose own command line contains that string.**
   That includes the `nohup` line of the restart you are about to run, which would kill itself.
   Find the process ID with `ps` and kill it by ID.

6. **A debootstrap `tar failed` right after an interrupted build means a corrupted bootstrap
   cache**, not a pool problem. Clear `cache/debootstrap*` and `cache/packages.bootstrap*` and run
   the build again.

7. **Smoke tests should check what the image contains, not what the boot line promises.** Boot
   parameters can promise things the image does not have. The `locales=en_US.UTF-8` parameter is
   the example: live-build 2025 removed its built-in locale handling, the parameter stayed, and no
   image ever contained the locale. When you add a boot parameter that promises something, add a
   post-build check that the promised thing exists.

## Routing apt through a caching proxy

A full build downloads many packages, and a local caching proxy such as apt-cacher-ng makes
repeat builds much faster. Set `apt_http_proxy` and `apt_https_proxy` in `ygg.local.toml`. The
value flows through `YGG_APT_HTTP_PROXY` into an active `/etc/apt/apt.conf.d/02proxy` include in
the image and into `--apt-http-proxy` for the build's own downloads. When the keys are unset, the
stock commented template ships instead. The same include also serves apt on the booted system,
so pointing it at your network's proxy makes runtime apt cache-friendly too.

## Importing extra pools at boot

Machines often have pools beyond `zroot`, and services that live on them need those pools
mounted before they start. Set `extra_pools = "poolname ..."` in `ygg.local.toml`, and the image
gets `/etc/default/ygg-import-zpool`. The `ygg-import-zpool-at-boot` service reads it and imports
each pool after `zroot`, on a best-effort basis: a missing disk never fails the boot. Datasets
whose mountpoint lies under `/zroot/data/...` come up with it, which is what services bound to
those paths need. `ygg-lxc-autostart` already declares `Requires=` and `After=` on this service,
so containers wait for the pools.

## How kernel parameters reach a ZFSBootMenu system

The ISO installs both rEFInd (with a `refind_linux.conf`) and ZFSBootMenu. On machines where the
boot actually goes rEFInd, then ZFSBootMenu, then the kernel, `refind_linux.conf` is dead
configuration: its kernel command lines never reach the kernel. This catches people out, because
none of the usual places show where the real command line comes from.

ZFSBootMenu builds the command line itself, from these sources:

- The ZFS user property `org.zfsbootmenu:commandline`, set on the pool root, on the boot
  environment, or both, and inherited by every snapshot. It can be set per dataset and per
  snapshot. This property overrides the command line embedded from the `Kernel: CommandLine`
  setting in ZFSBootMenu's `config.yaml`.
- That embedded command line, which travels compressed inside the initramfs of the generated
  ZFSBootMenu EFI file.
- `/etc/kernel/cmdline` in the boot environment's root filesystem, which ZFSBootMenu honours when
  it is not empty.

As a result:

- The live `/proc/cmdline` will not match any `refind_linux.conf` entry.
- `grep -r "your-option" /etc /boot` finds nothing, and neither do `strings` or grep on the EFI
  binary, because the command line is either in a ZFS property or compressed inside it.
- Editing `refind_linux.conf` or the defaults in `refind.conf` cannot change kernel parameters.
  rEFInd selection tweaks are harmless here, but irrelevant.

To find or change a parameter, check the property first, before grepping any files. Sweep the
pool recursively, because a value left on old snapshots comes back:

```bash
zfs get -H -o name,value,source org.zfsbootmenu:commandline -r POOL
zfs get all -r POOL | grep param
sudo zfs set org.zfsbootmenu:commandline="quiet loglevel=4" POOL BE...
```

In one real incident, an unwanted parameter survived four reboots and a ZFSBootMenu regeneration
because it sat in this property on the pool root, the boot environment and about 50 hourly
snapshots. One recursive `zfs set` cleared all 51 datasets.

If the parameter comes from the embedded command line instead, find the generation source (the
ZFSBootMenu config and the dracut configuration used when the EFI is generated), remove the
parameter there, and regenerate the EFI. Then prove it before you reboot: unpack the new EFI,
extract its initramfs and grep for the parameter. ZFSBootMenu EFIs also regenerate on their own
when the kernel or dracut changes, so check the embedded command line again after any kernel
update, or an old parameter can come back from a stale configuration.

These are exactly the kind of boot-time promises the smoke tests should verify against the built
image (rule 7 above).

## See also

- [Shipping images to the Ventoy stick](ventoy-injection.md)
- [A /var that survives the reboot](persistent-var.md)
- [The ZFS block-clone hang](zfs-block-clone-wedge.md)
- [CHANGELOG.md](../CHANGELOG.md) for the current kernel pin and recent changes
