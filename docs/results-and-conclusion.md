# Results and Conclusion: Detecting Fileless Execution in S0

Nov 19, 2026

SRUM per-process data correlated with Kernel-Power Event 506/507 did not reliably identify the 12 simulated fileless runs: the best single feature reached 18% recall at a 10% false positive rate, against the proposal's 90% target.

## What was built and tested

The project produced a baseline of normal S0 behaviour, a labelled set of simulated runs, and a native PowerShell utility that applies the baseline to new data.

- **Baseline.** 16 usable S0 episodes (about 373 hours) gave 58 clean SRUM flush batches and a profile for 254 processes. Exposure normalization was tested and dropped: per-process CPU cycles do not correlate with time since the previous flush (Spearman about 0.01).
- **Simulated runs.** 12 PowerShell runs between 28 October and 1 November 2026, each burning CPU for 30 to 125 seconds and making a network attempt. A wake-timer harness launched them inside one S0 episode. They form 11 attack batches, because R01 to R03 share one flush.
- **Utility.** `Invoke-S0Detector.ps1` reads Event 506/507 with `Get-WinEvent` and reads `SRUDB.dat` natively through `esent.dll`. On the project snapshot it reproduces the Python pipeline exactly: 23 episodes, 9,888 SRUM rows inside S0, and the same total of 91,617,205,409,788 CPU cycles from both its database reader and its CSV reader.

## SRUM batch detection results

No single SRUM batch feature came near the 90% recall target; the best two reach 18% recall at a 10% false positive rate.

The unit is one SRUM flush batch (all rows sharing a flush stamp): 11 attack batches against 58 baseline batches (38 for the two PowerShell features, because only those baseline batches contain PowerShell rows). Every baseline statistic is leave-one-batch-out. Each threshold sits at the 90th percentile of the baseline batches, which fixes the false positive rate near 10%. Confidence intervals come from a bootstrap over batches.

| Feature | AUC (95% CI) | Recall at 10% false positives |
| --- | --- | --- |
| PowerShell row CPU percentile | 0.56 (0.41 to 0.72) | 0% |
| PowerShell context-switch percentile | 0.58 (0.42 to 0.73) | 0% |
| Batch total CPU cycles | 0.45 (0.28 to 0.63) | 0% |
| Number of processes in batch | 0.68 (0.53 to 0.81) | 18% |
| Novel processes (not in other baseline batches) | 0.50 (0.34 to 0.69) | 9% |
| Max robust z-score of per-process CPU | 0.70 (0.57 to 0.82) | 0% |
| Processes with CPU z-score above 3 | 0.75 (0.60 to 0.88) | 18% |
| Max robust z-score of disk bytes | 0.61 (0.45 to 0.78) | 9% |
| Hours since previous flush (nuisance variable) | 0.30 (0.19 to 0.43) | 0% |

The two features with an AUC clearly above 0.5, process count and the number of processes with CPU z above 3, probably reflect that the batch followed an awake wake-timer period and not the payload. That explanation was not validated. With 11 attack batches every interval is wide, so this is a limited-sensitivity result and not a firm bound.

## Kernel-Power timing signals

The strongest-looking result, awake-gap length with an AUC of 0.97, disappeared once the comparison was made fair.

| Signal | Naive AUC (95% CI) | AUC after controlling the confound (95% CI) | Control applied |
| --- | --- | --- | --- |
| Awake-gap length | 0.97 (0.93 to 1.00) | 0.58 (0.26 to 0.89) | only real awake gaps of 15 s or more: 7 attack, 8 baseline |
| DRIPS transitions per hour | 0.74 (0.55 to 0.90) | 0.56 (0.36 to 0.77) | baseline limited to the same episode (E021) |
| Active-residency residual | 0.61 (0.42 to 0.78) | 0.55 (0.30 to 0.77) | baseline limited to the same episode (E021) |

- **Gap length.** 88 of the 99 baseline gaps are exactly 0 s (rapid 507 to 506 blips), so the naive test only recognised that a real awake period happened, which also occurs in the baseline (19.6 to 86 s). Recall at 10% false positives falls from 100% to 14%.
- **Runs with no gap.** Five of the 12 runs started inside S0, 3 to 7 seconds after a wake, and produce no gap at all. That caps any gap-based detector at 7 of 12 runs.
- **DRIPS transitions.** Its separation was a time trend: for non-attack sessions the median rose from 11.5 per hour before 28 October to 18.5 per hour after, and attack sessions were at 23.1 per hour.

Gap-based signals also partly reflect the test harness (a wake-to-run timer plus a CPU burn) and not fileless malware in general.

## The utility's own run

The PowerShell utility flagged all 11 attack batches but never flagged the payload host itself, and it scored batches the baseline had never seen almost as high.

Highest per-batch score from application-resource rows, using the baseline profile built from the same capture:

| Batch group | Batches | Score 2 or more | Score 3 or more |
| --- | --- | --- | --- |
| Baseline batches (in-sample) | 58 | 1 | 1 |
| Attack batches | 11 | 11 | 10 |
| Non-attack batches the baseline never saw | 13 | 10 | 6 |

- **The payload host was not flagged.** The `powershell.exe` rows inside the 11 attack batches scored 0 in every case. The flagged rows came from other processes, such as `svchost.exe [gpsvcgroup]`, `securityhealthservice.exe` and `wudfhost.exe`.
- **Unfamiliar data scores high regardless of cause.** Attack batches score high because the baseline never saw them, and the 13 non-attack batches it never saw score almost as high. Baseline batches score low by construction, since a value cannot exceed the maximum of a profile built from it.
- **Which figure to trust.** The leave-one-batch-out analysis above is the validated one. This table shows what an investigator would see in the report, not a detection rate.

## Why the signal is limited

SRUM records activity at a granularity much coarser than the runs, so a short fileless execution is a small part of one aggregate.

- **Flush interval.** SRUM writes one aggregate per process per flush. Flushes in this data were 0 to 5 hours apart, with a median of about 4.8 hours. A 30 to 300 second run is roughly 0.2% to 1.7% of a median interval.
- **Resident host process.** `powershell.exe` is already running in nearly every flush batch, because a PowerShell host is resident for the collector, the harness and normal use. A short run adds little to a figure that is already large and variable.
- **Reduced CPU in S0.** CPU cycles are throttled in Modern Standby, which shrinks the payload's footprint further.
- **No network trace.** All 12 runs made a successful network attempt, yet SRUM has no network rows for PowerShell in either the baseline or the attack data. The harness connected to a loopback listener on 127.0.0.1, and loopback traffic is not expected to appear in SRUM network usage (not verified separately), so the network table probably could not add evidence for these runs.
- **Timing signals need a gap.** Five runs started inside S0 and leave no awake gap, so gap-based timing cannot see them at all.

## Threats to validity and corrections to the proposal

The main limits are sample size and a single machine with a single test harness.

- **Small sample.** There are 12 runs, 11 attack batches and 58 baseline batches, so every confidence interval is wide.
- **One machine, one harness.** All runs came from one laptop in one S0 episode (E021), launched by a wake-timer PowerShell harness. The harness log records a PowerShell host, a CPU burn time and a network attempt. It does not show injection into another process such as `svchost.exe` or `explorer.exe`, which the proposal described.
- **Baseline quality.** The laptop clock was about 15 hours fast before 2026-10-12 03:03:33 UTC, so rows between 15:05:36 and 18:03:31 UTC that day are excluded. Six unclean reboots required trimming episodes, and the collector lost about 21 short sessions.
- **Same-capture baseline.** The baseline and the attack runs come from one capture, so scores for baseline batches are optimistic.

Checking the real `SRUDB.dat` also showed three details in the proposal's SRUM section that differ from the database:

| Proposal says | The database has |
| --- | --- |
| Application Resource Usage table GUID `{D10CA2FE-6FCF-4F6D-865E-4E62873DEDFA}` | `{D10CA2FE-6FCF-4F6D-848E-B2E99266FA89}` |
| Network table columns `BackgroundBytesSent` and `BackgroundBytesReceived` | `BytesSent` and `BytesRecvd` |
| `BackgroundEnergy` and `ForegroundEnergy` in the Application Resource Usage table | Foreground and Background columns for cycles, bytes, operations and context switches, but no energy columns; energy is in the separate EnergyUsage tables, which here hold 282 system-level rows, mostly with -1 values |

## Conclusion and future work

To the extent tested, correlating SRUM metrics with Event 506/507 does not reliably identify short fileless execution during S0: at flush-batch granularity the best result was 18% recall at a 10% false positive rate, and the timing signals fell to chance once confounds were controlled.

The work still delivers three things: a dependency-free PowerShell utility checked against an independent pipeline, a labelled dataset of S0 telemetry with 12 ground-truth runs, and a measured limit on what SRUM can show and why. The utility's report is a reasonable lead list for an investigator, but an empty report is not evidence that nothing ran.

Not done: the proposal's Plaso comparison and the Pearson correlation analysis.

Future work, in order of expected value:

1. Simulate injection into `svchost.exe` or `explorer.exe`, with longer or heavier payloads and real (non-loopback) network beaconing, to test whether a larger footprint crosses the baseline.
2. Collect more machines and more clean S0 time, so the baseline and the attack sample are both larger.
3. Evaluate the untested tables (AppTimeline, EnergyUsage) and other artifacts such as the Windows Sleep Study report, which may carry finer-grained S0 activity.
4. Restate the success criterion as a detectability threshold, for example the smallest CPU or network footprint that exceeds the baseline, instead of a fixed 90% accuracy.
