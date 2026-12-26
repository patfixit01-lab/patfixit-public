@{
    RootModule        = 'PatFixIt.Core.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = '4071e3bb-c035-4857-b0a2-ffed2d602532'
    Author            = 'patfixit01-lab'
    Copyright         = '(c) 2026 patfixit01-lab. MIT License.'
    Description       = 'Logic of PatFixIt Console: device state, SSH jobs, network scan, health parsing and command checks.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @(
        'Get-MonotonicSeconds', 'New-Device', 'Set-Phase', 'Test-ReferenceUp', 'Test-JustReplied', 'Update-DeviceState', 'Test-DeviceBusy', 'Test-CanPowerOff', 'Test-Confirm'
        'Start-Background', 'Start-ShutdownJob', 'Start-CommandJob', 'Test-SshUser'
        'Start-ScanJob', 'Get-LocalNetwork', 'Test-IPv4', 'ConvertTo-ScanPrefix'
        'Get-HealthCommand', 'ConvertFrom-HealthText'
        'Get-CommandPreset', 'Get-CommandLabel', 'ConvertTo-LogText', 'Test-NeedsTerminal', 'Test-PowersOff', 'Test-ChangesDevice'
        'Import-DeviceConfig'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
