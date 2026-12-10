# SCOM Toolkit

PowerShell and SQL scripts for migrating a SCOM 2022 management group to SCOM 2025, and for troubleshooting agents that show grey (unavailable) after the move.

All environment-specific names have been removed. Server names, management group names and domains are parameters, and examples use placeholders such as `OLDMG`, `NEWMG` and `oldms01.corp.contoso.com`.

## Requirements

- Windows PowerShell 5.1 (PowerShell 7 should also work)
- The `OperationsManager` module, for scripts that run on a management server
- `sqlcmd`, for the `.sql` scripts and `Get-SqlSpnCheck.ps1`
- WinRM to agents and servers, for the scripts that use `Invoke-Command`
- Run elevated. SQL scripts need sysadmin, or VIEW SERVER STATE plus msdb read.

## Before running anything

- **Read the script first.** Each one starts with a header describing what it does, where to run it and what it writes.
- **Use `-DryRun` where it exists.** Every script that changes something has one.
- **Change-making scripts:** `Remove-OldMG.ps1`, `Remove-OldMGAgents.ps1`, the `Import-*` scripts, `Set-UserRoleViews.ps1`, `Fix-MPReferences.ps1` (writes new files only), `Find-RetiredMGConfig.ps1 -Remove`, and `investigations/heartbeat-flood-config-reload/Suspend-AllNotifications.ps1` / `Resume-AllNotifications.ps1`. Everything in `diagnostics/` and `packaging/` is read-only on the systems it inspects.
- **Output is not committed.** `.gitignore` excludes results, logs and zips. Keep it that way, because collected results contain real server and account names.

## migration/

Run in this order. "Old MG" and "new MG" mean a management server in that management group.

| Script | Runs on | Changes anything? | What it does |
|---|---|---|---|
| `Export-SCOM2022.ps1` | Old MG | No | Full inventory and MP export: unsealed MPs, sealed MP XML (reference only), agents, groups and members, notifications, user roles, Run As accounts and profiles, overrides (flags instance-specific ones), global settings. With `-NewMS`, also writes a list of MPs missing or older on the new MG. Zips the result. |
| `Fix-MPReferences.ps1` | New MG | Writes files only | Fixes unsealed MP XML before import. Lowers reference versions to what's installed, removes unused references to missing MPs, and reports missing references that are in use. |
| `Import-SCOM2025.ps1` | New MG | **Yes** | Imports the export in phases: sealed gap MPs, unsealed MPs (with retry for dependency order), the Notifications Internal Library last (after backing up the new one), agent proxy settings, then a post-import report. |
| `Export-UserRoles.ps1` | Old MG | No | Exports every user role: profile, members, group and task scope by name, and view/dashboard/console task scope by ID. |
| `Import-UserRoles.ps1` | New MG | **Yes** (`-DryRun`, `-First`) | Adds missing members to built-in roles and creates custom roles with profile, members, group scope and task scope. Skips roles that already exist. |
| `Set-UserRoleViews.ps1` | New MG | **Yes** (`-DryRun`, `-Only`) | Adds view, dashboard and console task scope to custom roles by ID. Run after `Import-UserRoles.ps1`. Safe to re-run. |
| `Export-MaintSchedules.ps1` | Old MG | No | Exports maintenance schedules, translating target GUIDs to `Class::DisplayName` (GUIDs differ between MGs). |
| `Import-MaintSchedules.ps1` | New MG | **Yes** (`-DryRun`, `-Only`) | Recreates schedules as **disabled placeholders** with the right name, targets and duration. Owners set the real time and recurrence, then enable them. |
| `Remove-OldMG.ps1` | Any box with WinRM to the agents | **Yes** (`-DryRun`) | For agents listed in a file: removes the old MG and flushes the Health Service cache. Skips an agent unless it already has the new MG and can reach its new management server on TCP 5723. Restarts only HealthService. |
| `Remove-OldMGAgents.ps1` | Old MG | **Yes** (`-DryRun`) | Deletes agents from the old MG, but only those marked `DONE` in `Remove-OldMG.ps1` logs. |

## diagnostics/

For grey agents and database problems after the migration. All read-only unless noted.

| Script | Runs on | What it collects |
|---|---|---|
| `sql/Get-SqlStorageCapacity.sql` | Each SCOM SQL server | Volume free space, file size, max size and growth settings, space used per file, log reuse wait, file sizes at each full backup, an error log search for 1105/9002/autogrow/disk-full, default trace autogrow events, SQL Agent alerts, and a 5-minute per-file I/O latency sample. Run with `sqlcmd -e` so each query is echoed above its results. |
| `sql/Get-SCOMSqlServerDiagnostics.sql` | Each SCOM SQL server | For a time window you set at the top: database and broker state, Agent job history, backups, the error log, all login/SSPI failures, plus current blocking, top waits, log space, tempdb usage and file latency. |
| `sql/Get-SCOMOpsDBBrokerDiagnostics.sql` | OperationsManager SQL server | OpsDB file space and Service Broker state: queue settings and backlog, transmission queue, conversation states, queue monitors. No changes. |
| `Get-SqlSpnCheck.ps1` | Each SQL server | SQL service accounts, the listening TCP port, SPN messages in the SQL error log, SPNs registered for the host, and SPNs held by each service account. |
| `Collect-DomainAuth.ps1` | Any server | Secure channel (`nltest`, `Test-ComputerSecureChannel`), DC locator, time sync, DC SRV records per DNS server, machine Kerberos tickets, 30 days of auth/time events, and full System/Application logs. |
| `Test-SCOMSqlConnectivity.ps1` | Each management server | Reads the configured OpsDB and DW servers from the registry, then tests DNS, TCP and a Windows-authenticated connection as the running identity. Records the login SQL saw, the auth scheme (Kerberos/NTLM), full error text, SPNs, SCOM service identities, Run As accounts and key Operations Manager events. |
| `Get-OpsMgrLogCoverage.ps1` | Each management server | How far back the Operations Manager event log reaches, and any archived copies. |
| `Invoke-AgentStateCapture.ps1` | A management server | Synchronized capture comparing grey and healthy agents. `-Action Select` picks agents, `Start` begins perf counter logging on the management servers, `Watch` logs every state change, and `Stop` collects event logs and counters into one zip. Restarts nothing and flushes nothing. |
| `Find-SuspectMP.ps1` | A management server | Reads workflow and config failure events (1102, 1103, 1108, 10801, 29181, 33333) from the management servers and a sample of grey agents, resolves each message to a management pack (by MP name or rule/monitor/discovery name), and ranks MPs by how many machines they fail on. Optional flags from `MP_Reference_Fixes.csv`. |
| `Find-HealthyWatcher.ps1` | A management server (paste-friendly) | Finds agents whose Health Service and Health Service Watcher are both healthy, for use as a known-good comparison. Optional target agent limits results to its management server and sorts same-OS agents first. Also prints watcher states per management server and writes the full list to CSV. |
| `Compare-AgentConfig.ps1` | A management server (paste-friendly) | Healthy vs grey agent: SCOM's view of each, effective monitoring configuration with overrides (`Export-SCOMEffectiveMonitoringConfiguration`) plus a diff, the management packs each agent actually holds in its Health Service State folder plus a comparison, and full Operations Manager log exports for the agents and any servers you list. |
| `Find-RetiredMGConfig.ps1` | A management server, or a box in the agents' domain | Reports agents still configured for a retired MG or pointing at retired management servers. **`-Remove`** removes the old MG from agents that also have the new MG (reloads config, no restart). |

**Testing as a SCOM service account:** service accounts are often denied interactive logon (`runas` error 1385). Use `/netonly` with a label, then check that `SqlLogin` in the output shows the intended account:

```powershell
runas /netonly /user:DOMAIN\svc-account "powershell -NoExit -ExecutionPolicy Bypass -File C:\Temp\SCOMDiag\Test-SCOMSqlConnectivity.ps1 -Label svc-account_netonly"
```

Start each `runas` from your own window, not from an earlier `/netonly` window, or the new run inherits the previous account.

## packaging/

For turning a pile of collected results into something to review or send to a support vendor.

| Script | What it does |
|---|---|
| `New-SupportPackage.ps1` | Copies only the result files into `_Send` and zips run folders whose zip was deleted. Skips mislabeled `/netonly` runs, where the label doesn't match the login SQL saw. Strips script notes and headers from text results without changing the results, then prints a summary per result type. |
| `Bundle-TextResults.ps1` | Combines every `.txt`/`.csv`/`.log` under a folder into one file with a header per file, including files inside zips (nothing is extracted). Also writes an index of what was included or skipped. |
| `Split-SqlResultsBySection.ps1` | Splits storage capacity results into one file per section, and summarizes disk latency CSVs (max latency, min free space). |

Expected layout under `-Root`: one subfolder per server, holding that server's `C:\Temp\SCOMDiag` output.

## investigations/

One folder per problem, with a README describing what was found and scripts to run in order. Read-only unless the folder README says otherwise.

| Folder | Problem |
|---|---|
| `heartbeat-flood-config-reload/` | A management server drops at the same time every morning and floods Health Service Heartbeat Failure alerts. Traced to an hourly config reload (an unsealed overrides MP re-delivered every hour) followed by pool quorum loss. Scripts time each reload, merge event timelines across servers, snapshot pool membership and service start times, and catch whatever rewrites the MP. |

## Gotchas learned the hard way

- **Grey and Not Monitored are different.** Grey means the HealthService instance has `IsAvailable = False`. Not Monitored means the health state is Uninitialized. Select grey agents with `Get-SCOMClass Microsoft.SystemCenter.HealthService | Get-SCOMClassInstance`, not `Get-SCOMAgent`.
- **Don't flush caches before capturing.** Restarting HealthService or clearing its state folder often turns a grey agent green for a while and destroys the evidence.
- **Error log date filters:** `xp_readerrorlog 0, 1, NULL, NULL, 'start', 'end'` only reads the current log. Check `sp_enumerrorlogs` to see which archive covers your window.
- **No SQL SPN means NTLM.** `setspn -Q MSSQLSvc/<host>*` returning nothing means Kerberos to that SQL server isn't possible, and every connection falls back to NTLM.
- **`Split-Path -LeafBase` doesn't exist in Windows PowerShell 5.1.** Use `[IO.Path]::GetFileNameWithoutExtension()`.
- **Maintenance schedules:** `Get-SCOMMaintenanceSchedule` takes `-ID`, and recurrence fields often come back blank on export. Hence the placeholder approach.
- **Heartbeat alerts before quorum loss.** If Health Service Heartbeat Failure alerts fire before 15002/15004, the pool losing quorum didn't start the outage; the management server stalled first. Check how long its config reloads take (21025 → 1210).
