# Runs one step inside a scheduled task, so it does not depend on the agent connection.
# state\<step>.log is followed by the host; state\<step>.rc appears when it is finished:
#   0 ok, 3010 ok but reboot, anything else failed.
param([Parameter(Mandatory)][string]$Step)
$log = "C:\sqlag\state\$Step.log"; $rcFile = "C:\sqlag\state\$Step.rc"
$StepRc = 0
function Write-Log($Text) {
    for ($k = 0; $k -lt 20; $k++) {     # the host may be reading the file right now
        try { Add-Content $log $Text -Encoding ASCII -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 100 }
    }
}
try {
    . C:\sqlag\common.ps1
    . C:\sqlag\config.ps1
    . "C:\sqlag\steps\$Step.ps1" *>&1 | Out-String -Stream -Width 200 |
        Where-Object { $_.Trim() } | ForEach-Object { Write-Log $_ }
}
catch {
    $StepRc = 1
    Write-Log "FAILED: $_"
    Write-Log $_.ScriptStackTrace
}
Set-Content "$rcFile.tmp" $StepRc -Encoding ASCII
Move-Item "$rcFile.tmp" $rcFile -Force
