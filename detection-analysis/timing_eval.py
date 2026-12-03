#!/usr/bin/env python3
"""Detectors from native power telemetry: (A) awake-gap length at wake, (B) S0-session active-residency residual (Kernel-Power 507).
Read-only. Needs kp_events.csv (extract_kp_events.py) and EpisodeMerge outputs."""
import os, glob, numpy as np, pandas as pd
HERE = os.path.dirname(os.path.abspath(__file__)); EM = os.path.join(HERE, "..", "EpisodeMerge")
kp = pd.read_csv(os.path.join(HERE, "kp_events.csv"), dtype={"record_id": int}); k507 = kp[kp.event_id == 507].set_index("record_id")
sg = pd.read_csv(os.path.join(EM, "segments.csv"), parse_dates=["start_utc", "end_utc"])
sim = pd.read_csv(os.path.join(EM, "sim_runs_labeled.csv"))
gaps = pd.read_csv(os.path.join(EM, "gaps.csv"), parse_dates=["gap_start_utc", "gap_end_utc"])
ep = pd.read_csv(os.path.join(EM, "episodes.csv")).set_index("episode_id")
def auc(s, y):
    s = pd.Series(np.asarray(s, float)); y = np.asarray(y); rk = s.rank().values; n1 = y.sum(); n0 = len(y) - n1
    return (rk[y == 1].sum() - n1 * (n1 + 1) / 2) / (n1 * n0)
def boot(f, d, c, n=2000, seed=0):
    rng = np.random.default_rng(seed); v = []
    for _ in range(n):
        s = d.iloc[rng.integers(0, len(d), len(d))]
        if s.y.nunique() == 2: v.append(f(s[c], s.y))
    return tuple(np.round(np.percentile(v, [2.5, 97.5]), 3))
def report(name, d, c, higher=True):
    d = d.dropna(subset=[c]).copy(); x = d[c] if higher else -d[c]; d["_s"] = x
    thr = d[d.y == 0]._s.quantile(0.90); rec = (d[d.y == 1]._s > thr).mean(); fpr = (d[d.y == 0]._s > thr).mean()
    return dict(detector=name, n_attack=int(d.y.sum()), n_baseline=int((d.y == 0).sum()), auc=round(auc(d._s, d.y), 3), auc_ci95=boot(auc, d, "_s"),
                recall_at_10pct_fpr=round(rec, 3), fpr=round(fpr, 3))
out = []
# ---- (A) awake gaps (<=120 s, inside episodes) ----
g = gaps[gaps.episode_id.map(ep.usable_if_sim_windows_removed)].copy()   # usable episodes only
g["y"] = g.sim_runs_starting_in_gap.notna().astype(int)
g.to_csv(os.path.join(HERE, "gap_features.csv"), index=False)
print("gaps: attack", g.y.sum(), "baseline", (g.y == 0).sum()); print(g.groupby("y").gap_s.describe().round(1).to_string())
out.append(report("A: wake awake-gap length (s)", g, "gap_s"))
# ---- (B) S0 session active residency ----
s = sg[(sg.status == "ok") & (sg.end_reason == "wake_507")].copy()
s = s.join(k507[["ActiveResidencyInUs", "DripsResidencyInUs", "DurationInUs", "DripsTransitions", "EnergyDrain"]].astype(float), on="rid_end")
s = s.dropna(subset=["DurationInUs"]); s = s[s.DurationInUs > 0]
att = set(";".join(sim.overlapped_segments.dropna()).split(";")) - {""}
s["y"] = s.seg_id.isin(att).astype(int)
s["dur_s"] = s.DurationInUs / 1e6; s["active_s"] = s.ActiveResidencyInUs / 1e6
s["active_frac"] = s.active_s / s.dur_s; s["trans_per_h"] = s.DripsTransitions / (s.dur_s / 3600)
s["ld"] = np.log10(s.dur_s + 1); s["la"] = np.log10(s.active_s + 1)
base = s[(s.y == 0) & s.episode_id.map(ep.usable_if_sim_windows_removed).fillna(False).astype(bool)]  # baseline sessions
# leave-one-out linear fit log(active_s) ~ log(duration) over baseline sessions, robust residual
def resid(row):
    ref = base[base.seg_id != row.seg_id]; b1, b0 = np.polyfit(ref.ld, ref.la, 1)
    r_ref = ref.la - (b0 + b1 * ref.ld); mad = max(np.median(np.abs(r_ref - np.median(r_ref))) * 1.4826, 0.1)
    return (row.la - (b0 + b1 * row.ld) - np.median(r_ref)) / mad
cand = pd.concat([base.assign(y=0), s[s.y == 1]]); cand["resid_z"] = cand.apply(resid, axis=1)
cand.to_csv(os.path.join(HERE, "s0_session_features.csv"), index=False)
for lab, sub in (("all sessions", cand), ("sessions >= 600 s", cand[cand.dur_s >= 600])):
    out.append(report(f"B: active-residency residual z [{lab}]", sub, "resid_z"))
    out.append(report(f"B: active fraction [{lab}]", sub, "active_frac"))
    out.append(report(f"B: DRIPS transitions per hour [{lab}]", sub, "trans_per_h"))
# ---- (C) AppTimeline: is anything per-app? ----
F = os.path.join(HERE, "..", "FinalFinalSnapshot", "FinalSnapshot", "srum_output")
at = pd.read_csv(glob.glob(os.path.join(F, "*AppTimelineProvider_Output.csv"))[0], encoding="utf-8-sig", low_memory=False)
per = at.groupby("Timestamp").DurationMs.nunique()
print("AppTimeline: batches", len(per), "| share of batches where DurationMs is the same for every app:", round((per == 1).mean(), 2))

# ---- (D) confound checks ----
out2 = []
g15 = g[(g.gap_s >= 15)]; print("real awake gaps (>=15 s): attack", int(g15.y.sum()), "baseline", int((g15.y == 0).sum()))
out2.append(report("D1: gap length, only real awake gaps >= 15 s", g15, "gap_s"))
out2.append(report("D1b: gap length, only real awake gaps >= 15 s and outside E021", g15[g15.episode_id != "E021"], "gap_s")) if (g15[g15.episode_id != "E021"].y.sum() > 0) else None
same = cand[(cand.episode_id == "E021") | (cand.y == 1)]     # same episode / same weeks as the runs
for lab, sub in (("same episode E021 only", same), ("same episode, >= 600 s", same[same.dur_s >= 600])):
    if sub.y.nunique() == 2 and (sub.y == 0).sum() >= 5:
        out2.append(report(f"D2: DRIPS transitions/h [{lab}]", sub, "trans_per_h")); out2.append(report(f"D2: active residual z [{lab}]", sub, "resid_z"))
late = cand[cand.start_utc >= "2026-10-28"]
out2.append(report("D3: DRIPS transitions/h [baseline restricted to sessions on/after Oct 28]", late, "trans_per_h"))
print("trans_per_h median by period: before Oct 28 %.1f | Oct 28+ non-attack %.1f | attack %.1f" % (
    cand[(cand.y == 0) & (cand.start_utc < "2026-10-28")].trans_per_h.median(), cand[(cand.y == 0) & (cand.start_utc >= "2026-10-28")].trans_per_h.median(), cand[cand.y == 1].trans_per_h.median()))
R2 = pd.DataFrame(out2); R2.to_csv(os.path.join(HERE, "timing_confound_checks.csv"), index=False); 

R = pd.DataFrame(out); R.to_csv(os.path.join(HERE, "timing_results.csv"), index=False)
pd.set_option("display.width", 250); pd.set_option("display.max_colwidth", 60); print(R.to_string(index=False))
print(cand[cand.y == 1][["seg_id", "dur_s", "active_s", "active_frac", "trans_per_h", "resid_z"]].round(2).to_string(index=False))
print("baseline sessions:", len(base), " >=600s:", (base.dur_s >= 600).sum())

print(R2.to_string(index=False))
