BeforeAll { Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force }

Describe 'Test-PowersOff' {
    It 'finds: <C>' -ForEach @(
        @{ C = 'poweroff' }, @{ C = 'sudo systemctl poweroff' }, @{ C = 'halt' }, @{ C = 'init 0' }
        @{ C = 'shutdown now' }, @{ C = 'sudo shutdown -h +5' }, @{ C = 'uptime; poweroff' }, @{ C = 'telinit 0' }, @{ C = 'shutdown -h now; echo shutdown -r' }, @{ C = 'shutdown -r +5; shutdown now' }
    ) { Test-PowersOff $C | Should -BeTrue }
    It 'allows: <C>' -ForEach @(
        @{ C = 'uptime' }, @{ C = 'sudo systemctl reboot' }, @{ C = 'shutdown -r now' }, @{ C = 'shutdown -c' }, @{ C = 'df -h' }
    ) { Test-PowersOff $C | Should -BeFalse }
}

Describe 'Test-ChangesDevice' {
    It 'asks first for: <C>' -ForEach @(
        @{ C = 'sudo reboot' }, @{ C = 'rm -rf /tmp/x' }, @{ C = 'docker restart app' }, @{ C = 'docker system prune' }, @{ C = 'mkfs.ext4 /dev/sdx' }, @{ C = 'sudo apt update && sudo apt full-upgrade' }, @{ C = 'apt-get install x' }
        @{ C = 'systemctl kexec' }, @{ C = 'telinit 6' }, @{ C = 'init 6' }, @{ C = 'echo x > /etc/fstab' }, @{ C = 'systemctl disable ssh' }, @{ C = 'chmod -R 777 /' }
    ) { Test-ChangesDevice $C | Should -BeTrue }
    It 'runs directly: <C>' -ForEach @( @{ C = 'uptime' }, @{ C = 'docker ps -a' }, @{ C = 'journalctl -p 3 -n 30' }, @{ C = 'apt list --upgradable 2>/dev/null' }, @{ C = 'ls 2>&1' } ) { Test-ChangesDevice $C | Should -BeFalse }
}

Describe 'Test-NeedsTerminal' {
    It 'opens a terminal for: <C>' -ForEach @(
        @{ C = 'top' }, @{ C = 'sudo raspi-config' }, @{ C = 'cd /tmp && nano x' }, @{ C = 'sudo apt update && sudo apt full-upgrade' }, @{ C = 'journalctl -f' }, @{ C = 'docker logs --follow app' }
    ) { Test-NeedsTerminal $C | Should -BeTrue }
    It 'runs in the panel: <C>' -ForEach @( @{ C = 'ps aux' }, @{ C = 'apt list --upgradable' }, @{ C = 'docker logs app' } ) { Test-NeedsTerminal $C | Should -BeFalse }
}

Describe 'Test-SshUser' {
    It 'accepts <U>' -ForEach @( @{ U = 'pi' }, @{ U = 'first.last' }, @{ U = 'DOMAIN\user' }, @{ U = '_svc-1' } ) { Test-SshUser $U | Should -BeTrue }
    It 'refuses <U>, which ssh.exe or a shell could misread' -ForEach @( @{ U = '' }, @{ U = '-oProxyCommand=x' }, @{ U = 'a b' }, @{ U = 'a;b' }, @{ U = '$(x)' } ) { Test-SshUser $U | Should -BeFalse }
}

Describe 'Get-CommandPreset' {
    It 'keeps the menu order and has no power-off' {
        $p = Get-CommandPreset
        @($p.Keys)[0] | Should -Be 'Health check'
        foreach ($c in $p.Values) { Test-PowersOff $c | Should -BeFalse }
    }
}

Describe 'Get-CommandLabel' {
    It 'logs a menu command by its name' { Get-CommandLabel 'df -h -x tmpfs -x devtmpfs' | Should -Be 'Disk space' }
    It 'logs only the program of another command: <C>' -ForEach @(
        @{ C = 'mysql -u root -pSECRET'; L = 'mysql (rest not logged)' }
        @{ C = 'sudo mysql -pSECRET'; L = 'sudo mysql (rest not logged)' }
        @{ C = 'uptime'; L = 'uptime' }
        @{ C = 'PASS=SECRET ./run'; L = 'custom command (not logged)' }
        @{ C = '"SECRET"'; L = 'custom command (not logged)' }
    ) { Get-CommandLabel $C | Should -Be $L }
}

Describe 'ConvertTo-LogText' {
    It 'keeps text from a device on one line' { ConvertTo-LogText "a`r`n2026-01-01 00:00:00  forged`tx" | Should -Be 'a 2026-01-01 00:00:00  forged x' }
    It 'cuts very long text' { (ConvertTo-LogText ('x' * 5000)).Length | Should -BeLessOrEqual 520 }
}
