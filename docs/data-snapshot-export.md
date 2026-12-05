# Backing up data to the recovery stick

This page describes the second of yggdrasil's two backup legs: exporting your most important
datasets as ZFS stream files so they can travel on the same USB stick that carries the bootable
ISO. It is for anyone who wants to be able to rebuild a machine and its data from the stick alone.
After reading it you can configure the export, know where the files end up, and restore from them.

## The two backup legs

Backups on a yggdrasil machine come in two legs, because each covers a loss the other cannot:

1. **Live replication.** Every day, the irreplaceable datasets are replicated incrementally to a
   second pool on the same machine. This is the `jewel-backup` feature, configured with the
   `jewel_backup_*` keys in `ygg.local.toml` (it runs at 04:30 UTC by default). It is fast and
   automatic, and useless if the machine itself is lost.
2. **The stick.** `scripts/data-snapshot-export.sh` exports each protected dataset's newest
   backup snapshot as a standalone ZFS stream file into a spool directory, so the data can leave
   the machine entirely. The Ventoy recovery stick carries both the bootable ISO and the spool:
   you rebuild the machine from the ISO, then restore the data with `zfs recv`. No network, no
   second pool and no cloud service are needed.

## Why stream files and not a mirrored pool

A stream file is just a file. It survives on any filesystem, copies with `rsync`, and restores on
any ZFS machine of the same or a newer feature level. The stick stays readable even when the pool
layout the data came from no longer exists.

## Configuring the export

The repository ships the script. The configuration file and the timer that runs it are part of
your site setup and are never committed. The script reads `/etc/yggdrasil/data-export.conf`:

```sh
SOURCE_DATASETS="pool/data/one pool/data/two ..."   # the datasets worth a stick
SPOOL=/path/to/spool                                # stream files land here
KEEP_EXPORTS=3                                      # streams per chain: one full plus incrementals
STICK_DIR=/media/you/stick                          # optional; the spool is mirrored here when the stick is mounted
```

`SOURCE_DATASETS` and `SPOOL` are required. `KEEP_EXPORTS` defaults to 3. An optional `MARKER`
names the file that identifies the stick (default `.yggdrasil-stick`).

## What a run does

For each dataset, the script finds its newest `@jewel-` snapshot, the ones made by the live
replication. A dataset with no such snapshot is skipped with a note to run the daily backup
first.

The streams for a dataset form a chain: one full stream, then incremental streams that each build
on the one before. Every stream lands in `SPOOL/<name>/` with a name that says which kind it is,
`<name>-<timestamp>-full-<snapshot>.zfs` or `<name>-<timestamp>-incr-<snapshot>.zfs`. A run adds an
incremental while the current chain is shorter than `KEEP_EXPORTS`. Once the chain is full, or
when no full stream or state file exists, the run writes a new full stream instead, and only after
it has succeeded deletes the older chain. The spool therefore always holds exactly one complete
chain that restores onto an empty pool. A send that fails removes its partial file.

The script then writes `MANIFEST.txt` in the spool, listing what exists with sizes, so whoever is
holding the stick in an emergency knows what is there without reading the script. If `STICK_DIR`
is set and contains the marker file, the spool is mirrored onto the stick under
`STICK_DIR/graphs/`. Otherwise the files wait in the spool until next time.

Only one export runs at a time, because two concurrent runs would interleave their output into
the same stream file and produce a corrupt backup. A second run started meanwhile exits without exporting anything.
The script logs to `/var/log/data-snapshot-export.log`.

## When it should run

Run the export from a systemd timer shortly after the daily replication, for example with
`OnCalendar=*-*-* 05:30:00 UTC`, so that each export carries that day's backup snapshot. When
the stick is plugged in, the spool mirrors onto it automatically; otherwise the spool waits.

## Restoring from the stick

Boot the recovery image, then receive the full stream for a dataset followed by each incremental
stream, in file name order (the timestamp in the name sorts them, and the full stream comes first):

```sh
cd /path/to/stick/graphs/<name>
for f in $(ls <name>-*.zfs); do zfs recv -F pool/data/<name> < "$f"; done
```

`MANIFEST.txt` lists what each dataset directory holds. Spools written before chain rotation was
added contain stream files without the `full` or `incr` marker; the first run of the current script
starts a fresh chain and removes them.

## See also

- [Shipping images to the Ventoy stick](ventoy-injection.md), for the ISO half of the stick
- [A /var that survives the reboot](persistent-var.md), which is not a backup
