# Runs the real power-off job against a fake Posh-SSH, so every answer a device can give is covered.
BeforeAll {
    Import-Module "$PSScriptRoot/../../console/PatFixIt.Core/PatFixIt.Core.psd1" -Force
    $script:OldPath = $env:PSModulePath
    $dir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'Posh-SSH')
    Set-Content -Path (Join-Path $dir 'Posh-SSH.psm1') -Encoding ASCII -Value @'
function New-SSHSession { param($ComputerName, $Credential, [switch]$AcceptKey, $ConnectionTimeout)
    # Like the real one: the file with known host keys can be open only once.
    if ($env:FAKE_KEYS) { $f = [IO.File]::Open($env:FAKE_KEYS, "OpenOrCreate", "ReadWrite", "None"); Start-Sleep -Milliseconds 300; $f.Dispose() }
    [pscustomobject]@{ Id = 1 }
}
function Remove-SSHSession { param($SSHSession) }
function Invoke-SSHCommand { param($SSHSession, [string]$Command, $TimeOut)
    Add-Content -Path $env:FAKE_LOG -Value $Command
    if ($Command -match 'id -u') { return [pscustomobject]@{ Output = @("UID=$env:FAKE_UID", $(if ($env:FAKE_NOPASS) { 'NOPASS' })); ExitStatus = 0 } }
    if ($Command -eq 'sync') { if ($env:FAKE_CASE -eq 'sync-slow') { throw 'Operation has timed out.' }; return [pscustomobject]@{ Output = @(); ExitStatus = 0 } }
    switch ($env:FAKE_CASE) {
        'ok'      { [pscustomobject]@{ Output = @('PFX_OK'); ExitStatus = 0 } }
        'drop'    { throw 'An established connection was aborted by the server.' }
        'timeout' { throw 'Operation has timed out.' }
        'nostatus' { [pscustomobject]@{ Output = @(); ExitStatus = $null } }
        'refused' { [pscustomobject]@{ Output = @(); ExitStatus = 1 } }
    }
}
function New-SSHShellStream { param($SSHSession)
    $s = [pscustomobject]@{ Step = 0 }
    $s | Add-Member ScriptMethod WriteLine { param($t) if ($this.Step -eq 0) { Add-Content -Path $env:FAKE_LOG -Value $t } }
    $s | Add-Member ScriptMethod Dispose { }
    $s | Add-Member ScriptMethod Expect { param($r, $t)
        $this.Step++
        if ($this.Step -eq 1) { return 'PFX_SUDO:' }
        switch ($env:FAKE_CASE) { 'ok' { 'PFX_OK' } 'drop' { throw 'The session is not open: connection closed' } 'timeout' { $null } 'refused' { 'PFX_SUDO:' } }
    }
    $s
}
'@
    $env:PSModulePath = "$TestDrive$([IO.Path]::PathSeparator)$env:PSModulePath"
    $env:FAKE_LOG = Join-Path $TestDrive 'commands.txt'
    $script:Cred = New-Object pscredential('user', (New-Object securestring))

    function Invoke-Job {
        param([string]$Case, [string]$Login = 'root', [string]$OS = 'Linux', [string]$Action = 'poweroff')
        $env:FAKE_CASE = $Case
        $env:FAKE_UID = if ($Login -eq 'root') { '0' } else { '1000' }
        $env:FAKE_NOPASS = if ($Login -eq 'nopass') { '1' } else { '' }
        Set-Content -Path $env:FAKE_LOG -Value ''
        $job = Start-ShutdownJob '192.0.2.10' $Cred $OS $Action
        $null = $job.Handle.AsyncWaitHandle.WaitOne(20000)
        @($job.PS.EndInvoke($job.Handle))[-1]
        $job.PS.Dispose()
    }
}
AfterAll {
    $env:PSModulePath = $script:OldPath
    'FAKE_LOG', 'FAKE_KEYS', 'FAKE_CASE', 'FAKE_UID', 'FAKE_NOPASS' | ForEach-Object { Remove-Item "Env:$_" -ErrorAction SilentlyContinue }
}

Describe 'Power-off job as <Login>' -ForEach @( @{ Login = 'root' }, @{ Login = 'nopass' }, @{ Login = 'password' } ) {
    It 'is confirmed only when the device says so' { (Invoke-Job 'ok' $Login).Result | Should -Be 'Confirmed' }
    It 'is not confirmed when <Case>' -ForEach @( @{ Case = 'drop' }, @{ Case = 'timeout' } ) {
        $r = Invoke-Job $Case $Login
        $r.Result | Should -Be 'Unconfirmed'
        $r.LoggedIn | Should -BeTrue
    }
    It 'failed when the device refused' { (Invoke-Job 'refused' $Login).Result | Should -Be 'Failed' }
}

Describe 'Power-off job' {
    It 'is not confirmed without an exit status' { (Invoke-Job 'nostatus').Result | Should -Be 'Unconfirmed' }
    It 'writes the disk first, and does not power off when that hangs' {
        $r = Invoke-Job 'sync-slow'
        $r.Result | Should -Be 'Failed'
        $r.Message | Should -Match 'not powered off'
        Get-Content $env:FAKE_LOG | Where-Object { $_ -match 'poweroff' } | Should -BeNullOrEmpty
    }
    It 'handles Windows: <Case> = <Result>' -ForEach @(
        @{ Case = 'ok'; Result = 'Confirmed' }, @{ Case = 'drop'; Result = 'Unconfirmed' }, @{ Case = 'nostatus'; Result = 'Unconfirmed' }, @{ Case = 'refused'; Result = 'Failed' }
    ) { (Invoke-Job $Case 'root' 'Windows').Result | Should -Be $Result }
    It 'sends a reboot as a reboot' {
        (Invoke-Job 'ok' 'root' 'Linux' 'reboot').Result | Should -Be 'Confirmed'
        (Get-Content $env:FAKE_LOG) -join ' ' | Should -Not -Match 'poweroff'
    }
}

Describe 'Several SSH logins at once' {
    BeforeAll { $env:FAKE_KEYS = Join-Path $TestDrive 'hosts.json'; $env:FAKE_CASE = 'ok'; $env:FAKE_UID = '0' }
    AfterAll { Remove-Item Env:FAKE_KEYS }
    It 'take turns with the file of known host keys' {
        $jobs = @(1..4 | ForEach-Object { Start-CommandJob "192.0.2.$_" $Cred 'uptime' }) + @(Start-ShutdownJob '192.0.2.9' $Cred 'Linux' 'poweroff')
        $results = foreach ($j in $jobs) { $null = $j.Handle.AsyncWaitHandle.WaitOne(20000); @($j.PS.EndInvoke($j.Handle))[-1]; $j.PS.Dispose() }
        ($results | ForEach-Object { "$($_.Text)$($_.Message)" }) -join ' ' | Should -Not -Match 'another process'
        @($results | Where-Object { $_.LoggedIn }).Count | Should -Be 5
    }
}
