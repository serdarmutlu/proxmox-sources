# node1, domain administrator: database, availability group, seeding, listener.
$n1 = $Cfg.Node1; $n2 = $Cfg.Node2; $dom = $Cfg.Domain; $ag = $Cfg.Ag; $db = $Cfg.Database
$s1 = (Invoke-Sql 'SELECT @@SERVERNAME AS n' $n1).n
$s2 = (Invoke-Sql 'SELECT @@SERVERNAME AS n' $n2).n

if (-not (Invoke-Sql "SELECT 1 AS x FROM sys.availability_groups WHERE name = N'$ag'" $n1)) {
    Invoke-Sql "IF DB_ID(N'$db') IS NULL CREATE DATABASE [$db];" $n1
    Invoke-Sql @"
ALTER DATABASE [$db] SET RECOVERY FULL;
GO
USE [$db];
IF OBJECT_ID(N'dbo.heartbeat') IS NULL
  CREATE TABLE dbo.heartbeat (id int IDENTITY PRIMARY KEY, at datetime2 NOT NULL DEFAULT SYSDATETIME(),
                              server sysname NOT NULL DEFAULT @@SERVERNAME);
INSERT dbo.heartbeat DEFAULT VALUES;
GO
BACKUP DATABASE [$db] TO DISK = N'D:\Backup\$db-initial.bak' WITH INIT, FORMAT, COMPRESSION;
"@ $n1
    $replica = {
        param($s, $h) @"
  N'$s' WITH (ENDPOINT_URL = N'TCP://$h.${dom}:5022', AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
    FAILOVER_MODE = AUTOMATIC, SEEDING_MODE = AUTOMATIC,
    SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL, READ_ONLY_ROUTING_URL = N'TCP://$h.${dom}:1433'))
"@
    }
    Invoke-Sql @"
CREATE AVAILABILITY GROUP [$ag] WITH (AUTOMATED_BACKUP_PREFERENCE = SECONDARY, DB_FAILOVER = ON)
FOR DATABASE [$db] REPLICA ON
$(& $replica $s1 $n1),
$(& $replica $s2 $n2);
GO
ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$s1' WITH (PRIMARY_ROLE (READ_ONLY_ROUTING_LIST = (N'$s2', N'$s1')));
ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$s2' WITH (PRIMARY_ROLE (READ_ONLY_ROUTING_LIST = (N'$s1', N'$s2')));
ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;
"@ $n1
    "Availability group $ag created"
}
if (-not (Invoke-Sql "SELECT 1 AS x FROM sys.availability_groups WHERE name = N'$ag'" $n2)) {
    Invoke-Sql "ALTER AVAILABILITY GROUP [$ag] JOIN; ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;" $n2
    "$s2 joined, seeding started"
}
$primary = (Invoke-Sql "SELECT primary_replica AS p FROM sys.dm_hadr_availability_group_states" $n1).p
Wait-Until {
    (Invoke-Sql "SELECT COUNT(*) AS c FROM sys.dm_hadr_database_replica_states WHERE synchronization_state_desc = 'SYNCHRONIZED'" $primary).c -ge 2
} 15 'database did not reach SYNCHRONIZED'

if (-not (Invoke-Sql 'SELECT 1 AS x FROM sys.availability_group_listeners' $primary)) {
    Invoke-Sql "ALTER AVAILABILITY GROUP [$ag] ADD LISTENER N'$($Cfg.Listener)' (WITH IP ((N'$($Cfg.ListenerIp)', N'$($Cfg.Netmask)')), PORT = 1433);" $primary
}
Wait-Until { Invoke-Sql 'SELECT 1 AS x' $Cfg.ListenerIp } 5 'listener does not answer'
"Listener $($Cfg.Listener) ($($Cfg.ListenerIp)) -> $((Invoke-Sql 'SELECT @@SERVERNAME AS n' $Cfg.ListenerIp).n)"
