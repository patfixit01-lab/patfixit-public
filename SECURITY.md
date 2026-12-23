# Security

## Reporting a problem

Use GitHub's **Report a vulnerability** button on this repository's *Security* tab if it is enabled. If it isn't, open an issue that says only that you have a security report, with no details, and the maintainer will arrange a private way to receive them. Please don't post secrets, tokens or exploit details in a public issue.

## What PatFixIt does for you

- **Secrets stay private.** Generated passwords and keys live in `secrets/credentials.env` (mode `600`, folder `700`) and in compose files created with `umask 077`. `diagnose` warns if these modes change.
- **Settings are data, not code.** `config/patfixit.env` is parsed as plain `KEY=VALUE` lines and is never run as shell code.
- **Small exposure by default.** Databases and admin apps (Portainer, Yacht, Dockhand, Dozzle, Glances, cAdvisor, Termix, Guacamole, and the Nginx Proxy Manager admin page) listen on `127.0.0.1` only (`DB_BIND`, `ADMIN_BIND`). Other apps listen on `BIND_ADDR` (default `0.0.0.0`). The Wazuh manager API (`55000`) also listens on `ADMIN_BIND`, with a generated password instead of the image's published default. Only Nginx Proxy Manager's ports 80 and 443 use `PROXY_BIND` (default `0.0.0.0`).
- **No published default passwords.** Where an image ships with one (Wazuh's API, Duplicati, Guacamole), PatFixIt sets a generated password instead. Duplicati is covered since 19.8.2; `diagnose` flags older installs. If Guacamole's can't be replaced before its database first starts, the deploy stops.
- **Less Docker access.** Homarr, Homepage, Dozzle and Glances get a filtered socket each, which refuses every change. Homarr and Homepage can't read passwords or logs either.
- **Safe by default on destruction.** `remove` keeps data. `purge`, `restore`, `cleanup` and `uninstall` ask first, and `restore` moves your current data aside instead of deleting it. `cleanup` never touches containers, volumes or networks.
- **Verified downloads.** The Docker Compose binary is checked against its published SHA-256 before it is installed.
- **CI checks.** Every pull request runs ShellCheck, actionlint, a gitleaks secret scan, Docker Compose validation and a smoke test that deploys real apps. GitHub Actions are pinned to commit SHAs, the workflow token is read-only, and the release job is the only one with write access.

## Things to know

- **Alerts leave the server.** With `NOTIFY_URL` set, alert text (app names, states, the backup folder path) is sent to that ntfy server. On the public `ntfy.sh`, anyone who knows the topic name can read it: use a long random topic, or your own ntfy with a token (`NOTIFY_TOKEN`). The token is kept in `config/patfixit.env` (mode `600`) and in the generated cron scripts (mode `700`), and is passed to `curl` on stdin, never on its command line.
- **Apps are served over plain HTTP.** Put them behind a VPN or a reverse proxy with HTTPS (for example Nginx Proxy Manager) before exposing anything to the internet. Vaultwarden's web vault only works over HTTPS.
- **Nginx Proxy Manager's first visitor becomes its admin.** The admin page is local-only by default. Create the account right after deploying. The proxy shares a Docker network with every PatFixIt app, databases included, so keep it updated and give its accounts strong passwords.
- **Guacamole gives remote control of other machines.** Don't forward its port. If you publish it through a proxy, add an access list.
- **A mounted Docker socket is root-equivalent.** Mounting it read-only (`:ro`) does not make the Docker API read-only. Portainer, Yacht, Dockhand and Watchtower need it to do their job, and cAdvisor can reach it. Deploy only the ones you use.
- **Dozzle and Glances can read other containers' passwords.** They get a [filtered Docker socket](docs/DOCKER-SOCKET.md) that can't change anything, but they need the container details, and those include the environment. Dozzle also reads all logs.
- **Docker is installed with the official `get.docker.com` script** (Arch uses its package manager), which Docker does not publish a checksum for. If that matters to you, install Docker yourself from your distribution's or Docker's package repository first; PatFixIt then skips the installer.
- **Duplicati can read everything PatFixIt stores**: app data, and the backups with their `secrets/`. It listens on `BIND_ADDR` like other apps.
- **Backups contain `secrets/`**, and with Nginx Proxy Manager also your TLS private keys. Treat backup archives as sensitive, and store off-site copies somewhere you trust. PatFixIt does not encrypt backups.
- **PatFixIt does not change firewalls, routers or DNS.**

## Checking your server

```bash
sudo ./patfixit.sh diagnose     # read-only: Docker, apps, restart loops, disk, DNS, backups, file modes
sudo ./patfixit.sh inventory    # every container on the host, read-only
```
