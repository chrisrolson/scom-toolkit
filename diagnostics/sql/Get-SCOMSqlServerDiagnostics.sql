/*
  SCOM SQL server diagnostics. READ-ONLY. Run on each SCOM SQL server (OpsDB and DW).
  Needs sysadmin, or VIEW SERVER STATE + msdb read.

  Set the time window below (server local time), then run:
    sqlcmd -S localhost -E -i Get-SCOMSqlServerDiagnostics.sql -o %COMPUTERNAME%_SqlServerDiag.txt -W -s "|"

  Collects: databases and broker state, SQL Agent job history and backups in the window,
  error log for the window plus all login/SSPI failures, current blocking, top waits,
  log space, tempdb usage, and per-file I/O latency since SQL start.
*/
SET NOCOUNT ON;
DECLARE @From datetime = '2026-01-01 00:00';   -- window start
DECLARE @To   datetime = '2026-01-02 00:00';   -- window end
DECLARE @FromText nvarchar(30) = CONVERT(nvarchar(30), @From, 120);
DECLARE @ToText   nvarchar(30) = CONVERT(nvarchar(30), @To, 120);

SELECT @@SERVERNAME AS server_name, SYSDATETIMEOFFSET() AS server_time_with_offset, @@VERSION AS version;

SELECT name, state_desc, recovery_model_desc, is_broker_enabled, service_broker_guid
FROM sys.databases WHERE name LIKE 'OperationsManager%' OR name = 'tempdb';

/* SQL Agent job history in the window */
SELECT j.name AS job_name, msdb.dbo.agent_datetime(h.run_date, h.run_time) AS run_start,
       h.step_id, h.step_name, h.run_status, h.run_duration, LEFT(h.message, 400) AS message
FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id
WHERE h.run_date BETWEEN CONVERT(int, CONVERT(char(8), @From, 112)) AND CONVERT(int, CONVERT(char(8), @To, 112))
ORDER BY run_start;

/* Backups in the window */
SELECT database_name, type, backup_start_date, backup_finish_date, backup_size / 1048576.0 AS size_mb
FROM msdb.dbo.backupset
WHERE backup_start_date >= @From AND backup_start_date < @To
ORDER BY backup_start_date;

/* SQL error log for the window (if rolled, repeat with log number 1..6; sp_enumerrorlogs lists them) */
EXEC master.dbo.sp_enumerrorlogs;
EXEC master.dbo.xp_readerrorlog 0, 1, NULL, NULL, @FromText, @ToText;
EXEC master.dbo.xp_readerrorlog 0, 1, N'Login failed', NULL, NULL, NULL;
EXEC master.dbo.xp_readerrorlog 0, 1, N'SSPI', NULL, NULL, NULL;

/* Current blocking */
SELECT r.session_id, r.blocking_session_id, r.status, r.command, r.wait_type, r.wait_time,
       DB_NAME(r.database_id) AS db, s.login_name, s.program_name, LEFT(t.text, 400) AS sql_text
FROM sys.dm_exec_requests r
JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE r.session_id <> @@SPID AND s.is_user_process = 1
ORDER BY r.blocking_session_id DESC, r.wait_time DESC;

/* Top waits since restart (common benign waits excluded) */
SELECT TOP 20 wait_type, waiting_tasks_count, wait_time_ms, signal_wait_time_ms
FROM sys.dm_os_wait_stats
WHERE wait_type NOT IN ('SLEEP_TASK','BROKER_TASK_STOP','BROKER_TO_FLUSH','SQLTRACE_BUFFER_FLUSH','CLR_AUTO_EVENT',
  'CLR_MANUAL_EVENT','LAZYWRITER_SLEEP','XE_TIMER_EVENT','XE_DISPATCHER_WAIT','REQUEST_FOR_DEADLOCK_SEARCH',
  'LOGMGR_QUEUE','CHECKPOINT_QUEUE','WAITFOR','BROKER_EVENTHANDLER','BROKER_RECEIVE_WAITFOR','DIRTY_PAGE_POLL',
  'HADR_FILESTREAM_IOMGR_IOCOMPLETION','SP_SERVER_DIAGNOSTICS_SLEEP','QDS_PERSIST_TASK_MAIN_LOOP_SLEEP',
  'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP','SLEEP_SYSTEMTASK','ONDEMAND_TASK_QUEUE','BROKER_TRANSMITTER')
ORDER BY wait_time_ms DESC;

/* Log space, TempDB usage, file latency */
DBCC SQLPERF(LOGSPACE);

SELECT SUM(unallocated_extent_page_count) / 128.0 AS tempdb_free_mb,
       SUM(version_store_reserved_page_count) / 128.0 AS version_store_mb,
       SUM(internal_object_reserved_page_count) / 128.0 AS internal_objects_mb,
       SUM(user_object_reserved_page_count) / 128.0 AS user_objects_mb
FROM tempdb.sys.dm_db_file_space_usage;

SELECT DB_NAME(vfs.database_id) AS db, mf.physical_name, vfs.num_of_reads, vfs.num_of_writes,
       CASE WHEN vfs.num_of_reads  = 0 THEN 0 ELSE vfs.io_stall_read_ms  / vfs.num_of_reads  END AS avg_read_ms,
       CASE WHEN vfs.num_of_writes = 0 THEN 0 ELSE vfs.io_stall_write_ms / vfs.num_of_writes END AS avg_write_ms
FROM sys.dm_io_virtual_file_stats(NULL, NULL) vfs
JOIN sys.master_files mf ON mf.database_id = vfs.database_id AND mf.file_id = vfs.file_id
ORDER BY avg_write_ms DESC;
