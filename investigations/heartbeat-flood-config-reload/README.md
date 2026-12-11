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

### Update after running the scripts

- **The reload isn't slow.** No reload on either server took over 60 seconds (MS1 max 41s, MS2 max 52s), including 08:05. The working theory above is wrong about the reload being the stall.
- **Only the Health Service on MS1 goes quiet, not Windows.** MS1's Operations Manager log is silent for about 4 minutes each morning (day 1: 08:05:57–08:09:50, day 2: 08:08:56–08:12:56), but its System log keeps writing, and the Health Service process ID is unchanged.
- **MS2 takes over during the silence.** It logs a burst of Data Warehouse sync workflows, 15003 ("availability of one or more members of the pool has changed"), and group calculation rules starting. MS1 logs 15004 later, after it comes back and finds its lease gone.
- **Agent load isn't the cause.** MS1 logs ~430 file transfers (2110) every hour, because every agent re-downloads the overrides MP. The 08:00 hours are higher (743 and 661), but a 13:00 hour (637) and a 14:00 hour (1,623) had no drop. The extra transfers at 08:00 come after the silence: agents catching up.
- **Something else runs on MS1 at that time.** The System log shows the Network Setup Service trigger-starting at 08:08:08 on both days (to the second, so clock-scheduled; it starts when something queries network adapter configuration, typical of an inventory scan), and Microsoft Policy Platform services starting at 08:09:06. Leading suspects: a security or management agent's scheduled assessment or scan (vulnerability scanner agent or network scan hitting 5723/5724, EDR scheduled scan, ConfigMgr inventory or compliance evaluation).
- **ConfigMgr is ruled out.** Day 2's silence overlapped a CIDownloader burst, but `Test-ConfigMgrCorrelation.ps1` (ConfigMgr logs reaching back several days) showed zero ConfigMgr activity during day 1's silence, a ratio of only 2 on day 2, and configuration item IDs for a required application deployment, not a baseline. No baseline evaluated in either window, and the busiest ConfigMgr hours had no silences. Scheduled tasks, Defender and Rapid7/iboss logs also showed nothing in the window.
- **Still unexplained: the Network Setup Service starts at 08:08:08 on both days.** Something queries network configuration at the same clock time each morning. `Get-ProcessLaunches.ps1` (Security 4688 / Sysmon 1) or an EDR process search for 08:04–08:10 on both days should show what.
- **Side issues found:** event 100, `GetOpsMgrDBPercentFreeSpace.ps1` fails with "VIEW SERVER PERFORMANCE STATE" (the workflow's account lacks that SQL 2022 permission on the OpsDB server). About 250–290 20000 events an hour (devices not in this management group trying to connect).

## Scripts, in the order to run them

All read-only except `Suspend-AllNotifications.ps1`, `Resume-AllNotifications.ps1` and the `scheduled\` task scripts. Run on a management server, elevated, unless noted.

| Script | Question it answers |
|---|---|
| `Get-HeartbeatAlertSummary.ps1` | When exactly does the flood start, did a management server drop first, and are the affected agents all on one management server? |
| `Get-ConfigReloadTimeline.ps1` | **The key test.** How long does each hourly reload take (21025 → 1210)? If 08:05 takes minutes and other hours take seconds, the reload is the cause. Also lists every MP downloaded and every pool lease event. |
| `Get-MSEventWindow.ps1` | What did each server log between 08:00 and 08:25? Shows Operations Manager log gaps (a stalled Health Service goes quiet). Run it for both days and compare. Add the OpsDB SQL server with `-Computers`. |
| `Get-PoolSnapshot.ps1` | Are both pool members actually running and available (not grey)? When did HealthService, cshost and the SDK service last start? A start time near 08:05 explains the daily timing. |
| `Find-WindowActivity.ps1` | What else ran on the server during the silence? Scheduled tasks that ran in the window or have a daily trigger in it, ConfigMgr client log activity, Defender events, and Rapid7 / iboss (or any folder you add) log lines timestamped inside the window. Run with `-ComputerName <ms1> -Start '<date> 08:00'` for each day. |
| `Test-ConfigMgrCorrelation.ps1` | **Proves or rules out ConfigMgr.** For every Health Service silence, compares ConfigMgr client log activity around it with its average (a ratio), lists the configuration item IDs it was working on, and shows which compliance baselines last evaluated in that window, plus baseline schedules from client policy. Run with `-ComputerName <ms1> -Days 2`. |
| `Get-ProcessLaunches.ps1` | Which processes started in the window, with parent and command line (Security 4688, plus Sysmon 1 if installed)? Also reports whether process-creation auditing is on and how far back the Security log reaches, so an empty result means something. Run on MS1 with `-Start '<date> 08:04'` for each day. |
| `Find-HeartbeatSubscriptions.ps1` | Which enabled notification subscriptions could email heartbeat failure alerts? Lists those that reference the heartbeat alert or monitors, and those not limited to any group, class or object (they match every alert). Saves their IDs to a file you can edit and use to mute them for the morning window and re-enable afterwards. |
| `Suspend-AllNotifications.ps1` | **Changes SCOM** (`-DryRun` first). Turns off every enabled notification subscription for a noisy window, after saving the list. `-Keep '<regex>'` leaves matching subscriptions running throughout; `-Only '<regex>'` suspends just the matching ones (test the cycle on one first). Refuses to run twice without a resume in between. Alerts are still raised; only notifications stop. |
| `Resume-AllNotifications.ps1` | **Changes SCOM** (`-DryRun` first). Turns back on exactly what `Suspend-AllNotifications.ps1` turned off, so subscriptions that were already disabled stay disabled. |
| `scheduled\Register-NotificationWindow.ps1` | **Changes this server** (creates scheduled tasks; `-DryRun` first). For unattended mornings: on each day in `-Days`, suspends notifications at 07:50 (`-Keep` regex left running), resumes at 09:00 / 09:20 / 12:00 (extra runs are harmless), and at 09:35 runs `scheduled\Run-Capture.ps1` to save process launches, the event window, heartbeat alerts and pool events before the logs roll over. `-Show` lists the tasks, `-Unregister` removes them. Runs as an account in the SCOM Operations Manager Administrators role. Wrappers: `Run-Suspend.ps1`, `Run-Resume.ps1`, `Run-Capture.ps1` (each logs to `C:\Temp\SCOMDiag`). |
| `Watch-MPWriter.ps1` | What rewrites the overrides MP every hour? Start it at :00 with `-ManagementPack Microsoft.SQLServer.Overrides`. It exports the MP, diffs it when it changes and lists the SDK clients connected just before the change. |

Suggested first run:

```powershell
.\Get-HeartbeatAlertSummary.ps1
.\Get-ConfigReloadTimeline.ps1 -Hours 50
.\Get-MSEventWindow.ps1 -Start '<today> 08:00'
.\Get-MSEventWindow.ps1 -Start '<yesterday> 07:59'
.\Get-PoolSnapshot.ps1
.\Find-WindowActivity.ps1 -ComputerName <ms1> -Start '<today> 08:00'
.\Find-WindowActivity.ps1 -ComputerName <ms1> -Start '<yesterday> 08:00'
.\Test-ConfigMgrCorrelation.ps1 -ComputerName <ms1> -Days 2
.\Get-ProcessLaunches.ps1 -ComputerName <ms1> -Start '<today> 08:04'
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

Which process was busy on MS1 during the silence (look for a security agent, `HealthService` or `MonitoringHost` climbing):

```
index=<perfmon_index> host=<ms1> object=Process counter="% Processor Time"
  earliest="<MM/DD/YYYY>:08:00:00" latest="<MM/DD/YYYY>:08:20:00"
| timechart span=30s avg(Value) by instance limit=10 useother=f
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
