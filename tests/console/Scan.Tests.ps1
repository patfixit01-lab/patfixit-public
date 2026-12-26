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

Describe 'Get-LocalNetwork' {
    BeforeAll {
        # Takes over 5 seconds on a PC with several adapters, with nothing on the screen.
        Mock Get-NetIPConfiguration -ModuleName PatFixIt.Core { throw 'too slow to use at the start' }
        Mock Get-NetIPAddress -ModuleName PatFixIt.Core { [pscustomobject]@{ IPAddress = "192.0.2.$InterfaceIndex" } }
    }
    It 'finds the gateway and the network without the slow lookup' {
        Mock Get-NetRoute -ModuleName PatFixIt.Core { [pscustomobject]@{ NextHop = '192.0.2.1'; InterfaceIndex = 7; RouteMetric = 0; InterfaceMetric = 25 } }
        $n = Get-LocalNetwork
        $n.Gateways | Should -Be '192.0.2.1'
        $n.Prefix | Should -Be '192.0.2'
    }
    It 'lists every gateway once, the preferred one first' {
        Mock Get-NetRoute -ModuleName PatFixIt.Core {
            [pscustomobject]@{ NextHop = '198.51.100.1'; InterfaceIndex = 8; RouteMetric = 0; InterfaceMetric = 50 }
            [pscustomobject]@{ NextHop = '192.0.2.1'; InterfaceIndex = 7; RouteMetric = 0; InterfaceMetric = 25 }
            [pscustomobject]@{ NextHop = '192.0.2.1'; InterfaceIndex = 9; RouteMetric = 0; InterfaceMetric = 60 }
        }
        (Get-LocalNetwork).Gateways -join ' ' | Should -Be '192.0.2.1 198.51.100.1'
    }
    It 'ignores a VPN route without a gateway' {
        Mock Get-NetRoute -ModuleName PatFixIt.Core { [pscustomobject]@{ NextHop = '0.0.0.0'; InterfaceIndex = 7; RouteMetric = 0; InterfaceMetric = 5 } }
        (Get-LocalNetwork).Gateways | Should -BeNullOrEmpty
    }
    It 'still answers without a network' {
        Mock Get-NetRoute -ModuleName PatFixIt.Core { throw 'No matching objects found' }
        $n = Get-LocalNetwork
        $n.Gateways | Should -BeNullOrEmpty
        $n.Prefix | Should -Be '192.168.1'
    }
}
