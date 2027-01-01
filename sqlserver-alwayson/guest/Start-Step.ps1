# Registers and starts Run-Step.ps1 as SYSTEM, or as the domain administrator when the
# step needs AD/cluster/SQL rights. A step that is already running is left alone.
param([Parameter(Mandatory)][string]$Step, [switch]$DomainAdmin)
. C:\sqlag\common.ps1
. C:\sqlag\config.ps1
$name = "sqlag-$Step"
$task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
if ($task -and $task.State -eq 'Running') { 'already running'; return }
New-Item -ItemType Directory -Force C:\sqlag\state | Out-Null
Remove-Item "C:\sqlag\state\$Step.rc", "C:\sqlag\state\$Step.log" -ErrorAction SilentlyContinue
$a = @{
    TaskName = $name
    Force    = $true
    RunLevel = 'Highest'
    Action   = New-ScheduledTaskAction -Execute powershell.exe -Argument `
        "-NoProfile -ExecutionPolicy Bypass -File C:\sqlag\Run-Step.ps1 -Step $Step"
    Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 3) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
}
if ($DomainAdmin) { $a.User = "$($Cfg.Netbios)\Administrator"; $a.Password = $Cfg.AdminPassword }
else { $a.User = 'NT AUTHORITY\SYSTEM' }
Register-ScheduledTask @a | Out-Null
Start-ScheduledTask -TaskName $name
'started'
