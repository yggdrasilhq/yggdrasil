# The ZFS block-clone hang: symptoms, mitigation and watchdog

This page describes a failure in ZFS 2.4.x where block cloning can leave a pool unable to finish
writing, what the yggdrasil image does to prevent and detect it, and what to do if it happens
anyway. It is for anyone running yggdrasil on ZFS 2.4.x. After reading it you will recognise the
hang, know why big copies should use `dd`, and have a checklist for when the watchdog raises the
alarm.

## What goes wrong

ZFS writes data in batches called transaction groups (txgs). Each one moves through stages until
it is committed to disk. On ZFS 2.4.x, block cloning can leave a transaction group stuck after it
has been quiesced, so that it never syncs. Block cloning is what `copy_file_range(2)`,
`cp --reflink`, and some tools' automatic fast-copy paths use. In

```
/proc/spl/kstat/zfs/<pool>/txgs
```

the stuck group reaches state `Q` and never reaches `C`. From then on, every write to the pool
stalls in uninterruptible sleep (state `D`), and the machine degrades:

- The load average climbs, because processes in state `D` count towards it. Eventually SSH stops
  accepting logins while the machine still answers ping.
- Reads slow over a few minutes to well under 1 MB/s, because the cache cannot evict dirty data
  that cannot be synced.
- `zpool sync <pool>` hangs and cannot be killed. Killing the processes that were writing does
  not release the stuck group.
- The only recovery seen so far is a reboot, and it has to be `reboot -f`, because a clean
  `reboot` hangs while unmounting. After the reboot the pool imports cleanly with no data errors.

This was reproduced twice on ZFS 2.4.2 with copies of disk images several gigabytes in size. The
copy itself completed, but later small writes into the cloned file sat in the stuck group. The
trigger is the block-clone path, and on an affected pool a plain `cp` uses `copy_file_range`,
which clones. There is no safe "plain cp" on such a pool.

## What the image does about it

The image ships two defences.

**Block cloning is turned off in the ZFS module**, in `/etc/modprobe.d/zfs-bclone.conf`:

```
options zfs zfs_bclone_enabled=0
```

With that set, `copy_file_range` falls back to an ordinary copy. Large image copies should still
use `dd`, which behaves predictably and has no hidden fast paths:

```bash
dd if=src of=dst bs=4M status=none
```

If a future ZFS release fixes the problem, remove the override and test with a large `cp` before
trusting it.

**A watchdog watches for the hang.** `ygg-txg-watchdog.service` and its timer run every minute
and track the highest committed transaction group on each pool. If that number stops moving for
15 minutes while a pending group (in state `Q` or `S`) exists, the watchdog logs one `kern.crit`
line, which you can read with `journalctl -t ygg-txg-watchdog`, and creates `/run/ygg-txg-stuck`.
An idle pool has no pending groups, so it never raises the alarm. The watchdog only detects the
problem; deciding how to respond is up to you.

## What to do when the watchdog fires

1. Confirm the hang with `tail /proc/spl/kstat/zfs/*/txgs`. A group sitting in `Q` while the
   committed counter stays frozen is the signature.
2. Stop new writes to the affected pool. Killing the existing writers has not released the stuck
   group in the past.
3. Plan a reboot with `reboot -f` from the console, since SSH may already be unusable. Writes
   still buffered inside virtual machine guests are lost, but qcow metadata survives.
4. After the reboot, check `zpool status` for errors, and leave `zfs_bclone_enabled=0` in place.

## What is not in the repository

The watchdog and the module setting ship in the ISO. The habit of copying images with `dd` is an
operating practice, so record it in your own operations notes; nothing in the code enforces it.

## See also

- [A /var that survives the reboot](persistent-var.md), which keeps the watchdog's journal entries
  across the forced reboot
- [How the image build works](build-system.md)
