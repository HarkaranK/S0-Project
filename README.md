# S0-Project

Framework for Detecting Unauthorized Fileless Execution during Windows Modern Standby (S0).

BCIT FSCT-8611 Graduation Project, Harkaran Kang.

Research question: to what extent can correlating SRUM per-process energy and network metrics with Kernel-Power Event ID 507 power state transitions reliably identify unauthorized fileless execution during Windows 11 Modern Standby (S0)?

## Data collection

[`data-collection/`](data-collection/README.md) holds the PowerShell scripts that collected every S0 session (95 sessions: 83 baseline, 12 with the simulated runs) and `session_index.csv`. A scheduled task fires on each Kernel-Power Event 507 and runs `collect_session.ps1`, which saves the System event log, a copy of `SRUDB.dat` parsed with SrumECmd, the Sleep Study report and power settings, then hashes everything. Three more scripts (listener, arming script, harness) produced the 12 simulated runs. A zipped final snapshot of the raw data is in [`raw-data/`](raw-data/README.md).

## Baseline of normalization

The first project task is a baseline of normal S0 behaviour: what a clean Windows 11 machine does while in Modern Standby. New S0 activity is later compared against this profile.

- **What it is:** a per-process profile (how often each process appears, and median, p95, p99 and max CPU, disk and network use) built from SRUM rows during clean S0 episodes.
- **How it was built:** S0 episodes come from Kernel-Power Events 506 and 507. SRUM rows are assigned to episodes, and anything touching a simulated attack run or the Oct 12 clock error is excluded.
- **Size:** 16 usable episodes (about 373 h), 58 flush batches, 254 processes.
- **Normalization:** per-process CPU does not correlate with time since the previous SRUM flush (Spearman about 0.01), so raw per-batch values are used and no exposure normalization is applied.
- **Main limitation:** the pool is small, and `powershell.exe` appears in almost every batch.

Full details, method and limitations are in [`baseline-of-normalization/`](baseline-of-normalization/README.md).

## Simulated attacks (ground truth)

The "attacks" are 12 PowerShell runs launched by a wake-timer harness between 28 Oct and 1 Nov 2026, all inside one S0 episode (E021). Each run burns CPU for a set time and makes a network attempt (all succeeded). Their exact start and end times are the labels used to separate attack batches from the baseline.

| Run | Start (UTC) | Duration (s) | CPU burn (s) | Where it ran |
|---|---|---|---|---|
| R01 | 2026-10-28 21:01:39 | 30 | 30 | Awake gap only |
| R02 | 2026-10-28 23:25:16 | 970 | 45 | Starts awake, spills into S0 |
| R03 | 2026-10-29 01:21:33 | 122 | 45 | Starts awake, spills into S0 |
| R04 | 2026-10-29 05:16:36 | 335 | 45 | Starts awake, spills into S0 |
| R05 | 2026-10-29 10:13:05 | 172 | 45 | Inside S0 |
| R06 | 2026-10-29 22:23:05 | 45 | 45 | Starts awake, spills into S0 |
| R07 | 2026-10-30 02:18:38 | 204 | 45 | Inside S0 |
| R08 | 2026-10-30 10:13:39 | 237 | 125 | Inside S0 |
| R09 | 2026-10-31 07:25:51 | 219 | 125 | Starts awake, spills into S0 |
| R10 | 2026-10-31 21:51:57 | 203 | 125 | Starts awake, spills into S0 |
| R11 | 2026-11-01 02:49:29 | 30 | 30 | Inside S0 |
| R12 | 2026-11-01 10:04:46 | 67 | 67 | Inside S0 |

Only 5 of the 12 runs started inside S0. The other 7 started in the short awake gap after a wake and then spilled into S0 (or, for R01, never left it), which matters for any detector based on awake gaps. All runs used `powershell.exe`.

Files and caveats are in [`ground-truth/`](ground-truth/README.md).

## PowerShell utility

[`s0-detector/`](s0-detector/README.md) holds the native PowerShell utility (`Invoke-S0Detector.ps1`) that reads the event log and the SRUM database, assigns SRUM rows to S0 episodes, compares them with the baseline and writes a Suspicious Activity Report.

It has been checked against the Python pipeline on the collected snapshot: `s0-detector\tests\Test-Parity.ps1` passes (same 23 episodes, same SRUM rows and CPU totals, native and CSV readers agree). Its results on the simulated runs are in the write-up below.

## Detection analysis and triage tool

[`detection-analysis/`](detection-analysis/README.md) holds the Python evaluation scripts, their result tables and the 2 Dec 2026 re-run ([`rerun-2026-12-02.md`](detection-analysis/rerun-2026-12-02.md)), which found no higher detection rate in the existing data. It also has a per-run event timeline. [`s0-triage/`](s0-triage/README.md) is a small PowerShell script that lists S0 batches needing review and writes a Suspicious Activity Log for demos.

## Results and conclusion

[`docs/results-and-conclusion.md`](docs/results-and-conclusion.md) is the write-up. Short answer: SRUM batch features plus Event 506/507 timing did not reliably detect the 12 simulated runs (best single feature 18% recall at a 10% false positive rate, against the 90% target), the timing signals fell to chance once confounds were controlled, and the utility works as a lead generator, not a reliable detector.
