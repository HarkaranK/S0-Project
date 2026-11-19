# Raw data

`raw-data.zip` (4.7 MB) is the raw input the whole analysis was built from.

## Contents

| Path inside the zip | What it is |
| --- | --- |
| `final-snapshot/SRUDB.dat` (plus `SRUDB.jfm`, `SRU.chk`, `SRU.log`, `SRUres0000*.jrs`, `SRUtmp.log`, `SRUDB.INTEG.RAW`) | The SRUM database copied from the laptop on 3 Nov 2026, with its ESE log and checkpoint files so it can be recovered with `esentutl /r sru` |
| `final-snapshot/System.evtx` | System event log from the same moment (Kernel-Power 506/507 and the shutdown and boot events) |
| `final-snapshot/srum_output/` | The same database parsed by SrumECmd into CSV |
| `final-snapshot/sleepstudy.html`, `power_settings.txt`, `timezone.txt`, `w32tm.txt` | Sleep Study report, power configuration, time zone and clock settings |
| `final-snapshot/hashes.csv` | SHA-256 of the snapshot files, as recorded at collection time |
| `simulation-logs/ground_truth_log.csv` | The harness's log of the 12 simulated runs (the answer key) |
| `simulation-logs/listener_log.csv` | The loopback listener's log of the 12 beacons |

## Why this is enough

The database and event log are cumulative: the final snapshot covers 12 October to 2 November 2026, which includes all 16 baseline episodes and all 12 simulated runs. The `s0-detector` utility and the Python pipeline in `baseline-of-normalization/` both read this snapshot, which is how the parity test was run.

## What is not included

- The 95 per-session captures made by `collect_session.ps1` (about 4.4 GB). Each repeats the cumulative database and log, so they add little beyond the final snapshot, and they are too large for a normal git push.
- `SOFTWARE.hiv` (a 109 MB registry hive from the snapshot folder), which the analysis does not use.

## Use

```powershell
Expand-Archive raw-data.zip -DestinationPath .\raw-data
.\s0-detector\Invoke-S0Detector.ps1 -EventLogPath .\raw-data\raw-data\final-snapshot\System.evtx -SrumPath .\raw-data\raw-data\final-snapshot\SRUDB.dat
```

The data comes from a test laptop, so it includes that machine's process names, file paths and account name.
