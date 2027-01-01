# node1, domain administrator: file share witness = third vote, so one node can be lost.
Import-Module FailoverClusters
$share = "\\$($Cfg.DcHost).$($Cfg.Domain)\witness"
Wait-Until { Set-ClusterQuorum -FileShareWitness $share | Out-Null; $true } 5 "witness $share"
Get-ClusterQuorum | Format-List QuorumResource
