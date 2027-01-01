# node1, domain administrator: two-node cluster without shared storage.
Import-Module FailoverClusters
$nodes = $Cfg.Node1, $Cfg.Node2
foreach ($n in $nodes) { Wait-Until { Resolve-DnsName "$n.$($Cfg.Domain)" -Type A -DnsOnly } 5 "no DNS record for $n" }
if (-not (Get-Service ClusSvc -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running')) {
    New-Cluster -Name $Cfg.Cluster -Node $nodes -StaticAddress $Cfg.ClusterIp -NoStorage -Force `
        -WarningAction SilentlyContinue | Out-Null
}
$have = (Get-ClusterNode).Name
foreach ($n in $nodes) { if ($have -notcontains $n) { Add-ClusterNode -Name $n -NoStorage | Out-Null } }
Wait-Until { @(Get-ClusterNode | Where-Object State -eq 'Up').Count -eq 2 } 5 'both cluster nodes are not up'
Get-ClusterNode | Format-Table Name, State
