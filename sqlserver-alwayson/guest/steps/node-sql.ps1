# Stand-alone SQL Server default instance (an AG needs no clustered instance).
if (-not (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue)) {
    $cd = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=5' | ForEach-Object { $_.DeviceID } |
        Where-Object { Test-Path "$_\setup.exe" } | Select-Object -First 1
    if (-not $cd) { throw 'SQL Server ISO is not attached' }
    $svc = "$($Cfg.Netbios)\$($Cfg.SvcUser)"
    $arg = @(
        '/Q', '/ACTION=Install', '/IACCEPTSQLSERVERLICENSETERMS', '/SUPPRESSPRIVACYSTATEMENTNOTICE'
        "/FEATURES=$($Cfg.SqlFeatures)", '/INSTANCENAME=MSSQLSERVER', '/UPDATEENABLED=False'
        "/SQLSVCACCOUNT=`"$svc`"", "/SQLSVCPASSWORD=`"$($Cfg.SvcPassword)`"", '/SQLSVCSTARTUPTYPE=Automatic'
        "/AGTSVCACCOUNT=`"$svc`"", "/AGTSVCPASSWORD=`"$($Cfg.SvcPassword)`"", '/AGTSVCSTARTUPTYPE=Automatic'
        "/SQLSYSADMINACCOUNTS=`"$($Cfg.Netbios)\Domain Admins`" `"$($Cfg.Netbios)\Administrator`""
        '/SECURITYMODE=SQL', "/SAPWD=`"$($Cfg.SaPassword)`"", '/TCPENABLED=1', '/SQLSVCINSTANTFILEINIT=True'
        '/INSTALLSQLDATADIR="D:\MSSQL"', '/SQLUSERDBDIR="D:\Data"', '/SQLUSERDBLOGDIR="D:\Log"'
        '/SQLTEMPDBDIR="D:\TempDB"', '/SQLBACKUPDIR="D:\Backup"', "/SQLMAXMEMORY=$($Cfg.SqlMaxMemory)"
    )
    'SQL Server setup started'
    $p = Start-Process "$cd\setup.exe" -ArgumentList $arg -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) {
        Get-ChildItem 'C:\Program Files\Microsoft SQL Server\*\Setup Bootstrap\Log\Summary.txt' |
            Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content | Select-Object -First 40
        throw "SQL Server setup exit code $($p.ExitCode)"
    }
    if ($p.ExitCode -eq 3010) { $StepRc = 3010 }
}
foreach ($r in @{ n = 'SQL Server (1433)'; p = 1433 }, @{ n = 'SQL AG endpoint (5022)'; p = 5022 }) {
    if (-not (Get-NetFirewallRule -DisplayName $r.n -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $r.n -Direction Inbound -Protocol TCP -LocalPort $r.p -Action Allow | Out-Null
    }
}
if ($StepRc -eq 3010) { 'Installed, reboot required'; return }
Wait-Until { Invoke-Sql 'SELECT 1 AS x' } 5 'SQL Server does not answer'
$v = Invoke-Sql "SELECT @@SERVERNAME AS n, CONVERT(varchar(100),SERVERPROPERTY('Edition')) AS e, CONVERT(varchar(50),SERVERPROPERTY('ProductVersion')) AS v"
"$($v.n): $($v.e) $($v.v)"
if ($v.e -notmatch 'Enterprise|Developer') { "WARNING: '$($v.e)' may not support every availability group feature" }
