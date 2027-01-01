# New forest. Reboot is left to the host.
if ((Get-CimInstance Win32_ComputerSystem).DomainRole -ge 4) { 'Already a domain controller'; return }
Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
Import-Module ADDSDeployment
$r = Install-ADDSForest -DomainName $Cfg.Domain -DomainNetbiosName $Cfg.Netbios -InstallDns `
    -SafeModeAdministratorPassword (ConvertTo-SecureString $Cfg.AdminPassword -AsPlainText -Force) `
    -NoRebootOnCompletion -Force -WarningAction SilentlyContinue
if ("$($r.Status)" -ne 'Success') { throw "Install-ADDSForest: $($r.Status) $($r.Message)" }
$StepRc = 3010
