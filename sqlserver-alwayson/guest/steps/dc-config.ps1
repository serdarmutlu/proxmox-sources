# DNS forwarders, time source, OU, service account and SPNs.
Wait-Until { Get-ADDomain -Server localhost } 15 'Active Directory did not start'
Wait-Until { Get-DnsServerZone -Name $Cfg.Domain } 10 'DNS zone not loaded'
Wait-Until { Test-Path "\\$($Cfg.Domain)\SYSVOL" } 10 'SYSVOL not shared'

$i = Set-ServerAddress
Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses $Cfg.DcIp
Set-DnsServerForwarder -IPAddress $Cfg.Forwarders
w32tm /config /manualpeerlist:"pool.ntp.org,0x8" /syncfromflags:manual /reliable:yes /update | Out-Null

$dn = (Get-ADDomain).DistinguishedName
$ou = "OU=SQLAG,$dn"
if (-not (Get-ADOrganizationalUnit -Filter "Name -eq 'SQLAG'")) {
    New-ADOrganizationalUnit SQLAG -Path $dn -ProtectedFromAccidentalDeletion $false
}
$pw = ConvertTo-SecureString $Cfg.SvcPassword -AsPlainText -Force
if (-not (Get-ADUser -Filter "SamAccountName -eq '$($Cfg.SvcUser)'")) {
    New-ADUser $Cfg.SvcUser -SamAccountName $Cfg.SvcUser -UserPrincipalName "$($Cfg.SvcUser)@$($Cfg.Domain)" `
        -Path $ou -AccountPassword $pw -Enabled $true -PasswordNeverExpires $true `
        -KerberosEncryptionType AES128, AES256
}
# The service account may not register its own SPNs, so do it here (nodes + listener).
$have = (Get-ADUser $Cfg.SvcUser -Properties ServicePrincipalNames).ServicePrincipalNames
foreach ($h in $Cfg.Node1, $Cfg.Node2, $Cfg.Listener) {
    foreach ($spn in "MSSQLSvc/$h.$($Cfg.Domain)", "MSSQLSvc/$h.$($Cfg.Domain):1433") {
        if ($have -notcontains $spn) { Set-ADUser $Cfg.SvcUser -ServicePrincipalNames @{ Add = $spn } }
    }
}
"Domain $($Cfg.Domain) ready"
