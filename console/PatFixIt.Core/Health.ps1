# The health check: one read-only command, and the parser for its answer.

$HealthCommand = @'
echo "T=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)"; echo "L=$(cut -d' ' -f1 /proc/loadavg)"; echo "C=$(nproc)"
awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if(t) printf "M=%d\n",(t-a)*100/t}' /proc/meminfo
df -P / | awk 'NR==2{sub("%","",$5); print "D=" $5}'; echo "U=$(cut -d. -f1 /proc/uptime)"
echo "V=$(vcgencmd get_throttled 2>/dev/null)"; echo "N=$(tr -d '\0' 2>/dev/null </proc/device-tree/model)"
'@ -replace "`r", ''

function Get-HealthCommand { $HealthCommand }

function ConvertFrom-HealthText { param([string]$Text)
    $v = @{}
    foreach ($line in $Text -split "`r?`n") { if ($line -match '^([TLCMDUVN])=(.+)$') { $v[$Matches[1]] = $Matches[2].Trim() } }
    if (-not $v.U) { return $null }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $up = [timespan]::FromSeconds([double]$v.U)
    $power = ''
    if ($v.V -match '0x([0-9a-fA-F]+)') {
        $bits = [Convert]::ToInt64($Matches[1], 16)
        if ($bits -band 0x1) { $power = 'LOW VOLTAGE NOW: check PoE power.' }
        elseif ($bits -band 0x10000) { $power = 'Low voltage since boot.' }
        elseif ($bits -band 0x4) { $power = 'CPU is throttled now.' }
    }
    [pscustomobject]@{
        Temp  = if ($v.T) { [int]([double]$v.T / 1000) } else { $null }
        Cpu   = if ($v.L -and $v.C) { [int](100 * [double]::Parse($v.L, $inv) / [double]$v.C) } else { $null }
        Mem   = if ($v.M) { [int]$v.M } else { $null }
        Disk  = if ($v.D) { [int]$v.D } else { $null }
        Up    = if ($up.Days) { "$($up.Days) d $($up.Hours) h" } elseif ($up.Hours) { "$($up.Hours) h $($up.Minutes) min" } else { "$($up.Minutes) min" }
        Power = $power
        Model = ([string]$v.N) -replace 'Raspberry Pi (\w+) Model (\S+) Rev.*', 'Raspberry Pi $1 $2'
    }
}
