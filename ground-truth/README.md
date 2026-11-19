# Ground truth: simulated attack runs

The answer key for the 12 simulated PowerShell runs used as "attacks" in this project. All runs happened between 28 Oct and 1 Nov 2026 on one laptop, in a single S0 episode (E021).

## Files
- `ground_truth_log.csv` is the harness log, one row per run: start and end (local and UTC), duration, host process and PID, CPU burn seconds, and whether the network attempt succeeded. It contains no usernames, hostnames or network destinations.
- `sim_runs_labeled.csv` places each run against the S0 episodes built from Kernel-Power events: whether it started inside S0 or in an awake gap, how many seconds overlapped S0, and whether S0 throttled it.

## How it is used
`run_id` and `in_contamination_window` in `baseline-of-normalization/data/arui_rows.csv` come from these timestamps. Any SRUM flush batch whose interval overlaps a run is treated as an attack batch and kept out of the baseline pool.

## Caveats
- Run duration is not CPU burn. R02 lasted about 970 s but burned 45 s of CPU.
- A wake-timer PowerShell harness produced the runs, so some signals (such as awake gaps) reflect the harness and not fileless malware in general.
- All 12 network attempts succeeded, but SRUM has no network rows for PowerShell in either baseline or attack data.
- The `Local` columns for R12 are labelled -07:00 although daylight saving ended earlier that morning. The UTC times line up with the Kernel-Power wake event (2.9 s after wake), so the UTC columns look right and only the local label is off. Use the UTC columns.
