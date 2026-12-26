# SSH work. Every job runs in its own background runspace, so the window keeps pinging.

# --------------------------------------------- Background: one login at a time
# Posh-SSH keeps the known host keys in one file and fails when two logins open it at once.
$ConnectFunction = @'
function Connect-Device { param([string]$IP, [pscredential]$Credential)
    $turn = New-Object Threading.Mutex($false, 'Local\PatFixIt.Console.Login')
    $mine = $false
    try {
        # Abandoned: the previous owner was stopped halfway. The turn is ours then.
        try { $mine = $turn.WaitOne(120000) } catch [Threading.AbandonedMutexException] { $mine = $true }
        if (-not $mine) { throw 'Other SSH logins are still busy. Nothing was sent. Try again.' }
        # Trusts a new host key on first use, but refuses a CHANGED key.
        New-SSHSession -ComputerName $IP -Credential $Credential -AcceptKey -ConnectionTimeout 15 -WarningAction SilentlyContinue
    }
    finally { if ($mine) { $turn.ReleaseMutex() }; $turn.Dispose() }
}
'@

# ------------------------------------------------- Background: SSH power-off
# Result is Confirmed (the device accepted the command), Unconfirmed (sent, but no answer) or Failed.
# Only Confirmed may ever lead to SAFE.
$ShutdownWorker = {
    param([string]$IP, [pscredential]$Credential, [string]$OS, [string]$Action = 'poweroff')
    $label = if ($Action -eq 'reboot') { 'Reboot' } else { 'Power-off' }
    $ErrorActionPreference = 'Stop'
    $session = $null; $stream = $null; $sent = $false
    function New-Result { param([string]$Result, [string]$Message) [pscustomobject]@{ Result = $Result; Message = $Message; LoggedIn = [bool]$session } }
    try {
        Import-Module Posh-SSH
        $session = Connect-Device $IP $Credential
        if (-not $session) { throw 'SSH login failed' }

        if ($OS -eq 'Windows') {
            $sent = $true
            $r = Invoke-SSHCommand -SSHSession $session -Command $(if ($Action -eq 'reboot') { 'shutdown /r /t 0' } else { 'shutdown /s /t 0' }) -TimeOut 20
            if ($r.ExitStatus -eq 0 -and $null -ne $r.ExitStatus) { return New-Result 'Confirmed' "$label accepted" }
            if ($null -ne $r.ExitStatus -and $r.ExitStatus -ne -1) { return New-Result 'Failed' "shutdown returned exit code $($r.ExitStatus)" }
            throw 'no exit status'
        }

        # Write the disk first, with enough time for a slow SD card. Nothing is powered off if that hangs.
        try { $null = Invoke-SSHCommand -SSHSession $session -Command 'sync' -TimeOut 120 }
        catch { return New-Result 'Failed' "Writing the disk did not finish, so it was not powered off: $($_.Exception.Message)" }

        # The split quotes stop an echoed command line from matching the marker.
        $off = "{ systemctl --no-block $Action || $Action; } && echo PFX`"`"_OK"
        $probe = Invoke-SSHCommand -SSHSession $session -TimeOut 20 -Command 'echo "UID=$(id -u)"; sudo -n true >/dev/null 2>&1 && echo NOPASS; true'
        $text = $probe.Output -join "`n"

        if ($text -match 'UID=0\b' -or $text -match 'NOPASS') {
            $cmd = if ($text -match 'UID=0\b') { $off } else { "sudo -n sh -c '$off'" }
            $sent = $true
            $r = Invoke-SSHCommand -SSHSession $session -Command $cmd -TimeOut 20
            if (($r.Output -join "`n") -match 'PFX_OK') { return New-Result 'Confirmed' "$label accepted" }
            if ($null -ne $r.ExitStatus -and $r.ExitStatus -notin 0, -1) { return New-Result 'Failed' "$Action returned exit code $($r.ExitStatus)" }
            throw 'no confirmation'
        }

        # sudo wants a password: answer its prompt, so it never appears in the process list.
        $stream = New-SSHShellStream -SSHSession $session
        $stream.WriteLine(" sudo -k -p 'PFX''_SUDO:' sh -c '$off'")
        if (-not $stream.Expect([regex]'PFX_SUDO:', [timespan]::FromSeconds(15))) { throw 'No sudo password prompt received' }
        $sent = $true
        $stream.WriteLine($Credential.GetNetworkCredential().Password)
        $answer = $stream.Expect([regex]'PFX_OK|PFX_SUDO:|not in the sudoers|not allowed', [timespan]::FromSeconds(20))
        if ($answer -match 'PFX_OK') { return New-Result 'Confirmed' "$label accepted" }
        if ($answer) { return New-Result 'Failed' 'sudo refused: wrong password or user has no sudo rights' }
        throw 'no confirmation from sudo'
    }
    catch {
        if ($sent) { New-Result 'Unconfirmed' "$label sent, but the device did not confirm it: $($_.Exception.Message)" }
        else { New-Result 'Failed' $_.Exception.Message }
    }
    finally {
        try { if ($stream) { $stream.Dispose() } } catch { $null = $_ }
        try { if ($session) { $null = Remove-SSHSession -SSHSession $session } } catch { $null = $_ }
    }
}

# ----------------------------------------------- Background: run a command
$CommandWorker = {
    param([string]$IP, [pscredential]$Credential, [string]$Command)
    $ErrorActionPreference = 'Stop'
    $session = $null
    try {
        Import-Module Posh-SSH
        $session = Connect-Device $IP $Credential
        if (-not $session) { throw 'SSH login failed' }
        $r = Invoke-SSHCommand -SSHSession $session -Command $Command -TimeOut 90
        $text = (@($r.Output) + @($r.Error) | Where-Object { $_ }) -join "`n"
        if ($text -match 'sudo: (a password|a terminal|no tty|interactive)') { $text += "`n(This device asks for a sudo password. Use 'Open in terminal' for this command.)" }
        if (-not $text) { $text = '(no output)' }
        [pscustomobject]@{ Text = $text; Exit = $r.ExitStatus; LoggedIn = $true }
    }
    catch { [pscustomobject]@{ Text = "Error: $($_.Exception.Message)"; Exit = -1 } }
    finally { try { if ($session) { $null = Remove-SSHSession -SSHSession $session } } catch { $null = $_ } }
}

function Start-Background {
    param([scriptblock]$Script, [object[]]$Arguments)
    $ps = [powershell]::Create()
    $null = $ps.AddScript($ConnectFunction).AddStatement().AddScript($Script.ToString())
    foreach ($a in $Arguments) { $null = $ps.AddArgument($a) }
    [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Device = $null; Login = $null }
}

function Start-ShutdownJob { param([string]$IP, [pscredential]$Credential, [string]$OS, [string]$Action)
    Start-Background $ShutdownWorker @($IP, $Credential, $OS, $Action)
}

function Start-CommandJob { param([string]$IP, [pscredential]$Credential, [string]$Command)
    Start-Background $CommandWorker @($IP, $Credential, $Command)
}

# A name that ssh.exe can't mistake for an option, and that needs no quoting.
function Test-SshUser { param([string]$User) $User -match '^[A-Za-z0-9_][\w.@\\-]*$' }
