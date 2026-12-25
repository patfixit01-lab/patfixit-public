# Roadmap

Plans, not promises. Each phase is one branch and one pull request.

| Phase | Content |
|---|---|
| 1 | Console in this repository, logic separate from the window, tests and Windows CI |
| 1b | Fix the cases where SAFE could be wrong, and safer confirmations |
| 2 | Show and pin SSH host keys, log in with keys and ssh-agent |
| 3 | `--json` output, a fixed install path and a truly read-only mode in `patfixit.sh` |
| 3b | Web Console, read-only: log in from a browser on Windows, Linux or a phone, see status and health |
| 3c | Web Console: power-off with the SAFE TO UNPLUG checks |
| 4 | Web Console shows PatFixIt hosts: apps, health, backup age, updates |
| 5 | Web Console actions, and maintenance mode: back up, verify, shut down, wait for SAFE |
| Later | Managing Windows machines, command line, UniFi, network list, Proxmox (read-only first), packaging |

An agent on each device and customer management are not planned until someone needs them.

## Web Console (planned, not built)

A small server on an always-on Linux machine in your own network does the SSH, ping and SAFE checks. Browsers only show the result. The Windows app stays as it is until the web version can do the same. Phases 4 and 5 are built for the web version only.

- **Your network or a VPN only.** It is not meant to be reached from the internet: no port forward and no public proxy host. From outside, a phone connects through a VPN first.
- **Login:** a passkey, or a password with a one-time code. Short sessions, limited attempts, a log of who did what, and a new login check before every power action.
- **SSH keys and pinned host keys only,** no stored device passwords. So phase 2 comes first.
- **SAFE keeps all its rules,** and gets three more: the server never shows SAFE for the machine it runs on, it must not get its power from the PoE switch being worked on, and a browser that loses the server stops showing SAFE at once.
- **To find out first:** whether the current logic module runs on PowerShell 7 on Linux. Today it is only tested on Windows.

## Known Console problems

- The first connection to a device accepts any host key and then sends the password (phase 2).
- One password box is used for every ticked device without a saved login (phase 2).
- A reboot is recognized by an outage of 5 pings, not by asking the device. A faster reboot is reported as "No outage seen".
- The check for commands that change a device is a reminder. It can not know every command.
- The log file is never shortened.
