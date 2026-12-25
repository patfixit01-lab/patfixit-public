# Backup and restore

## What a backup contains

`sudo ./patfixit.sh backup` writes `backups/patfixit_<date>_<time>.tar.gz` with the `data/`, `config/` and `secrets/` folders. Before the archive is made, running databases (Postgres, Immich's and Guacamole's Postgres, MariaDB, MongoDB) are dumped to `data/<app>/dumps/`, so each backup also holds a dump.

### Apps with a database of their own

Some apps keep a database inside their own folder. Copying it while the app writes to it can give a copy that doesn't open, so PatFixIt takes a consistent copy of each before the archive is made, one app at a time:

| App | How | Downtime |
|---|---|---|
| Vaultwarden | its own `backup` command (1.32.1 or later; an older version is stopped instead) | none |
| Nextcloud | maintenance mode; stopped instead if its setup isn't finished | while all its files are copied |
| Uptime Kuma, Home Assistant, Activepieces, Nginx Proxy Manager, Paperless, Homarr | stopped, copied, started | while its folder is copied, plus its own startup |

- **While Nginx Proxy Manager is copied, every site behind it is unreachable.**
- The downtime of each app is printed, and written to the manifest as `consistent=APP method=… downtime_s=…`. App startup time is not included.
- An app that isn't running stays stopped, and Nextcloud stays in maintenance mode if you had turned that on yourself.
- If a copy can't be made, the app is started again and copied while it runs. The manifest then says `live=APP`, `verify-backup` warns, and the nightly backup sends an alert.
- An interrupted backup starts the app again. After a `kill -9` or a power loss that isn't possible, so the next backup or health check does it: `sudo ./patfixit.sh health` brings the app back right away, and `diagnose` tells you if one was left offline. With `health --schedule 15` it takes 15 minutes at most.
- The copies need temporary space in `backups/`, as much as these apps' folders together. If that doesn't fit, the backup stops before touching any app.

Next to every archive PatFixIt writes (mode `600`):

- `<backup>.sha256`: the checksum of the archive.
- `<backup>.manifest`: PatFixIt version, host, size, checksum, apps, database dumps and container images, how each app above was copied, and any dump that failed (`dump_failed=…`).

A new backup is checked before older ones are deleted. Retention keeps the last `KEEP_BACKUPS` backups (default 7, never fewer than 1).

## Nightly backups

Menu → Backup & Recovery → *Set up nightly backups* installs `/usr/local/bin/patfixit-backup` and a cron entry (`/etc/cron.d/patfixit`) for 02:00. The nightly script makes the same dumps, checksum and manifest. It stops early, with an alert, when there isn't room for a backup about the size of the newest one. If a database dump fails, the backup is still made and you get an alert. Only one backup or restore runs at a time. `diagnose` reports whether it is scheduled and how old the newest backup is.

## Copy backups to a second location

Set `BACKUP_COPY_DIR` in `~/patfixit/config/patfixit.env` to an absolute path, for example a mounted NAS share:

```bash
BACKUP_COPY_DIR=/mnt/nas/patfixit
```

After every backup (manual and nightly) PatFixIt copies the archive, its `.sha256` and its `.manifest` there and compares the copy's checksum with the original. Rules:

- An existing file is never overwritten; the copy fails instead.
- A missing, unwritable or full destination fails the run with a non-zero exit code. The local backup is kept.
- If the destination is not a mount point you get a warning: an unmounted share would otherwise fill the local disk.
- PatFixIt deletes nothing in `BACKUP_COPY_DIR` unless you set `BACKUP_COPY_KEEP` ([below](#delete-old-copies-optional)).
- Give each server a folder of its own: the file names don't say which server a copy came from.
- The nightly script is generated. Since 19.8.0 PatFixIt rewrites it the next time it runs whenever its settings changed (`KEEP_BACKUPS`, `BACKUP_COPY_*`, `NOTIFY_URL`, `NOTIFY_TOKEN`), so there's no need to set it up again. It is `chmod 700` because it can hold `NOTIFY_TOKEN`.
- With `NOTIFY_URL` set, a failed nightly backup, database dump or copy sends an alert; successful nights stay quiet.

Check the copy the same way as a local backup: `sudo ./patfixit.sh verify-backup /mnt/nas/patfixit/patfixit_<date>.tar.gz --full`.

Before writing, `backup` also checks that `~/patfixit/backups` has room for the data and stops with a message if not.

### Encrypt the second copy (optional)

A backup holds `secrets/` with every generated password. Encrypt the copy if others can read the share, or if it leaves your house. The local backup stays as it is.

The server only gets the **public** key, so it can write copies but not open them. Whoever takes over the server or the share can't read older copies with it. They can still read the server's own data and local backups.

**1. Make the key pair on another computer**, not on the server ([age](https://github.com/FiloSottile/age): `apt install age`, `brew install age`, `winget install FiloSottile.age`):

```bash
age-keygen -o patfixit-backup.key       # the private key
age-keygen -y patfixit-backup.key       # prints the public key: age1...
```

**2. Store the private key away from the server** ([how](#where-to-keep-the-private-key)). Do this before step 3: without it, nobody can open the copies, you included.

**3. On the server**, install age (`sudo apt install age`) and put the public key in `config/patfixit.env`:

```bash
BACKUP_COPY_DIR=/mnt/nas/patfixit
BACKUP_COPY_ENCRYPT=age
BACKUP_COPY_RECIPIENT=age1...
```

**4. Test it.** Run `sudo ./patfixit.sh backup`, then check the copy with the key, as below.

Each copy is three files: `<backup>.tar.gz.age`, its `.sha256`, and `<backup>.tar.gz.manifest.age`. The manifest is encrypted too, because it names your apps, images and host. The names and sizes of the files stay visible.

If encryption is set but can't work (tool missing, wrong or missing public key), **no** copy is made, not even a plain one. The backup then exits with an error, and the nightly backup sends an alert. Plain copies from before you turned encryption on stay on the share: delete those yourself.

**With gpg:** set `BACKUP_COPY_ENCRYPT=gpg` and `BACKUP_COPY_RECIPIENT` to the key's full fingerprint (an e-mail address works too, but can match the wrong key). Import only the public key on the server, for root: `sudo -H gpg --import public.asc`.

### Where to keep the private key

- **Not on the server, not on the share with the copies, and not only in Vaultwarden on this server.** If the server is gone, that key is gone with it.
- Keep **two copies in two places**, for example a password manager that doesn't run on this server, and a USB stick or a printout in a drawer or safe. An age key is a single line starting with `AGE-SECRET-KEY-`, short enough to print.
- Name it so you recognise it in a few years: "PatFixIt backup key, made 2026-12, for server X".
- Try it once a year: decrypt a copy with the key from its storage place, not from the computer where you made it.
- Changing the key only affects new copies. Keep the old private key for as long as you keep copies made with it.

### Check or restore an encrypted copy

The key has to be readable while you do this. On a server that still works, use a USB stick, or copy the key there and delete it again afterwards. Better still, do the test on another machine.

```bash
f=/mnt/nas/patfixit/patfixit_<date>.tar.gz.age
sudo ./patfixit.sh verify-backup "$f"                                      # without the key: only the file's checksum
sudo ./patfixit.sh verify-backup "$f" --full --identity patfixit-backup.key # decrypts it and test-restores into a scratch folder
sudo ./patfixit.sh restore "$f" --identity patfixit-backup.key             # decrypts it, then restores as usual
```

For gpg leave out `--identity`; root's keyring needs the private key (`sudo -H gpg --import private.asc`).

PatFixIt decrypts into a root-only folder in `backups/` and removes that afterwards, so it needs room for one more archive. With a wrong key nothing is stopped or changed.

Without PatFixIt, on any computer with age:

```bash
age -d -i patfixit-backup.key -o backup.tar.gz patfixit_<date>.tar.gz.age
```

### Delete old copies (optional)

Off by default. `BACKUP_COPY_KEEP=30` keeps the 30 newest copies in `BACKUP_COPY_DIR` and deletes older ones with their checksum and manifest, each time a new copy has arrived and matches its checksum. After a failed copy nothing is deleted. Only files named like PatFixIt's backups are touched, going by the date in the name.

Two servers writing to the same folder would delete each other's copies: use a folder per server.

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

1. The archive is verified first, and there must be room for the restored data next to the current data. Otherwise nothing changes.
2. Apps are stopped. If one keeps running, the restore stops there and starts the apps again.
3. Your current `data/`, `config/` and `secrets/` are **moved** to `pre-restore_<date>/` inside your PatFixIt folder, not deleted. If one can't be moved (for example because `data/` is itself a mount point), everything is put back and the restore stops.
4. The archive is unpacked and apps are started. If some don't start, you're told to check `status`, and where your previous data is.
5. If unpacking fails, or the paths in a compose file can't be updated, your previous folders are put back automatically and the apps are started again. The same happens when the restore is interrupted (Ctrl-C, a lost SSH session). Once the data is complete and apps are starting, an interruption keeps the restored data; start the remaining apps with Maintenance → Start all apps.
6. After a `kill -9` or a power loss nothing can be put back automatically. Your previous folders are then still in `pre-restore_<date>/`; see below for undoing a restore.

**Apps you installed after the backup was made** aren't in it. They are stopped and no longer listed, and the restore names them. Their data is in `pre-restore_<date>/data/`. To get one back, copy its folder to `data/`, copy its passwords from `pre-restore_<date>/secrets/credentials.env` to `secrets/credentials.env`, and then deploy it again.

### Restore on a new server

```bash
git clone https://github.com/patfixit01-lab/patfixit-public.git patfixit && cd patfixit
sudo ./patfixit.sh install                                   # Docker and dependencies
sha256sum -c patfixit_<date>.tar.gz.sha256                   # in the folder you copied the backup and its .sha256 to
sudo ./patfixit.sh restore /path/to/patfixit_<date>.tar.gz   # downloads the apps' images, so allow time
sudo ./patfixit.sh diagnose
sudo tools/release.sh verify                                 # does each app really answer?
```

- The new PatFixIt folder may be elsewhere (another user, another `PATFIXIT_HOME`): the paths in the generated compose files are updated. Your own `docker-compose.override.yml` files are not; you get a warning for each that still names the old folder.
- Settings come from the backup. Check `BACKUP_COPY_DIR`, `BIND_ADDR` and `SERVER_IP_OVERRIDE` in `config/patfixit.env` if they named something on the old server.
- Cron jobs are not in the backup: turn nightly backups and `health --schedule` on again.
- Stay on the same CPU type. Database files don't move between x86 and ARM; load their dumps instead.

**Practise it.** `verify-backup --full` proves an archive unpacks, not that your apps start from it. A spare VM and the steps above do. CI does the same with Postgres and four other apps, and reads data back from every app in the table above.

To undo a restore, stop the apps and move the folders from `pre-restore_<date>/` back.

## Limits you should know

- **Backups stay on the same server** as your data. A lost disk loses both. Copy backups elsewhere (`BACKUP_COPY_DIR`, or the Duplicati app) and keep the `.sha256` file with each copy.
- **Database files in the archive are copied while the database runs**, so they may not always start cleanly. `restore` unpacks the files; it does not replay the SQL dumps for you. If a database refuses to start after a restore, load the dump from `data/<app>/dumps/` by hand.
- **Other apps are still copied while they run**, for example Jellyfin, Navidrome, Grafana, Beszel, Portainer, File Browser, Termix and ntfy. They get no separate dump. For a copy that is certain to be consistent, stop the app before the backup: `sudo docker stop patfixit_jellyfin`, then `backup`, then `docker start`.
- **Nextcloud's maintenance mode blocks new requests**, and PatFixIt waits 5 seconds for running ones. An upload that takes longer to finish could still write during the copy.
- **Local backups are not encrypted** and contain `secrets/`. The second copy isn't either, unless you [turn that on](#encrypt-the-second-copy-optional).
- **Rollbacks from `tools/release.sh` do not roll back data.** See [DEPLOYMENT.md](DEPLOYMENT.md).
