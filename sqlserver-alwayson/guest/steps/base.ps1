# All VMs: static IP, name, remote access, no surprise reboots. Runs before the domain exists.
$i = Set-ServerAddress
if ($Cfg.Role -eq 'dc') { Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses $Cfg.Forwarders }
else { Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses $Cfg.DcIp }

net user Administrator $Cfg.AdminPassword | Out-Null
if ($LASTEXITCODE) { throw 'Administrator password could not be set' }
Set-LocalUser Administrator -PasswordNeverExpires $true
# Holds the template password. -Force: it came from a CD, so it is read-only.
if (Test-Path C:\sqlag\clone-unattend.xml) { Remove-Item C:\sqlag\clone-unattend.xml -Force }

# Same as in template-build.ps1, in case generalize reset it: the virtual RTC runs on UTC.
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' RealTimeIsUniversal 1 -Type DWord

Enable-NetFirewallRule -Name FPS-ICMP4-ERQ-In
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 0
Enable-NetFirewallRule -DisplayGroup 'Remote Desktop'
powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c                # high performance
$au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
New-Item $au -Force | Out-Null
Set-ItemProperty $au NoAutoUpdate 1 -Type DWord
Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null

if ($env:COMPUTERNAME -ne $Cfg.Hostname) { Rename-Computer -NewName $Cfg.Hostname -Force }
"$($Cfg.Hostname) $($Cfg.Ip)"
$StepRc = 3010
