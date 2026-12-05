# Shipping images to the Ventoy stick

This page covers `scripts/ventoy-inject.sh`, the script that copies freshly built ISOs onto a
Ventoy USB stick, prunes old ones and sets which image the boot menu highlights. It is for anyone
who boots yggdrasil machines from a stick. After reading it you will know which images survive on
the stick, which one boots by default, and how to configure the script for your stick.

## Why the injector exists

The script was written in September 2026 after a real incident. A test machine rebooted, and
Ventoy highlighted an old release by default: a `ventoy.json` written during an earlier round of
builds had pinned the then-latest ISO and was never updated. On top of that, the freshest image
on the stick booted as `localhost`, because the build that produced it had no site settings to
supply the real hostname. The injector removes both problems. It is the one supported way to put
yggdrasil ISOs on the stick.

## What each run does

1. Mounts the stick, found by its filesystem label. If the stick is plugged into another machine
   (`target_host`), it does this over SSH.
2. Copies every timestamped `yggdrasil-*.hybrid.iso` from `iso_source_dir` that the stick does
   not have yet, together with its `.sha256` file. It refuses a copy that would leave less than
   `min_free_mb` free.
3. Applies the retention rule below, separately for the server and KDE profiles, and deletes the
   `.sha256` files of the ISOs it prunes.
4. Rewrites `ventoy/ventoy.json` on the stick, first backing up any previous copy to
   `ventoy.json.bak`. `VTOY_DEFAULT_IMAGE` pins the `default_rank`-th latest timestamped ISO as
   the boot menu default, and any extra `VTOY_*` entries from your local config are kept.
5. Unmounts the stick and prints a summary of what it copied, pruned and set as default.

`--dry-run` performs every read for real and only pretends to make changes. It needs the stick to
be mounted already.

## The retention rule, and why it looks at dates

On a day of development the build produces image after image. A simple "keep the newest N" rule
would count N against that flood and rotate the real previous working copies off the stick at
exactly the moment you might need them.

The rule is therefore based on build dates:

- Every ISO built today stays.
- The `keep_previous_count` (default 2) most recent ISOs built before today stay, however many
  builds today produces. These are the last known working copies, and today's builds cannot push
  them out.
- Everything older is deleted.

The build time comes from the file name (`yggdrasil-YYYYMMDDHHMM-*`), never from the file's
modification time, which copying rewrites. Files without a valid timestamp in their name are
never touched and never counted.

## Which image boots by default

Unless `VTOY_DEFAULT_IMAGE` pins an entry, Ventoy highlights whichever entry it last chose. The
injector pins the third-latest timestamped ISO (`default_rank = 3`). On a stick during a normal
development day, that skips the two builds from today and lands on the newest copy from a
previous day, which is the release you want highlighted when a machine reboots while you are not
watching.

## Configuring the injector

Like the build, the injector reads a gitignored local settings file:

- `ventoy.example.toml` is tracked and documents every key.
- `ventoy.local.toml` is your untracked copy, with the stick's host, mountpoint, the directory
  for ISOs on the stick, retention numbers and extra boot menu entries. The script refuses to run
  without it.
- `ygg.local.toml` is the same arrangement for the build, and it is where the hostname lives. An
  ISO from the stick that boots as `localhost` was built without a real `hostname` in
  `ygg.local.toml`.

The keys, with their defaults from `ventoy.example.toml`:

| Key | Default | Meaning |
| --- | --- | --- |
| `target_host` | `""` | SSH destination of the machine the stick is plugged into; empty means this machine |
| `usb_mount` | `"/mnt/ventoy"` | Mountpoint of the Ventoy data partition |
| `usb_label` | `"Ventoy"` | Filesystem label used to find the data partition |
| `usb_device` | `""` | Explicit device, instead of looking up the label |
| `skip_mount` | `false` | `true` when `usb_mount` is already mounted |
| `iso_source_dir` | `"."` | Where built ISOs are found; the build leaves them in the repository root |
| `iso_stick_dir` | `"/"` | Directory on the stick that holds the ISOs |
| `keep_previous_count` | `2` | Copies kept from before today |
| `default_rank` | `3` | The boot menu default is the Nth latest ISO |
| `min_free_mb` | `4096` | Refuse a copy that would leave less free space than this |
| `unmount_after` | `true` | Unmount when done, if this run did the mounting |
| `ventoy_<key>` | unset | Each becomes an extra `VTOY_<KEY>` entry in `ventoy.json` |

Two keys need care on a stick that is already in use:

- `iso_stick_dir`: a stick may keep its ISOs in a subdirectory, such as `/yggdrasil`.
  `VTOY_DEFAULT_IMAGE` must include that path, so never change the stick's layout without
  changing the config.
- `ventoy_<key>` lines: the injector rewrites `ventoy.json`, so read the stick's current
  `ventoy.json` before the first run and carry its live entries over (for example
  `ventoy_menu_timeout` or `ventoy_secondary_boot_menu`). Otherwise the rewrite silently changes
  how the stick boots.

## When the machine holding the stick booted from it

If the machine the stick is plugged into was itself booted from that stick, Ventoy holds the data
partition behind device-mapper, and a plain `mount /dev/sdXN` fails with `Can't open blockdev`.
Mount the device-mapper passthrough instead: read `dmsetup table`, create the missing
`/dev/mapper/<name>` node with `mknod` (the major and minor numbers are in the table), mount that,
and run the injector with `skip_mount = true`. A machine booted from disk mounts the partition
normally.

## The usual loop

```bash
sudo ./mkconfig.sh --profile both     # builds both profiles and runs the smoke tests
./scripts/ventoy-inject.sh --dry-run
./scripts/ventoy-inject.sh
```

`scripts/prune-isos.sh` separately keeps the ISOs in the repository root tidy. The injector owns
the stick. They are separate policies for separate places, and neither reads the other.

## See also

- [How the image build works](build-system.md)
- [Backing up data to the recovery stick](data-snapshot-export.md), which uses the same stick
