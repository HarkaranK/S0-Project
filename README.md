# S0-Project

Framework for Detecting Unauthorized Fileless Execution during Windows Modern Standby (S0).

BCIT FSCT-8611 Graduation Project, Harkaran Kang.

Research question: to what extent can correlating SRUM per-process energy and network metrics with Kernel-Power Event ID 507 power state transitions reliably identify unauthorized fileless execution during Windows 11 Modern Standby (S0)?

## Baseline of normalization

The first project task is a baseline of normal S0 behaviour: what a clean Windows 11 machine does while in Modern Standby. New S0 activity is later compared against this profile.

- **What it is:** a per-process profile (how often each process appears, and median, p95, p99 and max CPU, disk and network use) built from SRUM rows during clean S0 episodes.
- **How it was built:** S0 episodes come from Kernel-Power Events 506 and 507. SRUM rows are assigned to episodes, and anything touching a simulated attack run or the Oct 12 clock error is excluded.
- **Size:** 16 usable episodes (about 373 h), 58 flush batches, 254 processes.
- **Normalization:** per-process CPU does not correlate with time since the previous SRUM flush (Spearman about 0.01), so raw per-batch values are used and no exposure normalization is applied.
- **Main limitation:** the pool is small, and `powershell.exe` appears in almost every batch.

Full details, method and limitations are in [`baseline-of-normalization/`](baseline-of-normalization/README.md).
