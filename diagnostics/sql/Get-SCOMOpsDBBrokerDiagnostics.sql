/*
  SCOM operational database: file space and Service Broker state. READ-ONLY.
  Run on the SQL server hosting OperationsManager. No queue or conversation changes.

    sqlcmd -S localhost -E -i Get-SCOMOpsDBBrokerDiagnostics.sql -o %COMPUTERNAME%_OpsDBBroker.txt -W -s "|"

  Collects: OperationsManager file sizes/growth, Service Broker queue settings and
  message backlog, transmission queue, conversation endpoint states, queue monitors
  and activated tasks.
*/
SET NOCOUNT ON;
USE OperationsManager;

SELECT DB_NAME() AS db, name, type_desc, size / 128.0 AS size_mb,
       FILEPROPERTY(name, 'SpaceUsed') / 128.0 AS used_mb, max_size, growth, physical_name
FROM sys.database_files;

/* Service Broker queues: configuration and message backlog */
SELECT q.name AS queue_name, q.is_activation_enabled, q.is_receive_enabled, q.is_enqueue_enabled,
       q.activation_procedure, q.max_readers, SUM(p.rows) AS messages_in_queue
FROM sys.service_queues q
JOIN sys.internal_tables it ON it.parent_object_id = q.object_id AND it.internal_type_desc = 'QUEUE_MESSAGES'
JOIN sys.partitions p ON p.object_id = it.object_id AND p.index_id IN (0, 1)
GROUP BY q.name, q.is_activation_enabled, q.is_receive_enabled, q.is_enqueue_enabled, q.activation_procedure, q.max_readers
ORDER BY messages_in_queue DESC;

/* Transmission errors / backlog */
SELECT to_service_name, transmission_status, COUNT(*) AS msg_count, MIN(enqueue_time) AS oldest
FROM sys.transmission_queue
GROUP BY to_service_name, transmission_status
ORDER BY msg_count DESC;

/* Conversation endpoint states */
SELECT state_desc, COUNT(*) AS conversations FROM sys.conversation_endpoints GROUP BY state_desc;

/* Activation / queue monitors */
SELECT * FROM sys.dm_broker_queue_monitors;
SELECT * FROM sys.dm_broker_activated_tasks;
