# PatFixIt Console

A Windows app that shuts down Linux devices over SSH and tells you when the evidence says it is safe to unplug them.

> **SAFE TO UNPLUG is strong evidence, not a guarantee.** Ping cannot see the disk, and it has only had one round of manual tests on a real device. Check the lights before you pull the cable.

## Start

You need Windows with PowerShell 5.1 or 7. The app offers to install Posh-SSH, which it uses to log in with a password.

1. Copy `devices.example.json` to `devices.local.json` and fill in your own devices. Git ignores that file. This step is optional: you can also scan your network.
2. Double-click `Start-PoE-SafeShutdown.cmd`.

`devices.local.json` is read for the first device list and by the **My Pis** button. After that, the app remembers its list in `%LOCALAPPDATA%\PoE-SafeShutdown`. The log is there too. The log names the commands you run, but not their full text. A command can still show up in the device's own history, so do not type secrets in one.

## When it says SAFE TO UNPLUG

All of these must be true:

1. The device answered ping within 5 seconds before the command was sent.
2. It confirmed the power-off over SSH. If the connection drops first, the card says **Not confirmed** and never turns SAFE.
3. It then missed 5 pings in a row, and stayed quiet for 30 more seconds.
4. All that time, something else on the same network answered this PC: the gateway, or another device in your list with the same first three numbers in its address. Otherwise the card says **Cannot verify**.

If this PC sleeps, stalls or loses that network, the countdown starts again, and a SAFE that was already shown is taken away until it is checked again.

If your gateway does not answer ping, add another device on that network that stays on.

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
