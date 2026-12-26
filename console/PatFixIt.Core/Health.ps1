# The health check: one read-only command, and the parser for its answer.

$HealthCommand = @'
echo "T=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)"; echo "L=$(cut -d' ' -f1 /proc/loadavg)"; echo "C=$(nproc)"
awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if(t) printf "M=%d\n",(t-a)*100/t}' /proc/meminfo
df -P / | awk 'NR==2{sub("%","",$5); print "D=" $5}'; echo "U=$(cut -d. -f1 /proc/uptime)"
echo "V=$(vcgencmd get_throttled 2>/dev/null)"; echo "N=$(tr -d '\0' 2>/dev/null </proc/device-tree/model)"
'@ -replace "`r", ''

function Get-HealthCommand { $HealthCommand }

# A number from a device, or nothing. Text from a device can be anything.
function ConvertTo-Number { param([string]$Text, [double]$Min, [double]$Max)
    $n = 0.0
    if ([double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -ge $Min -and $n -le $Max) { $n }
}

function ConvertFrom-HealthText { param([string]$Text)
    $v = @{}
    foreach ($line in $Text -split "`r?`n") { if ($line -match '^([TLCMDUVN])=(.+)$') { $v[$Matches[1]] = $Matches[2].Trim() } }
    $seconds = ConvertTo-Number $v.U 0 1e10
    if ($null -eq $seconds) { return $null }
    $up = [timespan]::FromSeconds($seconds)
    $temp = ConvertTo-Number $v.T -100000 200000; $load = ConvertTo-Number $v.L 0 100000; $cores = ConvertTo-Number $v.C 1 10000
    $mem = ConvertTo-Number $v.M 0 100; $disk = ConvertTo-Number $v.D 0 100
    $power = ''
    if ($v.V -match '0x([0-9a-fA-F]{1,8})\b') {
        $bits = [Convert]::ToInt64($Matches[1], 16)
        if ($bits -band 0x1) { $power = 'LOW VOLTAGE NOW: check PoE power.' }
        elseif ($bits -band 0x10000) { $power = 'Low voltage since boot.' }
        elseif ($bits -band 0x4) { $power = 'CPU is throttled now.' }
    }
    [pscustomobject]@{
        Temp  = if ($null -ne $temp) { [int]($temp / 1000) } else { $null }
        Cpu   = if ($null -ne $load -and $cores) { [int](100 * $load / $cores) } else { $null }
        Mem   = if ($null -ne $mem) { [int]$mem } else { $null }
        Disk  = if ($null -ne $disk) { [int]$disk } else { $null }
        Up    = if ($up.Days) { "$($up.Days) d $($up.Hours) h" } elseif ($up.Hours) { "$($up.Hours) h $($up.Minutes) min" } else { "$($up.Minutes) min" }
        Power = $power
        Model = ([string]$v.N) -replace 'Raspberry Pi (\w+) Model (\S+) Rev.*', 'Raspberry Pi $1 $2'
    }
}
