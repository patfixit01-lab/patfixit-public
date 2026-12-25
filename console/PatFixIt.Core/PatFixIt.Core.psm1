# The Console's logic, without a window. Runs on Windows PowerShell 5.1 and PowerShell 7.
# As in the window: an error stops the function instead of being ignored.
$ErrorActionPreference = 'Stop'

foreach ($part in 'State', 'Ssh', 'Scan', 'Health', 'Commands', 'Config') { . (Join-Path $PSScriptRoot "$part.ps1") }
