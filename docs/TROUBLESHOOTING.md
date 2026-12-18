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

**Low disk.** `sudo ./patfixit.sh cleanup --dry-run` lists unused images; `sudo ./patfixit.sh cleanup` removes them (never containers or volumes).

**Settings file "has a syntax error".** `sudo bash -n ~/patfixit/config/patfixit.env` shows the line.

More entries (ports, FileRise, Filebrowser, MongoDB, admin apps on 127.0.0.1) are in the [README troubleshooting table](../README.md#troubleshooting).
