# Changelog

## Unreleased

### Added
- **A long download says how far it is,** in the terminal and in Fleet: "yacht: 120 MB downloaded, 4 of 9 parts done", every 10 seconds, also during `update`. When nothing arrives, it says for how long. Needs a Docker Compose that knows `--progress json`; an older one downloads as before.
- `kuku-relay`: a private relay for [KuKu Remote](https://github.com/kukuvm/kuku-remote), a remote desktop app you install on your own devices. Port 17690 (TCP and UDP), with a generated access key, self-updates off, no rights and no stored data. CI checks it on x86 and ARM64: the generated key is accepted, a wrong, missing or example key is refused, and UDP answers.
- **PatFixIt Console** in `console/`: the Windows app for safe shutdown over SSH. Its logic is now a module without a window, with tests on Windows PowerShell 5.1 and PowerShell 7. Your own devices go in `console/devices.local.json`, which git ignores. Known limits are in `docs/ROADMAP.md`.

### Changed
- `.gitattributes` keeps LF line endings in shell scripts, so a copy cloned on Windows also runs on Linux.
- **Termix comes from the project's own address**, `ghcr.io/termix-ssh/termix`, instead of its author's personal one. Both got the same image when this was written, so nothing is urgent. `update` keeps an existing install on the old address; `sudo ./patfixit.sh deploy termix` moves it and keeps its data. **Run Termix 26.12.2 or newer:** older versions have published security flaws. **Still on 2.8 or older?** Start 2.9 once first, see [Troubleshooting](docs/TROUBLESHOOTING.md#common-situations). The new address has no versions before 26.10.0, so a `PIN_TERMIX` below that no longer works. If you have a newer pin, run `deploy termix` once; until then `update` leaves Termix as it is and says so.

### Fixed
- **Two runs could change apps at the same time,** for example Fleet and a person in a terminal. Now `deploy`, `remove`, `purge`, `update`, `restore`, `migrate-store`, `cleanup` and the same entries of the menu take one lock for the whole machine (`/run/patfixit.lock`), whichever folder they work in. A second run stops at once, changes nothing and says who is working. Looking (`status`, `health`, `logs`, `update --check`) and backups work as before.
- `restore`, and "Restart all", "Stop all" and "Start all" in the menu, leave apps of another PatFixIt folder alone. `restore` stops before it changes anything when an app of this folder's list belongs to another one.
- "Uninstall" removed the containers of every PatFixIt folder on the machine. Now it removes only those of its own.
- **Two PatFixIt folders on one machine took over each other's apps.** Containers have the same names in both, so a `deploy` or `update` from the second folder replaced the first one's container and started it with other data, and `remove` took it down. This happens for example when Fleet works in `/root/patfixit` and the script in `/home/<user>/patfixit`. Now `deploy` and `update` leave such an app alone and name the other folder, `remove` only takes it off this folder's list, and `purge` is refused. [How to get back to one folder](docs/TROUBLESHOOTING.md#two-patfixit-folders-on-one-machine).
- Console: SAFE TO UNPLUG could be shown wrongly when this PC lost its network, when the SSH connection dropped while the power-off was being sent, and when the PC slept or its clock changed. Now the device must confirm the command (otherwise: "Not confirmed"), another device on the same network must answer all the time (otherwise: "Cannot verify"), and time is measured with a clock that a time change can't move. SAFE is taken away when this PC can no longer check it.
- Console: a slow SD card no longer makes a power-off look failed while the device is shutting down. If writing the disk doesn't finish, nothing is powered off.
- Console: a device that stopped answering while it waited its turn is no longer sent the command.
- Console: two lost pings no longer count as a finished reboot.
- Console: the second click acts on the devices you saw at the first click, never on more. Installing updates and other changing commands now ask first, and a slow double-click no longer confirms.
- Console: the log no longer holds the full command text, and text from a device can't add lines to it.
- Console: odd health data can't cause errors, addresses such as `192.0.2.010` are refused, and Posh-SSH is installed in a fixed version (4.0.0).
- Console: it starts faster on a PC with several network adapters, and shows "Starting..." while it loads.
- Console: checking several devices at once, or powering one off during a health check, no longer fails with "hosts.json is being used by another process". Logins now take turns.

### Removed
- `rustdesk` is no longer in the catalog. **An existing RustDesk isn't touched:** it keeps its data, key and settings, and `deploy`, `update`, `backup`, `remove` and `migrate-store` still work for it. A new one can't be deployed.

### Not tested
- A real connection between two devices through the KuKu relay, and the KuKu Remote app itself.
- The Console on many kinds of device. The maintainer ran 8 manual tests on a real device on 25 December 2026, with a normal power-off, a reboot, a wrong password, a lost connection and a sleeping PC. All passed.
- Upgrading a real Termix 2.8 through 2.9. The steps follow Termix's release notes.

## 20.0.0

### Security
- **Homarr, Homepage, Dozzle and Glances could control Docker**, which is equivalent to root on the server. Each now gets a [filtered Docker socket](docs/DOCKER-SOCKET.md) through a proxy of its own, and can no longer change anything or take files out of containers. Homarr and Homepage can't read other containers' passwords or logs either. Dozzle and Glances still can read the passwords, because they need the container details. `SOCKET_PROXY=false` switches it off.

### Fixed
- **Apps with their own database were copied while it was being written**, so a backup could hold a copy that doesn't open. Before the archive is made, PatFixIt now takes a consistent copy of Vaultwarden, Nextcloud, Uptime Kuma, Home Assistant, Activepieces, Nginx Proxy Manager, Paperless and Homarr, one at a time, in manual and nightly backups:
  - Vaultwarden with its own backup command, without downtime;
  - Nextcloud in maintenance mode, for as long as all its files take to copy;
  - the others stopped while their folder is copied, then started again.
- The app is started again when its copy fails or the backup is interrupted. If the backup is killed or the server loses power, the next backup, `health` or scheduled health check starts it.
- **A failed database dump passed `verify-backup` as "readable and complete"**, with an older dump inside. The manifest now records it, and `verify-backup` warns.
- **Second copies could be readable for everyone** when the folder has default rights of its own (for example an ACL). They are now always mode 600, where the share supports that.
- **Watchtower with `AUTO_UPDATE=true` updated databases without a backup.** It now only reports new images of apps with a database, and still installs the others.
- The scheduled health check doesn't raise an alert for an app that a running backup has taken offline.
- **An interrupted `restore` left half-restored data and stopped apps**, for example after Ctrl-C or a lost SSH session. The previous data is now put back and the apps are started again.
- `restore` left every app stopped when the paths in a compose file couldn't be updated. It now puts the previous data back and starts them.
- Restoring a backup from before this version brings back the direct Docker socket for Homarr, Homepage, Dozzle and Glances, until you deploy them again. `restore` removes the proxies they no longer use, so `health` doesn't report them.
- `restore` names the apps that aren't in the backup, because they were installed later. They are stopped and no longer listed.
- **The logs in `logs/` grew without limit.** A log over 5 MB is now moved to `.1`, and three older ones are kept. This runs with every command that needs `sudo`, the nightly backup and the scheduled health check.

### Added
- **`update --check`** shows what `update` would change, and whether a backup would be made first. It pulls and changes nothing.
- **A verified backup before an update.** `update`, `deploy` and the menu only give an app with data another image when there is a backup of it from the last 24 hours that passes `verify-backup`. Otherwise one is made. Without one, the app stays as it is and you get an alert.
- **Pinned versions:** `PIN_<APP>=tag` in `config/patfixit.env`, applied by the next `update` or `deploy`. A value that isn't a tag stops the update of that app, it never falls back to the newest version.
- After a rolled back update, PatFixIt names the backup to restore if the new version already changed the database.
- **ARM64 in CI:** a check that every image has an ARM64 build (all of them do, so no app is marked), and a test on an ARM64 server that writes data, backs up, restores and reads it back, with Nginx Proxy Manager and Guacamole included. PatFixIt itself needed no change.
- [Migration plans](docs/MIGRATIONS.md) for Uptime Kuma 2 and Wazuh 5. Plans only: PatFixIt keeps installing version 1 and 4.14.
- **Encrypted second copy (optional).** `BACKUP_COPY_ENCRYPT=age` or `gpg` encrypts what goes to `BACKUP_COPY_DIR`, archive and manifest, to a public key (`BACKUP_COPY_RECIPIENT`). The private key never needs to be on the server. If encryption can't work, no copy is made, not even a plain one. The local backup doesn't change.
- `verify-backup` and `restore` open encrypted copies: `--identity KEY_FILE` for age, root's keyring for gpg.
- `BACKUP_COPY_KEEP` deletes older second copies, only after a new one has arrived and been checked. Off by default.
- `diagnose` checks that the second copy's folder is available, and whether the copy is encrypted.
- Docs: where to keep the private key.
- Each app's downtime is printed, and recorded in the manifest (`consistent=APP method=… downtime_s=…`). An app that could only be copied live is recorded as `live=APP`; the nightly backup sends an alert for it.
- `diagnose` points out apps that an interrupted backup left offline.
- CI restores a real Postgres from an age copy and from a gpg copy.
- CI writes data through all eight apps, backs up, restores and reads it back, checks every SQLite database in the archive, and interrupts a backup halfway (SIGTERM and SIGKILL).
- CI runs the four apps on their filtered sockets, on x86 and ARM64: what they need works, also after restarts of the proxies and of Docker, and 20 kinds of other requests per app are refused.

### Upgrading
- **Homarr can no longer start, stop, restart or remove containers, or show their logs**, from the next time you deploy it. Dozzle can no longer show disk usage, or network and volume details. Homepage with a `docker.yaml` of your own needs one changed line; the deploy tells you. Until you deploy them, these apps keep the direct Docker socket.
- Backups now cause short downtime for the apps above. While Nginx Proxy Manager is copied, every site behind it is unreachable.
- Backups need more temporary space in `backups/`: as much as these apps' folders take together. A backup that doesn't fit stops before touching any app.
- Run any command once with `sudo` after updating (`sudo ./patfixit.sh diagnose`), so the installed nightly backup and health check scripts get the changes.
- **`AUTO_UPDATE=true`?** Redeploy your apps once (`sudo ./patfixit.sh deploy <app>`), so Watchtower sees that it may only report them. `diagnose` lists the ones that still need it. Update them with `sudo ./patfixit.sh update`.
- The first `update` after this makes a new backup, because older backups don't say how each app was copied.
- `update` can take longer and take apps offline for a moment, for the backup.
- `restore` stops at an option it doesn't know. Before, extra words were ignored.

### Not tested
- How Homarr's and Dozzle's pages look without the features they lost (CI asks the apps directly, not through a browser), and Docker Swarm.
- The filtered sockets after a power loss or reboot (CI restarts Docker instead), with rootless Docker, or with SELinux. If Glances ever shows no containers after a reboot, `sudo docker restart patfixit_glances` makes it look again.
- An existing Homarr with its own data moving to the filtered socket (CI moves Dozzle back and forth).
- A real Raspberry Pi. A Pi 5 uses 16 KB memory pages, the ARM64 server in CI 4 KB.
- The migration plans, and Watchtower's nightly schedule (CI runs it once, by hand).
- Log rotation by cron on a real server (the scripts that cron runs are tested directly).
- A power loss during a backup (CI kills the process instead), a large Nextcloud library, and Homarr through its own interface (its database is tested directly).
- An encrypted copy on a real NAS or USB share (CI uses a local folder), keys on a hardware token, and gpg keys with a passphrase.

## 19.9.0

### Added
- **Nginx Proxy Manager** (`deploy nginx-proxy-manager`). It always uses ports 80 and 443, so a router forward keeps working. If either is taken, the deploy stops before changing anything and names what uses it. The admin page (81) is local-only.
- **Guacamole 1.6.0** (`deploy guacamole`): RDP, VNC and SSH in the browser, with `guacd` and its own Postgres. The published default password is replaced with a generated one before the database first starts. Its database is dumped before every backup.
- **`PROXY_BIND`** in `config/patfixit.env` (default `0.0.0.0`): the address of ports 80 and 443, separate from `BIND_ADDR`.
- A **Remote Access** category. It isn't part of `deploy-all` or the Complete preset.
- `tools/release.sh` checks both apps, and CI deploys them for real.

### Changed
- **Remembered ports are checked again on every deploy.** If another program took an app's port, the app moves to the next free one and says so. Before, the deploy failed.
- **Wazuh and RustDesk stop with a clear message when a port they need is taken.** Their main port no longer moves to another number on a new install, because agents and clients wouldn't find it. A number already in use on an existing install is kept.
- No app is given a port that Nginx Proxy Manager, Wazuh or RustDesk needs.
- Internal clean-up of `patfixit.sh`: repeated code replaced by small helpers, generated compose files unchanged. Health checks ask Docker for the container list once instead of once per app.

### Upgrading
- Nothing to do. Existing apps keep their ports, data and settings; without `PROXY_BIND` in your settings file, the default applies.
- Already running your own Nginx Proxy Manager? Keep it. See *Already running Nginx Proxy Manager?* in the README.

## 19.8.2

### Security
- **Duplicati used the image's published password.** PatFixIt never set one, so a new install could be opened with `changeme` by anyone on your network, with access to your app data and to backups that hold every generated password. It now gets a generated one (`DUPLICATI_PASSWORD` in `secrets/credentials.env`). `diagnose` flags older installs.
- The ntfy topic is no longer written to the log or shown by `health`; on `ntfy.sh`, the topic name is the only secret.

### Fixed
- **`restore` could overwrite your current data while saying it was kept.** If `data/`, `config/` or `secrets/` couldn't be moved aside (for example a disk mounted on `data/`), the backup was unpacked over it. Everything is now put back and the restore stops.
- `restore` stops before changing anything when an app won't stop or there isn't room for both copies. It creates the Docker network, and updates the paths in compose files when the backup comes from another folder. Before, apps restored on a new server could start empty.
- **A backup of a symlinked `data/`, `config/` or `secrets/` held only the link** and still passed every check. It now fails and says why.
- **`update APP` updated every app.** It now updates only the ones you name.
- **A mistyped option was ignored**: `cleanup --dryrun` really cleaned up. Unknown options now stop `cleanup`, `inventory` and commands that take none.
- **An alert that couldn't be sent was lost.** The health check now sends it at the next run, and sending is retried.
- **A failed nightly database dump sent no alert.** It does now. The nightly script and the health check also look for `docker` outside cron's short `PATH`; not finding it looked like "no databases running".
- Two backups, or a backup and a restore, can no longer run at once and mix up their dumps. The nightly backup stops early when the disk is too full.
- `health`, `diagnose` and the alerts notice when a helper container is down (Immich's database, Redis or ML).
- `nettest tls` called a certificate that expired less than a day ago "expires in 0 day(s)" and exited 0.
- `tools/release.sh`:
  - a wrong name in `APPS` was skipped, and `verify` could report READY without checking anything;
  - `rollback` failed after a cancelled or refused deploy, because it picked that attempt's empty folder;
  - `rollback` dropped apps deployed since the snapshot from the app list, and deleted a compose file the snapshot didn't have;
  - `preflight` accepted 5 GB free, but a deploy needs 10 GB;
  - `HTTPS_URLS` with a port always warned about the certificate.

### Added
- `nettest tls` says whether this server trusts the certificate and whether it matches the host name. This doesn't change the exit code.
- `proxmox storage` warns about inactive storage, and about storage or thin pools that are 85% full or more.
- `tools/release.sh prune [KEEP]` deletes old snapshots with the images they hold on to (asks first).
- Docs: restoring on a new server.
- CI restores a real Postgres, recovers five apps into another folder, checks Duplicati's password, and runs weekly. A release now also waits for the `migrate-store` job.

### Upgrading
- **Duplicati:** run `sudo ./patfixit.sh deploy duplicati`, then log in with the new password. This replaces a password you set yourself.
- No other app needs a redeploy. Run any command once with `sudo` after updating (`sudo ./patfixit.sh diagnose`): that also refreshes the installed nightly backup and health check scripts.
- Cron jobs or scripts that pass extra words to commands like `backup` or `status` now fail.

### Not tested
- The Proxmox warnings were tested with stub commands, not on a real Proxmox host.

## 19.8.1

### Fixed
- **A deploy could fill the disk.** The free-space check before each app looked only at the PatFixIt folder, not at the disk Docker writes images to (`/var/lib/docker`, or `/var/lib/containerd` with Docker 29's containerd store), and not at how big the next image is. One large image (e.g. Activepieces) could take a disk from just over 10 GB free to `no space left on device` mid-run. Now:
  - free space is checked on both, and the fuller one counts (the message names it);
  - for an image that isn't downloaded yet, its size for this CPU is read from the registry (`docker manifest inspect`, parsed with `jq`), and the app is **skipped** when the download, its unpacked copy (about 3x the download; 4x on the containerd store, which also keeps the compressed copy) and the 10 GB margin won't fit. The other apps in the run still deploy;
  - without `jq`, or when the registry can't be reached, the plain 10 GB minimum applies as before.
- **Long redeploys kept every replaced image until the end of the run.** Untagged images are now removed after each app (rollback images are tagged and stay), so a 28-app redeploy no longer piles up old versions.

## 19.8.0

### Fixed
- **Wazuh agents couldn't send events.** Only the enrollment port (1515) was published, so agents enrolled but never reported on 1514. Both are published now.
- **Wazuh lost its agent keys, rules and alerts on every redeploy or update**: nothing was mounted. The manager now keeps the same folders as Wazuh's own single-node setup in `data/wazuh/` (so they're in backups too). Installs from before 19.8.0: redeploy once and re-enroll your agents; `diagnose` reminds you.
- **The Wazuh API used the image's published default password.** It now gets a generated one (in `secrets/credentials.env`) and listens on `ADMIN_BIND` (`127.0.0.1`) only.
- **Watchtower moves to the maintained fork `nickfedor/watchtower`.** `containrrr/watchtower` was archived on 2025-12-17 and fails on Docker 29 ("client version 1.25 is too old"). The fork negotiates the API version itself, so the `DOCKER_API_VERSION` workaround is gone. Existing installs: `sudo ./patfixit.sh deploy watchtower`.
- **cAdvisor moves to `ghcr.io/google/cadvisor`.** cAdvisor publishes v0.53.0 and later there only; `gcr.io/cadvisor/cadvisor` got no new releases.
- CI: two `grep -q` checks fed by a pipe could fail at random under `pipefail` (ShellCheck SC2337); they read here-strings now.

### Changed
- **Wazuh manager 4.14.6 → 4.14.12** (latest 4.14 patch; 5.0 is a major upgrade and left for later). It also gets Wazuh's recommended open-files limit.
- **Yacht is marked abandoned** (last release January 2023): deploying it shows a warning. Existing installs keep working; Dockhand or Portainer do the same job.
- Generated cron scripts (`patfixit-backup`, `patfixit-health`) are rewritten whenever their content would change, not only on a new version, so changing `KEEP_BACKUPS`, `BACKUP_COPY_DIR` or the alert settings no longer needs *Set up nightly backups* again. They are `chmod 700` because they can hold `NOTIFY_TOKEN`.

### Added
- **Alerts** to an ntfy topic: set `NOTIFY_URL` (and `NOTIFY_TOKEN` if needed) in `config/patfixit.env`. Sent when a nightly backup or its copy fails, when `update` rolls an app back or leaves one down, and by the health check. `sudo ./patfixit.sh notify-test` sends a test.
- **`health --notify`**: alerts only when the result changes (a new problem, or all clear again), so it can run often without repeating itself.
- **`health --schedule 5|10|15|20|30|60`** installs `/usr/local/bin/patfixit-health` and `/etc/cron.d/patfixit-health` to run that check; changes are logged in `logs/health.log`. `health --schedule off` removes them. `health` shows whether it's on and where alerts go.
- `diagnose` flags containers still on a replaced image (old Watchtower, cAdvisor on gcr.io, Wazuh without its data folders).
- CI job **deploy-security**: deploys Wazuh, Watchtower, cAdvisor and ntfy on a real Docker runner; a real Wazuh agent enrolls and goes *Active* through the published ports, its key survives a remove and redeploy, the API accepts the generated password and refuses the default one, Watchtower runs without the API error, and alerts arrive in ntfy (test, problem, all clear).

### Not tested here
- These changes were written and unit-tested (225 tests) without access to Docker Hub, ghcr.io or gcr.io, so the new image tags were checked against the upstream repositories' release tags and publishing workflows, not pulled. The deploy-security CI job pulls and runs all of them before a release.

## 19.7.4

### Added
- **`migrate-store`**: moves a host that already has apps from Docker 29's containerd image store (which keeps an extra compressed copy of every image) to the classic one. It checks first (only PatFixIt containers, a `daemon.json` it can edit safely, room to download every app's images again), asks you to type `MIGRATE`, takes a verified backup, switches the store, restarts Docker and redeploys every app. If any app doesn't come back, it switches back automatically and your apps run on their old containers again. Other settings in `daemon.json` are kept (with `jq`); the original is saved as `daemon.json.before-migrate-store`.
- **`migrate-store --cleanup`**: after a finished migration, deletes the old copies from Docker's containerd namespace (`moby`) only, after you type `DELETE`. From then on, switching back means downloading every image again.
- Scripts confirm these two with `PATFIXIT_CONFIRM=MIGRATE` / `PATFIXIT_CONFIRM=DELETE`; `NON_INTERACTIVE=true` alone does not.
- `diagnose` now points to `migrate-store` when a host is on the containerd store.
- CI runs the whole migration and cleanup on a real Docker 29 runner. There, `/var/lib/containerd` went from about 4.4 GB to under 0.2 GB; containerd frees the space in the background for a few seconds, so `--cleanup` waits for it before reporting.

## 19.7.3

### Changed
- **Redeploys remove the images they replace.** Deploying again pulls newer images and leaves the old ones untagged; they are now removed at the end of the run, as `update` already did. Rollback images are tagged and kept.
- **Free space is checked before every app**, not only at the start. A long deploy stops before an image download fills the disk, and lists the apps it didn't get to.

### Added
- **`JOURNAL_MAX`** (default `500M`, in `config/patfixit.env`): host setup caps the systemd journal in `/etc/systemd/journald.conf.d/patfixit.conf`. A crash-looping app had grown it to about 800 MB. Empty = leave journald alone. Existing installs get the cap the next time they deploy.
- **`DOCKER_STORE`** (default `classic`): Docker 29 uses the containerd image store on new installs, which keeps a compressed copy of every image as well. On a host with no images or containers yet, PatFixIt sets `"containerd-snapshotter": false` in `/etc/docker/daemon.json`, restarts Docker and checks the result; if the switch doesn't take, the file is restored. An existing `daemon.json` with settings is never edited. Hosts that already have images are **never switched** (that would hide them); `diagnose` reports the extra space instead. `DOCKER_STORE=default` keeps Docker's choice.
- `docs/TROUBLESHOOTING.md` has a **Disk space** section.
- **README requirements rewritten**: CPU row (AVX), RAM corrected to 8 GB for the full stack with Immich (4 GB wasn't enough), and a per-preset table of disk and RAM needs.

### Not tested
- The image store switch was tested with stubbed Docker commands, not on a real fresh Docker 29 host. Docker's docs show only the key that turns the containerd store on; setting it to `false` follows from that and is verified at runtime, with automatic undo.

## 19.7.2

### Changed
- **Disk requirement corrected**: the README said 20GB+ for the full stack, but the full stack's images alone are about 32GB. It now says 40GB+. Deploying 10 or more apps with less than 40GB free shows a warning (it doesn't stop; redeploying apps whose images are already present needs much less). The 10GB minimum from 19.7.1 still applies.
- **File Browser is marked as archived**: upstream archived it on 2026-09-01, with no further releases or security fixes. The Essentials preset in Quick Deploy now uses FileRise instead, and deploying `filebrowser` shows a warning. Existing Filebrowser installs keep working and are not removed.

### Note
- MongoDB on a CPU without AVX already falls back to `mongo:4.4` (since an earlier release). Hosts still on 19.1.x deploy `mongo:latest`, which crash-loops with exit code 132; update the script and redeploy `mongodb`, or set the Proxmox VM CPU type to `host`.

## 19.7.1

### Fixed
- **Wazuh never deployed**: Wazuh publishes no `:latest` tag, so `wazuh/wazuh-manager:latest` failed to pull every time. It is now pinned to `4.14.6` (the version in Wazuh's current Docker docs). To upgrade later, change the tag in the app table.
- **"Its last log lines:" was empty in `logs/patfixit.log`**: after a crash or a failed update, the container's log lines were only printed to the terminal. They are now also written to the log file.
- **Deploying from the menu on a nearly full disk**: the menu opens on a full disk on purpose so you can clean up, but deploying from it only warned and then pulled images anyway. Every deploy now stops before changing anything if less than 10GB is free on the PatFixIt folder.

### Not changed
- Wazuh is still the manager container only (agent enrollment on port 1515). The indexer and dashboard need more memory than a small host has, and are not added.

## 19.7.0

### Added
- **`proxmox [info|guests|storage|snapshots|backups]`**: a read-only view for a Proxmox VE host: version and node status, VM and container lists, storage and LVM thin-pool usage, snapshot inventory, backup jobs and the last vzdump tasks. It only calls list/status commands (`pvesh get`, `qm list`, `qm listsnapshot`, `pct list`, `pct listsnapshot`, `pvesm status`, `lvs`). On a host without `pvesh` it says so and exits 1; nothing else in PatFixIt depends on Proxmox.
- **`sysinfo`** now shows each disk's SMART overall health when `smartctl` and `lsblk` are installed (usually needs root); otherwise it says "not available".

### Not tested
- The Proxmox command was tested against stub commands that check which verbs are called, not on a real Proxmox host. Try `proxmox info` and `proxmox guests` on yours first.

## 19.6.0

### Added
- **`sysinfo`**: read-only host overview: OS, kernel, uptime, load, CPU cores, memory, filesystems, interfaces, default gateway, DNS servers, listening ports and failed systemd units. Anything whose tool is missing is reported as "not available" instead of failing.
- **`nettest`**: read-only network checks: `dns HOST`, `tcp HOST PORT`, `http URL` (status and timing; no credentials in URLs) and `tls HOST [PORT]` (subject, issuer, SAN, expiry with a warning under 14 days). Inputs are validated; nothing is sent beyond the connection itself.
- **`unused`**: lists dangling images, volumes no container uses, empty networks and `docker system df`. It deletes nothing; volumes may hold data.
- **`BACKUP_COPY_DIR`** (in `config/patfixit.env`): optional second location (for example a mounted NAS share). After each backup, the archive and its checksum and manifest are copied there and the copy is checksum-verified. An existing file is never overwritten, a missing or read-only destination fails the backup run (the local backup is kept), and a destination that isn't a mount point triggers a warning. The nightly job does the same; run `backup` once or re-run the nightly backup setup to refresh `/usr/local/bin/patfixit-backup`.
- **Backups check free space first** and stop with a clear message before writing anything if the disk is too small.

### Fixed
- A backup taken while Docker wasn't answering lost its `.manifest` file (the container list at the end of it failed the whole step). The checksum was never affected; the manifest is now always written.

### Not included
- Retention is not applied to `BACKUP_COPY_DIR`; PatFixIt never deletes files there.
- No Proxmox integration, disk-health (SMART) reporting, scheduled alerts or notification channels yet.

## 19.5.0

### Added
- **`diagnose`**: a read-only check of Docker and Compose, every deployed app (including restart loops and unhealthy containers), disk, memory, DNS, the newest backup's checksum, nightly-backup scheduling and the modes of `secrets/`. Exit code 1 if anything fails, so it works from cron.
- **`logs <app> [N] [--all]`**: the last N log lines (default 100, up to 5000) of an app; `--all` adds its helper containers (for Immich: database, Redis, ML).
- **`inventory`** now shows each container's image version (when the image publisher sets one) and short image ID; `--tsv` gets two new columns at the end.
- New documents: `SECURITY.md`, `docs/BACKUP-RESTORE.md`, `docs/DEPLOYMENT.md`, `docs/TROUBLESHOOTING.md`. `tests/docs_check.sh` makes sure they exist, are linked from the README and have no broken links.

### Changed
- `tests/run.sh` and `tests/docs_check.sh` are now executable.
- No change to deploy, update, backup or restore behaviour.

## 19.4.1

### Fixed
- **Immich could crash on its first start.** It was only told to start after its database, not to wait for it, so on a cold start it hit `ECONNREFUSED`, crashed, and `deploy` reported "keeps crashing" even though Docker restarted it. Immich now waits until its Postgres and Redis report healthy, and their health checks run every 5 seconds. Redeploy Immich (`deploy immich`) to pick this up; its data and settings are untouched.

### Added
- Deploying Homarr now prints the one setting it needs: set **Usual server address** to `http://<this server's IP>` before importing apps from Docker. Without it, Homarr fills in `http://localhost:<port>` for every app. The README troubleshooting entry no longer blames only Homarr 0.x.
- **CI deploys Immich and Homarr on real Docker** (new `deploy-media` job): it checks that Immich answers `/api/server/ping` (so it found its database and Redis) and uses the database container's name, and that Homarr answers. The release job waits for it.

## 19.4.0

### Upgrading
- No action needed. The next time PatFixIt runs, an installed nightly backup script is updated automatically, so nightly backups get checksums and manifests too.
- Backups made before 19.4.0 have no `.sha256` file. `verify-backup` and `restore` still accept them and say so.
- **Maintenance → Clean up Docker no longer removes stopped containers.** It used to run `docker system prune -af`, which also deleted stopped containers that PatFixIt didn't create and the images kept for rollbacks. To remove a stopped container, use `docker rm <name>`.
- `update` exits with code 1 when an app was rolled back, couldn't be pulled, or is still down. Before, it only failed when a pull or start failed.

### Added
- **Safe updates:** `update` now updates one app at a time. It tags the image each container runs as `patfixit-previous/<container>:latest`, pulls, recreates only apps whose image changed, watches each one like a new deploy, and **rolls back to the previous image** if it crashes or turns unhealthy.
- **Backup checksums and manifests:** every backup, manual or nightly, gets `<backup>.sha256` and `<backup>.manifest` (PatFixIt version, host, size, checksum, apps, database dumps, container images), root-only.
- `verify-backup` checks the checksum and confirms every database dump in the archive decompresses. `verify-backup --full` also test-restores the backup into a scratch folder and removes it afterwards.
- `inventory [--tsv]` and **System → Docker inventory**: every container on the host with its state, health, compose project, restarts, image, and whether PatFixIt manages it. Read-only.
- `cleanup [--dry-run]`: removes images no container uses and clears the build cache.
- CI: actionlint for the workflows, a documentation check (`tests/docs_check.sh`), Dependabot for GitHub Actions, smoke tests for `update`, `inventory`, `cleanup --dry-run` and `verify-backup --full` against real containers, and a release job that publishes a GitHub release for a `v*` tag only after every other job passes.

### Fixed
- `update` pruned dangling images straight after recreating containers, which deleted each app's previous image and made a bad update impossible to roll back.
- `restore` reported success even when apps failed to start afterwards.
- Commands that need Docker reported every app as `missing` when the Docker daemon was stopped; they now say the daemon isn't running.
- `tools/release.sh`: `APPS=` is matched exactly, the pre-deploy backup gets the full check, and preflight fails if the newest backup doesn't match its checksum.
- CI: a `zcat | grep -q` check in the smoke test could fail at random under `pipefail`.
- README: the CI badge pointed at the archived private repository, and `PATFIXIT_STARTUP_WAIT` was documented as 6 seconds (it's 15).

### Changed
- Pruning old backups also removes their checksum and manifest, and refuses a keep count below 1.
- **Maintenance → Clean up Docker** and `cleanup` never touch containers, volumes or networks, keep `patfixit-previous/*` and `patfixit-rollback/*` images, show what they'd remove first, and refuse to run if Docker can't say which images are in use.


## 19.3.2

### Fixed
- `tools/release.sh preflight` crashed at the backup check, and `deploy` would have stopped after taking its backup: backup names were treated as full paths (introduced in 19.3.1)
- `preflight` reported every app with a data folder as "will change" even when a redeploy would change nothing

### Added
- CI: compose validation of all 34 apps (`tests/compose_validate.sh`), YAML lint, gitleaks secret scan of the full history (checksum-verified download), a check that the script version has a CHANGELOG section and matches the release tag, and job timeouts
- CI fails if the release preflight crashes instead of finishing its checklist

### Changed
- GitHub Actions are pinned to commit SHAs
- `patfixit-public` is the only maintained repository


## 19.3.1

### Fixed
- Deploy reported every app without a Docker healthcheck as "keeps crashing", even when it was running fine (introduced in 19.3.0)

### Added
- `tools/release.sh` for production roll-outs:
  - `preflight` — read-only checklist with PASS / WARN / FAIL: code matches the release, Docker, disk, settings, PUID, secret permissions, every compose file validated with `docker compose config`, images available for this CPU, app dependencies, database data versions, MongoDB image changes, backup age and integrity, current health, HTTP, and HTTPS certificates (`HTTPS_URLS`)
  - `deploy` — runs the preflight, asks you to type `DEPLOY <version>`, snapshots compose files, settings and the exact images now running, takes and verifies a backup, redeploys, checks that each app actually works (not just that it runs), and rolls back automatically if one doesn't
  - `verify`, `rollback [snapshot]`, `snapshots`
- CI runs the functional checks against real containers


## 19.3.0

### Upgrading
- **Admin apps become local-only on redeploy.** Portainer, Yacht, Dockhand, Dozzle, Glances, cAdvisor and Termix now listen on `ADMIN_BIND` (default `127.0.0.1`). Reach them through Nginx Proxy Manager or `ssh -L <port>:127.0.0.1:<port> you@server`. To keep the old behaviour, add `ADMIN_BIND=0.0.0.0` to `config/patfixit.env` before redeploying.
- **Watchtower stops installing updates** once redeployed: it only reports them. Add `AUTO_UPDATE=true` to `config/patfixit.env` to keep automatic updates.
- `config/patfixit.env` is no longer run as shell code. Plain `KEY=VALUE` lines keep working; anything else (commands, `export`, unknown keys) is ignored with a warning, and an unclosed quote stops the script.
- If nightly backups are set up, the nightly script is updated automatically the next time you run PatFixIt, so it also dumps databases.

### Added
- Database dumps before every backup: Postgres, Immich, MariaDB and MongoDB are dumped to `data/<app>/dumps/` while running
- `docker-compose.override.yml` support documented and pointed to from every generated compose file — your changes survive redeploys
- `ADMIN_BIND` and `AUTO_UPDATE` settings

### Changed
- Deploy watches a new app for 15 seconds instead of 6. Apps with a healthcheck (e.g. Immich) are watched up to 60 seconds and pass as soon as they report healthy; an unhealthy result now counts as a failed deploy
- `BIND_ADDR`, `ADMIN_BIND` and `DB_BIND` must be IPv4 addresses; anything else falls back to `127.0.0.1`
- CI also deploys a few real apps in Docker and checks that they stay up


## 19.2.0

### Upgrading
- Redeploy the apps that were failing: `sudo ./patfixit.sh deploy activepieces filebrowser filerise immich mongodb`
- If `config/patfixit.env` has `PUID=0` or `PGID=0` (PatFixIt run from a root login), it's changed to a normal user on the next start. Redeploy apps afterwards so they pick it up.
- Homarr 0.x installs are left on 0.x. To move to 1.x: `sudo ./patfixit.sh remove homarr && sudo mv ~/patfixit/data/homarr ~/patfixit/data/homarr-0.x && sudo ./patfixit.sh deploy homarr`, then import the old `configs` folder in Homarr's setup screen.
- Immich now stores photos in `data/immich/library` (Immich 2+ uses `/data`). The old `data/immich/upload` folder isn't used.

### Fixed
- Activepieces wouldn't start ("Host is required"): it looked for a Redis server. It now uses its built-in database and queue
- Immich crashed with "getaddrinfo EAI_AGAIN database": it was deployed without its database. It now gets Postgres, Redis and machine learning, on a network of their own
- FileRise wouldn't start ("Apache … running as root") and other apps ran as root when PatFixIt was run from a root login: `PUID`/`PGID` were 0. They now default to the first normal user, and 0 is replaced
- Filebrowser crash-looped ("can't create '/config/settings.json'"): Filebrowser 2.33+ runs as a normal user, and its folders belonged to root
- MongoDB crashed with "Illegal instruction" on CPUs without AVX, including Proxmox VMs with the default CPU type and the Raspberry Pi 4. It now falls back to MongoDB 4.4 there and says so
- A port in use could occasionally be reported as free, and the docker group check could fail, because of `grep -q` in a pipeline

### Changed
- New Homarr installs get Homarr 1.x (`ghcr.io/homarr-labs/homarr`). 0.x adds every app imported from Docker as `http://localhost:<port>` and is archived; 1.x asks for your server's address

## 19.1.0

### Upgrading
- Already using nightly backups? Run Backup & Recovery → *Set up nightly backups* once to install the safer nightly script.
- Already using Watchtower on Docker 29+? Run `sudo ./patfixit.sh deploy watchtower` so it can talk to Docker again.
- `health` now exits with code 1 when an app is down or 10 GB or less is free, and `purge`/`restore` ask for confirmation in a terminal. Scripts and cron jobs are not asked.

### Fixed
- `purge ""` deleted every app's data, and `purge ../backups` deleted all backups. Only apps PatFixIt deployed can be removed now
- `PATFIXIT_HOME` could be set to a system folder or your home folder, which Uninstall would then delete
- Apps stuck in a crash loop were reported as deployed and healthy. Each new app is now watched for 6 seconds, and its log is shown if it crashes
- Logs, status, help and other text windows were blank in a standard 80×24 terminal
- Paperless was deployed without Redis everywhere except the wizard
- Redeploying an app silently discarded edits to its compose file. The previous version is now kept as `docker-compose.yml.bak-<date>`
- Watchtower couldn't connect to Docker 29+
- A damaged archive was only noticed after a restore had stopped your apps and moved your data
- Restoring on another machine could change file ownership
- The menu wouldn't open with less than 10 GB free, so you couldn't use it to free up space
- Cancelling the wizard's app list continued to the next step
- Updates were reported as successful even when some apps failed
- A typo in `deploy` was only reported after installing Docker
- Invalid `KEEP_BACKUPS` or `MEM_LIMIT` settings, and syntax errors in the settings file, are now caught

### Added
- `verify-backup` command and menu item. New backups, including nightly ones, are checked before older ones are deleted
- `remove` and `purge` accept several apps
- `NO_COLOR` and `PATFIXIT_STARTUP_WAIT` settings
- Test suite (`tests/run.sh`), run by GitHub Actions

### Changed
- Menus and text windows fit the terminal, from small SSH windows to large screens
- "No" is preselected for purge, restore, clean-up, deleting backups and uninstall
- Docker clean-up says that it affects the whole server, not only PatFixIt
- The Docker Compose download is checked against its published checksum
- README: added updating, troubleshooting, backup checks, and notes on Homarr and Watchtower
- GitHub Actions: read-only permissions, newer checkout action, and one run per pull request update instead of two

## 19.0.0

### Removed
- Traefik reverse proxy (and its SSL/self-signed certificate handling and port-conflict logic for 80/443/8080)
- Jump Server (Ubuntu Desktop + xRDP + `Administrator`/`Password1` account)
- Prometheus, Netdata and Node Exporter (Node Exporter only fed Prometheus)
- "Security & VPN Setup" menu (UFW/Fail2ban hardening, WireGuard, SSL)
- "Cloudflare & Networking" menu (Cloudflare Tunnel, Speedtest, AdGuard)
- Background watchdog — Docker's `restart: unless-stopped` already restarts crashed apps
- Unused `MASTER_PASS` setting

### Added
- Single app catalog — every menu, category and the CLI read from one list
- Command-line mode: `deploy`, `deploy-all`, `remove`, `purge`, `status`, `backup`, `restore`, `update`, `health`, `list`
- "Choose Apps to Deploy" checklist (the wizard's "Custom" option previously called a function that didn't exist)
- Persistent data folders for every app (previously most apps lost their data on update)
- Generated random passwords stored in `secrets/credentials.env` instead of `patfixit123` / `admin`
- Databases bound to `127.0.0.1` by default
- Restore keeps your current data in `pre-restore_<date>/` instead of deleting it
- Settings for bind address, memory limit and backup retention
- GitHub Actions ShellCheck workflow

### Fixed
- Script exited on the first app because `((count++))` returns non-zero under `set -e`
- `secrets/` directory was `chmod 600`, making it unusable
- Menu options for single apps passed literal `\n`, producing broken compose files
- IP detection read the wrong field from `ip route get`
- Ports were bound to the detected IP, breaking apps whenever the IP changed
- Nightly backup script hard-coded `/root/patfixit` and appended duplicate cron entries
- Docker cleanup used `--volumes`, which could delete data
- `ntfy`, `rustdesk`, `homepage`, `glances` and `watchtower` were missing the command, environment or Docker socket they need to start
- Immich container port (2283), Portainer/Dozzle/Watchtower Docker socket access
- Fake health checks (`|| exit 0` always reported healthy) removed
- Obsolete `version:` key removed from compose files
