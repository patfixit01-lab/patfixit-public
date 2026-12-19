# Backup and restore

## What a backup contains

`sudo ./patfixit.sh backup` writes `backups/patfixit_<date>_<time>.tar.gz` with the `data/`, `config/` and `secrets/` folders. Before the archive is made, running databases (Postgres, Immich's Postgres, MariaDB, MongoDB) are dumped to `data/<app>/dumps/`, so each backup also holds a dump.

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
- The nightly script is generated: after changing `BACKUP_COPY_DIR`, re-run *Set up nightly backups* so `/usr/local/bin/patfixit-backup` picks it up.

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


## Encrypting the second copy (optional)

Set these in `config/patfixit.env` (public information only):

```
BACKUP_COPY_DIR=/mnt/nas/patfixit
BACKUP_COPY_ENCRYPT=age
BACKUP_COPY_RECIPIENT=age1...        # output of: age-keygen -y key.txt
```

Create the key pair on your workstation, not on the server (`age-keygen -o key.txt`) and keep `key.txt` somewhere safe that is NOT only on the server: without it the encrypted copies can't be opened. The nightly job then writes `patfixit_DATE.tar.gz.age` plus two checksum files next to it. For gpg use `BACKUP_COPY_ENCRYPT=gpg` and a key id or e-mail that is imported on the server.

Check a copy (the key file stays wherever you keep it):

```
sudo ./patfixit.sh verify-backup /mnt/nas/patfixit/patfixit_2026-01-01_020000.tar.gz.age --identity ./key.txt
```

To restore from one, decrypt it on a machine that has the key, then use the normal `restore`:

```
age -d -i key.txt -o patfixit_2026-01-01_020000.tar.gz patfixit_2026-01-01_020000.tar.gz.age
sha256sum -c patfixit_2026-01-01_020000.tar.gz.sha256
```

The `.manifest` file next to the copy is not encrypted; it lists app names and file paths, not contents. Do a test restore before you rely on this.
