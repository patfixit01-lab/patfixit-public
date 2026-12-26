# Roadmap

Plans, not promises. Each phase is one branch and one pull request.

| Phase | Content |
|---|---|
| 1 | Console in this repository, logic separate from the window, tests and Windows CI |
| 1b | Fix the known Console problems below |
| 2 | Show and pin SSH host keys, log in with keys and ssh-agent |
| 3 | `--json` output, a fixed install path and a truly read-only mode in `patfixit.sh` |
| 4 | Console shows PatFixIt hosts: apps, health, backup age, updates |
| 5 | Console actions, and maintenance mode: back up, verify, shut down, wait for SAFE |
| Later | Command line, UniFi, network list, Proxmox (read-only first), packaging |

A central server, an agent and customer management are not planned until someone needs them.

## Known Console problems (phase 1b, unless noted)

- SAFE can be wrong when this PC loses its network and the gateway never answered ping.
- SAFE can be wrong when the SSH connection drops while the power-off command is being sent.
- The quiet period uses the wall clock, so sleep or a clock change can cut it short.
- The first connection to a device accepts any host key and then sends the password (phase 2).
- Two lost pings are enough to report a finished reboot.
- The log holds the full command text.
- The target list is built again at the confirming click.
- The check for commands that power off or change a device misses some of them.
