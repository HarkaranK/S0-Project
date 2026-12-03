#!/usr/bin/env python3
"""Batch-level detector evaluation: attack batches (contain/overlap a simulated run) vs baseline-pool batches.
Leave-one-batch-out for every baseline statistic. Read-only on inputs."""
import os, numpy as np, pandas as pd
HERE = os.path.dirname(os.path.abspath(__file__)); BF = os.path.join(HERE, "..", "BaselineFeatures")
r = pd.read_csv(os.path.join(BF, "arui_rows.csv"), parse_dates=["ts"])
r = r[r.episode_id.notna() & ~r.clock_ambiguous]
r["lc"] = np.log10(r.cycles_total + 1); r["lb"] = np.log10(r.bytes_rw_total + 1); r["lx"] = np.log10(r.BackgroundContextSwitches + r.ForegroundContextSwitches + 1)
pool = r[r.baseline_pool]; att = r[r.in_contamination_window & r.episode_usable]
batches = pd.concat([pool.assign(y=0), att.assign(y=1)])
# only keep batches that are purely one class (an attack batch is never also baseline by construction)
ids = sorted(batches.ts.unique())

def auc(s, y):
    s = pd.Series(s); y = np.asarray(y); rk = s.rank().values
    n1, n0 = y.sum(), (1 - y).sum(); return (rk[y == 1].sum() - n1 * (n1 + 1) / 2) / (n1 * n0)

def feats(t, y):
    """features of batch t computed against baseline pool EXCLUDING batch t"""
    ref = pool[pool.ts != t]; cur = batches[(batches.ts == t)]
    out = {}
    # f_ps: PowerShell row log-cycles percentile vs other PS baseline rows (1-percentile -> anomalous high)
    ps = cur[cur.proc_base == "powershell.exe"]; psr = ref[ref.proc_base == "powershell.exe"]
    out["ps_cycles_pct"] = (psr.lc < ps.lc.max()).mean() if len(ps) else np.nan
    out["ps_ctxsw_pct"] = (psr.lx < ps.lx.max()).mean() if len(ps) else np.nan
    # f_batch: total cycles of batch, normalised by interval length
    out["batch_log_cycles"] = np.log10(cur.cycles_total.sum() + 1)
    out["batch_n_proc"] = cur.proc_key.nunique()
    # f_novel: processes absent from every other baseline batch
    out["n_novel"] = (~cur.proc_key.isin(set(ref.proc_key))).sum()
    # f_z: max robust z over processes with >=5 reference batches (cycles)
    g = ref.groupby("proc_key").lc.agg(["median", "count", lambda s: (s - s.median()).abs().median()]); g.columns = ["med", "n", "mad"]
    z = cur.merge(g, left_on="proc_key", right_index=True)
    z = z[z.n >= 5]; z["z"] = (z.lc - z.med) / (1.4826 * z.mad.clip(lower=0.15))
    out["max_z_cycles"] = z.z.max(); out["n_z_gt3"] = (z.z > 3).sum()
    zb = cur.merge(ref.groupby("proc_key").lb.agg(["median", "count", lambda s: (s - s.median()).abs().median()]).set_axis(["bmed", "bn", "bmad"], axis=1), left_on="proc_key", right_index=True)
    zb = zb[zb.bn >= 5]; out["max_z_bytes"] = ((zb.lb - zb.bmed) / (1.4826 * zb.bmad.clip(lower=0.3))).max()
    out["y"] = y; out["ts"] = t; out["runs"] = cur.run_id.dropna().iloc[0] if y else ""
    out["hours_since_prev_flush"] = cur.hours_since_prev_flush.iloc[0]
    return out
F = pd.DataFrame([feats(t, int(t in set(att.ts))) for t in ids])
F.to_csv(os.path.join(HERE, "batch_detector_features.csv"), index=False)
rows = []
for c in ["ps_cycles_pct", "ps_ctxsw_pct", "batch_log_cycles", "batch_n_proc", "n_novel", "max_z_cycles", "n_z_gt3", "max_z_bytes", "hours_since_prev_flush"]:
    d = F.dropna(subset=[c]); a = auc(d[c], d.y)
    # threshold at 90th percentile of baseline batches (10% FPR)
    thr = d[d.y == 0][c].quantile(0.90); rec = (d[d.y == 1][c] > thr).mean(); fpr = (d[d.y == 0][c] > thr).mean()
    rows.append(dict(feature=c, auc=round(a, 3), n_attack=int(d.y.sum()), n_baseline=int((1 - d.y).sum()), thr_at_10pct_fpr=round(thr, 3), recall_at_thr=round(rec, 3), fpr_at_thr=round(fpr, 3)))
R = pd.DataFrame(rows); R.to_csv(os.path.join(HERE, "detector_results.csv"), index=False)
# bootstrap CI for AUC (resample batches)
rng = np.random.default_rng(0); ci = []
for c in R.feature:
    d = F.dropna(subset=[c]).reset_index(drop=True); v = []
    for _ in range(1000):
        i = rng.integers(0, len(d), len(d)); s = d.iloc[i]
        if s.y.nunique() == 2: v.append(auc(s[c], s.y))
    ci.append((round(np.percentile(v, 2.5), 3), round(np.percentile(v, 97.5), 3)))
R["auc_ci95"] = ci; R.to_csv(os.path.join(HERE, "detector_results.csv"), index=False)
pd.set_option("display.width", 220); print(R.to_string(index=False))
print(F[F.y == 1][["ts", "runs", "ps_cycles_pct", "batch_log_cycles", "n_novel", "max_z_cycles", "max_z_bytes", "hours_since_prev_flush"]].round(2).to_string(index=False))
