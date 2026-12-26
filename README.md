# 💎 PatFixIt

**One script to set up and run a self-hosted homelab.** PatFixIt installs Docker, then deploys and manages 30+ popular self-hosted apps — dashboards, media servers, file sync, monitoring, databases and backups — from a friendly terminal menu or straight from the command line.

[![CI](https://github.com/patfixit01-lab/patfixit-public/actions/workflows/shellcheck.yml/badge.svg?branch=main)](https://github.com/patfixit01-lab/patfixit-public/actions/workflows/shellcheck.yml)
![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)

## Features

- 🚀 **Quick Deploy Wizard** — pick a preset (Essentials, Media, Complete) or choose apps yourself
- 📦 **36 apps** in one catalog, each with its own folder, persistent data and stable port
- 🔑 **Generated passwords** — no shared default passwords; secrets are stored root-only
- 🔒 **Safe defaults** — databases only listen on `127.0.0.1`; compose files are `chmod 600`
- 💾 **Backups** — one-click or nightly (cron), with a SHA-256 checksum and manifest for each archive, database dump checks, optional test restores, rotation, and a restore that moves your current data aside instead of deleting it, also onto a new server
- 🔄 **Safe updates** — apps update one at a time and are watched; a failing update goes back to the previous image automatically
- 🐳 **Docker inventory** — every container on the host with its compose project, health and restarts (read-only)
- 🚨 **Crash detection** — watches each new app for a few seconds and shows its log if it keeps crashing
- 🔧 **App manager** — logs, restart, update, remove, per-app stats
- 🩺 **Dashboard & health check** — disk, memory, containers, network; optionally every few minutes from cron
- 📣 **Alerts** — push to an ntfy topic when a nightly backup, a database dump or the backup copy fails, an update is rolled back, or an app goes down (and again when it recovers)
- 🖥️ **CLI mode** — everyday actions are scriptable (`deploy`, `status`, `backup`, `update`…)
- 🌡️ **Raspberry Pi friendly** — pauses deployments when the CPU runs hot

## Requirements

| | Minimum | Recommended |
|---|---|---|
| OS | Debian, Ubuntu, Raspberry Pi OS, Fedora, CentOS/RHEL, Arch | Ubuntu 22.04+ / Debian 12+ |
| CPU | 64-bit x86 or ARM (Raspberry Pi 4/5, [see below](#arm64-and-raspberry-pi)) | x86 with AVX (on a Proxmox VM: CPU type `host`) |
| RAM | 2 GB (Essentials) | 8 GB (full stack with Immich) |
| Disk | 10 GB free | Depends on what you deploy (below), plus room for your files |
| Access | `sudo` / root | |

**Plan by preset** (approximate, measured on x86; your photos, media and documents come on top):

| Quick Deploy preset | Apps | Images on disk | Free disk to start | RAM |
|---|---|---|---|---|
| Essentials | Homarr, Portainer, FileRise, Vaultwarden, Uptime Kuma | ~4 GB | 15 GB | 2 GB |
| Media | Homarr, Jellyfin, Navidrome, Immich (+ its database, Redis, ML) | ~10 GB | 20 GB | 6 GB (Immich ML needs ~2 GB) |
| Complete | every core app | ~32 GB | 40 GB+ | 8 GB |

- Before each app, PatFixIt checks free space both in its own folder and where Docker stores images, and stops below **10 GB**. For an image that isn't downloaded yet, it also looks up the image's size and skips that app (the rest carry on) when the download, its unpacked copy and the 10 GB margin won't fit. See [Troubleshooting → Disk space](docs/TROUBLESHOOTING.md#disk-space).
- On Docker 29+ installs, PatFixIt uses the classic image store on a new host (`DOCKER_STORE=classic`). Docker's default containerd store keeps an extra compressed copy of every image and needs noticeably more disk than the table shows. A host that already has apps can move with `sudo ./patfixit.sh migrate-store` ([how it works](docs/TROUBLESHOOTING.md#disk-space)).
- Under 8 GB of RAM, skip what you don't use rather than running everything: Immich's ML, Paperless, Home Assistant, Activepieces and Nextcloud are the largest. With less RAM, keep swap enabled.
- MongoDB 5+ needs AVX (x86) or ARMv8.2; without it PatFixIt falls back to `mongo:4.4` ([details](#apps-that-need-extra-setup)).

### ARM64 and Raspberry Pi

Every app in the catalog has an ARM64 image, helper containers included. CI asks the registries on every change and once a week, and runs Nginx Proxy Manager, Guacamole, Vaultwarden, Uptime Kuma, Home Assistant and MongoDB on an ARM64 server. The other apps have an ARM64 image, but aren't started on ARM64 in CI.

CI doesn't run on a Raspberry Pi. On a **Raspberry Pi 5**, Raspberry Pi OS uses 16 KB memory pages (`getconf PAGESIZE` shows `16384`), while the CI server uses 4 KB. Some programs don't start with that, often with `Unsupported system page size` in `sudo docker logs`. If an app does that, add `kernel=kernel8.img` to `/boot/firmware/config.txt` and reboot to use the 4 KB kernel.

Docker and Docker Compose are installed automatically if missing.

## Quick start

Read the script before running it as root — it installs Docker and manages containers.

```bash
git clone https://github.com/patfixit01-lab/patfixit-public.git patfixit
cd patfixit
sudo ./patfixit.sh
```

Then choose **🚀 Quick Deploy Wizard**. When it finishes you'll get a list of URLs like `http://192.168.1.50:8004`.

## Command line

```bash
sudo ./patfixit.sh                      # interactive menu
sudo ./patfixit.sh install              # install Docker + dependencies only
sudo ./patfixit.sh deploy jellyfin ntfy # deploy specific apps
sudo ./patfixit.sh deploy-all           # deploy every core app
sudo ./patfixit.sh status               # what's running + URLs (same as: urls)
sudo ./patfixit.sh urls
sudo ./patfixit.sh backup               # back up now (+ .sha256 and .manifest)
sudo ./patfixit.sh verify-backup        # check the newest backup: checksum, contents, DB dumps
sudo ./patfixit.sh verify-backup --full # ...and test-restore it into a scratch folder
sudo ./patfixit.sh health               # exit code 1 = app down or disk low
sudo ./patfixit.sh health --schedule 15  # check every 15 min from cron, alert only when something changes (off = stop)
sudo ./patfixit.sh notify-test          # send a test alert to NOTIFY_URL
sudo ./patfixit.sh diagnose             # read-only diagnostics: Docker, apps, restart loops, disk, DNS, backups (exit 1 = a failure)
sudo ./patfixit.sh sysinfo              # read-only host overview: OS, kernel, uptime, load, memory, disk, network, ports, failed services
sudo ./patfixit.sh nettest dns example.com        # also: tcp HOST PORT | http URL | tls HOST [PORT] (certificate issuer, SAN, expiry, trust, host name)
sudo ./patfixit.sh proxmox guests          # Proxmox VE host only, read-only: info | guests | storage | snapshots | backups
sudo ./patfixit.sh unused               # dangling images, unused volumes/networks, Docker disk usage (deletes nothing)
sudo ./patfixit.sh migrate-store        # move Docker to the classic image store (less disk); --cleanup deletes the old copies
sudo ./patfixit.sh logs immich 200 --all  # last 200 log lines of an app (default 100); --all adds helper containers
sudo ./patfixit.sh restore patfixit_2026-01-01_020000.tar.gz
sudo ./patfixit.sh update --check       # what would change? Pulls and changes nothing
sudo ./patfixit.sh update               # update apps one at a time, roll back any that fail (update jellyfin = only that app)
sudo ./patfixit.sh inventory            # every container on this host (read-only; --tsv for scripts)
sudo ./patfixit.sh cleanup --dry-run    # unused images that cleanup would remove
sudo ./patfixit.sh remove jellyfin      # remove container, keep data (accepts several apps)
sudo ./patfixit.sh purge jellyfin       # remove container AND data (asks first)
./patfixit.sh list                      # show the app catalog
./patfixit.sh version
./patfixit.sh help
```

| Variable | Default | Purpose |
|---|---|---|
| `PATFIXIT_HOME` | `~/patfixit` (of the sudo user) | Where all data lives. Must be a folder of its own, not a system folder or your home folder, with no spaces |
| `PATFIXIT_BIND` | `0.0.0.0` | Address app ports listen on |
| `PATFIXIT_IP` | auto-detected | IP shown in URLs |
| `PATFIXIT_STARTUP_WAIT` | `15` | Seconds to watch a new or updated app for crashes (×4 for apps with a healthcheck, `0` = off) |
| `NO_COLOR` | unset | Any value turns colors off |
| `NON_INTERACTIVE` | `false` | `true` = never prompt (for automation) |

In a terminal, `purge`, `restore` and `cleanup` ask for confirmation. Scripts and cron jobs are not asked, so check the app name first.

## Apps

Ports are the defaults. If one is taken, PatFixIt picks the next free port and remembers it. Each deploy checks the remembered port again: if another program has taken it since, the app moves to a free one and you get a warning with the new number.

Some ports never move, because clients or your router expect exactly those numbers: 80 and 443 (Nginx Proxy Manager), 1514, 1515 and 55000 (Wazuh), and 17690 (KuKu relay). If one is taken, that app's deploy stops before changing anything and names what is using it. No other app is ever given one of these ports.

| App | Category | Port | Notes |
|---|---|---|---|
| `homarr` | Dashboards & Management | 8004 | Homelab start page |
| `portainer` | Dashboards & Management | 9000 | Docker management UI |
| `yacht` | Dashboards & Management | 8001 | Docker web UI (abandoned upstream; prefer Dockhand) |
| `dockhand` | Dashboards & Management | 3010 | Docker web UI |
| `homepage` | Dashboards & Management | 3003 | YAML-configured dashboard |
| `dozzle` | Monitoring | 8888 | Live container logs |
| `uptime-kuma` | Monitoring | 3001 | Uptime monitoring |
| `glances` | Monitoring | 61208 | System monitor |
| `beszel` | Monitoring | 8090 | Lightweight server monitoring |
| `scrutiny` | Monitoring | 8086 | Disk S.M.A.R.T. monitoring |
| `vaultwarden` | Security apps (Vaultwarden, Wazuh) | 8012 | Password manager (needs HTTPS) |
| `wazuh` | Security apps (Vaultwarden, Wazuh) | 1515 | Wazuh manager (agents: 1514 events, 1515 enrollment) |
| `filebrowser` | File Management | 8031 | Web file manager — archived upstream (2026-09-01), no security fixes; prefer `filerise` |
| `filerise` | File Management | 3005 | File sharing |
| `nextcloud` | File Management | 8006 | Cloud storage suite |
| `paperless` | File Management | 8010 | Documents (needs redis) |
| `jellyfin` | Media Servers | 8096 | Movies & TV |
| `navidrome` | Media Servers | 4533 | Music streaming |
| `immich` | Media Servers | 2283 | Photos (with its own database, Redis and ML) |
| `it-tools` | Developer Tools | 8085 | Developer utilities |
| `stirling-pdf` | Developer Tools | 8088 | PDF toolbox |
| `termix` | Developer Tools | 9292 | Web SSH terminal |
| `homeassistant` | Automation | 8123 | Home automation |
| `activepieces` | Automation | 8032 | Workflow automation |
| `ntfy` | Communication | 8087 | Push notifications |
| `kuku-relay` | Communication | 17690 | Relay for [KuKu Remote](https://github.com/kukuvm/kuku-remote), a remote desktop app |
| `watchtower` | Maintenance | — | Nightly check for new images (reports only; with `AUTO_UPDATE=true` it installs them for apps without a database) |
| `grafana` | Metrics (Grafana + cAdvisor) | 3000 | Dashboards & graphs |
| `cadvisor` | Metrics (Grafana + cAdvisor) | 8080 | Per-container resource usage |
| `postgres` | Databases | 5432 | PostgreSQL |
| `mariadb` | Databases | 3306 | MariaDB |
| `redis` | Databases | 6379 | Redis |
| `mongodb` | Databases | 27017 | MongoDB |
| `duplicati` | Backup | 8200 | Backup UI (to cloud/NAS) |
| `nginx-proxy-manager` | Remote Access | 81 | Reverse proxy with HTTPS. Also needs ports 80 and 443; not part of the complete stack |
| `guacamole` | Remote Access | 8089 | Remote desktop in the browser: RDP, VNC, SSH (with its own database); not part of the complete stack |

### Apps that need extra setup

- **Immich** — deploys four containers, like Immich's own compose file: the server, machine learning, Redis (Valkey) and Postgres with the vector extensions. Photos are stored in `data/immich/library`. The ML container needs about 2 GB of RAM.
- **Paperless-ngx** — needs the `redis` app (added automatically).
- **Vaultwarden** — the web vault only works over **HTTPS**. Put it behind your own reverse proxy, or reach it through a VPN/tunnel that provides HTTPS.
- **Scrutiny** — edit `data/scrutiny/docker-compose.yml` to pass your disks in (`devices:`).
- **KuKu relay** — passes connections between devices that run KuKu Remote, when they can't reach each other directly. Install that app on your devices yourself. Add your server's address and port 17690 there, with `KUKU_RELAY_KEY` from `secrets/credentials.env` (the relay also writes this key to its own log). It runs in private mode, with self-updates off, no rights, and nothing stored. The project is new and, as far as we know, has had no independent security audit: use it on your own network or a VPN, and don't forward port 17690 on your router. The version is fixed, because new ones come out almost daily; `PIN_KUKU_RELAY` picks another.
- **RustDesk** — no longer in the catalog. If you already have it, it keeps running, and `deploy`, `update`, `backup` and `remove` still work for it. A new one can't be deployed.
- **Homarr** — new installs get Homarr 1.x. On first visit, set **Usual server address** to your server's IP, so apps imported from Docker don't get `http://localhost` URLs. Existing 0.x installs stay on 0.x, because 1.x can't read its data; the deploy output shows how to move to 1.x and import your old dashboards.
- **Watchtower** — checks **every** container on the server each night at 04:00, including ones PatFixIt didn't create. By default it only reports new images; update when you're ready with `sudo ./patfixit.sh update`. Set `AUTO_UPDATE=true` in `config/patfixit.env` and redeploy your apps to install updates automatically. Apps with a database are only reported even then, because Watchtower makes no backup first. Since 19.8.0 PatFixIt uses the maintained fork `nickfedor/watchtower`; the original `containrrr/watchtower` was archived in December 2025 and fails on Docker 29. Existing installs move with `sudo ./patfixit.sh deploy watchtower` (`diagnose` reminds you).
- **Wazuh** — the manager only (no indexer or dashboard, which need far more RAM). Agents enroll on port 1515 and send events on 1514; point them at your server's IP. Alerts are kept in `data/wazuh/logs/alerts/`. The API listens on `127.0.0.1:55000` only, as user `wazuh-wui` with a generated password in `secrets/credentials.env` (the image's published default is replaced). Filebeat inside the container logs connection errors because there is no indexer; that is expected. Installs from before 19.8.0 kept agent keys inside the container: redeploy once and re-enroll your agents.
- **Yacht** — abandoned upstream (last release January 2023). Existing installs keep working; Dockhand or Portainer do the same job.
- **Activepieces** — runs as a single container with its built-in database (PGLite) and queue, meant for personal use. Finish setup in the web UI on first visit.
- **MongoDB** — version 5 and later needs a CPU with AVX (x86) or ARMv8.2 (ARM). Without it PatFixIt installs `mongo:4.4` (`4.4.18` on a Raspberry Pi 4), which no longer gets updates. On a Proxmox VM, set the CPU type to `host` instead.
- **Nginx Proxy Manager** — takes ports 80 and 443, so a router that forwards those to this server keeps working. The admin page listens on `127.0.0.1:81` only, and its **first visitor becomes the admin**: open it right after deploying with `ssh -L 8181:127.0.0.1:81 you@server`, then `http://127.0.0.1:8181`. To proxy a PatFixIt app, forward to its container name and *container* port, e.g. `patfixit_jellyfin` and `8096`. Already running your own? See [below](#already-running-nginx-proxy-manager).
- **Guacamole** — deploys three containers: the web app, `guacd` and its own Postgres. It listens on `127.0.0.1:8089` only. Log in as `guacadmin` with `GUACAMOLE_ADMIN_PASSWORD` from `secrets/credentials.env`; Guacamole's published default password never works. That password is set once, when the database is created, so changing it in Guacamole doesn't update the file. Behind a proxy, forward to `patfixit_guacamole` port `8080`, turn on websockets and add an access list. The version is pinned, because `latest` has no ARM64 build and a new version can need a manual database upgrade.
- **Nextcloud / Home Assistant** — finish setup in the web UI on first visit.
- **Duplicati** — log in with `DUPLICATI_PASSWORD` from `secrets/credentials.env`. It is set again on every start, so a password changed in Duplicati itself doesn't last. Installs from before 19.8.2 use the image's published password (`changeme`) unless you changed it: run `sudo ./patfixit.sh deploy duplicati`. It can read your app data and your backups, which hold every generated password.

### Already running Nginx Proxy Manager?

Keep it. PatFixIt doesn't take over or migrate an existing install, and its own copy won't deploy while 80 or 443 is in use. To let yours reach PatFixIt apps by container name, add the network to **its** compose file and run `docker compose up -d` there:

```yaml
services:
  app:                                  # your service's name
    networks: [default, patfixit_net]
networks:
  patfixit_net:
    external: true
```

Then add proxy hosts such as `patfixit_guacamole` port `8080`. This works only on the same machine.

## Where things live

```
~/patfixit/
├── data/<app>/            # each app's docker-compose.yml + persistent data
├── config/patfixit.env    # your settings (timezone, bind address, memory limit, DOCKER_STORE, JOURNAL_MAX, NOTIFY_URL…)
├── config/apps.map        # deployed apps and their ports
├── secrets/credentials.env# generated passwords (root-only)
├── backups/               # backup archives (root-only)
└── logs/                  # patfixit.log, backup.log, health.log; over 5 MB they are rotated, three older ones are kept
```

To change an app beyond what PatFixIt offers, create `data/<app>/docker-compose.override.yml` and run `docker compose up -d` in that folder. Compose merges it with the generated file, and PatFixIt never touches it, so your changes survive redeploys and updates. For example, to publish Dozzle on the LAN:

```yaml
services:
  dozzle:
    ports: !override
      - "0.0.0.0:8888:8080"
```

Don't edit `docker-compose.yml` itself: redeploying regenerates it (your version is kept beside it as `docker-compose.yml.bak-<date>`).

## Security notes

- Apps are served over **plain HTTP**. That's fine on a home LAN, but **don't port-forward them to the internet**. Use a VPN (e.g. WireGuard/Tailscale) or a reverse proxy with HTTPS that you set up yourself.
- Databases listen on `127.0.0.1` only. Change `DB_BIND` in `config/patfixit.env` if another machine needs them.
- Docker publishes ports with its own firewall rules, so **UFW does not block them**. Choose what listens where with these settings in `config/patfixit.env`:
  - `BIND_ADDR` — normal apps (default `0.0.0.0`, the whole LAN). Set `127.0.0.1` and put [Nginx Proxy Manager](https://nginxproxymanager.com) with HTTPS in front to expose only what you choose.
  - `ADMIN_BIND` — apps that control Docker or the host, or have no login of their own: Portainer, Yacht, Dockhand, Dozzle, Glances, cAdvisor and Termix. Also Guacamole and the Nginx Proxy Manager admin page (default `127.0.0.1`, this machine only). Reach them through Nginx Proxy Manager by container name with an access list, or an SSH tunnel: `ssh -L 8888:127.0.0.1:8888 you@server`.
  - `DB_BIND` — databases (default `127.0.0.1`).
  - `PROXY_BIND` — ports 80 and 443 of Nginx Proxy Manager (default `0.0.0.0`). Separate from `BIND_ADDR`, so the proxy stays reachable when the apps behind it are local-only.
- On your router, forward **only 80 and 443**. Never forward the Nginx Proxy Manager admin page (81) or Guacamole (8089): whoever gets into Guacamole can control the machines set up in it.
- Homarr, Homepage, Dozzle and Glances get a **filtered Docker socket**: they can look, but not change anything. Dozzle and Glances can still read other containers' passwords. What each may ask, what stopped working and how to turn it off (`SOCKET_PROXY=false`): [docs/DOCKER-SOCKET.md](docs/DOCKER-SOCKET.md).
- Portainer, Yacht, Dockhand and Watchtower control Docker, which is equivalent to root on the host. Only deploy the ones you use.
- `config/patfixit.env` is read as `KEY=VALUE` settings, never run as code.
- Most apps make the **first visitor the admin** — open them right after deploying.

## Backups

- **Create now:** menu → Backup & Recovery, or `sudo ./patfixit.sh backup`
- **Nightly:** menu → Backup & Recovery → *Set up nightly backups* (02:00, keeps the last 7, configurable with `KEEP_BACKUPS`). This also deploys Duplicati so you can copy backups off-site. Or set `BACKUP_COPY_DIR` for a verified second copy ([details](docs/BACKUP-RESTORE.md)), optionally encrypted with age or gpg ([how, and where to keep the key](docs/BACKUP-RESTORE.md#encrypt-the-second-copy-optional)).
- **Check:** every new backup is checked before older ones are deleted, and gets two files next to it: `<backup>.sha256` and `<backup>.manifest` (PatFixIt version, apps, database dumps, images). `sudo ./patfixit.sh verify-backup [file]` checks the checksum, reads the whole archive and confirms each database dump decompresses. Add `--full` to also unpack it into a scratch folder next to the backups (needs about 3× the archive size free; removed afterwards). Copied a backup elsewhere? `sha256sum -c <backup>.sha256` checks it there.
- **Restore:** checks the archive (and refuses one that doesn't match its checksum), then moves your current data to `pre-restore_<date>/`, so a restore can be undone. It needs room for both, and stops without changing anything if an app won't stop or the data can't be moved. Works on a new server too ([steps](docs/BACKUP-RESTORE.md#restore-on-a-new-server)).
- **Databases:** before every backup (manual and nightly), PatFixIt dumps running databases — Postgres, Immich's and Guacamole's Postgres, MariaDB and MongoDB — to `data/<app>/dumps/`. Restore from the dump if the raw database files in the archive won't start.
- **Apps with their own database:** Vaultwarden, Nextcloud, Uptime Kuma, Home Assistant, Activepieces, Nginx Proxy Manager, Paperless and Homarr get a consistent copy. Most are stopped for a moment, one at a time, and started again; the downtime is printed. Nextcloud is in maintenance mode while all its files are copied, and sites behind Nginx Proxy Manager are unreachable while it is copied ([details](docs/BACKUP-RESTORE.md#apps-with-a-database-of-their-own)).

- **Alerts:** set `NOTIFY_URL` in `config/patfixit.env` to an ntfy topic (`https://ntfy.sh/<a-long-random-topic>`, or your own `ntfy` app, e.g. `http://192.168.1.10:8087/patfixit`) and `NOTIFY_TOKEN` if the topic needs one. The nightly backup then pushes an alert when it, a database dump or its `BACKUP_COPY_DIR` copy fails; successful nights stay quiet. Check with `sudo ./patfixit.sh notify-test`.

Backups are stored on the same server as your data. Copy them to another machine or the cloud as well, for example with Duplicati.

Backups include `secrets/`, so treat the archives as sensitive. Only the second copy can be encrypted (`BACKUP_COPY_ENCRYPT`).

## Updates and clean-up

`sudo ./patfixit.sh update` updates one app at a time:

1. The image each of the app's containers runs is tagged `patfixit-previous/<name>:latest` (for example `patfixit-previous/ntfy:latest`).
2. New images are pulled. If nothing changed, the app isn't touched.
3. The app is recreated and watched like a new deploy (crash loops, restarts, failing healthchecks).
4. If it fails, the previous image is put back and the app recreated from it.

**A verified backup comes first.** Before an app that keeps data gets another image, there must be a backup of it from the last 24 hours that passes `verify-backup`. Otherwise PatFixIt makes one, and [some apps are offline for a moment](docs/BACKUP-RESTORE.md#apps-with-a-database-of-their-own). One backup covers the whole run. No verified backup, no update: the app stays as it is. This applies to `update`, `deploy` and the menu. It doesn't apply to IT-Tools, Dozzle, Glances, Homepage, cAdvisor, Watchtower and FileRise, which keep no database. Nothing is backed up when there is no new image.

**See it first:** `sudo ./patfixit.sh update --check` asks the registries and shows what `update` would change, with versions where the image has them, and whether a backup would be made. It pulls and changes nothing. Exit code 0 = nothing to update, 10 = there are updates, 1 = it couldn't tell. It needs `docker buildx`, which comes with Docker's own packages.

**Pin a version** in `config/patfixit.env`, with the app's name in capitals and `_` for `-`:

```bash
PIN_UPTIME_KUMA=1.23.16
PIN_NEXTCLOUD=31-apache
```

The value is the image's tag. The next `update` or `deploy` applies it; remove the line to go back to PatFixIt's usual version. A pinned app only gets new images published under that same tag. Immich's server and machine learning move together, and so do Guacamole's web app and `guacd`; their databases aren't touched. Find the running version with `inventory`. **Don't use a pin to go back to an older version** of an app with a database: it may not be able to read its data any more. Restore a backup instead. For the next major version of Uptime Kuma or Wazuh, read [the migration plans](docs/MIGRATIONS.md) first.

The exit code is 1 if any app was rolled back, couldn't be pulled, or is still down, so it's safe to run from cron. With `NOTIFY_URL` set, a rollback or an app left down also sends an alert. An app that wasn't updated for lack of a backup counts too, and sends an alert. This updates app images only. Apart from a pinned version, `update` doesn't change compose files; to apply new PatFixIt settings, redeploy (`sudo ./patfixit.sh deploy <app>`) or use `tools/release.sh deploy`.

`sudo ./patfixit.sh cleanup` removes images that no container uses, running or stopped, and clears Docker's build cache. It keeps `patfixit-previous/*` and `patfixit-rollback/*` images, and never removes containers, volumes or networks. Run `cleanup --dry-run` to see the list first.

## Production roll-outs

`tools/release.sh` wraps an update in checks and a way back:

```bash
sudo tools/release.sh preflight     # read-only checklist: PASS / WARN / FAIL
sudo tools/release.sh deploy        # asks you to type "DEPLOY <version>" first
sudo tools/release.sh verify        # does each app actually work?
sudo tools/release.sh rollback      # back to the last snapshot
sudo tools/release.sh prune 3       # delete all but the newest 3 snapshots, with the old images they keep
```

`deploy` refuses to start if a critical check fails. Before changing anything it snapshots every app's compose files, your settings and the exact image each container runs, then takes and verifies a backup. After redeploying, it checks each app properly: Immich must answer its ping API with its database, Redis and ML running, Activepieces must serve its API, databases must accept connections, and every web app must respond. If any check fails, it rolls back to the snapshot on its own. Set `HTTPS_URLS="https://photos.example.com …"` to check your proxied sites and certificates as well.

Rollback restores containers, compose files and settings. It does not roll back app data, because an app may have migrated its database during the deploy. If that happened, restore the pre-deploy backup, whose path is in the release log. Logs and snapshots are kept in `~/patfixit/releases/`.

## Updating PatFixIt

```bash
cd patfixit
git pull
./patfixit.sh version
sudo ./patfixit.sh diagnose   # read-only check; also refreshes the installed nightly backup and health check scripts
```

This updates the script only. Running apps aren't touched until you redeploy or update them. Check the *Upgrading* notes in [CHANGELOG.md](CHANGELOG.md) for each version.

## Troubleshooting

| Problem | What to do |
|---|---|
| An app "keeps crashing" | Read the log lines shown, or `sudo ./patfixit.sh logs <app>`. `sudo ./patfixit.sh diagnose` flags restart loops. Full log: `~/patfixit/logs/patfixit.log` |
| "Only N GB free" / "Stopped before …" | Deploying needs 10 GB free, checked before every app. The menu still opens: Maintenance & Updates → Clean up Docker, or `sudo ./patfixit.sh cleanup`. More in [Troubleshooting → Disk space](docs/TROUBLESHOOTING.md#disk-space) |
| `verify-backup`: "Checksum MISMATCH" | The archive changed after it was made (disk error, partial copy, tampering). Use another backup; don't restore this one |
| `update` says an app was rolled back | The new upstream image failed to start. The app runs its previous image. See `sudo docker logs patfixit_<app>` and try again later |
| Wazuh agents enroll but show "Never connected" / "Disconnected" | Before 19.8.0 only port 1515 was published, so agents couldn't send events on 1514. Redeploy: `sudo ./patfixit.sh deploy wazuh`, then re-enroll the agents once |
| Watchtower: "client version 1.25 is too old" | It's still on the archived `containrrr/watchtower`. Redeploy to move to the maintained fork: `sudo ./patfixit.sh deploy watchtower` |
| No alerts arrive | `sudo ./patfixit.sh notify-test` shows whether ntfy is reachable. The health check only alerts when the result changes, so a problem that was already there when you turned it on is reported once |
| "line N isn't KEY=VALUE" / "unclosed quote" | Fix that line in `~/patfixit/config/patfixit.env`. The first is ignored with a warning; an unclosed quote stops the script |
| "Another backup or restore is running" | Only one runs at a time. Wait for it to finish, e.g. the nightly backup at 02:00 |
| "… is a symbolic link, so a backup would hold only the link" | `data/`, `config/` or `secrets/` was replaced by a link. Move the whole PatFixIt folder and set `PATFIXIT_HOME`, or mount the disk there. Backups made with the link hold none of that folder's files |
| "needs port 80/tcp, which is used by …" | Another program has a port this app can't change. Nothing was changed. Stop that program, or [keep your existing proxy](#already-running-nginx-proxy-manager) |
| "port … is now used by … — moved to …" | Something else took the app's port since the last deploy. Use the new URL, and update dashboards and proxy hosts |
| An app uses an unexpected port | Its default port was taken. `sudo ./patfixit.sh status` shows the real URL |
| Your compose edits are gone after a redeploy | They're in `data/<app>/docker-compose.yml.bak-<date>`. Move them to `docker-compose.override.yml` |
| Portainer, Dozzle, Glances… unreachable after updating to 19.3.0 | They now listen on `127.0.0.1` only. Use an SSH tunnel or Nginx Proxy Manager, or set `ADMIN_BIND=0.0.0.0` and redeploy them |
| FileRise: "Apache has not been designed to serve pages while running as root" | `PUID`/`PGID` were 0. PatFixIt 19.2.0 fixes the setting on start; then redeploy: `sudo ./patfixit.sh deploy filerise` |
| Filebrowser: "cp: can't create '/config/settings.json': Permission denied" | Redeploy with 19.2.0: `sudo ./patfixit.sh deploy filebrowser` |
| MongoDB: "Illegal instruction" / "requires a CPU with AVX" | Redeploy with 19.2.0 (falls back to 4.4), or give the VM a CPU type with AVX (Proxmox: `host`) |
| Homepage lost its container status after a redeploy | In `data/homepage/config/docker.yaml`, change `/var/run/docker.sock` to `/run/patfixit/docker.sock`, then `sudo docker restart patfixit_homepage`. [Why](docs/DOCKER-SOCKET.md) |
| Homarr can't show logs or restart containers | By design: it can only look. Use Dozzle and Portainer, or [switch back](docs/DOCKER-SOCKET.md#switching-back) |
| Homarr adds apps as `http://localhost:<port>` | Homarr can't know this server's address, so Docker imports get a `localhost` placeholder (0.x and 1.x). Set *Usual server address* to `http://<server IP>` in Homarr's setup *before* importing, or edit each app's address afterwards. `./patfixit.sh urls` lists the right addresses, and `deploy homarr` now prints this reminder |

## PatFixIt Console

A separate Windows app in [`console/`](console/README.md) that checks and shuts down several Linux devices over SSH, and says **SAFE TO UNPLUG** when the evidence supports it, for example before you cut the power of a PoE-powered Raspberry Pi. It is early and has only had one round of manual tests on a real device: read [its warning](console/README.md) first.

**Planned, not built yet:** a web version with a login, for a browser on Windows, Linux or a phone, on your own network or through a VPN. See the [roadmap](docs/ROADMAP.md).

## Uninstall

Menu → Advanced Settings → **Uninstall**. You choose whether to keep or delete `~/patfixit` (deleting requires typing `DELETE`).

## More documentation

- [SECURITY.md](SECURITY.md): reporting a problem, what PatFixIt protects and what it doesn't
- [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md): backups, checksums, verifying and restoring, limits
- [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md): updating, gated roll-outs and rollback
- [docs/DOCKER-SOCKET.md](docs/DOCKER-SOCKET.md): what Homarr, Homepage, Dozzle and Glances can ask Docker
- [docs/MIGRATIONS.md](docs/MIGRATIONS.md): plans for Uptime Kuma 2 and Wazuh 5 (not built in)
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): where to look first, common problems
- [docs/ROADMAP.md](docs/ROADMAP.md): what is planned
- [console/README.md](console/README.md): PatFixIt Console, a Windows app for safe shutdown (early, read its warning first)

## Contributing

1. Fork the repository and create a branch.
2. To add an app, add **one line** to the catalog (`app name image port container-port category "description"`) and, if it needs volumes or environment variables, a case in `app_opts` / `app_env`.
3. Run `shellcheck -x patfixit.sh tests/*.sh tools/release.sh`, `bash tests/run.sh` (uses a fake Docker, needs Python 3 with PyYAML), `bash tests/docs_check.sh`, and, if Docker Compose is installed, `bash tests/compose_validate.sh`. CI runs all of them, plus actionlint, a secret scan, and a smoke test that deploys real apps.
4. Open a pull request.

## License

[MIT](LICENSE)
