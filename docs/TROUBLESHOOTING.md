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

Full script log: `~/patfixit/logs/patfixit.log` (under your `PATFIXIT_HOME`). Next to it are `backup.log` (nightly backup) and `health.log` (scheduled health check). A log over 5 MB is moved to `.1`, so older lines are in `patfixit.log.1` to `.3`. The oldest is deleted.

## Common situations

**An app "keeps crashing" or shows `restarting`.** `sudo ./patfixit.sh logs <app>`. A restart count above 3 is reported by `diagnose` as a possible restart loop.

**Immich: `getaddrinfo EAI_AGAIN database`.** Immich is looking for a host called `database`, its built-in default, so it wasn't started from a compose file written by this version (which sets `DB_HOSTNAME` to `immich-db`). Update the script (`git pull`), then `sudo ./patfixit.sh deploy immich`. Your photos and database are kept. Check what the container uses: `sudo docker inspect patfixit_immich --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^(DB_HOSTNAME|DB_URL)'`.

**Immich crashes once on first start with `ECONNREFUSED`.** Fixed in 19.4.1: Immich now waits until its database and Redis are healthy. Redeploy Immich to pick it up.

**Homarr shows `http://localhost:<port>` for every app.** Homarr can't know this server's address. In Homarr's setup, set *Usual server address* to `http://<server IP>` before importing from Docker, or edit each app's address afterwards. `sudo ./patfixit.sh urls` lists the correct addresses.

**`update` says an app was rolled back.** The new upstream image failed. The app runs its previous image. Read `sudo ./patfixit.sh logs <app>` and try again later.

**`verify-backup`: "Checksum MISMATCH".** The archive changed after it was made. Use another backup and don't restore this one.

**"needs port … which is used by …".** Nginx Proxy Manager, Wazuh and KuKu relay use port numbers that can't change. See what has them: `sudo ss -ltnp '( sport = :80 or sport = :443 )'` and `sudo docker ps --filter publish=80`. If it's your own Nginx Proxy Manager, [keep it](../README.md#already-running-nginx-proxy-manager).

**Guacamole's database never becomes healthy on the first deploy.** Its first-time setup was interrupted, for example by a power cut. Check with `sudo ./patfixit.sh logs guacamole --all`. If you have never logged in, start over with `sudo ./patfixit.sh purge guacamole` and deploy it again. `purge` deletes its data, so don't do this once you have connections set up; restore a backup instead.

**Nginx Proxy Manager shows "502 Bad Gateway".** Forward to the container name and the *container* port (`patfixit_guacamole`, `8080`), not to `127.0.0.1` or the port in `status`. Inside the proxy's container, `127.0.0.1` is the proxy itself.

**Termix 2.8 or older: update in two steps.** Termix's release notes say a 2.8 install has to start 2.9 once before anything newer. `sudo ./patfixit.sh inventory` shows your version. If it's 2.8 or older, don't run `update` or `deploy` for Termix yet:

1. `sudo ./patfixit.sh backup`
2. Create `~/patfixit/data/termix/docker-compose.override.yml`. Version 2.9 only exists at the old address:
   ```yaml
   services:
     termix:
       image: ghcr.io/lukegus/termix:2.9.2
   ```
3. In that folder, run `sudo docker compose up -d`. Log in and check that your hosts are there.
4. Delete the override file, then `sudo ./patfixit.sh deploy termix`.

**Docker daemon not reachable.** `sudo systemctl start docker`, then `sudo ./patfixit.sh diagnose`.

## Two PatFixIt folders on one machine

"… was left alone: the container … belongs to another PatFixIt folder" means that this app was deployed from a different `PATFIXIT_HOME`. The usual cause: the script was started once as root (or by [Fleet](https://github.com/patfixit01-lab/patfixit-fleet)) and once with `sudo` by a normal user. Each has its own data, passwords and list of apps, but container names exist only once per machine.

See which folder each container uses:

```bash
sudo docker ps -a --filter name=patfixit_ --format '{{.Names}}  {{.Label "com.docker.compose.project.working_dir"}}'
```

Choose one folder and keep it. If Fleet controls this machine, choose the folder in `/usr/local/lib/patfixit-fleet/engine.json`. Stop any PatFixIt run first, and **copy both folders to a safe place** before you change anything: each may hold data that the other doesn't.

Then, for each app that uses the wrong folder (here with `/root/patfixit` as the one to keep):

```bash
sudo docker rm -f patfixit_<app>                                     # also its helpers, e.g. patfixit_immich_db. Data in the folders stays
sudo env PATFIXIT_HOME=/root/patfixit ./patfixit.sh deploy <app>     # starts it with the data in that folder
```

From then on, always start the script with `sudo env PATFIXIT_HOME=/root/patfixit ./patfixit.sh`.

`restore` refuses to start while an app on this folder's list belongs to another one. Use `remove <app>` to take it off the list; its container goes on running.

## "Another PatFixIt run is changing apps"

Only one run at a time deploys, updates, removes or restores apps on a machine. The message names the process and its folder. It can be Fleet, another terminal, or a menu that is still working. Wait until it has finished and try again. The lock (`/run/patfixit.lock`) is free as soon as that run ends, also when it was killed, so never delete the file.

## Disk space

The full stack's images are about 32 GB, so plan for 40 GB+ free. Where the space goes, all read-only:

```bash
sudo docker system df                                    # images, containers, volumes
sudo du -xsh /var/lib/containerd /var/lib/docker ~/patfixit /var/log 2>/dev/null
journalctl --disk-usage
```

- **Unused images.** `sudo ./patfixit.sh cleanup --dry-run` lists them; `sudo ./patfixit.sh cleanup` removes them (never containers, volumes or rollback images). Since 19.7.3, redeploys also remove the old untagged images they replace; since 19.8.1 that happens after each app instead of at the end of the run.
- **"Skipped APP: its image needs about N GB free".** The image would not fit next to the 10 GB margin. Free space (above) or deploy something smaller; the other apps in the run still deploy. The size comes from the registry (needs `jq`); without it, only the 10 GB minimum is checked.
- **`no space left on device` from an older version.** Versions before 19.8.1 checked only the PatFixIt folder, not the disk Docker writes images to, and not the size of the next image, so one large image (Activepieces, Immich) could fill the disk mid-run. Clean up as above, upgrade, and deploy again.
- **Deploys stop below 10 GB free.** The check runs before every app, so a long run stops before an image download fills the disk. The apps it didn't get to are listed.
- **Old roll-out snapshots.** Each `tools/release.sh deploy` keeps the images it replaced (`patfixit-rollback/*`), and `cleanup` leaves them alone. `sudo tools/release.sh prune 3` deletes all but the newest three snapshots with their images.
- **System journal.** A crash-looping app can grow it by GBs. PatFixIt caps it at `JOURNAL_MAX` (default `500M`) in `/etc/systemd/journald.conf.d/patfixit.conf` when it sets up the host. Set `JOURNAL_MAX=` (empty) in `config/patfixit.env` to leave journald alone.
- **Docker's image store.** Docker 29 uses the containerd image store on new installs. It keeps a compressed copy of every image next to the unpacked one, so the same apps take noticeably more disk. `diagnose` warns when a host uses it and shows the size of the compressed copies (`/var/lib/containerd/io.containerd.content.v1.content`).
  - **New hosts:** with `DOCKER_STORE=classic` (the default), PatFixIt writes `{"features": {"containerd-snapshotter": false}}` to `/etc/docker/daemon.json` before the first image is pulled, restarts Docker and checks that the switch took. If it didn't, the file is put back. An existing `daemon.json` with settings in it is never edited; you get the line to add instead. `DOCKER_STORE=default` keeps Docker's choice.
  - **Hosts that already have apps** are never switched automatically, because switching hides every existing image and container (they come back if you switch back). Move them with `sudo ./patfixit.sh migrate-store`:
    1. It checks that every container was created by PatFixIt (others would disappear), that `daemon.json` can be edited safely (empty, or `jq` installed), and that there is room to download every app's images again next to the old ones. If any check fails, nothing changes.
    2. You type `MIGRATE`. It takes a verified backup, sets `"containerd-snapshotter": false` (keeping your other settings; the original file is saved as `daemon.json.before-migrate-store`), restarts Docker (all apps stop) and redeploys every app.
    3. If any app doesn't come back, it removes what it created on the classic store, puts `daemon.json` back and restarts Docker: your apps run on their old containers again.
    4. When you're happy, `sudo ./patfixit.sh migrate-store --cleanup` (type `DELETE`) deletes the old copies from Docker's containerd namespace (`moby`) only. After this, switching back means downloading every image again.
    - Scripts: set `PATFIXIT_CONFIRM=MIGRATE` or `PATFIXIT_CONFIRM=DELETE`; `NON_INTERACTIVE=true` alone is not enough for these two.
    - Your app data in `~/patfixit/data` is never touched; expect 10–40 minutes of downtime, mostly downloads.
- **Still short?** Grow the disk (on a Proxmox VM: resize the disk, then `growpart` and `resize2fs`), or remove apps you don't use: `sudo ./patfixit.sh remove <app>` keeps their data.

**"line N isn't KEY=VALUE" or "unclosed quote".** Fix that line in `~/patfixit/config/patfixit.env`. The file is read as settings, not run as code.

More entries (ports, FileRise, Filebrowser, MongoDB, admin apps on 127.0.0.1) are in the [README troubleshooting table](../README.md#troubleshooting).
