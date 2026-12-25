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
    $Command -match '\b(poweroff|halt|init\s+0)\b' -or ($Command -match '\bshutdown\b' -and $Command -notmatch 'shutdown\s+(-r|-c|--reboot)')
}

function Test-ChangesDevice { param([string]$Command) $Command -match '\b(reboot|shutdown|rm|dd|mkfs\S*|prune|stop|restart|kill|pkill|down)\b' }
