# Troubleshooting

Start here, in this order. All of these only read.

```bash
sudo ./patfixit.sh diagnose          # Docker, every app, restart loops, disk, memory, DNS, backups, file modes
sudo ./patfixit.sh status            # apps, state, URLs
sudo ./patfixit.sh logs <app> 200    # last 200 log lines (default 100); add --all for helper containers
sudo ./patfixit.sh inventory         # every container on the host, with image version and compose project
sudo ./patfixit.sh health            # short check; exit code 1 = app down or disk low
```

`diagnose` exits `1` if anything fails, so it also works from cron. Warnings don't change the exit code. None of these commands change your apps or data; like every PatFixIt command, the very first run creates the PatFixIt folder and settings file if they don't exist yet.

Full script log: `~/patfixit/logs/patfixit.log` (under your `PATFIXIT_HOME`).

## Common situations

**An app "keeps crashing" or shows `restarting`.** `sudo ./patfixit.sh logs <app>`. A restart count above 3 is reported by `diagnose` as a possible restart loop.

**Immich: `getaddrinfo EAI_AGAIN database`.** Immich is looking for a host called `database`, its built-in default, so it wasn't started from a compose file written by this version (which sets `DB_HOSTNAME` to `immich-db`). Update the script (`git pull`), then `sudo ./patfixit.sh deploy immich`. Your photos and database are kept. Check what the container uses: `sudo docker inspect patfixit_immich --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^(DB_HOSTNAME|DB_URL)'`.

**Immich crashes once on first start with `ECONNREFUSED`.** Fixed in 19.4.1: Immich now waits until its database and Redis are healthy. Redeploy Immich to pick it up.

**Homarr shows `http://localhost:<port>` for every app.** Homarr can't know this server's address. In Homarr's setup, set *Usual server address* to `http://<server IP>` before importing from Docker, or edit each app's address afterwards. `sudo ./patfixit.sh urls` lists the correct addresses.

**`update` says an app was rolled back.** The new upstream image failed. The app runs its previous image. Read `sudo ./patfixit.sh logs <app>` and try again later.

**`verify-backup`: "Checksum MISMATCH".** The archive changed after it was made. Use another backup and don't restore this one.

**Docker daemon not reachable.** `sudo systemctl start docker`, then `sudo ./patfixit.sh diagnose`.

## Disk space

The full stack's images are about 32 GB, so plan for 40 GB+ free. Where the space goes, all read-only:

```bash
sudo docker system df                                    # images, containers, volumes
sudo du -xsh /var/lib/containerd /var/lib/docker ~/patfixit /var/log 2>/dev/null
journalctl --disk-usage
```

- **Unused images.** `sudo ./patfixit.sh cleanup --dry-run` lists them; `sudo ./patfixit.sh cleanup` removes them (never containers, volumes or rollback images). Since 19.7.3, redeploys also remove the old untagged images they replace.
- **Deploys stop below 10 GB free.** The check runs before every app, so a long run stops before an image download fills the disk. The apps it didn't get to are listed.
- **System journal.** A crash-looping app can grow it by GBs. PatFixIt caps it at `JOURNAL_MAX` (default `500M`) in `/etc/systemd/journald.conf.d/patfixit.conf` when it sets up the host. Set `JOURNAL_MAX=` (empty) in `config/patfixit.env` to leave journald alone.
- **Docker's image store.** Docker 29 uses the containerd image store on new installs. It keeps a compressed copy of every image next to the unpacked one, so the same apps take noticeably more disk. `diagnose` warns when a host uses it and shows the size of the compressed copies (`/var/lib/containerd/io.containerd.content.v1.content`).
  - **New hosts:** with `DOCKER_STORE=classic` (the default), PatFixIt writes `{"features": {"containerd-snapshotter": false}}` to `/etc/docker/daemon.json` before the first image is pulled, restarts Docker and checks that the switch took. If it didn't, the file is put back. An existing `daemon.json` with settings in it is never edited; you get the line to add instead. `DOCKER_STORE=default` keeps Docker's choice.
  - **Hosts that already have images are never switched.** Switching hides every existing image and container (they come back if you switch back), so every app would need its images downloaded again, which needs the free space you are short of. To do it anyway: take a backup, write the setting yourself, restart Docker, then `sudo ./patfixit.sh deploy <apps>`. Your app data in `~/patfixit/data` is not affected.
- **Still short?** Grow the disk (on a Proxmox VM: resize the disk, then `growpart` and `resize2fs`), or remove apps you don't use: `sudo ./patfixit.sh remove <app>` keeps their data.

**Settings file "has a syntax error".** `sudo bash -n ~/patfixit/config/patfixit.env` shows the line.

More entries (ports, FileRise, Filebrowser, MongoDB, admin apps on 127.0.0.1) are in the [README troubleshooting table](../README.md#troubleshooting).
