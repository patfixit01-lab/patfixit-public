# The command menu, and the checks before a command is sent.

# Command menu. Add your own lines here: 'Menu text' = 'command'
$Presets = [ordered]@{
    'Health check'                 = 'uptime; vcgencmd measure_temp 2>/dev/null; vcgencmd get_throttled 2>/dev/null; free -h; df -h /'
    'Live process monitor (top)'   = 'top'
    'Busiest processes'            = 'ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu | head -12'
    'Disk space'                   = 'df -h -x tmpfs -x devtmpfs'
    'SD card and disk errors'      = 'journalctl -k --no-pager | grep -iE "mmc.*error|ext4.*error|i/o error|under-?voltage" | tail -20 || true'
    'Failed services'              = 'systemctl --failed --no-pager'
    'Recent system errors'         = 'journalctl -p 3 -n 30 --no-pager'
    'Docker containers'            = 'docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"'
    'Docker resource use'          = 'docker stats --no-stream'
    'Network addresses'            = 'ip -br addr'
    'List available updates'       = 'apt list --upgradable 2>/dev/null'
    'Install updates'              = 'sudo apt update && sudo apt full-upgrade'
    'Raspberry Pi settings'        = 'sudo raspi-config'
    'Reboot'                       = 'sudo systemctl reboot'
}

function Get-CommandPreset { $Presets }

function Test-NeedsTerminal { param([string]$Command)
    $Command -match '(^|[;&|]\s*)(sudo\s+)?(top|htop|btop|nano|vim?|less|watch|raspi-config)\b' -or
    $Command -match '\bapt(-get)?\s+(full-upgrade|upgrade|dist-upgrade|install|remove)\b' -or ($Command -match '\s(-f|--follow)\b.*$' -and $Command -match 'journalctl|docker|tail')
}

function Test-PowersOff { param([string]$Command)
    foreach ($part in $Command -split '[;&|\r\n]+') {
        if ($part -match '\b(poweroff|halt|(tel)?init\s+0)\b') { return $true }
        if ($part -match '\bshutdown\b' -and $part -notmatch '\bshutdown\s+(-r|-c|--reboot)\b') { return $true }
    }
    $false
}

# Asks for a second click. It can't know every command: it is a reminder, not a protection.
function Test-ChangesDevice { param([string]$Command)
    $Command -match '\b(reboot|shutdown|kexec|(tel)?init\s+\d|rm|rmdir|mv|dd|truncate|shred|mkfs\S*|wipefs|fdisk|parted|prune|stop|restart|kill|pkill|killall|down)\b' -or
    $Command -match '\b(systemctl|service)\b.*\b(start|disable|mask|isolate)\b' -or
    $Command -match '\b(apt|apt-get|dnf|yum|pacman|snap|dpkg)\b.*\s(full-upgrade|upgrade|dist-upgrade|install|remove|purge|autoremove|-i|-S\S*|-R\S*)(\s|$)' -or
    $Command -match '\b(chmod|chown|passwd|userdel|usermod|ufw|iptables|nft|crontab|tee|raspi-config)\b' -or
    ($Command -replace '\d?>\s*(/dev/null|&\d)') -match '>'
}

# What the log may say about a command. The full text can hold a password.
function Get-CommandLabel { param([string]$Command)
    foreach ($k in $Presets.Keys) { if ($Presets[$k] -ceq $Command) { return $k } }
    if ($Command -match '^(sudo\s+)?[A-Za-z][\w.-]*$') { return $Command }
    if ($Command -match '^((sudo\s+)?[A-Za-z][\w.-]*)\s') { return "$($Matches[1]) (rest not logged)" }
    'custom command (not logged)'
}

# Text from a device can't add its own lines to the log.
function ConvertTo-LogText { param([string]$Text)
    $t = ($Text -replace '[\x00-\x1F\x7F]+', ' ').Trim()
    if ($t.Length -gt 500) { $t.Substring(0, 500) + ' (cut)' } else { $t }
}
