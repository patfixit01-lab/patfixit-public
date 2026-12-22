# Backup and restore

## What a backup contains

`sudo ./patfixit.sh backup` writes `backups/patfixit_<date>_<time>.tar.gz` with the `data/`, `config/` and `secrets/` folders. Before the archive is made, running databases (Postgres, Immich's and Guacamole's Postgres, MariaDB, MongoDB) are dumped to `data/<app>/dumps/`, so each backup also holds a dump.

Next to every archive PatFixIt writes (mode `600`):

- `<backup>.sha256`: the checksum of the archive.
- `<backup>.manifest`: PatFixIt version, host, size, checksum, apps, database dumps and container images.

A new backup is checked before older ones are deleted. Retention keeps the last `KEEP_BACKUPS` backups (default 7, never fewer than 1).

## Nightly backups

Menu → Backup & Recovery → *Set up nightly backups* installs `/usr/local/bin/patfixit-backup` and a cron entry (`/etc/cron.d/patfixit`) for 02:00. The nightly script makes the same dumps, checksum and manifest. `diagnose` reports whether it is scheduled and how old the newest backup is.

## Copy backups to a second location

Set `BACKUP_COPY_DIR` in `~/patfixit/config/patfixit.env` to an absolute path, for example a mounted NAS share:

```bash
BACKUP_COPY_DIR=/mnt/nas/patfixit
```

After every backup (manual and nightly) PatFixIt copies the archive, its `.sha256` and its `.manifest` there and compares the copy's checksum with the original. Rules:

- An existing file is never overwritten; the copy fails instead.
- A missing, unwritable or full destination fails the run with a non-zero exit code. The local backup is kept.
- If the destination is not a mount point you get a warning: an unmounted share would otherwise fill the local disk.
- PatFixIt never deletes anything in `BACKUP_COPY_DIR`; prune it yourself.
- The nightly script is generated. Since 19.8.0 PatFixIt rewrites it the next time it runs whenever its settings changed (`KEEP_BACKUPS`, `BACKUP_COPY_DIR`, `NOTIFY_URL`, `NOTIFY_TOKEN`), so there's no need to set it up again. It is `chmod 700` because it can hold `NOTIFY_TOKEN`.
- With `NOTIFY_URL` set, a failed nightly backup or a failed copy sends an alert; successful nights stay quiet.

Check the copy the same way as a local backup: `sudo ./patfixit.sh verify-backup /mnt/nas/patfixit/patfixit_<date>.tar.gz --full`.

Before writing, `backup` also checks that `~/patfixit/backups` has room for the data and stops with a message if not.

## Check a backup

```bash
sudo ./patfixit.sh verify-backup                 # newest backup: checksum, archive contents, every database dump
sudo ./patfixit.sh verify-backup FILE            # a specific one
sudo ./patfixit.sh verify-backup --full          # also test-restores it into a scratch folder next to the backups
```

`--full` needs roughly three times the archive size free, and removes the scratch folder afterwards. A backup made before 19.4.0 has no checksum file; it is still accepted, with a notice. A checksum mismatch means the archive changed after it was made. Don't restore it.

Copied a backup to another machine? Check it there with `sha256sum -c <backup>.sha256`.

## Restore

```bash
sudo ./patfixit.sh restore patfixit_2026-01-01_020000.tar.gz
```

1. The archive is verified first. A mismatching archive is refused and nothing changes.
2. Apps are stopped.
3. Your current `data/`, `config/` and `secrets/` are **moved** to `pre-restore_<date>/` inside your PatFixIt folder, not deleted.
4. The archive is unpacked and apps are started. If some don't start, you're told to check `status`, and where your previous data is.
5. If unpacking fails, your previous folders are put back automatically.

To undo a restore, stop the apps and move the folders from `pre-restore_<date>/` back.

## Limits you should know

- **Backups stay on the same server** as your data. A lost disk loses both. Copy backups elsewhere (the Duplicati app is offered for this) and keep the `.sha256` file with each copy.
- **Database files in the archive are copied while the database runs**, so they may not always start cleanly. `restore` unpacks the files; it does not replay the SQL dumps for you. If a database refuses to start after a restore, load the dump from `data/<app>/dumps/` by hand.
- **Backups are not encrypted** and contain `secrets/`.
- **Rollbacks from `tools/release.sh` do not roll back data.** See [DEPLOYMENT.md](DEPLOYMENT.md).
