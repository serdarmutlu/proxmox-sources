# First logon of the template VM: VirtIO drivers, guest agent, then sysprep + shutdown.
# The host waits for the VM to power off. Log: C:\sqlag\template-build.log
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force C:\sqlag | Out-Null
Start-Transcript C:\sqlag\template-build.log | Out-Null
try {
    $cds = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=5' | ForEach-Object { $_.DeviceID })
    $virtio = $cds | Where-Object { Test-Path "$_\guest-agent\qemu-ga-x86_64.msi" } | Select-Object -First 1
    if (-not $virtio) { throw 'VirtIO ISO not found' }

    foreach ($msi in "$virtio\virtio-win-gt-x64.msi", "$virtio\guest-agent\qemu-ga-x86_64.msi") {
        Write-Output "Installing $msi"
        $p = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart" -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "$msi failed: $($p.ExitCode)" }
    }
    Set-Service QEMU-GA -StartupType Automatic

    # Proxmox gives the VMs a UTC clock (localtime=0). Without this Windows is off by
    # the time zone until NTP answers, and Kerberos rejects the domain join.
    New-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' `
        -Name RealTimeIsUniversal -PropertyType DWord -Value 1 -Force | Out-Null
    powercfg /hibernate off

    Copy-Item "$PSScriptRoot\clone-unattend.xml" C:\sqlag\clone-unattend.xml -Force
    $p = Start-Process "$env:SystemRoot\System32\Sysprep\sysprep.exe" -Wait -PassThru -ArgumentList `
        '/generalize /oobe /shutdown /quiet /unattend:C:\sqlag\clone-unattend.xml'
    Write-Output "sysprep exit code: $($p.ExitCode)"
    Set-Content C:\sqlag\template-build.rc $p.ExitCode
}
catch {
    Write-Output "FAILED: $_"
    Set-Content C:\sqlag\template-build.rc 1
}
Stop-Transcript | Out-Null
