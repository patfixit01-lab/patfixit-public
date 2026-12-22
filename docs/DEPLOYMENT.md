# Deploying and updating

PatFixIt never deploys anything on its own except what you run. Nothing in this repository connects to your servers.

## Update the script

```bash
cd patfixit
git pull
./patfixit.sh version
sudo ./patfixit.sh diagnose   # also refreshes the installed nightly backup and health check scripts
```

This changes the script only. Running apps are not touched until you redeploy or update them. Read the *Upgrading* notes of each version in [CHANGELOG.md](../CHANGELOG.md) first.

## Update app images

```bash
sudo ./patfixit.sh backup && sudo ./patfixit.sh verify-backup
sudo ./patfixit.sh update              # or only some apps: update jellyfin ntfy
```

`sudo ./patfixit.sh update --check` shows first what would change. Apps with a database only get another image when there is a verified backup of them from the last 24 hours; otherwise `update` makes one ([details](../README.md#updates-and-clean-up)).

`update` goes one app at a time. It tags the image each container runs as `patfixit-previous/<name>:latest` (for example `patfixit-previous/ntfy:latest`), pulls, recreates only apps whose image changed, watches each one, and puts the previous image back if it fails. Exit codes: `0` ok, `1` an app was rolled back, couldn't be pulled or is still down (the output says which).

`update` does not regenerate compose files. To apply new PatFixIt settings or a new compose layout (for example the Immich readiness fix in 19.4.1), redeploy the app: `sudo ./patfixit.sh deploy <app>`. Your data is kept. Your own compose changes belong in `docker-compose.override.yml`; the previous generated file is kept as `docker-compose.yml.bak-<date>`.

## A gated roll-out

`tools/release.sh` wraps an update in checks and a way back:

```bash
sudo tools/release.sh preflight      # read-only checklist: PASS / WARN / FAIL
sudo tools/release.sh deploy         # asks you to type "DEPLOY <version>"
sudo tools/release.sh verify         # functional check of every deployed app
sudo tools/release.sh snapshots      # list snapshots
sudo tools/release.sh rollback       # back to the last snapshot (or name one)
sudo tools/release.sh prune 3        # delete all but the newest 3 snapshots, with the old images they keep (asks first)
```

`deploy` refuses to start if a critical preflight check fails. Before changing anything it snapshots every app's compose files, your settings and the exact image each container runs, then takes and verifies a backup. After redeploying it checks each app really works (for example Immich must answer its ping API, Activepieces its API, Guacamole its database and `guacd`, Nginx Proxy Manager port 80, databases must accept connections) and rolls back by itself if a check fails.

Options (environment variables): `APPS="immich activepieces"` limits the roll-out, `HTTPS_URLS="https://photos.example.com"` also checks your proxied sites and their certificates, `NO_ROLLBACK=1` keeps the new version even if verification fails, `VERIFY_TIMEOUT=180` is the wait per app. Exit codes: `0` ok, `1` a critical check failed or the deploy was rolled back, `2` usage, `3` not confirmed.

## Rolling back

- **Images, compose files and settings:** `sudo tools/release.sh rollback`.
- **App data is not rolled back**, because an app may have changed its database during the deploy. If that happened, restore the pre-deploy backup named in the release log: `sudo ./patfixit.sh restore <backup>`.
- **One app after `update`:** a failing app is put back automatically. To do it by hand, tag the saved image back to the image named in `data/<app>/docker-compose.yml` (`docker tag patfixit-previous/<name>:latest <that image>`), then run `docker compose up -d --force-recreate --pull never` in `data/<app>/`.
- Snapshots and logs are kept in `releases/` inside your PatFixIt folder. Rollback images (`patfixit-rollback/*`) are kept by `cleanup`, so each roll-out can hold on to several GB. `sudo tools/release.sh prune` removes old snapshots together with their images.
- Apps deployed after the snapshot keep running and stay listed.

## Before and after

1. `sudo ./patfixit.sh diagnose` before you start: fix any failure first.
2. Back up and run `verify-backup`.
3. Update or deploy.
4. `sudo ./patfixit.sh diagnose` and `sudo ./patfixit.sh logs <app>` for anything that isn't `running`.
