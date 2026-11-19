# Baseline of Normalization

This folder documents the baseline of normal Modern Standby (S0) behaviour (Task 1 of the project plan) and the normalization question that came with it.

Source: the `Nov2` working folder (`EpisodeMerge`, `BaselineFeatures`, `Dataset`). Raw telemetry (`SRUDB.dat`, `System.evtx`) is not stored in this repo.

## What the baseline is

A statistical profile of what a clean Windows 11 laptop does in S0, built from SRUM (System Resource Usage Monitor) rows and Kernel-Power events. Detection later compares new S0 activity against this profile.

Data was collected 10 Oct to 3 Nov 2026. All timestamps are UTC (laptop local time is UTC-7).

## How it was built

1. **S0 episodes.** Kernel-Power Event 506 (enter S0) is paired with the next Event 507 (exit S0) to form a segment, in record order so the Oct 12 clock correction does not matter. Segments separated by an awake gap of 120 s or less are merged into one episode. 145 segments became 23 episodes.
2. **Episode trimming.** Six episodes ended in an unclean reboot. They are trimmed to the last SRUM row actually written, so an unwritten tail does not look falsely quiet.
3. **SRUM rows.** Each row is aggregated per (process, flush stamp, user) and assigned to an episode. Rows stamped up to 15 minutes after a wake are included, because SRUM stamps them at the first flush after wake.
4. **Exclusions.** The baseline pool leaves out:
   - episodes touched by a simulated attack run
   - any flush batch whose interval overlaps one of the 12 simulated runs (flush stamps are 0 to 5 hours apart, so this removes whole batches)
   - rows in the clock-ambiguous window (2026-10-12 15:05:36 to 18:03:31 UTC)
5. **Per-process profile.** For each process: how often it appears (by batch and by episode), and median, p95, p99 and max for CPU cycles, bytes read and written, context switches and network bytes.

## Resulting pool

| item | count |
|---|---|
| usable S0 episodes | 16 |
| usable S0 time | about 373 h (no attack episodes) |
| baseline flush batches | 58 |
| processes profiled | 254 |
| baseline SRUM rows | 6,773 |
| attack batches (excluded) | 11 |

## The normalization question

The question was whether raw SRUM values need to be normalized by exposure time, since each row aggregates activity since the previous flush and flushes are 0 to 5 hours apart.

**Result: no normalization is applied.** Per-process CPU cycles do not correlate with time since the previous flush (median Spearman about 0.01 across 148 processes), so raw per-batch values are used. `hours_since_prev_flush` is kept as a column for reference.

## Known limitations

- The pool is small. 58 batches is the real sample size for batch-level statistics, and percentiles for rare processes are weak.
- `powershell.exe` appears in nearly every flush batch because a PowerShell host is resident (collector, harness, own sessions). It is not a rare process, so its baseline is wide.
- About 21 short S0 sessions were lost by the collector. Their boundaries are recoverable from the event log, but most have no SRUM rows.
- 99 rows stamped 2026-11-03 00:00 UTC (post-collection flush) fall outside every episode and are unassigned.
- An earlier version used fixed "run end + 65 min" contamination windows. That was wrong and left 4 attack batches in the baseline. The corrected interval-overlap labelling is what the numbers above use.

## What the baseline did and did not give us

The baseline is complete, but detectors built on it do not yet separate the simulated attacks from normal activity. The best SRUM batch feature reaches about 18% recall at a 10% false positive rate. See the detection analysis for details.

## Files in this folder

| path | what |
|---|---|
| `scripts/build_episodes.py` | builds S0 episodes from Kernel-Power 506/507 events (re-run with `--gap N`) |
| `scripts/build_features.py` | builds the baseline pool, per-process profiles and batch features |
| `episodes/` | episodes, segments, awake gaps, anomalies, simulated-run labels, gap-threshold sensitivity |
| `data/process_baseline_profile.csv` | the per-process baseline (appearance rates, median/p95/p99/max) |
| `data/network_baseline_profile.csv` | network baseline per process |
| `data/batch_features.csv`, `process_by_episode.csv`, `summary_counts.csv` | batch-level features and counts |
| `data/arui_rows.csv`, `network_rows.csv` | every SRUM row with episode and baseline-pool labels (`baseline_pool` = normal) |
| `*/README_source.md` | the original READMEs from the Nov2 working folders |

The scripts read the raw `SRUDB.dat`, `System.evtx` and SrumECmd output from the original `Nov2` folder (`FinalFinalSnapshot`), which is not in this repo, so they cannot be re-run from here without that data. The CSVs are the outputs.

Note: process paths in the data contain the local Windows username.
