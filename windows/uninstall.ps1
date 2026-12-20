# Removes Ruled Live startup task on Windows (keeps your saved pages in ~\RuledLive).
$ErrorActionPreference = "SilentlyContinue"
$TaskName = "RuledLive"

Stop-ScheduledTask -TaskName $TaskName | Out-Null
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false | Out-Null

Write-Host "Ruled Live has been stopped and removed from startup."
Write-Host "Your synced pages in $env:USERPROFILE\RuledLive were kept."
