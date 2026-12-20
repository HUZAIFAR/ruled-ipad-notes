# Removes Ruled Live from this PC: its startup task, the ruled-live skills that
# install.ps1 wrote and, after you confirm, its private files: the TLS key and
# certificate, the list of connected iPads, the security code and the log.
# The pages in ~\RuledLive are kept.
# Run in PowerShell, from the repository folder (Bypass applies to this one run only):
#   powershell -ExecutionPolicy Bypass -File windows\uninstall.ps1
# Add -Yes to delete the private files without asking.
param([switch]$Yes)

$TaskName   = "RuledLive"
$InstallDir = Join-Path $env:LOCALAPPDATA "RuledLive"

Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
# Make sure the receiver itself has ended (it holds its lock file and log open).
$Script = Join-Path $InstallDir "ruled_live.py"
Get-CimInstance Win32_Process -Filter "Name LIKE 'python%'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Script) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Write-Host "Ruled Live has been stopped and removed from startup."

# The ruled-live skill in each agent's skills folder, only where it's the one
# install.ps1 wrote (its SKILL.md is named ruled-live).
$CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE ".codex" }
$SkillDirs = @(
    (Join-Path $env:USERPROFILE ".claude\skills\ruled-live"),
    (Join-Path $env:USERPROFILE ".gemini\config\skills\ruled-live"),
    (Join-Path $CodexHome "skills\ruled-live")
)
foreach ($Dir in $SkillDirs) {
    $File = Join-Path $Dir "SKILL.md"
    if ((Test-Path -LiteralPath $File -PathType Leaf) -and
        (Select-String -LiteralPath $File -Pattern '^name: ruled-live\s*$' -Quiet)) {
        Remove-Item -LiteralPath $File -Force
        if (-not (Get-ChildItem -LiteralPath $Dir -Force | Select-Object -First 1)) {
            Remove-Item -LiteralPath $Dir -Force
        }
        Write-Host "Removed the ruled-live skill: $File"
    }
}

if (Test-Path -LiteralPath $InstallDir) {
    $Answer = "y"
    if (-not $Yes) {
        $Answer = Read-Host ("Also delete Ruled Live's private files in ${InstallDir} (TLS key and certificate, " +
                             "connected iPads, security code, log)? iPads will need a new code to connect again. [y/N]")
    }
    if ($Answer -match '^(y|yes)$') {
        Start-Sleep -Milliseconds 500
        Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $InstallDir) {
            Write-Warning "Some files in $InstallDir couldn't be deleted (still in use?). Sign out and in, then run this again."
        } else {
            Write-Host "Deleted $InstallDir. On the iPad, choose Forget This Mac, then connect again with the new code."
        }
    } else {
        Write-Host "Kept $InstallDir."
    }
}

Write-Host "Your pages in $env:USERPROFILE\RuledLive were kept."
