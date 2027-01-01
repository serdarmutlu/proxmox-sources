# Helpers shared by every step. ASCII only: files are sent through the guest agent.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Off

function Wait-Until([scriptblock]$Test, [int]$Minutes, [string]$What) {
    $end = (Get-Date).AddMinutes($Minutes); $last = ''
    while ((Get-Date) -lt $end) {
        try { if (& $Test) { return } ; $last = '' } catch { $last = "$_" }
        Start-Sleep 5
    }
    throw "Timeout ($Minutes min): $What. $last"
}

function Set-ServerAddress {
    # One NIC per VM. Static address, and only the lab DC as DNS server on the nodes.
    $nic = Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | Select-Object -First 1
    if (-not $nic) { throw 'No connected network adapter (VirtIO NetKVM driver?)' }
    $i = $nic.ifIndex
    if (-not (Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object IPAddress -eq $Cfg.Ip)) {
        Set-NetIPInterface -InterfaceIndex $i -Dhcp Disabled
        Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Remove-NetIPAddress -Confirm:$false
        Get-NetRoute -InterfaceIndex $i -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Remove-NetRoute -Confirm:$false
        New-NetIPAddress -InterfaceIndex $i -IPAddress $Cfg.Ip -PrefixLength $Cfg.Prefix `
            -DefaultGateway $Cfg.Gateway | Out-Null
    }
    $i
}

function Invoke-Sql {
    # .NET client, so no sqlcmd or SqlServer module is needed. Returns rows.
    param([string]$Query, [string]$Server = 'localhost', [string]$Database = 'master', [int]$Timeout = 300)
    $c = New-Object Data.SqlClient.SqlConnection
    $c.ConnectionString = "Server=$Server;Database=$Database;Integrated Security=SSPI;" +
                          'TrustServerCertificate=True;Connect Timeout=15;Pooling=False'
    $c.Open()
    try {
        foreach ($batch in [regex]::Split($Query, '(?im)^\s*GO\s*$')) {
            if (-not $batch.Trim()) { continue }
            $cmd = $c.CreateCommand(); $cmd.CommandText = $batch; $cmd.CommandTimeout = $Timeout
            # Fill() also drains later result sets, so an error in any statement surfaces.
            $ds = New-Object Data.DataSet
            [void](New-Object Data.SqlClient.SqlDataAdapter $cmd).Fill($ds)
            if ($ds.Tables.Count) { $ds.Tables[0].Rows }
        }
    }
    finally { $c.Close() }
}
