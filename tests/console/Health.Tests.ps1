BeforeAll { Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force }

Describe 'ConvertFrom-HealthText' {
    It 'reads a Raspberry Pi' {
        $h = ConvertFrom-HealthText "T=48312`nL=0.52`nC=4`nM=37`nD=61`nU=183845`nV=throttled=0x0`nN=Raspberry Pi 4 Model B Rev 1.4"
        $h.Temp | Should -Be 48
        $h.Cpu | Should -Be 13
        $h.Mem | Should -Be 37
        $h.Disk | Should -Be 61
        $h.Up | Should -Be '2 d 3 h'
        $h.Power | Should -BeNullOrEmpty
        $h.Model | Should -Be 'Raspberry Pi 4 B'
    }
    It 'accepts Windows line endings' { (ConvertFrom-HealthText "U=60`r`nM=10`r`n").Mem | Should -Be 10 }
    It 'leaves out what the host does not have' {
        $h = ConvertFrom-HealthText "T=`nL=1.00`nC=2`nU=300`nV=`nN="
        $h.Temp | Should -BeNullOrEmpty
        $h.Cpu | Should -Be 50
        $h.Up | Should -Be '5 min'
        $h.Model | Should -BeNullOrEmpty
    }
    It 'returns nothing for text that is not a health answer' {
        ConvertFrom-HealthText 'Error: Permission denied (password).' | Should -BeNullOrEmpty
        ConvertFrom-HealthText '' | Should -BeNullOrEmpty
    }
    It 'survives nonsense from a device: <T>' -ForEach @(
        @{ T = "U=60`nL=1`nC=0" }, @{ T = "U=60`nM=99999999999" }, @{ T = "U=60`nT=abc`nD=x" }
        @{ T = "U=60`nV=0xFFFFFFFFFFFFFFFFFFFF" }, @{ T = 'U=1e400' }, @{ T = 'U=nope' }
    ) { { ConvertFrom-HealthText $T } | Should -Not -Throw }
    It 'explains power flags <Flags>' -ForEach @(
        @{ Flags = '0x50005'; Text = 'LOW VOLTAGE NOW*' }
        @{ Flags = '0x50000'; Text = 'Low voltage since boot.' }
        @{ Flags = '0x4';     Text = 'CPU is throttled now.' }
        @{ Flags = '0x0';     Text = '' }
    ) { (ConvertFrom-HealthText "U=60`nV=throttled=$Flags").Power | Should -BeLike $Text }
    It 'reads decimals the same way in a culture with decimal commas' {
        $old = [Globalization.CultureInfo]::CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]'de-DE'
            (ConvertFrom-HealthText "U=60`nL=1.50`nC=2").Cpu | Should -Be 75
        }
        finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
    }
}

Describe 'Get-HealthCommand' {
    It 'has no carriage returns, which a Linux shell would choke on' { Get-HealthCommand | Should -Not -Match "`r" }
}
