# Data collection

This folder holds the scripts that collected every S0 session in this project, plus the index of what they collected. A zipped sample of the raw captures is in [`../raw-data/`](../raw-data/README.md); the full set of per-session captures (about 4.4 GB) is not in the repository.

Everything was collected on one Windows 11 laptop, from 12 October to 2 November 2026.

## What was collected

95 sessions in total, listed in [`session_index.csv`](session_index.csv):

| Session type | Sessions | What it is |
| --- | --- | --- |
| `Baseline` | 83 | Ordinary S0 periods (lid closed, normal use around them), with nothing run on purpose |
| `FilelessSim` | 12 | S0 periods in which the benign test harness ran, one per simulated run R01 to R12 |

A session is one stretch between a Kernel-Power Event 506 (enter S0) and the following Event 507 (exit S0). The index records the session tag (entry time in UTC), type, local entry and exit times, duration, and the folder it was saved to. The folder paths in the index are the original paths on the laptop.

## How collection works

Collection is automatic and happens on wake, so no session depends on remembering to capture it.

1. **Trigger** (`setup_s0_trigger.ps1`, run once as administrator). Registers a scheduled task, `S0SessionCollector`, that fires on every Kernel-Power Event 507. It runs `collect_session.ps1` as the logged-in user with highest privileges, and is allowed to start on battery.
2. **Collector** (`collect_session.ps1`). When the laptop wakes, it:
   1. Finds the latest 506/507 pair in the System log and skips the session if it is already in `session_index.csv`.
   2. Reads `next_session_type.txt` to decide whether this is a `Baseline` or `FilelessSim` session (no file means `Baseline`), then deletes the flag.
   3. Creates a folder `<type>\S0_<entry time UTC>Z`.
   4. Exports the System event log (`wevtutil epl System`) as `System.evtx`.
   5. Copies the live `SRUDB.dat` with `esentutl /y ... /vss`, repairs the copy with `esentutl /p`, and parses it with SrumECmd (Eric Zimmerman's tool) into CSV files in `srum_output`.
   6. Saves the Sleep Study report (`powercfg /sleepstudy`) and the power settings (`powercfg /a`).
   7. Writes `metadata.json` (entry and exit times in local and UTC, duration, computer name), a SHA-256 `hashes.csv` of every file in the folder, and `collection_log.txt`.
   8. Appends a row to `session_index.csv`.

Each session therefore has the same set of artifacts, which is what later lets the episode and baseline scripts treat them uniformly.

## How the simulated runs were produced

The 12 `FilelessSim` sessions use three more scripts. The runs are benign, self-written and kept on the machine; they imitate the telemetry of a fileless run (CPU use and a network attempt from an already-running PowerShell process) without injecting into any other process or dropping a file.

1. **Listener** (`local_test_listener.ps1`). Run in a separate window first. It listens on `127.0.0.1:8765`, logs each short connection to `FilelessSim\listener_log.csv`, and does nothing else.
2. **Arming** (`start_fileless_session.ps1`, run as administrator just before closing the lid). It writes `FilelessSim` into `next_session_type.txt` so the next collection is tagged correctly, then registers a one-time task, `S0FilelessSimHarness`, set to wake the machine (`WakeToRun`) after a delay (default 3 minutes) and run the harness. This is the same mechanism Windows maintenance tasks use to run during Modern Standby.
3. **Harness** (`run_benign_harness.ps1`). Run by that task inside S0. It burns CPU with random SHA-256 hashing for a set time (`-CpuBurnSeconds`, default 30 s; the runs used 30 to 125 s), then makes one short TCP connection to the loopback listener, then appends one row to `FilelessSim\ground_truth_log.csv`: start and end times (local and UTC), duration, host process name and PID, CPU burn seconds, and whether the network attempt succeeded.

When the machine goes back to S0 and later wakes, the collector captures the session as usual. The ground-truth log is the answer key for scoring detection; a copy is in [`../ground-truth/`](../ground-truth/README.md).

## Order of use

1. Run `setup_s0_trigger.ps1` once. From then on every S0 exit is collected as a `Baseline` session.
2. For a simulated run: start the listener, run `start_fileless_session.ps1`, close the lid, and let the collector capture the wake.
3. Downstream, [`../baseline-of-normalization/`](../baseline-of-normalization/README.md) turns the collected sessions into S0 episodes and a baseline, and [`../s0-detector/`](../s0-detector/README.md) applies it.

## Things to know

- **Hard-coded paths.** The scripts use the original account paths (`C:\Users\harkt\Documents\S0Research`, `C:\Users\harkt\Downloads\SrumECmd\SrumECmd.exe`). Change the config block at the top of each script (or pass the parameters) to reuse them.
- **Needs administrator.** Registering tasks and copying the live SRUM database require an elevated session.
- **Loopback only.** The harness never leaves the machine. SRUM probably does not record loopback traffic, which is one reason the simulated runs left no network rows (see [`../docs/results-and-conclusion.md`](../docs/results-and-conclusion.md)).
- **Collection gaps.** The collector missed about 21 short sessions, and the laptop clock was about 15 hours fast before 2026-10-12 03:03:33 UTC; both are handled in the baseline.
- **Repair method.** The collector repairs its copy with `esentutl /p`, which can discard damaged pages. The detector utility instead uses soft recovery (`esentutl /r`) on a temporary copy.
- **Raw data.** Only the final snapshot is published (see [`../raw-data/`](../raw-data/README.md)). It contains test-machine process names, paths and the account name, which was judged fine for this test laptop.
