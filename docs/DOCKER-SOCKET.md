# Docker socket access: review and proposal

Status: **review only**. Nothing described under "Proposal" is implemented, and the proposal has not been tested.

## Why it matters

Anything that can talk to `/var/run/docker.sock` can start a container that mounts the whole host, so it is effectively root on the machine. Mounting the socket **read-only (`:ro`) does not change that**: `:ro` only stops the socket file from being replaced; the Docker API behind it still accepts create, exec and delete calls.

## What PatFixIt mounts today (from `app_opts` in `patfixit.sh`)

| App | Mount | Needs to change things? | Listens on |
|---|---|---|---|
| portainer | docker.sock (rw) | yes, it is a Docker manager | `ADMIN_BIND` (127.0.0.1) |
| yacht | docker.sock (rw) | yes, it is a Docker manager | `ADMIN_BIND` |
| dockhand | docker.sock (rw) | yes, it is a Docker manager | `ADMIN_BIND` |
| watchtower | docker.sock (rw) | yes, it pulls and recreates containers | no port |
| homarr | docker.sock `:ro` | no, it only lists containers | `BIND_ADDR` (all interfaces by default) |
| homepage | docker.sock `:ro` | no, it only reads container state | `BIND_ADDR` |
| dozzle | docker.sock `:ro` | no, it reads logs | `ADMIN_BIND` |
| glances | docker.sock `:ro`, `pid: host` | no, it reads stats | `ADMIN_BIND` |
| cadvisor | `/`, `/var/run`, `/var/lib/docker`, `/sys` read-only | no | `ADMIN_BIND` |

Findings:

1. **homarr and homepage are the weakest spots.** They only need to read, but they sit on `BIND_ADDR` (all interfaces unless you changed it) while holding a socket that is root-equivalent. A bug or a weak login there is a path to the host.
2. cadvisor mounts `/var/run` (which contains `docker.sock`) and `/var/lib/docker`, so it can reach the socket path too.
3. The four managers (portainer, yacht, dockhand, watchtower) really do need write access; a proxy can't remove that need. The existing protection is `ADMIN_BIND=127.0.0.1` plus their own logins.
4. **watchtower**: the catalog deploys `containrrr/watchtower:latest`. That project's repository was archived in December 2025, so it receives no more fixes, and `update` (with rollback) in PatFixIt already covers the same job more safely. Decision for you: drop it from the catalog, or switch to a maintained fork. Neither has been done.

## Proposal (not implemented)

Run one small read-only proxy between the socket and the apps that only read, for example the community image `tecnativa/docker-socket-proxy`. The proxy holds the real socket; apps get a TCP endpoint on the private `patfixit_net` network that only allows the read calls they need (for example `CONTAINERS=1`, with write calls such as `POST` left off).

Sketch:

- New catalog app `socket-proxy` (no published port, only on `patfixit_net`, socket mounted `:ro`, `POST=0`, `CONTAINERS=1`, everything else off).
- homarr, homepage, dozzle and glances point at `tcp://patfixit_socket-proxy:2375` instead of mounting the socket.
- portainer, yacht, dockhand and watchtower keep their direct mount.
- Existing installs keep working: the change would apply only when an app is redeployed, and `restore` is unaffected.

Open questions before building it (your call):

1. Is a new third-party image acceptable in the catalog? It would need a pinned version and a digest.
2. Dozzle and Glances need more API endpoints than a plain "read containers" rule; each must be tested to see which flags they need. This has **not** been tested here.
3. Homarr's Docker integration must be reconfigured by hand to use a TCP host. Redeploying alone would not do that, so it needs a documented migration step.
4. Should it be opt-in (`SOCKET_PROXY=true` in `patfixit.env`) at first? That is the safe default.

## What you can do today without any code change

- Keep `BIND_ADDR=127.0.0.1` and reach homarr and homepage through Nginx Proxy Manager with an access list or Cloudflare Access in front, so they are not open on the LAN.
- Leave `ADMIN_BIND=127.0.0.1` as it is and use an SSH tunnel or the reverse proxy for the admin apps.
- Run `sudo ./patfixit.sh inventory` to confirm what is listening, and `sudo ./patfixit.sh diagnose` after changes.
