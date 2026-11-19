# EpisodeMerge

Standby *episodes* built from the FINAL `System.evtx` (`FinalFinalSnapshot/FinalSnapshot`), so they do not depend on the
per-session collector, which skipped some sessions. Nothing outside this folder was modified.

## Method
1. Parse every Kernel-Power event 506 (enter S0) and 507 (exit S0) in **record order** (immune to the Oct-12 clock jump).
   A 506 is paired with the next 507 -> *segment*. Odd sequences are listed in `anomalies.csv`.
2. Drop segments whose records precede the clock correction (record 2592; clock was ~15 h fast before it). They are kept in `segments.csv` with status `excluded_pre_clock_fix`.
3. Merge consecutive segments whose awake gap is <= **120 s** into one *episode*. `sensitivity.csv` shows other thresholds.
   (Gaps in your data are bimodal: 106 of 123 are <= 90 s, the rest >= 183 s, so 120 s sits in the natural break.)
4. SRUM rows are attributed to an episode if stamped in (start, end + 15 min]. SRUM stamps rows at the first flush after a wake, so a window that stops at the exit time under-counts.
5. Each ground-truth sim run is located relative to the episodes (see `sim_runs_labeled.csv`).

## Files
- `episodes.csv` one row per episode: times (UTC; local = UTC-7), segments, folder coverage, SRUM row counts, `label` (baseline / attack_contaminated), `usable_for_baseline`, `notes`.
- `segments.csv` every 506->507 segment, its episode, and the matching session folder (if any).
- `gaps.csv` the awake gaps that were merged across, and which sim runs started in them.
- `sim_runs_labeled.csv` the 12 runs: where each starts (in an awake gap vs inside S0), overlap with S0, and whether the *folder* label agrees.
- `contamination_windows.csv` per sim run: run start .. run end + 65 min. Drop SRUM rows stamped inside these windows instead of discarding whole episodes (`episodes.csv` has `clean_hours_excl_sim_windows` and `usable_if_sim_windows_removed`).
- `sensitivity.csv`, `anomalies.csv`, `build_episodes.py` (re-run with `--gap N`).

## Caveats
- "Awake" is inferred from 506/507 events only; SRUM cannot show whether the screen was on.
- `attack_contaminated` marks the whole episode that a run touches; narrow it to the run's time window if you need more baseline data.
- `usable_for_baseline` excludes attack episodes, episodes overlapping the clock-ambiguous SRUM window (2026-10-12 15:05:36 - 2026-10-12 18:03:31 UTC) and episodes with no SRUM rows. Use `effective_hours` / `effective_end_utc`, not `duration_h`, as the usable length: they differ only for episodes ended by an unclean reboot.
- Segments with no session folder are still real S0 time; their raw data is only in the final snapshot.
- **Reboots.** Some S0 periods end with no logged 507 because the machine shut down or crashed while in S0. `anomalies.csv` lists each one and
  what the log shows (clean restart, or Kernel-Power 41 / EventLog 6008 = unclean reboot, e.g. battery exhaustion or a hang). Those segments are closed
  at the first shutdown/boot evidence (`end_estimated=True`, an estimate), episodes are never merged across a reboot, and episodes that end in an unclean
  reboot are **trimmed**: SRUM rows after its last flush were never written, so the tail would look falsely quiet. `effective_end_utc` is the timestamp of the last SRUM row
  that reached the database before the reboot (`last_srum_row_utc`); `trimmed_off_hours` is what was removed (it includes any time the machine was dead before being
  restarted, since the crash time itself is not in the log; EventLog 6008 "last alive" stops updating once S0 begins, so it can't be used).

## Run summary
```
Episodes built with gap threshold 120s (SRUM lag allowance 15 min)
  event log: 4897 records parsed (1 undecodable), 278 Kernel-Power 506/507 events
  clock fix detected: record 2592: clock set back 2026-10-12 18:03:55 -> 2026-10-12 03:03:33
  pre-fix (unreliable-clock) window: 2026-10-12 15:05:36 .. 2026-10-12 18:03:31
  segments (506->507): 145  | excluded: 6 | merged into 23 episodes
  episodes: 22 baseline, 1 attack-contaminated, usable_for_baseline=15
  total episode time: 527.0 h  (S0 time 526.8 h, awake-gap time 0.18 h)
  sim runs by relation: {'entirely_in_awake_gap': 1, 'starts_in_gap_spills_into_S0': 6, 'inside_S0': 5}
  sim runs vs folder label: {'no_S0_overlap': 1, 'tagged_FilelessSim': 6, 'NOT_TAGGED': 5}
  segments by how they ended: {'wake_507': 133, 'clean_shutdown': 6, 'unclean_reboot': 6}
  episodes ended by unclean reboot: 6 - trimmed to the last SRUM row written; 20.2 h removed (unwritten tail / dead time)
  usable_for_baseline: 15 episodes, 372.8 h | usable with sim windows removed: 16 episodes, 458.4 h
  clean hours in the attack episode(s) after removing sim windows: 85.5 h
  anomalies logged: 12
```


## CORRECTION (added later)
`contamination_windows.csv` and `clean_hours_excl_sim_windows` assume SRUM flushes ~hourly (run end + 65 min). Flush stamps are actually 0-5 h apart, so those windows miss batches that contain run activity. Use `BaselineFeatures/arui_rows.csv` (`in_contamination_window`, `run_id`) for the corrected interval-overlap labelling. Episode boundaries, segments and run labelling are unaffected.
