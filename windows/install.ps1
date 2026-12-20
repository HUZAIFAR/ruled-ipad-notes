# Installs Ruled Live on Windows and registers it to start at sign-in.
# Run in PowerShell, from the repository folder:
#   powershell -ExecutionPolicy Bypass -File windows\install.ps1
# "-ExecutionPolicy Bypass" lets this one unsigned script run in that one
# PowerShell process only; it doesn't change this PC's execution policy. There's
# no need to change the machine or user policy (Set-ExecutionPolicy) for Ruled Live.

$ErrorActionPreference = "Stop"

$InstallDir = Join-Path $env:LOCALAPPDATA "RuledLive"
$ScriptSrc  = Join-Path $PSScriptRoot "..\mac\ruled_live.py"
$ScriptDst  = Join-Path $InstallDir "ruled_live.py"
$TaskName   = "RuledLive"

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Copy-Item -Force $ScriptSrc $ScriptDst

# Find a real Python 3 (avoid Microsoft Store stub in WindowsApps).
$Python = $null
foreach ($cmd in @("python", "python3")) {
    $candidate = (Get-Command $cmd -ErrorAction SilentlyContinue).Source
    if ($candidate -and ($candidate -notmatch "WindowsApps")) {
        $check = & $candidate -c "import sys; print(sys.version_info[0])" 2>$null
        if ($LASTEXITCODE -eq 0 -and $check.Trim() -eq "3") {
            $Python = $candidate
            break
        }
    }
}
if (-not $Python) {
    Write-Error "Python 3 is required. Install it from https://www.python.org/downloads/windows/ and re-run."
}

# Check OpenSSL (needed once to generate the pinned TLS certificate).
$HasOpenSSL = [bool](Get-Command openssl -ErrorAction SilentlyContinue) -or `
              (Test-Path "C:\Program Files\Git\usr\bin\openssl.exe") -or `
              (Test-Path "C:\Program Files\OpenSSL-Win64\bin\openssl.exe") -or `
              (Test-Path "C:\Program Files (x86)\OpenSSL-Win32\bin\openssl.exe")
if (-not $HasOpenSSL) {
    Write-Warning "OpenSSL not found. Install Git for Windows (https://git-scm.com/download/win) so Ruled Live can create its TLS certificate."
}

# Install zeroconf for automatic local-network discovery from the iPad, pinned to
# a release known to work: 0.152.1 (October 2026) is the newest that still
# supports Python 3.10, has Windows wheels for Python 3.10-3.15, and keeps the
# ServiceInfo/register_service API Ruled Live uses. Update the pin deliberately.
$Zeroconf = "zeroconf==0.152.1"
Write-Host "Installing $Zeroconf for iPad discovery..."
& $Python -m pip install --user --quiet $Zeroconf
if ($LASTEXITCODE -ne 0) {
    Write-Warning "pip install $Zeroconf failed (it needs Python 3.10 or newer). Install it with: $Python -m pip install --user $Zeroconf"
}

$PythonW = Join-Path (Split-Path $Python) "pythonw.exe"
$Runner = if (Test-Path $PythonW) { $PythonW } else { $Python }

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

$Action   = New-ScheduledTaskAction -Execute $Runner -Argument "`"$ScriptDst`"" -WorkingDirectory $InstallDir
$CurrentUser = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$env:USERNAME" } else { $env:USERNAME }
$Trigger  = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Settings $Settings -Description "Ruled Live receiver for iPad notes" | Out-Null

Start-ScheduledTask -TaskName $TaskName

# Install the ruled-live skill for each agent that's set up here (its own folder
# exists). Antigravity keeps global skills in ~\.gemini\config\skills, but
# ~\.gemini alone can be the Gemini CLI, so look for ~\.gemini\antigravity.
# A SKILL.md that isn't Ruled Live's is left alone; uninstall.ps1 removes ours.
function Install-RuledSkill {
    param([string]$Src, [string]$AgentHome, [string]$Dst, [string]$Label)
    if (-not (Test-Path -LiteralPath $Src)) { return }
    if (-not (Test-Path -LiteralPath $AgentHome -PathType Container)) {
        Write-Host "Skipped the ruled-live skill for ${Label}: $AgentHome not found."
        return
    }
    $File = Join-Path $Dst "SKILL.md"
    if ((Test-Path -LiteralPath $File) -and
        -not (Select-String -LiteralPath $File -Pattern '^name: ruled-live\s*$' -Quiet)) {
        Write-Warning "Left $File alone: it isn't Ruled Live's."
        return
    }
    New-Item -ItemType Directory -Force -Path $Dst | Out-Null
    Copy-Item -Force -LiteralPath $Src -Destination $File
    Write-Host "Installed the ruled-live skill for ${Label}: $File"
}
$ClaudeSkillSrc = Join-Path $PSScriptRoot "..\mac\claude-skill\SKILL.md"
$SharedSkillSrc = Join-Path $PSScriptRoot "..\mac\skills\ruled-live\SKILL.md"
$CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE ".codex" }
Install-RuledSkill -Src $ClaudeSkillSrc -AgentHome (Join-Path $env:USERPROFILE ".claude") `
    -Dst (Join-Path $env:USERPROFILE ".claude\skills\ruled-live") -Label "Claude Code"
Install-RuledSkill -Src $SharedSkillSrc -AgentHome (Join-Path $env:USERPROFILE ".gemini\antigravity") `
    -Dst (Join-Path $env:USERPROFILE ".gemini\config\skills\ruled-live") -Label "Antigravity"
Install-RuledSkill -Src $SharedSkillSrc -AgentHome $CodexHome `
    -Dst (Join-Path $CodexHome "skills\ruled-live") -Label "Codex"

Write-Host ""
Write-Host "Ruled Live is installed and running!"
Write-Host "Logs: $InstallDir\RuledLive.log"
Write-Host "If prompted, allow Python through Windows Defender Firewall (Private networks)."
Write-Host "Open Ruled on your iPad and tap Live to Computer to connect."
