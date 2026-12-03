/*
  SQL storage, capacity and growth review for the SCOM databases.
  READ-ONLY. Run on the OperationsManager and OperationsManagerDW SQL servers (sysadmin).
  Same file works on both servers; sections for a database that is not on the
  server return no rows.

  Run (from the SQL server, in the folder holding this file):
    sqlcmd -S localhost -E -e -i Get-SqlStorageCapacity.sql -o %COMPUTERNAME%_StorageCapacity_Results.txt -W -s "|"

  -e echoes every command into the output file ahead of its results.
  Section 10 samples I/O for 5 minutes (change @SampleSeconds below if needed).
*/
SET NOCOUNT ON;
GO
PRINT '=== Section 1: Server and collection time ===';
SELECT @@SERVERNAME AS server_name,
       SERVERPROPERTY('ProductVersion') AS product_version,
       SYSDATETIMEOFFSET() AS local_time,
       SYSUTCDATETIME() AS utc_time,
       (SELECT sqlserver_start_time FROM sys.dm_os_sys_info) AS sql_start_time;
GO
PRINT '=== Section 2: Volume free space for volumes holding SCOM and tempdb files ===';
SELECT DISTINCT vs.volume_mount_point,
       vs.logical_volume_name,
       CAST(vs.total_bytes / 1048576.0 AS decimal(18,0))     AS total_mb,
       CAST(vs.available_bytes / 1048576.0 AS decimal(18,0)) AS free_mb,
       CAST(100.0 * vs.available_bytes / vs.total_bytes AS decimal(5,1)) AS free_pct
FROM sys.master_files mf
CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
WHERE DB_NAME(mf.database_id) IN ('OperationsManager','OperationsManagerDW','tempdb')
ORDER BY vs.volume_mount_point;
GO
PRINT '=== Section 3: File size, max size and growth settings ===';
SELECT DB_NAME(mf.database_id) AS database_name,
       mf.name AS logical_name,
       mf.type_desc,
       mf.physical_name,
       CAST(mf.size / 128.0 AS decimal(18,2)) AS size_mb,
       CASE mf.max_size WHEN -1 THEN 'UNLIMITED' WHEN 0 THEN 'NO GROWTH'
            ELSE CAST(CAST(mf.max_size / 128.0 AS decimal(18,0)) AS varchar(20)) + ' MB' END AS max_size,
       CASE WHEN mf.growth = 0 THEN 'DISABLED'
            WHEN mf.is_percent_growth = 1 THEN CAST(mf.growth AS varchar(10)) + ' %'
            ELSE CAST(mf.growth / 128 AS varchar(10)) + ' MB' END AS growth
FROM sys.master_files mf
WHERE DB_NAME(mf.database_id) IN ('OperationsManager','OperationsManagerDW','tempdb')
ORDER BY database_name, mf.file_id;
GO
PRINT '=== Section 4: Space used inside each file ===';
IF DB_ID('OperationsManager') IS NOT NULL
EXEC ('USE [OperationsManager];
SELECT DB_NAME() AS database_name, name AS logical_name, type_desc,
       CAST(size/128.0 AS decimal(18,2)) AS size_mb,
       CAST(FILEPROPERTY(name,''SpaceUsed'')/128.0 AS decimal(18,2)) AS used_mb,
       CAST((size - FILEPROPERTY(name,''SpaceUsed''))/128.0 AS decimal(18,2)) AS free_mb
FROM sys.database_files;');
IF DB_ID('OperationsManagerDW') IS NOT NULL
EXEC ('USE [OperationsManagerDW];
SELECT DB_NAME() AS database_name, name AS logical_name, type_desc,
       CAST(size/128.0 AS decimal(18,2)) AS size_mb,
       CAST(FILEPROPERTY(name,''SpaceUsed'')/128.0 AS decimal(18,2)) AS used_mb,
       CAST((size - FILEPROPERTY(name,''SpaceUsed''))/128.0 AS decimal(18,2)) AS free_mb
FROM sys.database_files;');
GO
PRINT '=== Section 5: Log reuse wait, recovery model, and log space ===';
SELECT name AS database_name, recovery_model_desc, log_reuse_wait_desc, state_desc
FROM sys.databases
WHERE name IN ('OperationsManager','OperationsManagerDW','tempdb');
DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS;
GO
PRINT '=== Section 6: File size history from full backups since 2026-09-01 ===';
SELECT bs.database_name,
       bs.backup_start_date,
       bf.logical_name,
       bf.file_type,
       CAST(bf.file_size / 1048576.0 AS decimal(18,2)) AS file_size_mb,
       CAST(bf.backup_size / 1048576.0 AS decimal(18,2)) AS used_in_backup_mb
FROM msdb.dbo.backupset bs
JOIN msdb.dbo.backupfile bf ON bf.backup_set_id = bs.backup_set_id
WHERE bs.database_name IN ('OperationsManager','OperationsManagerDW')
  AND bs.type = 'D'
  AND bs.backup_start_date >= '2026-09-01'
ORDER BY bs.database_name, bf.logical_name, bs.backup_start_date;
GO
PRINT '=== Section 7: Error log search (all retained logs) for space and log-full errors ===';
IF OBJECT_ID('tempdb..#logs') IS NOT NULL DROP TABLE #logs;
IF OBJECT_ID('tempdb..#hits') IS NOT NULL DROP TABLE #hits;
CREATE TABLE #logs (ArchiveNo int, LogDate datetime, LogSize bigint);
INSERT #logs EXEC sys.sp_enumerrorlogs;
CREATE TABLE #hits (ArchiveNo int NULL, LogDate datetime, ProcessInfo nvarchar(100), Text nvarchar(max));
DECLARE @n int, @s nvarchar(100);
DECLARE @terms TABLE (t nvarchar(100));
INSERT @terms VALUES (N'1105'),(N'9002'),(N'could not allocate'),(N'transaction log for database'),
                     (N'Autogrow'),(N'5144'),(N'5145'),(N'disk is full'),(N'insufficient disk space');
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT l.ArchiveNo, t.t FROM #logs l CROSS JOIN @terms t;
OPEN c; FETCH NEXT FROM c INTO @n, @s;
WHILE @@FETCH_STATUS = 0
BEGIN
    INSERT #hits (LogDate, ProcessInfo, Text) EXEC sys.xp_readerrorlog @n, 1, @s;
    UPDATE #hits SET ArchiveNo = @n WHERE ArchiveNo IS NULL;
    FETCH NEXT FROM c INTO @n, @s;
END
CLOSE c; DEALLOCATE c;
SELECT ArchiveNo, LogDate AS ArchiveLastWrite FROM #logs ORDER BY ArchiveNo;
SELECT DISTINCT ArchiveNo, LogDate, ProcessInfo, Text FROM #hits ORDER BY LogDate;
GO
PRINT '=== Section 8: Default trace - autogrow, shrink and ALTER DATABASE events ===';
DECLARE @p nvarchar(260);
SELECT @p = path FROM sys.traces WHERE is_default = 1;
IF @p IS NULL
    SELECT 'Default trace is disabled' AS note;
ELSE
BEGIN
    SET @p = LEFT(@p, LEN(@p) - CHARINDEX('_', REVERSE(@p))) + '.trc';
    SELECT MIN(StartTime) AS trace_oldest_event, MAX(StartTime) AS trace_newest_event
    FROM sys.fn_trace_gettable(@p, DEFAULT);
    SELECT t.StartTime, te.name AS event_name, t.DatabaseName, t.FileName,
           CAST(t.IntegerData * 8 / 1024.0 AS decimal(18,2)) AS growth_mb,
           t.Duration / 1000 AS duration_ms, t.LoginName, t.HostName, t.ApplicationName
    FROM sys.fn_trace_gettable(@p, DEFAULT) t
    JOIN sys.trace_events te ON te.trace_event_id = t.EventClass
    WHERE t.EventClass IN (92, 93, 94, 95, 164)
      AND ( (t.EventClass IN (92,93,94,95) AND t.DatabaseName IN ('OperationsManager','OperationsManagerDW','tempdb'))
         OR (t.EventClass = 164 AND t.ObjectType = 16964) )   -- 16964 = database object (ALTER DATABASE)
    ORDER BY t.StartTime;
END
GO
PRINT '=== Section 9: SQL Agent alerts and who they notify ===';
SELECT a.name, a.message_id, a.severity, a.enabled, a.performance_condition,
       a.occurrence_count, a.last_occurrence_date, a.last_occurrence_time,
       o.name AS operator_name, o.email_address
FROM msdb.dbo.sysalerts a
LEFT JOIN msdb.dbo.sysnotifications n ON n.alert_id = a.id
LEFT JOIN msdb.dbo.sysoperators o ON o.id = n.operator_id
ORDER BY a.name;
GO
PRINT '=== Section 10: I/O latency sample per file (delta over sample window) ===';
DECLARE @SampleSeconds int = 300;
DECLARE @delay char(8) = CONVERT(char(8), DATEADD(second, @SampleSeconds, 0), 108);
IF OBJECT_ID('tempdb..#io1') IS NOT NULL DROP TABLE #io1;
SELECT database_id, file_id, num_of_reads, num_of_writes, io_stall_read_ms, io_stall_write_ms,
       num_of_bytes_read, num_of_bytes_written
INTO #io1 FROM sys.dm_io_virtual_file_stats(NULL, NULL);
SELECT SYSDATETIMEOFFSET() AS sample_start, @SampleSeconds AS sample_seconds;
WAITFOR DELAY @delay;
SELECT SYSDATETIMEOFFSET() AS sample_end;
SELECT DB_NAME(b.database_id) AS database_name, mf.name AS logical_name, mf.type_desc,
       b.num_of_reads - a.num_of_reads   AS reads,
       b.num_of_writes - a.num_of_writes AS writes,
       CAST((b.num_of_bytes_read - a.num_of_bytes_read) / 1048576.0 AS decimal(18,2))       AS mb_read,
       CAST((b.num_of_bytes_written - a.num_of_bytes_written) / 1048576.0 AS decimal(18,2)) AS mb_written,
       CASE WHEN b.num_of_reads - a.num_of_reads = 0 THEN 0
            ELSE (b.io_stall_read_ms - a.io_stall_read_ms) / (b.num_of_reads - a.num_of_reads) END   AS avg_read_ms,
       CASE WHEN b.num_of_writes - a.num_of_writes = 0 THEN 0
            ELSE (b.io_stall_write_ms - a.io_stall_write_ms) / (b.num_of_writes - a.num_of_writes) END AS avg_write_ms
FROM sys.dm_io_virtual_file_stats(NULL, NULL) b
JOIN #io1 a ON a.database_id = b.database_id AND a.file_id = b.file_id
JOIN sys.master_files mf ON mf.database_id = b.database_id AND mf.file_id = b.file_id
WHERE DB_NAME(b.database_id) IN ('OperationsManager','OperationsManagerDW','tempdb')
ORDER BY database_name, mf.file_id;
GO
