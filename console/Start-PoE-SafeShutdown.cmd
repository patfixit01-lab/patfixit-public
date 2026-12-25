@echo off
rem Double-click launcher. Bypass applies to this one process only.
start "" powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0PoE-SafeShutdown.ps1" %*
