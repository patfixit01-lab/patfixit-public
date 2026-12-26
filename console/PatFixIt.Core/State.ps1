# State of each device, and the rule for when it is safe to unplug.

function New-Device {
    param([string]$Name, [string]$IP, [string]$OS = 'Linux')
    [pscustomobject]@{
        Name = $Name; IP = $IP; OS = $OS
        Phase = 'Idle'; Detail = ''; LastReply = $null; LastMs = $null
        Misses = 0; TotalLost = 0; Action = 'poweroff'; WentDown = $false
        PhaseStart = [datetime]::Now
        Ping = $null; Task = $null; Row = $null
    }
}

function Set-Phase {
    param($Device, [string]$Phase, [datetime]$Now = [datetime]::Now, [string]$Detail = '')
    $Device.Phase = $Phase
    $Device.PhaseStart = $Now
    $Device.Detail = $Detail
}

# Feeds one ping result into the device state. Returns a log line, or $null.
function Update-DeviceState {
    param($Device, [bool]$Reply, [datetime]$Now, [bool]$ReferenceDown,
          [int]$MissesRequired, [int]$SettleSeconds)

    $Device.LastReply = $Reply

    if (-not $Reply -and $ReferenceDown) {
        # Our own network is down: this miss proves nothing. Start over.
        $Device.Misses = 0
        if ($Device.Phase -eq 'Settling') {
            Set-Phase $Device 'ShuttingDown' $Now
            return 'Reference host lost - countdown reset'
        }
        return $null
    }

    if ($Reply) { $Device.Misses = 0 } else { $Device.Misses++; $Device.TotalLost++ }

    switch ($Device.Phase) {
        'ShuttingDown' {
            if ($Device.Misses -ge $MissesRequired) {
                Set-Phase $Device 'Settling' $Now
                return "Ping stopped - waiting $SettleSeconds s for disk to finish"
            }
        }
        'Settling' {
            if ($Reply) {
                Set-Phase $Device 'ShuttingDown' $Now
                return 'Ping came back - countdown reset, DO NOT unplug'
            }
            if (($Now - $Device.PhaseStart).TotalSeconds -ge $SettleSeconds) {
                Set-Phase $Device 'Safe' $Now
                return 'SAFE TO UNPLUG'
            }
        }
        'Rebooting' {
            # Never reports SAFE: the device is about to write to its disk again.
            if ($Device.Misses -ge 2) { $Device.WentDown = $true }
            if ($Reply -and $Device.WentDown) {
                Set-Phase $Device 'Idle' $Now
                return 'Back online after reboot'
            }
        }
        'Safe' {
            if ($Reply) {
                Set-Phase $Device 'Idle' $Now
                return 'Device is back online'
            }
        }
    }
    return $null
}

function Test-DeviceBusy { param($D) $D.Phase -in 'Queued', 'Sending', 'ShuttingDown', 'Settling', 'Rebooting' }
function Test-CanPowerOff { param($D) ($D.Phase -in 'Idle', 'Failed') -and $D.LastReply -eq $true }

# First click arms, second click confirms. The short gap stops a double-click from confirming.
function Test-Confirm { param($ArmedAt)
    $ArmedAt -and ([datetime]::Now - $ArmedAt).TotalMilliseconds -ge 500
}
