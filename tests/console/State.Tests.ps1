BeforeAll {
    Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force
    $script:T0 = [datetime]'2026-01-01 12:00:00'

    # Feeds one result per second: '.' = reply, 'x' = no reply, 'n' = no reply while this PC has no network
    function Send-Pings {
        param($Device, [string]$Pattern)
        foreach ($c in $Pattern.ToCharArray()) {
            $script:Now = $script:Now.AddSeconds(1)
            Update-DeviceState -Device $Device -Reply ($c -eq '.') -Now $script:Now -ReferenceDown ($c -eq 'n') -MissesRequired 5 -SettleSeconds 30
        }
    }
    function New-TestDevice {
        param([string]$Phase)
        $script:Now = $script:T0
        $d = New-Device -Name 'test' -IP '192.0.2.10'
        Set-Phase $d $Phase $script:T0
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
    It 'starts over when this PC loses its network' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d ('xxxxx' + 'x' * 20)
        Send-Pings $d 'n' | Should -Match 'countdown reset'
        $d.Phase | Should -Be 'ShuttingDown'
        $d.Misses | Should -Be 0
    }
    It 'never reaches SAFE while this PC has no network' {
        $d = New-TestDevice 'ShuttingDown'
        $null = Send-Pings $d ('n' * 300)
        $d.Phase | Should -Be 'ShuttingDown'
    }
    It 'takes SAFE away when the device answers again' {
        $d = New-TestDevice 'Safe'
        Send-Pings $d '.' | Should -Be 'Device is back online'
        $d.Phase | Should -Be 'Idle'
    }
    It 'never shows SAFE without a power-off: <Phase>' -ForEach @(
        @{ Phase = 'Idle' }, @{ Phase = 'Queued' }, @{ Phase = 'Sending' }, @{ Phase = 'Failed' }, @{ Phase = 'Rebooting' }
    ) {
        $d = New-TestDevice $Phase
        $null = Send-Pings $d ('x' * 300)
        $d.Phase | Should -Be $Phase
    }
    It 'reports a finished reboot, never SAFE' {
        $d = New-TestDevice 'Rebooting'
        $null = Send-Pings $d '..xxxxx'
        Send-Pings $d '.' | Should -Be 'Back online after reboot'
        $d.Phase | Should -Be 'Idle'
    }
}

Describe 'Test-CanPowerOff' {
    It 'is <Expected> for phase <Phase> with last reply <Reply>' -ForEach @(
        @{ Phase = 'Idle';         Reply = $true;  Expected = $true }
        @{ Phase = 'Failed';       Reply = $true;  Expected = $true }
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

Describe 'Test-DeviceBusy' {
    It 'is <Expected> for <Phase>' -ForEach @(
        @{ Phase = 'Queued'; Expected = $true }, @{ Phase = 'Sending'; Expected = $true }, @{ Phase = 'ShuttingDown'; Expected = $true }
        @{ Phase = 'Settling'; Expected = $true }, @{ Phase = 'Rebooting'; Expected = $true }
        @{ Phase = 'Idle'; Expected = $false }, @{ Phase = 'Safe'; Expected = $false }, @{ Phase = 'Failed'; Expected = $false }
    ) { Test-DeviceBusy (New-TestDevice $Phase) | Should -Be $Expected }
}

Describe 'Test-Confirm' {
    It 'refuses a click that was never armed' { Test-Confirm $null | Should -BeFalse }
    It 'refuses a double-click' { Test-Confirm ([datetime]::Now.AddMilliseconds(-100)) | Should -BeFalse }
    It 'accepts a deliberate second click' { Test-Confirm ([datetime]::Now.AddSeconds(-1)) | Should -BeTrue }
}
