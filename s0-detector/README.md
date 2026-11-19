# s0-detector

A native PowerShell utility that looks for unusual activity during Windows Modern Standby (S0). It correlates Kernel-Power Event 506/507 with the SRUM database and compares each process against the baseline in [`../baseline-of-normalization`](../baseline-of-normalization/README.md). It needs no third-party tools: SRUDB.dat is read through the built-in `esent.dll`.

> **Status: verified against the Python pipeline on the project snapshot (Windows PowerShell 5.1).** `tests\Test-Parity.ps1` passes all checks: 23 episodes identical to the Python results, 9,987 aggregated SRUM rows (9,888 inside S0) and the same total CPU cycles, from both the SrumECmd CSV reader and the native `esent.dll` reader. The live mode (`-Live`) and the scoring against the ground-truth log have not been run yet.

## What it does

1. **Events.** `Get-WinEvent` reads Kernel-Power 506 (enter S0) and 507 (exit S0). Segments closer than 120 s are merged into episodes. Shutdowns and unclean reboots while in S0 close a segment, and rows before a clock correction are excluded. This is the same logic as `baseline-of-normalization/scripts/build_episodes.py`.
2. **SRUM.** It copies SRUDB.dat and its logs to a temp folder, replays the logs with `esentutl /r sru /i`, and reads three tables through `esent.dll`: `SruDbIdMapTable` (names), Application Resource Usage and Network Data Usage. As an alternative it reads a folder of SrumECmd CSVs.
3. **Correlation.** SRUM rows are aggregated per process, flush stamp and user, then assigned to the S0 episode they fall in (plus a 15 minute allowance for the first flush after wake).
4. **Comparison.** Each row is compared with the per-process baseline profile.
5. **Output.** A timeline, the flagged rows, the episodes and a Suspicious Activity Report.

## Usage

```powershell
# a collected snapshot (System.evtx + SRUDB.dat with its SRU*.log files)
.\Invoke-S0Detector.ps1 -EventLogPath D:\snap\System.evtx -SrumPath D:\snap\SRUDB.dat -OutputDir D:\out

# the machine you are on (elevated PowerShell; copies the live database with esentutl /vss)
.\Invoke-S0Detector.ps1 -Live -OutputDir C:\S0Report

# SrumECmd CSV output instead of reading the database
.\Invoke-S0Detector.ps1 -EventLogPath D:\snap\System.evtx -SrumCsvDir D:\snap\srum_output

# also score the result against the simulated-run ground truth
.\Invoke-S0Detector.ps1 ... -GroundTruthLog ..\ground-truth\ground_truth_log.csv
```

Parameters: `-BaselineProfile` (default `..\baseline-of-normalization\data\process_baseline_profile.csv`), `-NetworkBaselineProfile` (default `network_baseline_profile.csv` beside it), `-GapSeconds` (120), `-SrumLagMinutes` (15), `-MinNetBytes` (10240).

The inputs are never modified.

## Output files

| file | content |
|---|---|
| `suspicious_activity_report.md` | summary, top flagged rows, episodes, how to read the scores |
| `flagged_rows.csv` | every row with a score above 0 |
| `s0_timeline.csv` | every SRUM row inside an S0 episode: time, process, CPU cycles, disk bytes, network bytes, score, flags |
| `s0_episodes.csv` | the S0 episodes |

## Scoring

| flag | points | meaning |
|---|---|---|
| `NOVEL_PROCESS` | 2 | process not in the baseline, with CPU use |
| `CPU_OVER_BASELINE_MAX` | 2 | CPU cycles above the baseline maximum for that process |
| `CPU_OVER_P99` | 1 | above the baseline 99th percentile only |
| `DISK_OVER_BASELINE_MAX` | 1 | bytes read and written above the baseline maximum |
| `NET_OVER_BASELINE_MAX` | 2 | bytes sent or received above that process's maximum in the network baseline |
| `NET_NOVEL_PROCESS` | 2 | network use of at least `-MinNetBytes` by a process not in the network baseline |

A row's score is the sum. 3 or more is High, 2 is Medium, 1 is Low.

## Testing it

`tests\Test-Parity.ps1` runs the tool on your collected snapshot and checks it against the results the Python pipeline already produced:

```powershell
.\tests\Test-Parity.ps1 -SnapshotDir D:\BCIT_Bach_Sem4\Gradproject\Nov2\FinalFinalSnapshot\FinalSnapshot
```

Expected from the Python results (all pass): 23 episodes with identical start, end, effective end, segment count and end reason; 9,888 SRUM rows inside episodes with 91,617,205,409,788 total CPU cycles. The test runs both the CSV reader and the native `esent.dll` reader, and checks they agree.

## Limitations

- SRUM saves one aggregate per process per flush, and flushes are 0 to 5 hours apart. The detection analysis found that short runs usually do not stand out against the baseline (best recall about 18% at 10% false positives). A clean report is not evidence that nothing ran. See `../baseline-of-normalization/README.md`.
- The baseline is small (58 batches), and `powershell.exe` appears in almost every batch, so it is hard to flag.
- If the profile was built from the same capture you analyse, scores for batches that were in the baseline are too low by construction (in-sample), while batches the baseline never saw (for example the first flush after the clock correction) score high. The built-in ground-truth table is therefore illustrative, not a false-positive rate.
- First run on the project snapshot: attack batches (where the baseline was not trained on them) scored Medium or higher in 11 of 11 cases, but so did most other batches the baseline never saw, and the `powershell.exe` rows of the simulated runs were not flagged in any attack batch. The flags came from other processes in those batches. This matches the Python finding that SRUM batch statistics do not isolate the payload.
- The live mode (`-Live`) needs an elevated prompt and VSS, and has not been tested.

## Notes on the proposal

Checking the real SRUDB.dat showed three details in the proposal's SRUM section that differ from the database:
- The Application Resource Usage table GUID is `{D10CA2FE-6FCF-4F6D-848E-B2E99266FA89}`.
- The Network Data Usage table (`{973F5D5C-1D90-4944-BE8E-24B94231A174}`) has `BytesSent` and `BytesRecvd`, not `BackgroundBytesSent` or `BackgroundBytesReceived`.
- The Application Resource Usage table has Foreground and Background columns for CPU cycles, bytes, operations and context switches, but no `BackgroundEnergy` or `ForegroundEnergy`. Energy data is in the separate EnergyUsage tables, which are mostly -1 values here.
