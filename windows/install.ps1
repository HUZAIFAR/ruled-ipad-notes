# Installs Ruled Live on Windows and registers it to start at sign-in.
# Run in PowerShell:
#   powershell -ExecutionPolicy Bypass -File windows\install.ps1

$ErrorActionPreference = "Stop"

$InstallDir = Join-Path $env:LOCALAPPDATA "RuledLive"
$ScriptSrc  = Join-Path $PSScriptRoot "..\mac\ruled_live.py"
$ScriptDst  = Join-Path $InstallDir "ruled_live.py"
$TaskName   = "RuledLive"

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Copy-Item -Force $ScriptSrc $ScriptDst

# Find Python 3
$Python = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $Python) { $Python = (Get-Command python3 -ErrorAction SilentlyContinue).Source }
if (-not $Python) {
    Write-Error "Python 3 is required. Install it from https://www.python.org/downloads/windows/ and re-run."
}

# Install zeroconf for automatic local-network discovery from the iPad (mDNS/Bonjour).
Write-Host "Installing zeroconf for iPad discovery..."
& $Python -m pip install --user --quiet zeroconf

# Pick pythonw.exe so the receiver runs silently in the background without a console window.
$PythonW = Join-Path (Split-Path $Python) "pythonw.exe"
$Runner = if (Test-Path $PythonW) { $PythonW } else { $Python }

# Remove existing task if re-installing
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

$Action  = New-ScheduledTaskAction -Execute $Runner -Argument "`"$ScriptDst`"" -WorkingDirectory $InstallDir
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Description "Ruled Live receiver for iPad notes" | Out-Null

# Start right away
Start-ScheduledTask -TaskName $TaskName

Write-Host ""
Write-Host "Ruled Live is installed and running!"
Write-Host "Note: Allow Python through Windows Defender Firewall (Private networks) if prompted."
Write-Host "Open Ruled on your iPad and tap Live to Computer to connect."
