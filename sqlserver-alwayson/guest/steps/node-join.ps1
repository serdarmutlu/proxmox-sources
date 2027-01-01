# Cluster feature, D: data disk, domain join.
Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null

# CD drives first, so that D: is free for the data disk on both nodes (seeding needs equal paths).
$letter = 90   # Z, Y, X ...
foreach ($cd in Get-CimInstance Win32_Volume -Filter 'DriveType=5') {
    $want = "$([char]$letter):"; $letter--
    if ($cd.DriveLetter -ne $want) { $cd | Set-CimInstance -Property @{ DriveLetter = $want } }
}
if (-not (Get-Volume -DriveLetter D -ErrorAction SilentlyContinue)) {
    $disk = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.PartitionStyle -eq 'RAW' })
    if ($disk.Count -ne 1) { throw "Expected exactly one empty data disk, found $($disk.Count)" }
    $n = $disk[0].Number
    Set-Disk -Number $n -IsOffline $false
    Set-Disk -Number $n -IsReadOnly $false
    Initialize-Disk -Number $n -PartitionStyle GPT
    New-Partition -DiskNumber $n -UseMaximumSize -DriveLetter D |
        Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel Data -Confirm:$false | Out-Null
}

if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain) { 'Already joined' }
else {
    Wait-Until { Resolve-DnsName "_ldap._tcp.dc._msdcs.$($Cfg.Domain)" -Type SRV -DnsOnly } 10 'DC not found in DNS'
    $cred = New-Object Management.Automation.PSCredential("$($Cfg.Netbios)\Administrator",
        (ConvertTo-SecureString $Cfg.AdminPassword -AsPlainText -Force))
    $ou = 'OU=SQLAG,' + (($Cfg.Domain.Split('.') | ForEach-Object { "DC=$_" }) -join ',')
    Add-Computer -DomainName $Cfg.Domain -OUPath $ou -Credential $cred -Force -WarningAction SilentlyContinue
    "Joined $($Cfg.Domain)"
}
$StepRc = 3010
