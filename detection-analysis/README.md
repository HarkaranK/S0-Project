# Analysis: can SRUM batch statistics separate simulated fileless runs from baseline?

`python3 detector_eval.py` -> `detector_results.csv`, `batch_detector_features.csv`.

Unit = SRUM flush batch (rows sharing one stamp). 11 attack batches (overlap any of the 12 runs; R01-R03 share one) vs 58 baseline-pool batches.
All baseline statistics are leave-one-batch-out. Threshold = 90th percentile of baseline batches (10% FPR). AUC 95% CI by bootstrap over batches.

| feature | AUC (95% CI) | recall @10% FPR |
|---|---|---|
| PowerShell row CPU percentile | 0.56 (0.41-0.72) | 0% |
| PowerShell context-switch percentile | 0.58 (0.42-0.73) | 0% |
| batch total CPU cycles | 0.45 (0.28-0.63) | 0% |
| number of processes in batch | 0.68 (0.53-0.81) | 18% |
| novel processes (not in other baseline batches) | 0.50 (0.34-0.69) | 9% |
| max robust z of per-process CPU | 0.70 (0.57-0.82) | 0% |
| count of processes with CPU z>3 | 0.75 (0.60-0.88) | 18% |
| max robust z of disk bytes | 0.61 (0.45-0.78) | 9% |
| hours since previous flush (nuisance) | 0.30 (0.19-0.43) | 0% |

## Reading
- No single SRUM per-batch feature meets the proposal's >=90% recall / <=10% FPR. Best case ~18% recall at 10% FPR.
- Cause: SRUM writes one aggregate per process per flush (every 0-5 h, median ~4.8 h); a 30-300 s run is a tiny fraction of that interval, and `powershell.exe` is already resident in every batch. CPU cycles throttled in S0 add to the effect.
- The two features with AUC clearly >0.5 (process count, number of processes with CPU z>3) likely reflect "the batch followed an awake wake-timer period", not the payload. Not validated.
- n=11 attack batches: all CIs are wide. Treat as a negative/limited-sensitivity result, not a final number.
- Untested here (needs more data or other artifacts): Kernel-Power timing features (S0 wake/exit around the run), network (PowerShell has no NetworkUsages rows in baseline or attack), and the unsimulated SRUM tables (EnergyUsage/AppTimeline).

---
# Round 2: Kernel-Power timing / power-residency signals

`extract_kp_events.py` -> `kp_events.csv` (596 Kernel-Power 506/507/566 events incl. DRIPS residency fields); `timing_eval.py` -> `timing_results.csv`, `timing_confound_checks.csv`, `gap_features.csv`, `s0_session_features.csv`.

Headline numbers (naive comparison): awake-gap length AUC 0.97 (recall 100% @ ~10% FPR); DRIPS transitions/hour AUC 0.74-0.81.
**Both collapse once confounds are controlled:**
- Gap length: 88 of 99 baseline gaps are 0 s (rapid 507->506 blips). Comparing only real awake gaps (>=15 s): 7 attack vs 8 baseline, AUC 0.58 (CI 0.26-0.89), recall 14%. So the detector only recognises "a real awake period happened", which also occurs in baseline (19.6-86 s). 5 of 12 runs started inside S0 (3-7 s after wake) and produce no gap at all (recall ceiling 7/12).
- DRIPS transitions/h: its separation is a time trend (median 11.5/h before Oct 28, 18.5/h after for non-attack sessions, 23.1/h attack sessions). Baseline restricted to the same episode/weeks: AUC 0.56 (CI 0.36-0.77); sessions >=600 s: 0.40.
- Active-residency residual (active seconds vs session length): AUC 0.61 (CI 0.42-0.78); same-episode 0.55.
- AppTimelineProvider: 48% of batches have identical DurationMs for every app (batch-level), no per-app sub-second signal used. EnergyUsage: mostly -1 fields (282 system-level rows), unusable per run. Not evaluated further.

## Conclusion
No native-telemetry signal tested (SRUM per-process, SRUM batch, Kernel-Power gap/residency) separates the 12 simulated runs from baseline at useful accuracy once confounds are controlled. n is small (11-12 positives), CIs are wide; this supports "limited sensitivity at hourly SRUM granularity", not a firm upper bound.
Caveat: gap-based signals partly reflect the harness (WakeToRun timer + burn), not fileless malware in general.
