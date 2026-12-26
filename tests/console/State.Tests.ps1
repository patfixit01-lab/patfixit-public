BeforeAll {
    Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force

    # One result per second: '.' = reply, 'x' = no reply while another device on that network answers,
    # 'n' = no reply and nothing else on that network answers either
    function Send-Pings {
        param($Device, [string]$Pattern)
        foreach ($c in $Pattern.ToCharArray()) {
            $script:Now += 1
            Update-DeviceState -Device $Device -Reply ($c -eq '.') -Now $script:Now -ReferenceUp ($c -ne 'n') -MissesRequired 5 -SettleSeconds 30
        }
    }
    function New-TestDevice {
        param([string]$Phase)
        $script:Now = 1000.0
        $d = New-Device -Name 'test' -IP '192.0.2.10'
        $d.LastSeen = $script:Now
        Set-Phase $d $Phase $script:Now
        $d
    }
}

Describe 'Safe shutdown' {
    It 'needs 5 missed pings, then 30 quiet seconds' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d 'xxxx';       $d.Phase | Should -Be 'ShuttingDown'
        $null = Send-Pings $d 'x';          $d.Phase | Should -Be 'Settling'
        $null = Send-Pings $d ('x' * 29);   $d.Phase | Should -Be 'Settling'
        Send-Pings $d 'x' | Should -Be 'SAFE TO UNPLUG'
        $d.Phase | Should -Be 'Safe'
    }
    It 'counts only misses in a row' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d 'xxxx.xxxx'
        $d.Phase | Should -Be 'ShuttingDown'
    }
    It 'starts over when a reply comes during the countdown' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d ('xxxxx' + 'x' * 29)
        Send-Pings $d '.' | Should -Match 'DO NOT unplug'
        $d.Phase | Should -Be 'ShuttingDown'
        $null = Send-Pings $d ('xxxxx' + 'x' * 29)
        $d.Phase | Should -Be 'Settling'
    }
    It 'takes SAFE away when the device answers again' {
        $d = New-TestDevice 'Safe'
        Send-Pings $d '.' | Should -Be 'Device is back online'
        $d.Phase | Should -Be 'Idle'
    }
    It 'never shows SAFE without a confirmed power-off: <Phase>' -ForEach @(
        @{ Phase = 'Idle' }, @{ Phase = 'Queued' }, @{ Phase = 'Sending' }, @{ Phase = 'Failed' }, @{ Phase = 'Rebooting' }, @{ Phase = 'Unconfirmed' }
    ) {
        $d = New-TestDevice $Phase
        $null = Send-Pings $d ('x' * 300)
        $d.Phase | Should -Be $Phase
    }
}

Describe 'Safe shutdown when this PC cannot see the network' {
    It 'starts over when the network goes away' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d ('xxxxx' + 'x' * 20)
        Send-Pings $d 'n' | Should -Match 'countdown reset'
        $d.Phase | Should -Be 'ShuttingDown'
        $d.Misses | Should -Be 0
        $d.CanVerify | Should -BeFalse
    }
    It 'never reaches SAFE when nothing else ever answers' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d ('n' * 300)
        $d.Phase | Should -Be 'ShuttingDown'
    }
    It 'takes SAFE away, and gives it back only after a full new check' {
        $d = New-TestDevice 'Safe'
        Send-Pings $d 'n' | Should -Match 'SAFE withdrawn'
        $d.Phase | Should -Be 'ShuttingDown'
        $null = Send-Pings $d ('xxxxx' + 'x' * 29); $d.Phase | Should -Be 'Settling'
        $null = Send-Pings $d 'x';                  $d.Phase | Should -Be 'Safe'
    }
}

Describe 'Safe shutdown when this PC slept or stalled' {
    It 'does not count the time asleep as quiet time' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d 'xxxxxx'
        $d.Phase | Should -Be 'Settling'
        $script:Now += 3600
        Send-Pings $d 'x' | Should -Match 'countdown reset'
        $d.Phase | Should -Be 'ShuttingDown'
        $null = Send-Pings $d ('xxxx' + 'x' * 29); $d.Phase | Should -Not -Be 'Safe'
    }
    It 'takes SAFE away after a gap, because the device may have started' {
        $d = New-TestDevice 'Safe'
        $null = Send-Pings $d 'x'; $d.Phase | Should -Be 'Safe'
        $script:Now += 600
        Send-Pings $d 'x' | Should -Match 'SAFE withdrawn'
        $d.Phase | Should -Be 'ShuttingDown'
    }
    It 'accepts pings that take two seconds each' {
        $d = New-TestDevice 'ShuttingDown'
        foreach ($i in 1..60) {
            $script:Now += 2
            $null = Update-DeviceState -Device $d -Reply $false -Now $script:Now -ReferenceUp $true -MissesRequired 5 -SettleSeconds 30
        }
        $d.Phase | Should -Be 'Safe'
    }
    It 'needs enough pings, not only enough time' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d 'xxxxx'
        foreach ($i in 1..7) {
            $script:Now += 4.5
            $null = Update-DeviceState -Device $d -Reply $false -Now $script:Now -ReferenceUp $true -MissesRequired 5 -SettleSeconds 30
        }
        $d.Phase | Should -Be 'Settling'
    }
    It 'has a clock that does not follow the Windows clock' {
        $a = Get-MonotonicSeconds
        Start-Sleep -Milliseconds 50
        $b = Get-MonotonicSeconds
        $b | Should -BeOfType [double]
        $b - $a | Should -BeGreaterThan 0.03
        $b - $a | Should -BeLessThan 10
    }
}

Describe 'Reboot' {
    It 'reports a finished reboot after a real outage, never SAFE' {
        $d = New-TestDevice 'Rebooting'
        $null = Send-Pings $d '..xxxxx'
        Send-Pings $d '.' | Should -Match '^Back online'
        $d.Phase | Should -Be 'Idle'
    }
    It 'does not call two lost pings a reboot' {
        $d = New-TestDevice 'Rebooting'
        $null = Send-Pings $d '..xx...xxx..'
        $d.Phase | Should -Be 'Rebooting'
        $d.WentDown | Should -BeFalse
    }
    It 'does not count lost pings while this PC has no network' {
        $d = New-TestDevice 'Rebooting'
        $null = Send-Pings $d 'nnnnnnnnnn.'
        $d.Phase | Should -Be 'Rebooting'
    }
}

Describe 'Unconfirmed power-off' {
    It 'goes back to normal when the device answers after an outage' {
        $d = New-TestDevice 'Unconfirmed'
        $null = Send-Pings $d '..xxxxx'
        Send-Pings $d '.' | Should -Match 'back online'
        $d.Phase | Should -Be 'Idle'
    }
}

Describe 'Test-CanPowerOff' {
    It 'is <Expected> for phase <Phase> with last reply <Reply>' -ForEach @(
        @{ Phase = 'Idle';         Reply = $true;  Expected = $true }
        @{ Phase = 'Failed';       Reply = $true;  Expected = $true }
        @{ Phase = 'Unconfirmed';  Reply = $true;  Expected = $true }
        @{ Phase = 'Unconfirmed';  Reply = $false; Expected = $false }
        @{ Phase = 'Idle';         Reply = $false; Expected = $false }
        @{ Phase = 'Idle';         Reply = $null;  Expected = $false }
        @{ Phase = 'ShuttingDown'; Reply = $true;  Expected = $false }
        @{ Phase = 'Safe';         Reply = $false; Expected = $false }
    ) {
        $d = New-TestDevice $Phase
        $d.LastReply = $Reply
        Test-CanPowerOff $d | Should -Be $Expected
    }
}

Describe 'Test-JustReplied' {
    It 'is true only for a reply in the last 5 seconds' {
        $d = New-Device -Name 'test' -IP '192.0.2.10'
        Test-JustReplied $d 1000 | Should -BeFalse
        $d.LastReplyAt = 1000
        Test-JustReplied $d 1004 | Should -BeTrue
        Test-JustReplied $d 1006 | Should -BeFalse
    }
    It 'is set by a reply' {
        $d = New-TestDevice 'Idle'
        $null = Send-Pings $d '.x'
        $d.LastReplyAt | Should -Be 1001
    }
}

Describe 'Test-ReferenceUp' {
    BeforeAll {
        function New-Seen { param([string]$IP, $At) $d = New-Device -Name $IP -IP $IP; $d.LastReplyAt = $At; $d }
    }
    It 'accepts a gateway or other device on the same network that just replied' {
        $d = New-Seen '192.0.2.10' $null
        Test-ReferenceUp $d @($d, (New-Seen '192.0.2.1' 999)) 1000 | Should -BeTrue
    }
    It 'refuses: <Why>' -ForEach @(
        @{ Why = 'nothing else';              IP = $null;         At = $null }
        @{ Why = 'never replied';             IP = '192.0.2.1';   At = $null }
        @{ Why = 'replied too long ago';      IP = '192.0.2.1';   At = 990 }
        @{ Why = 'another network, e.g. VPN'; IP = '198.51.100.1'; At = 1000 }
        @{ Why = 'the device itself';         IP = '192.0.2.10';  At = 1000 }
    ) {
        $d = New-Seen '192.0.2.10' $null
        $list = @($d); if ($IP) { $list += New-Seen $IP $At }
        Test-ReferenceUp $d $list 1000 | Should -BeFalse
    }
}

Describe 'Test-DeviceBusy' {
    It 'is <Expected> for <Phase>' -ForEach @(
        @{ Phase = 'Queued'; Expected = $true }, @{ Phase = 'Sending'; Expected = $true }, @{ Phase = 'ShuttingDown'; Expected = $true }
        @{ Phase = 'Settling'; Expected = $true }, @{ Phase = 'Rebooting'; Expected = $true }, @{ Phase = 'Unconfirmed'; Expected = $false }
        @{ Phase = 'Idle'; Expected = $false }, @{ Phase = 'Safe'; Expected = $false }, @{ Phase = 'Failed'; Expected = $false }
    ) { Test-DeviceBusy (New-TestDevice $Phase) | Should -Be $Expected }
}

Describe 'Test-Confirm' {
    It 'refuses a click that was never armed' { Test-Confirm $null | Should -BeFalse }
    It 'refuses the slowest double-click Windows allows (900 ms)' { Test-Confirm ((Get-MonotonicSeconds) - 0.8) | Should -BeFalse }
    It 'accepts a deliberate second click' { Test-Confirm ((Get-MonotonicSeconds) - 1.2) | Should -BeTrue }
}
