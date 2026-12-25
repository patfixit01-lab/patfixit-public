# PatFixIt Console

A Windows app that shuts down Linux devices over SSH and tells you when the evidence says it is safe to unplug them.

> **Do not rely on SAFE TO UNPLUG yet.** It can be shown wrongly when this PC loses its network, when the SSH connection drops while the command is being sent, or when the PC sleeps or its clock jumps. See [the roadmap](../docs/ROADMAP.md). Even when that is fixed, SAFE is strong evidence and not a guarantee: ping cannot see the disk.

## Start

You need Windows with PowerShell 5.1 or 7. The app offers to install Posh-SSH, which it uses to log in with a password.

1. Copy `devices.example.json` to `devices.local.json` and fill in your own devices. Git ignores that file. This step is optional: you can also scan your network.
2. Double-click `Start-PoE-SafeShutdown.cmd`.

`devices.local.json` is read for the first device list and by the **My Pis** button. After that, the app remembers its list in `%LOCALAPPDATA%\PoE-SafeShutdown`. The log is there too. **The log contains the full text of the commands you run**, so do not type secrets in a command.

## Files

| File | What it holds |
|---|---|
| `PoE-SafeShutdown.ps1` | The window |
| `PatFixIt.Core/` | The logic without a window: device state, SSH, scan, health, command checks, config |
| `../tests/console/` | Tests for the logic |

## Test

```powershell
Install-Module Pester -RequiredVersion 6.3.0 -Scope CurrentUser -Force -SkipPublisherCheck
Import-Module Pester -RequiredVersion 6.3.0
Invoke-Pester tests/console
```
