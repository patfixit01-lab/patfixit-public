# Docker access for Homarr, Homepage, Dozzle and Glances

The Docker socket gives full control over the server. Mounting it read-only (`:ro`) only protects the socket file, not what can be asked through it. These four apps only look, so each gets a filtered socket instead.

## How it works

- Every app has its own small proxy, `patfixit_<app>_socket` ([wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy), fixed at version 1.14.0). It lets the requests below through and refuses all others.
- The proxy has no network and no open port. It shares one volume with its app, so other containers can't reach it.
- The proxy itself does hold the real socket. It runs without extra rights and with a read-only file system.
- Watchtower doesn't move it to another version, because the version is fixed.

| App | Can ask Docker for | Can see other containers' passwords? |
|---|---|---|
| Homarr | container list, CPU and memory use | No |
| Homepage | container list, CPU and memory use | No |
| Dozzle | the same, plus container details, logs, events, server information and version | **Yes** |
| Glances | the same as Homarr, plus container details, image details and version | **Yes** |

Dozzle and Glances don't work without the container details, and those include the environment, where most generated passwords are. Dozzle also reads every log. Keep both on `ADMIN_BIND` (this machine only by default). The container list includes labels and start commands, so don't put passwords in those.

None of the four can start, stop, create or remove anything, or take files out of a container.

## What no longer works

| App | Gone | Use instead |
|---|---|---|
| Homarr | start, stop, restart and remove; container logs | Portainer or Dockhand; Dozzle |
| Dozzle | disk usage and clean-up, network and volume details; actions and shell can't be turned on (PatFixIt leaves them off) | Portainer or Dockhand |
| Homepage | Docker Swarm services | |

## Switching over

An app switches the next time you deploy it:

```bash
sudo ./patfixit.sh deploy homarr homepage dozzle glances   # only the ones you use
```

**Homepage with Docker set up in `docker.yaml`:** change the path, or Homepage loses its container status. The deploy tells you if this is needed.

```yaml
my-docker:
  socket: /run/patfixit/docker.sock   # was /var/run/docker.sock
```

```bash
sudo docker restart patfixit_homepage
```

**Homarr 0.x** keeps the direct socket, because it can't be pointed at another one. Moving to Homarr 1.x solves that.

**Your own `docker-compose.override.yml`** still counts. If it mounts `/var/run/docker.sock`, the app keeps full access.

## Switching back

Set `SOCKET_PROXY=false` in `config/patfixit.env` and deploy the app again. It gets the direct socket and its proxy is removed. The empty volume `<app>_socket` stays. For Homepage, change the path in `docker.yaml` back.

**Restoring a backup from before 20.0.0** also brings back the direct socket, because the old compose files come with it. Deploy the app again to filter it.

## Not covered

- Portainer, Yacht, Dockhand and Watchtower manage containers, so they keep the direct socket.
- cAdvisor mounts all of `/var/run` read-only, which includes the Docker socket. It listens on `ADMIN_BIND`.
