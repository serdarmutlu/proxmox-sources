# DC: witness share for the cluster account, and its right to create the listener's AD object.
$cno = "$($Cfg.Netbios)\$($Cfg.Cluster)$"
Wait-Until { Get-ADComputer $Cfg.Cluster } 5 'cluster computer object not in AD'
$ou = 'OU=SQLAG,' + (Get-ADDomain).DistinguishedName
foreach ($ace in "${cno}:CCDC;computer", "${cno}:GR") {
    $o = dsacls $ou /I:T /G $ace
    if ($LASTEXITCODE) { throw "dsacls $ace failed: $($o | Select-Object -Last 2)" }
}
New-Item -ItemType Directory -Force C:\witness | Out-Null
icacls C:\witness /grant "${cno}:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE) { throw 'icacls failed on C:\witness' }
if (-not (Get-SmbShare witness -ErrorAction SilentlyContinue)) {
    New-SmbShare witness -Path C:\witness -FullAccess $cno, "$($Cfg.Netbios)\Domain Admins" | Out-Null
}
'Witness share and OU rights ready'
