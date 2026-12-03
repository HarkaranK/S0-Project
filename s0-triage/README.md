# s0-triage

`Invoke-S0Triage.ps1` is a small companion to [`../s0-detector`](../s0-detector/README.md). It reads Kernel-Power 506/507 from a `System.evtx`, a folder of SrumECmd CSV exports and the baseline profile, and writes a Suspicious Activity Log (`SuspiciousActivityLog.csv`) and a summary (`S0_Summary.csv`, `S0_Summary.txt`). It prints a colour-coded table of S0 flush batches, built for a short demo run.

A batch is marked `REVIEW` if PowerShell ran inside S0 (SRUM App Timeline rows, optionally the live "Windows PowerShell" log with `-IncludePowerShellLog`) or if 11 or more processes exceed their own baseline p99. Otherwise it is `CLEAN`.

## Run (from the folder that holds `Dataset\`)
```powershell
.\Invoke-S0Triage.ps1 `
  -SystemEvtx .\Dataset\raw\System.evtx `
  -SrumCsvDir .\Dataset\raw\srum_output `
  -BaselineProfile .\Dataset\data\process_baseline_profile.csv `
  -FromUtc '2026-10-28 20:00' -ToUtc '2026-11-01 12:00' `
  -OutDir .\demo_attack_window
```
Quiet window with no simulated runs: `-FromUtc '2026-11-02 00:00' -ToUtc '2026-11-03 05:00'`.

## Status
Run on Windows on 2 Dec 2026 against the project snapshot: 132 S0 sessions, 22 batches, 18 REVIEW. That run exposed a rounding problem (SRUM stamps are whole seconds, event times have fractions), which hid PowerShell rows at session edges and made one attack batch read CLEAN. The script now allows 2 s of slack. After that fix, the Python reference (`expected_s0triage_output.csv`) expects 19 of 22 REVIEW, with all 11 attack batches flagged; the fixed script has not been re-run yet.

## Limits
- REVIEW is not a detection. In the attack window 8 of the 11 batches with no simulated run are also REVIEW, because PowerShell also runs in normal batches (collector, normal use). In the quiet window 3 of 6 batches are REVIEW.
- Activity is placed only inside the flush window (1 to 5 h).
- It reads SrumECmd CSV exports, not `SRUDB.dat` directly. `s0-detector` has the native reader.
- App Timeline keeps about 7 days. Windows outside 27 Oct to 3 Nov have no PowerShell indicator for lack of data.
- On an S3 machine there are no 506/507 events, so the script stops with a message.
