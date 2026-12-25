BeforeAll { Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force }

Describe 'ConvertTo-ScanPrefix' {
    It 'reads <Text> as 192.0.2' -ForEach @(
        @{ Text = '192.0.2' }, @{ Text = '192.0.2.' }, @{ Text = '192.0.2.1' }, @{ Text = '192.0.2.0/24' }
        @{ Text = '192.0.2.x' }, @{ Text = '192.0.2.*' }, @{ Text = '  192.0.2  ' }
    ) { ConvertTo-ScanPrefix $Text | Should -Be '192.0.2' }
    It 'refuses <Text>' -ForEach @(
        @{ Text = '' }, @{ Text = '192.0' }, @{ Text = '192.0.2.0/16' }, @{ Text = '300.0.2' }
        @{ Text = 'server' }, @{ Text = '192.0.2.1; reboot' }
    ) { ConvertTo-ScanPrefix $Text | Should -BeNullOrEmpty }
}

Describe 'Test-IPv4' {
    It 'accepts 192.0.2.10' { Test-IPv4 '192.0.2.10' | Should -BeTrue }
    It 'refuses <Text>' -ForEach @(
        @{ Text = '' }, @{ Text = '192.0.2' }, @{ Text = '192.0.2.256' }, @{ Text = '2001:db8::1' }, @{ Text = 'pi.example.com' }, @{ Text = '-192.0.2.1' }, @{ Text = '192.0.2.010' }, @{ Text = '0300.0.2.1' }
    ) { Test-IPv4 $Text | Should -BeFalse }
}
