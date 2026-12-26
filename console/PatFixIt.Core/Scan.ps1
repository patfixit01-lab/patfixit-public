# Finds devices with SSH on the local network.

# ------------------------------------------------- Background: network scan
$ScanWorker = {
    param([string]$Prefix)
    $piOui = 'B827EB', 'DCA632', 'E45F01', 'D83ADD', '2CCF67', '28CDC1', '88A29E'
    $jobs = foreach ($i in 1..254) {
        $ip = "$Prefix.$i"
        [pscustomobject]@{ IP = $ip; Task = ([Net.NetworkInformation.Ping]::new()).SendPingAsync($ip, 1500) }
    }
    try { [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$jobs.Task, 6000) | Out-Null } catch { $null = $_ }
    $alive = $jobs | Where-Object { $_.Task.Status -eq 'RanToCompletion' -and $_.Task.Result.Status -eq 'Success' }
    $tcp = foreach ($a in $alive) {
        $c = [Net.Sockets.TcpClient]::new()
        [pscustomobject]@{ IP = $a.IP; Client = $c; Task = $c.ConnectAsync($a.IP, 22) }
    }
    Start-Sleep -Milliseconds 1500
    $arp = @{}
    try { Get-NetNeighbor -AddressFamily IPv4 | ForEach-Object { $arp[$_.IPAddress] = $_.LinkLayerAddress } } catch { $null = $_ }
    foreach ($t in $tcp) {
        $open = $t.Task.Status -eq 'RanToCompletion'
        $t.Client.Dispose()
        if (-not $open) { continue }
        $mac = [string]$arp[$t.IP]
        $clean = ($mac -replace '[^0-9A-Fa-f]', '').ToUpper()
        $isPi = $clean.Length -ge 6 -and $piOui -contains $clean.Substring(0, 6)
        $name = ''
        try {
            $d = [Net.Dns]::GetHostEntryAsync([string]$t.IP)
            if ($d.Wait(1000)) { $name = $d.Result.HostName }
        } catch { $null = $_ }
        [pscustomobject]@{ RaspberryPi = $isPi; IP = $t.IP; Name = $name; MAC = $mac }
    }
}

function Start-ScanJob { param([string]$Prefix) Start-Background $ScanWorker @($Prefix) }

function Test-IPv4 { param([string]$Text)
    $ip = $null
    # No leading zeros: Windows reads 010 as 8.
    ($Text -match '^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$') -and [Net.IPAddress]::TryParse($Text, [ref]$ip)
}

# Accepts 192.0.2, 192.0.2.1, 192.0.2.0/24 and similar. Returns the first three numbers, or nothing.
function ConvertTo-ScanPrefix { param([string]$Text)
    if ($Text.Trim() -notmatch '^(\d{1,3}\.\d{1,3}\.\d{1,3})(\.(\d{1,3}|x|\*)?)?(/24)?$') { return }
    $prefix = $Matches[1]
    if (Test-IPv4 "$prefix.1") { $prefix }
}

# This PC's gateways (preferred one first) and the first three numbers of its network.
# Get-NetIPConfiguration gives the same, but takes seconds on a PC with several adapters.
function Get-LocalNetwork {
    $gateways = @(); $prefix = '192.168.1'
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Where-Object { $_.NextHop -ne '0.0.0.0' } | Sort-Object { $_.RouteMetric + $_.InterfaceMetric })
        $gateways = @($routes | ForEach-Object { [string]$_.NextHop } | Select-Object -Unique)
        if ($routes.Count) {
            $address = @(Get-NetIPAddress -InterfaceIndex $routes[0].InterfaceIndex -AddressFamily IPv4)[0].IPAddress
            $prefix = ([string]$address) -replace '\.\d+$', ''
        }
    } catch { $null = $_ }
    [pscustomobject]@{ Gateways = $gateways; Prefix = $prefix }
}
