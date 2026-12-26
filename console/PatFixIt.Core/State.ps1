# State of each device, and the rule for when it is safe to unplug.

$MaxGap = 5        # seconds between two pings before we say that we were not looking
$FreshReply = 4    # seconds that a reply from another device proves that this PC sees the network

# Seconds on a clock that a time change can't move. It also runs on while the PC sleeps.
function Get-MonotonicSeconds { [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency }

function New-Device {
    param([string]$Name, [string]$IP, [string]$OS = 'Linux')
    [pscustomobject]@{
        Name = $Name; IP = $IP; OS = $OS
        Phase = 'Idle'; Detail = ''; LastReply = $null; LastMs = $null
        LastSeen = $null; LastReplyAt = $null; CanVerify = $true
        Misses = 0; QuietMisses = 0; TotalLost = 0; Action = 'poweroff'; WentDown = $false
        PhaseStart = Get-MonotonicSeconds
        Ping = $null; Task = $null; Row = $null
    }
}

function Set-Phase {
    param($Device, [string]$Phase, [double]$Now = (Get-MonotonicSeconds), [string]$Detail = '')
    $Device.Phase = $Phase
    $Device.PhaseStart = $Now
    $Device.Detail = $Detail
    $Device.QuietMisses = 0
}

# True when something else on the device's own network just replied. Without that, silence proves nothing:
# this PC may have lost its network. A gateway on another network, such as a VPN, does not count.
function Test-ReferenceUp {
    param($Device, [object[]]$Others, [double]$Now)
    $net = $Device.IP -replace '\.\d+$', ''
    foreach ($o in $Others) {
        if ($o.IP -eq $Device.IP -or ($o.IP -replace '\.\d+$', '') -ne $net) { continue }
        if ($null -ne $o.LastReplyAt -and $Now - $o.LastReplyAt -le $FreshReply) { return $true }
    }
    $false
}

# Feeds one ping result into the device state. Returns a log line, or $null.
# Now is in seconds, from Get-MonotonicSeconds.
function Update-DeviceState {
    param($Device, [bool]$Reply, [double]$Now, [bool]$ReferenceUp,
          [int]$MissesRequired, [int]$SettleSeconds)

    $gap = $null -ne $Device.LastSeen -and $Now - $Device.LastSeen -gt $MaxGap
    $Device.LastSeen = $Now
    $Device.LastReply = $Reply
    $Device.CanVerify = $Reply -or $ReferenceUp

    if (-not $Reply -and ($gap -or -not $ReferenceUp)) {
        # This PC slept, stalled or lost its network: this miss proves nothing. Start over.
        $why = if ($gap) { 'This PC was not watching for a while' } else { 'Nothing else on that network answers' }
        $Device.Misses = 0
        if ($Device.Phase -eq 'Settling') { Set-Phase $Device 'ShuttingDown' $Now; return "$why - countdown reset" }
        if ($Device.Phase -eq 'Safe') { Set-Phase $Device 'ShuttingDown' $Now; return "$why - SAFE withdrawn, checking again" }
        return $null
    }

    if ($Reply) { $Device.Misses = 0; $Device.LastReplyAt = $Now } else { $Device.Misses++; $Device.TotalLost++ }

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
            $Device.QuietMisses++
            # Time alone is not enough: a ping can take 2 s, so at least one per 3 s must really have been missed.
            if ($Now - $Device.PhaseStart -ge $SettleSeconds -and $Device.QuietMisses -ge $SettleSeconds / 3) {
                Set-Phase $Device 'Safe' $Now
                return 'SAFE TO UNPLUG'
            }
        }
        { $_ -in 'Rebooting', 'Unconfirmed' } {
            # Never reports SAFE: after a reboot the device writes to its disk again,
            # and without a confirmation we don't know that it is shutting down at all.
            if ($Device.Misses -ge $MissesRequired) { $Device.WentDown = $true }
            if ($Reply -and $Device.WentDown) {
                $text = if ($Device.Phase -eq 'Rebooting') { 'Back online after an outage' } else { 'Device is back online' }
                Set-Phase $Device 'Idle' $Now
                return $text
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
function Test-CanPowerOff { param($D) ($D.Phase -in 'Idle', 'Failed', 'Unconfirmed') -and $D.LastReply -eq $true }

# Checked again right before the command is sent, because a device can wait in the queue for a while.
function Test-JustReplied { param($D, [double]$Now = (Get-MonotonicSeconds)) $null -ne $D.LastReplyAt -and $Now - $D.LastReplyAt -le 5 }

# First click arms, second click confirms. The gap is as long as the slowest double-click Windows allows.
function Test-Confirm { param($ArmedAt)
    $null -ne $ArmedAt -and (Get-MonotonicSeconds) - $ArmedAt -ge 0.9
}
