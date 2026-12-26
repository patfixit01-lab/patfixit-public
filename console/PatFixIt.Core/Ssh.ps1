# SSH work. Every job runs in its own background runspace, so the window keeps pinging.

# ------------------------------------------------- Background: SSH power-off
$ShutdownWorker = {
    param([string]$IP, [pscredential]$Credential, [string]$OS, [string]$Action = 'poweroff')
    $label = if ($Action -eq 'reboot') { 'Reboot' } else { 'Power-off' }
    $ErrorActionPreference = 'Stop'
    $session = $null; $stream = $null; $sent = $false
    try {
        Import-Module Posh-SSH
        # Trusts a new host key on first use, but refuses a CHANGED key.
        $session = New-SSHSession -ComputerName $IP -Credential $Credential -AcceptKey -ConnectionTimeout 15 -WarningAction SilentlyContinue
        if (-not $session) { throw 'SSH login failed' }

        if ($OS -eq 'Windows') {
            $sent = $true
            $r = Invoke-SSHCommand -SSHSession $session -Command $(if ($Action -eq 'reboot') { 'shutdown /r /t 0' } else { 'shutdown /s /t 0' }) -TimeOut 20
            if ($null -ne $r.ExitStatus -and $r.ExitStatus -notin 0, -1) { throw "shutdown returned exit code $($r.ExitStatus)" }
            return [pscustomobject]@{ Ok = $true; Message = "$label accepted" }
        }

        $off = "sync; systemctl --no-block $Action || $Action"
        $probe = Invoke-SSHCommand -SSHSession $session -TimeOut 20 -Command 'echo "UID=$(id -u)"; sudo -n true >/dev/null 2>&1 && echo NOPASS; true'
        $text = $probe.Output -join "`n"

        if ($text -match 'UID=0\b' -or $text -match 'NOPASS') {
            $cmd = if ($text -match 'UID=0\b') { $off } else { "sudo -n sh -c '$off'" }
            $sent = $true
            $r = Invoke-SSHCommand -SSHSession $session -Command $cmd -TimeOut 20
            # No exit status = the device dropped the connection while going down.
            if ($null -ne $r.ExitStatus -and $r.ExitStatus -notin 0, -1) { $sent = $false; throw "$Action returned exit code $($r.ExitStatus)" }
        }
        else {
            # sudo wants a password: answer its prompt, so it never appears in the process list.
            # The split quotes stop the echoed command line from matching the markers.
            $stream = New-SSHShellStream -SSHSession $session
            $stream.WriteLine(" sudo -k -p 'PFX''_SUDO:' sh -c '{ $off; } && echo PFX`"`"_OK'")
            if (-not $stream.Expect([regex]'PFX_SUDO:', [timespan]::FromSeconds(15))) { throw 'No sudo password prompt received' }
            $sent = $true
            $stream.WriteLine($Credential.GetNetworkCredential().Password)
            $answer = $stream.Expect([regex]'PFX_OK|PFX_SUDO:|not in the sudoers|not allowed', [timespan]::FromSeconds(20))
            if ($answer -and $answer -notmatch 'PFX_OK') { $sent = $false; throw 'sudo refused: wrong password or user has no sudo rights' }
            if (-not $answer) { $sent = $false; throw 'No confirmation from sudo' }
        }
        [pscustomobject]@{ Ok = $true; Message = "$label accepted" }
    }
    catch {
        $m = $_.Exception.Message
        $dropped = $sent -and $m -match 'connection|aborted|closed|socket|not connected'
        if ($dropped) { [pscustomobject]@{ Ok = $true; Message = "$label sent, connection closed by device" } }
        else { [pscustomobject]@{ Ok = $false; Message = $m } }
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
        $session = New-SSHSession -ComputerName $IP -Credential $Credential -AcceptKey -ConnectionTimeout 15 -WarningAction SilentlyContinue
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
    $null = $ps.AddScript($Script.ToString())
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
