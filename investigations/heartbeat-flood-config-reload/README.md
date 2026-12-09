# Daily heartbeat failure flood after an hourly config reload

A SCOM 2025 management group with two management servers (MS1, MS2) and an OpsDB acting as the pool's observer. Every morning at about the same time, MS1 drops and a flood of **Health Service Heartbeat Failure** alerts goes out. No SQL Agent job runs at that time.

## What's been found so far

| | Day 1 | Day 2 |
|---|---|---|
| Config reload on MS1 (21025 → 1210) | ~08:05 | 08:05:18 |
| First heartbeat failure alert | 08:07:49 | 08:08:30 |
| Pool lease lost on all 4 pools (15002 / 15004) | 08:19:02 | 08:16:10–24 |
| Pool regained (15003) | 08:20:03 | 08:17:25 |

- **MS1 receives new config every hour at about :05.** Each reload logs 21025, 1210, 7023, three 5009s (instance tables deleted from the Health Service store) and one 1201 for the same unsealed MP, `Microsoft.SQLServer.Overrides` version 1.0.0.0. Nobody is knowingly editing that MP.
- **Only the 08:00 reload is followed by quorum loss.** Other hours with several reloads in them (up to 9) had none.
- **The heartbeat alerts come 8–11 minutes before the quorum loss.** So quorum loss isn't what starts this. The working theory is:

  **08:05 reload → MS1's Health Service stalls → heartbeats stop (alert ~3 min later) → the stall lasts long enough for lease requests to time out (15004) → it recovers and pool ownership is reassigned (the extra reloads in that hour).**

- The daily time creeps by ~40 seconds a day, which fits a timer counted from a service start rather than a clock-time schedule.
- Pool membership is correct: both management servers, no gateways. Each pool has 3 voters (2 members + the OpsDB observer), so MS1 needs 2 of 3 to keep its lease.

## Scripts, in the order to run them

All read-only. Run on a management server, elevated, unless noted.

| Script | Question it answers |
|---|---|
| `Get-HeartbeatAlertSummary.ps1` | When exactly does the flood start, did a management server drop first, and are the affected agents all on one management server? |
| `Get-ConfigReloadTimeline.ps1` | **The key test.** How long does each hourly reload take (21025 → 1210)? If 08:05 takes minutes and other hours take seconds, the reload is the cause. Also lists every MP downloaded and every pool lease event. |
| `Get-MSEventWindow.ps1` | What did each server log between 08:00 and 08:25? Shows Operations Manager log gaps (a stalled Health Service goes quiet). Run it for both days and compare. Add the OpsDB SQL server with `-Computers`. |
| `Get-PoolSnapshot.ps1` | Are both pool members actually running and available (not grey)? When did HealthService, cshost and the SDK service last start? A start time near 08:05 explains the daily timing. |
| `Watch-MPWriter.ps1` | What rewrites the overrides MP every hour? Start it at :00 with `-ManagementPack Microsoft.SQLServer.Overrides`. It exports the MP, diffs it when it changes and lists the SDK clients connected just before the change. |

Suggested first run:

```powershell
.\Get-HeartbeatAlertSummary.ps1
.\Get-ConfigReloadTimeline.ps1 -Hours 50
.\Get-MSEventWindow.ps1 -Start '<today> 08:00'
.\Get-MSEventWindow.ps1 -Start '<yesterday> 07:59'
.\Get-PoolSnapshot.ps1
# at hh:00, ahead of the next :05 reload:
.\Watch-MPWriter.ps1 -ManagementPack Microsoft.SQLServer.Overrides
```

## Reading the results

- **The 08:05 reload is slow, others are fast:** the reload is the trigger. Find the MP writer. Then check whether the 08:05 run changes more (`Diff_*.txt`) or whether MS1 or the OpsDB is busier at that time (Splunk query below).
- **Every reload is fast, including 08:05:** something else stalls MS1 around 08:05. Use the event window gaps and the Splunk query to find it.
- **`Watch-MPWriter` sees LastModified change:** the diff shows what changes, and the connection list shows who was connected. A client seen only around the change is the writer. If the diff is empty, the MP is being re-saved unchanged.
- **LastModified never changes, but 1201 keeps logging:** nothing is editing the MP. The Health Service is dropping and re-downloading it, so look for 1102/1103 load failures (`..\..\diagnostics\Find-SuspectMP.ps1`).
- **`Get-PoolSnapshot` shows MS2 grey or a service stopped:** MS1 is holding quorum only with the OpsDB observer, so any slow lease response during a reload drops it. Fixing MS2 makes the pool tolerant of one slow member.

## Splunk: resource use during the window

If Windows perfmon is collected from the management servers and the OpsDB SQL server (field names assume the Splunk Add-on for Windows):

```
index=<perfmon_index> host IN (<ms1>, <ms2>, <opsdb_sql>)
  earliest="<MM/DD/YYYY>:08:00:00" latest="<MM/DD/YYYY>:08:25:00"
  (object=Processor OR object=Memory OR object=LogicalDisk OR object="Health Service*")
| timechart span=30s avg(Value) by host
```

Split by `counter` once a host stands out. A CPU or memory spike on MS1 means the reload itself is heavy. Disk latency on the SQL server means the reload is waiting on the OpsDB. A gap in MS1's data means it hung.

## Event IDs used here

| ID | Source | Meaning |
|---|---|---|
| 21025 | OpsMgr Connector | New configuration received from the config service |
| 1210 | HealthService | New configuration became active |
| 1200 / 1201 | HealthService | New management pack requested / received (names the MP and version) |
| 5009 | Health Service ESE Store | Instance table deleted from the local store |
| 7023–7028 | HealthService | Secure configuration and Run As accounts reloaded |
| 15002 / 15004 | HealthService (Pool Manager) | Lease lost: half or fewer pool members acknowledged; workflows for the pool's objects unloaded |
| 15003 | HealthService (Pool Manager) | Pool ownership restored |
| 20000 | OpsMgr Connector | A device not in this management group tried to connect |
