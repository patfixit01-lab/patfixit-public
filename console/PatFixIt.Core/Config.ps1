# Your own devices, from a local file that git ignores.

# Returns one object with Name, IP and User per device, or nothing when the file does not exist.
function Import-DeviceConfig { param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try { $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { throw "$Path is not valid JSON: $($_.Exception.Message)" }
    foreach ($d in @($config.devices)) {
        if ($null -eq $d) { continue }
        $ip = [string]$d.ip; $name = [string]$d.name; $user = [string]$d.user
        if (-not (Test-IPv4 $ip)) { throw "${Path}: '$ip' is not a valid IPv4 address" }
        if ($user -and -not (Test-SshUser $user)) { throw "${Path}: '$user' is not a valid SSH user" }
        [pscustomobject]@{ Name = $(if ($name) { $name } else { $ip }); IP = $ip; User = $user }
    }
}
