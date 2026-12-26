BeforeAll {
    Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force
    $script:Console = "$PSScriptRoot/../../console"
    function Write-Config { param([string]$Json) $f = Join-Path $TestDrive 'devices.local.json'; Set-Content -Path $f -Value $Json -Encoding ASCII; $f }
}

Describe 'Import-DeviceConfig' {
    It 'returns nothing when there is no file' { @(Import-DeviceConfig (Join-Path $TestDrive 'none.json')).Count | Should -Be 0 }
    It 'reads one device as a list of one' {
        $d = @(Import-DeviceConfig (Write-Config '{"devices":[{"name":"pi-1","ip":"192.0.2.11","user":"pi"}]}'))
        $d.Count | Should -Be 1
        $d[0].Name | Should -Be 'pi-1'
        $d[0].IP | Should -Be '192.0.2.11'
        $d[0].User | Should -Be 'pi'
    }
    It 'accepts an empty list' { @(Import-DeviceConfig (Write-Config '{"devices":[]}')).Count | Should -Be 0 }
    It 'uses the address when there is no name' { @(Import-DeviceConfig (Write-Config '{"devices":[{"ip":"192.0.2.11"}]}'))[0].Name | Should -Be '192.0.2.11' }
    It 'says which file is not valid JSON' { { Import-DeviceConfig (Write-Config '{"devices":[') } | Should -Throw '*devices.local.json*' }
    It 'names the wrong address' { { Import-DeviceConfig (Write-Config '{"devices":[{"name":"a","ip":"192.0.2.999"}]}') } | Should -Throw '*192.0.2.999*' }
    It 'refuses a user name that ssh could misread' { { Import-DeviceConfig (Write-Config '{"devices":[{"name":"a","ip":"192.0.2.11","user":"-oX"}]}') } | Should -Throw '*-oX*' }
}

Describe 'What is in the repository' {
    It 'has a working example that uses documentation addresses only' {
        $d = @(Import-DeviceConfig "$Console/devices.example.json")
        $d.Count | Should -BeGreaterThan 0
        foreach ($x in $d) { $x.IP | Should -BeLike '192.0.2.*' }
    }
    It 'keeps every script plain ASCII, for Windows PowerShell 5.1' {
        $files = Get-ChildItem $Console, $PSScriptRoot -Recurse -Include *.ps1, *.psm1, *.psd1, *.cmd
        $bad = @($files | Where-Object { [IO.File]::ReadAllText($_.FullName) -match '[^\x00-\x7F]' })
        ($bad | ForEach-Object Name) -join ', ' | Should -BeNullOrEmpty
    }
}
