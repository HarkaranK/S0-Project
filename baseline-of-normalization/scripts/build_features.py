#!/usr/bin/env python3
"""Per-process SRUM baseline features inside usable S0 episode windows.
Read-only on all inputs. Usage: python3 build_features.py [--root DIR] [--out DIR] [--lag-min 15]"""
import argparse, glob, os, re
import numpy as np, pandas as pd

ap = argparse.ArgumentParser()
ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
ap.add_argument("--lag-min", type=float, default=15)
A = ap.parse_args()
ROOT, OUT = os.path.abspath(A.root), os.path.abspath(A.out)
SR = os.path.join(ROOT, "FinalFinalSnapshot", "FinalSnapshot", "srum_output")
EP = os.path.join(ROOT, "EpisodeMerge")
rd = lambda k: pd.read_csv(glob.glob(os.path.join(SR, f"*_SrumECmd_{k}_Output.csv"))[0], encoding="utf-8-sig", low_memory=False)

ep = pd.read_csv(os.path.join(EP, "episodes.csv"), parse_dates=["start_utc", "end_utc", "effective_end_utc"])
cw = pd.read_csv(os.path.join(EP, "contamination_windows.csv"), parse_dates=["window_start_utc", "window_end_utc"])
sim = pd.read_csv(os.path.join(EP, "sim_runs_labeled.csv"), parse_dates=["start_utc", "end_utc"])
lag = pd.Timedelta(minutes=A.lag_min)

# clock-ambiguous SRUM window (bogus clock domain), taken from the README of EpisodeMerge
BOG = (pd.Timestamp("2026-10-12 15:05:36"), pd.Timestamp("2026-10-12 18:03:31"))

def keyify(s):
    s = str(s) if pd.notna(s) else ""
    full = re.sub(r"^\\device\\harddiskvolume\d+", "", s, flags=re.I)
    low = full.lower()
    base = low.rsplit("\\", 1)[-1] if "\\" in low else low
    return full, low, base

def prep(df, tcol="Timestamp"):
    df = df.copy(); df["ts"] = pd.to_datetime(df[tcol])
    k = df["ExeInfo"].map(keyify)
    df["proc_path"] = [x[0] for x in k]; df["proc_key"] = [x[1] for x in k]; df["proc_base"] = [x[2] for x in k]
    return df

def assign(df):
    """episode assignment + exclusion flags"""
    df["episode_id"] = None; df["post_wake_lag"] = False
    for _, e in ep.iterrows():
        m = (df.ts > e.start_utc) & (df.ts <= e.effective_end_utc) & df.episode_id.isna()
        df.loc[m, "episode_id"] = e.episode_id
    for _, e in ep.iterrows():  # rows stamped just after an episode ended (first flush after wake)
        if e.ended_by == "unclean_reboot": continue
        m = (df.ts > e.effective_end_utc) & (df.ts <= e.effective_end_utc + lag) & df.episode_id.isna()
        df.loc[m, "episode_id"] = e.episode_id; df.loc[m, "post_wake_lag"] = True
    df["clock_ambiguous"] = (df.ts >= BOG[0]) & (df.ts <= BOG[1])
    # A SRUM row stamped t aggregates the interval (previous stamp, t]. A simulated run contaminates every batch whose interval
    # overlaps [run start, run end]: from the first stamp >= start up to the first stamp >= end. (Flush stamps are 0-5 h apart, so a
    # fixed "end + 65 min" window, used in EpisodeMerge/contamination_windows.csv, misses batches.)
    st = np.sort(df.ts.unique()); lab = {}
    for _, r_ in sim.iterrows():
        i0 = np.searchsorted(st, np.datetime64(r_.start_utc), side="left")
        i1 = np.searchsorted(st, np.datetime64(r_.end_utc), side="left")
        for i in range(i0, min(i1, len(st) - 1) + 1):
            lab.setdefault(st[i], []).append(r_.run_id)
    df["run_id"] = df.ts.map(lambda t: ";".join(lab[t.to_datetime64()]) if t.to_datetime64() in lab else None)
    df["in_contamination_window"] = df.run_id.notna()
    ok = ep.set_index("episode_id").usable_if_sim_windows_removed
    df["episode_usable"] = df.episode_id.map(ok).fillna(False).astype(bool)
    df["baseline_pool"] = df.episode_usable & ~df.clock_ambiguous & ~df.in_contamination_window
    est = ep.set_index("episode_id").start_utc
    df["secs_since_episode_start"] = (df.ts - df.episode_id.map(est)).dt.total_seconds()
    return df

# ---------------- ARUI ----------------
a = assign(prep(rd("AppResourceUseInfo")))
num = ["BackgroundCycleTime", "ForegroundCycleTime", "BackgroundBytesRead", "BackgroundBytesWritten", "ForegroundBytesRead",
       "ForegroundBytesWritten", "BackgroundContextSwitches", "ForegroundContextSwitches", "FaceTime"]
# several SRUM records share one (process, flush stamp, user): they are DISTINCT intervals (values differ), so sum them
keys = ["ts", "proc_key", "proc_path", "proc_base", "UserId", "episode_id", "post_wake_lag", "clock_ambiguous", "run_id",
        "in_contamination_window", "episode_usable", "baseline_pool", "secs_since_episode_start"]
g = a.groupby(keys, dropna=False, sort=False)
row = g[num].sum().reset_index()
row["n_srum_records"] = g.size().values
row["cycles_total"] = row.BackgroundCycleTime + row.ForegroundCycleTime
row["bytes_rw_total"] = row[["BackgroundBytesRead", "BackgroundBytesWritten", "ForegroundBytesRead", "ForegroundBytesWritten"]].sum(axis=1)
row["bg_cycle_share"] = np.where(row.cycles_total > 0, row.BackgroundCycleTime / row.cycles_total.replace(0, np.nan), np.nan)
stamps = pd.Series(sorted(a.ts.unique()))
gap = dict(zip(stamps, stamps.diff().dt.total_seconds() / 3600))
row["hours_since_prev_flush"] = row.ts.map(gap)
row = row.sort_values(["ts", "proc_key"]).reset_index(drop=True)
row.to_csv(os.path.join(OUT, "arui_rows.csv"), index=False)

# ---------------- Network ----------------
n = assign(prep(rd("NetworkUsages")))
n["null_exeinfo"] = n.ExeInfo.isna()
nk = ["ts", "proc_key", "proc_path", "proc_base", "UserId", "episode_id", "post_wake_lag", "clock_ambiguous", "run_id",
      "in_contamination_window", "episode_usable", "baseline_pool", "secs_since_episode_start", "null_exeinfo"]
nrow = n.groupby(nk, dropna=False, sort=False)[["BytesSent", "BytesReceived"]].sum().reset_index()
nrow["bytes_total"] = nrow.BytesSent + nrow.BytesReceived
nrow.to_csv(os.path.join(OUT, "network_rows.csv"), index=False)

# ---------------- per-process baseline profile ----------------
pool = row[row.baseline_pool]; npool = nrow[nrow.baseline_pool]
n_ep = pool.episode_id.nunique(); n_batch = pool.groupby(["episode_id", "ts"]).ngroups
def q(s, p): return s.quantile(p)
prof = pool.groupby("proc_key").agg(
    proc_base=("proc_base", "first"), proc_path=("proc_path", "first"),
    n_rows=("ts", "size"), n_batches=("ts", "nunique"), n_episodes=("episode_id", "nunique"),
    first_seen=("ts", "min"), last_seen=("ts", "max"),
    cycles_median=("cycles_total", "median"), cycles_p95=("cycles_total", lambda s: q(s, .95)),
    cycles_p99=("cycles_total", lambda s: q(s, .99)), cycles_max=("cycles_total", "max"),
    bytesrw_median=("bytes_rw_total", "median"), bytesrw_p95=("bytes_rw_total", lambda s: q(s, .95)), bytesrw_max=("bytes_rw_total", "max"),
    ctxsw_median=("BackgroundContextSwitches", "median"), bg_cycle_share_median=("bg_cycle_share", "median"),
    median_secs_since_start=("secs_since_episode_start", "median"),
).reset_index()
prof["batch_appearance_rate"] = prof.n_batches / n_batch
prof["episode_appearance_rate"] = prof.n_episodes / n_ep
np_ = npool.groupby("proc_key").agg(net_batches=("ts", "nunique"), net_sent_median=("BytesSent", "median"), net_sent_p95=("BytesSent", lambda s: q(s, .95)),
        net_sent_max=("BytesSent", "max"), net_recv_median=("BytesReceived", "median"), net_recv_p95=("BytesReceived", lambda s: q(s, .95)),
        net_recv_max=("BytesReceived", "max")).reset_index()
prof = prof.merge(np_, on="proc_key", how="left")
prof = prof.sort_values("n_batches", ascending=False)
prof.to_csv(os.path.join(OUT, "process_baseline_profile.csv"), index=False)

nprof = npool.groupby("proc_key").agg(n_batches=("ts", "nunique"), n_episodes=("episode_id", "nunique"), sent_median=("BytesSent", "median"),
        sent_p95=("BytesSent", lambda s: q(s, .95)), sent_max=("BytesSent", "max"), recv_median=("BytesReceived", "median"),
        recv_p95=("BytesReceived", lambda s: q(s, .95)), recv_max=("BytesReceived", "max")).reset_index().sort_values("n_batches", ascending=False)
nprof.to_csv(os.path.join(OUT, "network_baseline_profile.csv"), index=False)

# ---------------- per (process x episode) ----------------
pe = pool.groupby(["episode_id", "proc_key"]).agg(n_batches=("ts", "nunique"), cycles_sum=("cycles_total", "sum"), cycles_max=("cycles_total", "max"),
        bytesrw_sum=("bytes_rw_total", "sum")).reset_index()
eh = ep.set_index("episode_id").effective_hours
pe["episode_effective_hours"] = pe.episode_id.map(eh)
pe["batches_per_hour"] = pe.n_batches / pe.episode_effective_hours.replace(0, np.nan)
pe.to_csv(os.path.join(OUT, "process_by_episode.csv"), index=False)

# ---------------- episode / batch level system features ----------------
seen = set(); recs = []
bat = pool.sort_values("ts")
for (e, t), gb in bat.groupby(["episode_id", "ts"], sort=True):
    ks = set(gb.proc_key)
    recs.append(dict(episode_id=e, ts=t, secs_since_episode_start=gb.secs_since_episode_start.iloc[0], hours_since_prev_flush=gb.hours_since_prev_flush.iloc[0],
                     n_processes=len(ks), cycles_total=gb.cycles_total.sum(), bytes_rw_total=gb.bytes_rw_total.sum(),
                     n_new_processes_vs_prior_batches=len(ks - seen)))
    seen |= ks
bf = pd.DataFrame(recs)
nb = npool.groupby(["episode_id", "ts"]).agg(net_sent=("BytesSent", "sum"), net_recv=("BytesReceived", "sum"), net_processes=("proc_key", "nunique")).reset_index()
bf = bf.merge(nb, on=["episode_id", "ts"], how="left")
bf.to_csv(os.path.join(OUT, "batch_features.csv"), index=False)

# ---------------- attack candidates (contamination windows; NOT baseline) ----------------
ac = row[row.in_contamination_window].copy()
bk = set(prof.proc_key); pf = prof.set_index("proc_key")
ac["seen_in_baseline"] = ac.proc_key.isin(bk)
ac["baseline_cycles_p99"] = ac.proc_key.map(pf.cycles_p99); ac["baseline_cycles_max"] = ac.proc_key.map(pf.cycles_max)
ac["cycles_over_baseline_p99"] = ac.cycles_total / ac.baseline_cycles_p99
ac["is_powershell"] = ac.proc_base.isin(["powershell.exe", "pwsh.exe"])
ac.to_csv(os.path.join(OUT, "attack_candidate_rows.csv"), index=False)

# ---------------- summary ----------------
S = dict(arui_rows_raw=len(a), arui_rows_aggregated=len(row), arui_assigned=int(row.episode_id.notna().sum()),
         arui_baseline_pool_rows=len(pool), pool_episodes=n_ep, pool_batches=n_batch, pool_processes=len(prof),
         net_rows_raw=len(n), net_pool_rows=len(npool), contamination_rows=len(ac), contamination_ps_rows=int(ac.is_powershell.sum()))
pd.Series(S).to_csv(os.path.join(OUT, "summary_counts.csv"), header=["value"])
print(S)
