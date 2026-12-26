# Roadmap

Plans, not promises. Each phase is one branch and one pull request.

| Phase | Content |
|---|---|
| 1 | Console in this repository, logic separate from the window, tests and Windows CI |
| 1b | Fix the cases where SAFE could be wrong, and safer confirmations |
| 2 | Show and pin SSH host keys, log in with keys and ssh-agent |
| 3 | `--json` output, a fixed install path and a truly read-only mode in `patfixit.sh` |
| 4 | Console shows PatFixIt hosts: apps, health, backup age, updates |
| 5 | Console actions, and maintenance mode: back up, verify, shut down, wait for SAFE |
| Later | Command line, UniFi, network list, Proxmox (read-only first), packaging |

A central server, an agent and customer management are not planned until someone needs them.

## Known Console problems

- The first connection to a device accepts any host key and then sends the password (phase 2).
- One password box is used for every ticked device without a saved login (phase 2).
- A reboot is recognized by an outage of 5 pings, not by asking the device. A faster reboot is reported as "No outage seen".
- The check for commands that change a device is a reminder. It can not know every command.
- The log file is never shortened.
