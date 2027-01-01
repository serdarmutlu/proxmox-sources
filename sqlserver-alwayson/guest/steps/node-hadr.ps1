# Each node, domain administrator: Always On switch, mirroring endpoint, logins.
if ((Invoke-Sql "SELECT CONVERT(int,SERVERPROPERTY('IsHadrEnabled')) AS h").h -ne 1) {
    $ns = Get-CimInstance -Namespace root\Microsoft\SqlServer -ClassName __NAMESPACE |
        Where-Object Name -like 'ComputerManagement*' |
        Sort-Object { [int]($_.Name -replace '\D') } | Select-Object -Last 1
    $h = Get-CimInstance -Namespace "root\Microsoft\SqlServer\$($ns.Name)" -ClassName HADRServiceSettings `
        -Filter "InstanceName='MSSQLSERVER'"
    Invoke-CimMethod -InputObject $h -MethodName ChangeHADRService -Arguments @{ HADRServiceEnabled = [uint32]1 } | Out-Null
    Restart-Service MSSQLSERVER -Force
    Start-Service SQLSERVERAGENT
    Wait-Until { Invoke-Sql 'SELECT 1 AS x' } 5 'SQL Server does not answer'
    if ((Invoke-Sql "SELECT CONVERT(int,SERVERPROPERTY('IsHadrEnabled')) AS h").h -ne 1) { throw 'Always On could not be enabled' }
}
$svc = "$($Cfg.Netbios)\$($Cfg.SvcUser)"
# SYSTEM: the cluster service checks AG health with it, and the host's status/failover use it.
Invoke-Sql @"
IF NOT EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints)
  CREATE ENDPOINT Hadr_endpoint STATE = STARTED AS TCP (LISTENER_PORT = 5022)
  FOR DATABASE_MIRRORING (ROLE = ALL, AUTHENTICATION = WINDOWS NEGOTIATE, ENCRYPTION = REQUIRED ALGORITHM AES);
IF SUSER_ID(N'$svc') IS NULL CREATE LOGIN [$svc] FROM WINDOWS;
GRANT CONNECT ON ENDPOINT::Hadr_endpoint TO [$svc];
IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
GRANT ALTER ANY AVAILABILITY GROUP, CONNECT SQL, VIEW SERVER STATE, VIEW ANY DEFINITION TO [NT AUTHORITY\SYSTEM];
IF SUSER_ID(N'$($Cfg.MonLogin)') IS NULL
  CREATE LOGIN [$($Cfg.MonLogin)] WITH PASSWORD = N'$($Cfg.MonPassword)', SID = $($Cfg.MonSid), CHECK_POLICY = OFF;
GRANT VIEW SERVER STATE, VIEW ANY DEFINITION, CONNECT ANY DATABASE TO [$($Cfg.MonLogin)];
ALTER EVENT SESSION AlwaysOn_health ON SERVER WITH (STARTUP_STATE = ON);
IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'AlwaysOn_health')
  ALTER EVENT SESSION AlwaysOn_health ON SERVER STATE = START;
"@
'Always On enabled, endpoint 5022 ready'
