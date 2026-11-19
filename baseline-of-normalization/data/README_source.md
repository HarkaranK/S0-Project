# BaselineFeatures (built from Nov2; no existing file modified)

Run: `python3 build_features.py` (reads `FinalFinalSnapshot/FinalSnapshot/srum_output` + `EpisodeMerge/*`; writes only here).

## Files
- `arui_rows.csv` / `network_rows.csv` – every SRUM row, aggregated per (process, flush stamp, user), with episode_id, flags (`baseline_pool`, `in_contamination_window`, `run_id`, `clock_ambiguous`, `post_wake_lag`) and `secs_since_episode_start`.
- `process_baseline_profile.csv` – per-process baseline over the pool: appearance rate (batches/episodes), median/p95/p99/max for cycles, bytes, context switches, network sent/received, timing.
- `network_baseline_profile.csv`, `process_by_episode.csv`, `batch_features.csv` (system-level per flush batch, incl. new-process counts).
- `attack_candidate_rows.csv` – rows inside the 12 contamination windows, compared against baseline p99/max. NOT baseline.
- `summary_counts.csv`.

## Method
- Baseline pool = rows in episodes with `usable_if_sim_windows_removed`, minus clock-ambiguous window (2026-10-12 15:05:36–18:03:31 UTC) and minus every flush batch whose interval (previous stamp, stamp] overlaps a simulated run (a run contaminates the first stamp >= its start through the first stamp >= its end; flush stamps are 0-5 h apart).
- Rows belong to an episode if stamped in (start, effective_end]; rows stamped up to 15 min after a wake/clean-shutdown end are also assigned (`post_wake_lag`, 10.8% of pool rows).
- Several SRUM records share one (process, stamp, user) with different values (distinct intervals, not duplicates) -> summed (914 merges).
- No exposure normalisation: cycles do not correlate with time since previous flush (median Spearman 0.01 over 148 processes), so raw per-batch values are used. `hours_since_prev_flush` is provided.

## Caveats
- Pool is small: 16 episodes, 58 flush batches, 254 processes. Percentiles for rare processes are weak; 58 is the real sample size for batch-level statistics.
- `powershell.exe` has a row in nearly EVERY flush batch (a PowerShell host is resident: collector/harness/own sessions; FaceTime ~ the whole interval), so it is not a rare process. 38 baseline rows, foreground cycles up to 2.6e10.
- CORRECTION: an earlier version used fixed 'run end + 65 min' windows (EpisodeMerge/contamination_windows.csv). That was wrong: it left 4 attack batches in the baseline pool. Fixed in this version (11 attack batches).
- 99 rows stamped 2026-11-03 00:00 UTC (post-collection flush) are outside every episode and unassigned.
