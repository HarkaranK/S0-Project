#!/usr/bin/env python3
"""
build_episodes.py - merge Modern Standby (S0) segments into "standby episodes".

A segment is one Kernel-Power 506 (enter) -> 507 (exit) pair from the FINAL System.evtx.
Segments separated by an awake gap <= --gap seconds are merged into one episode, so the
brief maintenance wakes (including the WakeToRun harness wakes) no longer split a standby
period into pieces.

READ-ONLY on every input. Writes only into the output folder (default: <root>/EpisodeMerge).
Usage:  python3 build_episodes.py [--gap 120] [--srum-lag-min 15] [--root DIR] [--out DIR]
"""
import os, re, csv, glob, argparse, collections
from datetime import datetime, timedelta, timezone
import pandas as pd
import Evtx.Evtx as evtx

ap = argparse.ArgumentParser()
ap.add_argument("--root", default=os.path.expanduser("~/mnt/Nov2"))
ap.add_argument("--out", default=None)
ap.add_argument("--gap", type=float, default=120.0, help="max awake gap (s) to merge across")
ap.add_argument("--srum-lag-min", type=float, default=15.0, help="SRUM rows stamped up to N min after exit still count")
a = ap.parse_args()
ROOT = a.root
OUT = a.out or os.path.join(ROOT, "EpisodeMerge")
os.makedirs(OUT, exist_ok=True)
EVTX = os.path.join(ROOT, "FinalFinalSnapshot/FinalSnapshot/System.evtx")
SRUM = os.path.join(ROOT, "FinalFinalSnapshot/FinalSnapshot/srum_output")
GTCSV = os.path.join(ROOT, "S0Research/FilelessSim/ground_truth_log.csv")
SESS = os.path.join(ROOT, "S0Research")
FMT = "%Y-%m-%d %H:%M:%S"

def T(s):
    """ISO string (Z / offset / none) -> naive UTC datetime"""
    s = s.strip().lstrip("﻿")
    s = re.sub(r"(\.\d{6})\d+", r"\1", s)
    d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    return d.astimezone(timezone.utc).replace(tzinfo=None) if d.tzinfo else d
def fmt(d): return d.strftime(FMT) if d else ""

# ---------------------------------------------------------------- 1. parse the event log
rec, parse_err, clock_fix = [], 0, None
with evtx.Evtx(EVTX) as log:
    for r in log.records():
        try:
            x = r.xml()
        except Exception:
            parse_err += 1
            continue
        eid = re.search(r"<EventID[^>]*>(\d+)</EventID>", x).group(1)
        rid = int(re.search(r"<EventRecordID>(\d+)</EventRecordID>", x).group(1))
        t = T(re.search(r'SystemTime="([^"]+)"', x).group(1))
        prov = re.search(r'Provider Name="([^"]+)"', x).group(1)
        rec.append((rid, t, eid, prov))
        if prov == "Microsoft-Windows-Kernel-General" and eid == "1":
            mo = re.search(r'Name="OldTime">([^<]+)', x); mn = re.search(r'Name="NewTime">([^<]+)', x)
            if mo and mn:
                o, n = T(mo.group(1)), T(mn.group(1))
                if (o - n).total_seconds() > 3600:
                    clock_fix = (rid, o, n)
rec.sort()

fix_rid, bog_min, bog_max = None, None, None
if clock_fix:
    fix_rid = clock_fix[0]
    fut = [t for rid, t, e, p in rec if rid < fix_rid and t > clock_fix[2] + timedelta(hours=1)]
    if fut: bog_min, bog_max = min(fut), max(fut)

# ---------------------------------------------------------------- 2. segments (506 -> 507)
kp = [r for r in rec if r[3] == "Microsoft-Windows-Kernel-Power" and r[2] in ("506", "507")]
# A 506 followed by another 506 means S0 ended without a logged 507 (machine shut down / crashed).
UNCLEAN = {("Microsoft-Windows-Kernel-Power", "41"), ("EventLog", "6008")}
CLEAN = {("User32", "1074"), ("EventLog", "6006"), ("Microsoft-Windows-Kernel-General", "13")}
BOOT = {("Microsoft-Windows-Kernel-General", "12"), ("EventLog", "6005")}
def find_end(r0, r1):
    c = [(rid, t, (p, e)) for rid, t, e, p in rec if r0 < rid < r1 and (p, e) in (UNCLEAN | CLEAN | BOOT)]
    if not c: return None
    reason = "unclean_reboot" if any(k in UNCLEAN for _, _, k in c) else "clean_shutdown"
    return c[0][1], reason
segs, anoms, open_ = [], [], None
for rid, t, eid, _ in kp:
    if eid == "506":
        if open_:
            fe = find_end(open_[0], rid)
            if fe:
                segs.append(dict(start=open_[1], end=fe[0], rid_start=open_[0], rid_end=None, end_reason=fe[1], end_estimated=True))
            anoms.append((rid, fmt(t), "506_while_open", f"506 at {fmt(open_[1])} (rid {open_[0]}) never got a 507; " + (f"segment closed at {fmt(fe[0])} = first {fe[1]} evidence (end time is an estimate)" if fe else "no shutdown evidence found, segment dropped")))
        open_ = (rid, t)
    else:
        if open_:
            segs.append(dict(start=open_[1], end=t, rid_start=open_[0], rid_end=rid, end_reason="wake_507", end_estimated=False)); open_ = None
        else:
            anoms.append((rid, fmt(t), "507_without_506", "exit with no matching entry"))
if open_:
    anoms.append((open_[0], fmt(open_[1]), "506_without_507", "entered S0 and log ends (still in S0, or exit not logged)"))

# session folders
folders = {}
for typ in ("Baseline", "FilelessSim"):
    d = os.path.join(SESS, typ)
    for n in sorted(os.listdir(d)):
        if n.startswith("S0_") and os.path.isdir(os.path.join(d, n)):
            p = os.path.join(d, n)
            need = ["SRUDB.dat", "System.evtx", "metadata.json", "hashes.csv"]
            ok = all(os.path.exists(os.path.join(p, f)) for f in need) and os.path.isdir(os.path.join(p, "srum_output")) and bool(os.listdir(os.path.join(p, "srum_output")))
            folders[n[3:]] = (typ, datetime.strptime(n[3:], "%Y%m%d_%H%M%SZ"), ok)

for i, s in enumerate(segs, 1):
    s["seg_id"] = f"S{i:03d}"
    s["dur"] = (s["end"] - s["start"]).total_seconds()
    s["status"] = "ok"
    if fix_rid and s["rid_start"] < fix_rid: s["status"] = "excluded_pre_clock_fix"
    elif s["dur"] < 0: s["status"] = "excluded_negative_duration"
    m = [(tg, v) for tg, v in folders.items() if abs((v[1] - s["start"]).total_seconds()) < 3]
    s["tag"], s["ftype"], s["fcomplete"] = (m[0][0], m[0][1][0], m[0][1][2]) if m else ("", "", "")

# ---------------------------------------------------------------- 3. merge
def build(gap, valid):
    eps = []
    for s in sorted(valid, key=lambda z: z["start"]):
        if eps and eps[-1]["segs"][-1]["end_reason"] == "wake_507" and (s["start"] - eps[-1]["segs"][-1]["end"]).total_seconds() <= gap:
            eps[-1]["segs"].append(s)
        else:
            eps.append({"segs": [s]})
    return eps
valid = [s for s in segs if s["status"] == "ok"]
eps = build(a.gap, valid)
for k, e in enumerate(eps, 1):
    e["id"] = f"E{k:03d}"; e["start"] = e["segs"][0]["start"]; e["end"] = max(z["end"] for z in e["segs"])
    for z in e["segs"]: z["episode"] = e["id"]
    e["gaps"] = [(e["segs"][i]["end"], e["segs"][i+1]["start"]) for i in range(len(e["segs"]) - 1)]

# ---------------------------------------------------------------- 4. SRUM row counts
def load(kind):
    df = pd.read_csv(glob.glob(os.path.join(SRUM, f"*_{kind}_Output.csv"))[0], encoding="utf-8-sig", low_memory=False)
    return pd.to_datetime(df["Timestamp"]).sort_values().reset_index(drop=True)
arui, net = load("AppResourceUseInfo"), load("NetworkUsages")
lag = timedelta(minutes=a.srum_lag_min)
def cnt(ts, s, e): return int(((ts > pd.Timestamp(s)) & (ts <= pd.Timestamp(e + lag))).sum())

# ---------------------------------------------------------------- 5. ground truth runs
gt = list(csv.DictReader(open(GTCSV, encoding="utf-8-sig")))
runs = []
for k, r in enumerate(gt, 1):
    s, e = T(r["StartTimeUtc"]), T(r["EndTimeUtc"])
    run = dict(run_id=f"R{k:02d}", start=s, end=e, dur=float(r["DurationSeconds"]), burn=float(r["CpuBurnSeconds"]),
               host=r["HostProcessName"], pid=r["HostPID"])
    ep = next((x for x in eps if x["start"] <= s <= x["end"]), None)
    run["episode"] = ep["id"] if ep else ""
    inseg = next((z for z in valid if z["start"] <= s <= z["end"]), None)
    ov_s0 = sum(max(0, (min(e, z["end"]) - max(s, z["start"])).total_seconds()) for z in valid)
    ov_gap = sum(max(0, (min(e, g1) - max(s, g0)).total_seconds()) for x in eps for g0, g1 in x["gaps"])
    prev = [z["end"] for z in valid if z["end"] <= s]
    run["secs_after_wake"] = round((s - max(prev)).total_seconds(), 1) if prev else ""
    run["overlap_s0_s"], run["overlap_gap_s"] = round(ov_s0, 1), round(ov_gap, 1)
    if not ep: run["start_location"] = "outside_any_episode"
    elif inseg: run["start_location"] = "inside_S0_segment"
    else: run["start_location"] = "in_awake_gap"
    if run["start_location"] == "in_awake_gap" and ov_s0 == 0: run["relation"] = "entirely_in_awake_gap"
    elif run["start_location"] == "in_awake_gap": run["relation"] = "starts_in_gap_spills_into_S0"
    elif run["start_location"] == "inside_S0_segment": run["relation"] = "inside_S0"
    else: run["relation"] = "outside_any_episode"
    ovl = [z for z in valid if min(e, z["end"]) > max(s, z["start"])]
    run["overlapped_segments"] = ";".join(z["seg_id"] for z in ovl)
    run["overlapped_folder_types"] = ";".join(sorted({z["ftype"] or "no_folder" for z in ovl})) or "none"
    if not ovl: run["folder_label_check"] = "no_S0_overlap"
    elif any(z["ftype"] == "FilelessSim" for z in ovl): run["folder_label_check"] = "tagged_FilelessSim"
    else: run["folder_label_check"] = "NOT_TAGGED_overlaps_" + run["overlapped_folder_types"].replace(";", "+")
    run["throttled"] = "yes" if run["dur"] > 3 * run["burn"] else "no"
    runs.append(run)
by_ep = collections.defaultdict(list)
for r in runs:
    for x in eps:
        if r["start"] <= x["end"] and r["end"] >= x["start"]: by_ep[x["id"]].append(r["run_id"])

# ---------------------------------------------------------------- 6. write episodes.csv
rows = []
for e in eps:
    s0 = sum(z["dur"] for z in e["segs"]); gaps = sum((g1 - g0).total_seconds() for g0, g1 in e["gaps"])
    withf = sum(z["dur"] for z in e["segs"] if z["tag"])
    amb = bool(bog_min and e["start"] <= bog_max and e["end"] + lag >= bog_min)
    ar, nr = cnt(arui, e["start"], e["end"]), cnt(net, e["start"], e["end"])
    attack = by_ep.get(e["id"], [])
    reasons = []
    if attack: reasons.append("overlaps_sim_run")
    if amb: reasons.append("SRUM_clock_ambiguous")
    if ar == 0: reasons.append("no_SRUM_rows")
    rows.append(dict(episode_id=e["id"], start_utc=fmt(e["start"]), end_utc=fmt(e["end"]),
        start_local_utc_minus7=fmt(e["start"] - timedelta(hours=7)), duration_s=round((e["end"] - e["start"]).total_seconds(), 1),
        duration_h=round((e["end"] - e["start"]).total_seconds() / 3600, 2), n_segments=len(e["segs"]), s0_time_s=round(s0, 1),
        awake_gap_s=round(gaps, 1), n_awake_gaps=len(e["gaps"]), segment_ids=";".join(z["seg_id"] for z in e["segs"]),
        folder_tags=";".join(z["tag"] for z in e["segs"] if z["tag"]), pct_s0_time_with_folder=round(100 * withf / s0, 1) if s0 else 0,
        any_incomplete_folder=any(z["tag"] and not z["fcomplete"] for z in e["segs"]),
        folder_types=";".join(sorted({z["ftype"] for z in e["segs"] if z["ftype"]})),
        srum_appresource_rows=ar, srum_network_rows=nr, srum_clock_ambiguous=amb,
        sim_runs=";".join(attack), label="attack_contaminated" if attack else "baseline",
        usable_for_baseline=(not attack and not amb and ar > 0), notes=";".join(reasons)))
WIN = timedelta(minutes=65)   # SRUM aggregates ~hourly, so rows stamped up to ~1 h after a run can contain it
wins = [(r["run_id"], r["start"], r["end"] + WIN) for r in runs]
def union_overlap(s0, e0):
    iv_ = sorted((max(s0, w0), min(e0, w1)) for _, w0, w1 in wins if min(e0, w1) > max(s0, w0))
    tot, cur = 0.0, None
    for x0, x1 in iv_:
        if cur is None: cur = [x0, x1]
        elif x0 <= cur[1]: cur[1] = max(cur[1], x1)
        else: tot += (cur[1] - cur[0]).total_seconds(); cur = [x0, x1]
    if cur: tot += (cur[1] - cur[0]).total_seconds()
    return tot
for row, e in zip(rows, eps):
    ended = e["segs"][-1]["end_reason"]
    eff_end, last_srum, ar_eff, nr_eff = e["end"], None, row["srum_appresource_rows"], row["srum_network_rows"]
    if ended == "unclean_reboot":
        # The machine died in S0. SRUM rows after its last flush were never written, so the tail of this episode has
        # no SRUM data (it would look falsely "quiet"). Trim the episode to the last SRUM row that reached the database.
        st, bt = pd.Timestamp(e["start"]), pd.Timestamp(e["end"])      # e["end"] = reboot evidence time
        cand = [ts[(ts > st) & (ts <= bt)].max() for ts in (arui, net)]
        cand = [c for c in cand if pd.notna(c)]
        last_srum = max(cand).to_pydatetime() if cand else None
        eff_end = last_srum if last_srum else e["start"]
        ar_eff = int(((arui > st) & (arui <= pd.Timestamp(eff_end))).sum())
        nr_eff = int(((net > st) & (net <= pd.Timestamp(eff_end))).sum())
        row["notes"] = (row["notes"] + ";" if row["notes"] else "") + "trimmed_unclean_reboot_tail"
    eff_s = max(0.0, (eff_end - e["start"]).total_seconds())
    sw = union_overlap(e["start"], eff_end)
    row["ended_by"] = ended
    row["reboot_evidence_utc"] = fmt(e["end"]) if ended != "wake_507" else ""
    row["last_srum_row_utc"] = fmt(last_srum)
    row["effective_end_utc"] = fmt(eff_end)
    row["effective_hours"] = round(eff_s / 3600, 2)
    row["trimmed_off_hours"] = round((e["end"] - eff_end).total_seconds() / 3600, 2) if ended == "unclean_reboot" else 0.0
    row["srum_appresource_rows_effective"] = ar_eff
    row["sim_window_s"] = round(sw, 1)
    row["clean_hours_excl_sim_windows"] = round((eff_s - sw) / 3600, 2)
    base_ok = (not row["srum_clock_ambiguous"]) and ar_eff > 0 and eff_s > 0
    row["usable_if_sim_windows_removed"] = base_ok
    row["usable_for_baseline"] = base_ok and not row["sim_runs"]
with open(os.path.join(OUT, "contamination_windows.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(["run_id", "window_start_utc", "window_end_utc", "rule"])
    for rid_, w0, w1 in wins: w.writerow([rid_, fmt(w0), fmt(w1), "run start .. run end + 65 min (SRUM hourly aggregation)"])
pd.DataFrame(rows).to_csv(os.path.join(OUT, "episodes.csv"), index=False)

# segments.csv
with open(os.path.join(OUT, "segments.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(["seg_id", "start_utc", "end_utc", "duration_s", "status", "episode_id", "folder_tag", "folder_type", "folder_complete", "rid_start", "rid_end", "end_reason", "end_estimated"])
    for s in segs: w.writerow([s["seg_id"], fmt(s["start"]), fmt(s["end"]), round(s["dur"], 1), s["status"], s.get("episode", ""), s["tag"], s["ftype"], s["fcomplete"], s["rid_start"], s["rid_end"], s["end_reason"], s["end_estimated"]])
# gaps.csv
with open(os.path.join(OUT, "gaps.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(["episode_id", "gap_start_utc", "gap_end_utc", "gap_s", "sim_runs_starting_in_gap"])
    for e in eps:
        for g0, g1 in e["gaps"]:
            w.writerow([e["id"], fmt(g0), fmt(g1), round((g1 - g0).total_seconds(), 1), ";".join(r["run_id"] for r in runs if g0 <= r["start"] <= g1)])
# sim_runs_labeled.csv
cols = ["run_id", "start_utc", "end_utc", "duration_s", "cpu_burn_s", "host", "pid", "episode_id", "start_location", "relation", "secs_after_wake", "overlap_s0_s", "overlap_awake_gap_s", "throttled_by_S0", "overlapped_segments", "overlapped_folder_types", "folder_label_check"]
with open(os.path.join(OUT, "sim_runs_labeled.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(cols)
    for r in runs: w.writerow([r["run_id"], fmt(r["start"]), fmt(r["end"]), r["dur"], r["burn"], r["host"], r["pid"], r["episode"], r["start_location"], r["relation"], r["secs_after_wake"], r["overlap_s0_s"], r["overlap_gap_s"], r["throttled"], r["overlapped_segments"], r["overlapped_folder_types"], r["folder_label_check"]])
# anomalies.csv
with open(os.path.join(OUT, "anomalies.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(["record_id", "time_utc", "type", "detail"]); w.writerows(anoms)
# sensitivity.csv
sens = []
for g in (0, 5, 30, 60, 120, 300, 600, 1800):
    E = build(g, valid)
    inside = sum(1 for r in runs if any(x["segs"][0]["start"] <= r["start"] <= max(z["end"] for z in x["segs"]) for x in E))
    sens.append(dict(gap_threshold_s=g, n_episodes=len(E), sim_runs_starting_inside_an_episode=f"{inside}/{len(runs)}",
                     longest_episode_h=round(max((max(z["end"] for z in x["segs"]) - x["segs"][0]["start"]).total_seconds() for x in E) / 3600, 1)))
pd.DataFrame(sens).to_csv(os.path.join(OUT, "sensitivity.csv"), index=False)

# ---------------------------------------------------------------- 7. README + console summary
ex = [s for s in segs if s["status"] != "ok"]
E = pd.DataFrame(rows)
rel = collections.Counter(r["relation"] for r in runs); lab = collections.Counter(r["folder_label_check"].split("_overlaps")[0] for r in runs)
summary = f"""Episodes built with gap threshold {a.gap:.0f}s (SRUM lag allowance {a.srum_lag_min:.0f} min)
  event log: {len(rec)} records parsed ({parse_err} undecodable), {len(kp)} Kernel-Power 506/507 events
  clock fix detected: {('record %d: clock set back %s -> %s' % (clock_fix[0], fmt(clock_fix[1]), fmt(clock_fix[2]))) if clock_fix else 'none'}
  pre-fix (unreliable-clock) window: {fmt(bog_min)} .. {fmt(bog_max)}
  segments (506->507): {len(segs)}  | excluded: {len(ex)} | merged into {len(eps)} episodes
  episodes: {(E.label=='baseline').sum()} baseline, {(E.label=='attack_contaminated').sum()} attack-contaminated, usable_for_baseline={int(E.usable_for_baseline.sum())}
  total episode time: {E.duration_h.sum():.1f} h  (S0 time {E.s0_time_s.sum()/3600:.1f} h, awake-gap time {E.awake_gap_s.sum()/3600:.2f} h)
  sim runs by relation: {dict(rel)}
  sim runs vs folder label: {dict(lab)}
  segments by how they ended: {dict(collections.Counter(s['end_reason'] for s in segs))}
  episodes ended by unclean reboot: {int((E.ended_by == 'unclean_reboot').sum())} - trimmed to the last SRUM row written; {E.trimmed_off_hours.sum():.1f} h removed (unwritten tail / dead time)
  usable_for_baseline: {int(E.usable_for_baseline.sum())} episodes, {E[E.usable_for_baseline].effective_hours.sum():.1f} h | usable with sim windows removed: {int(E.usable_if_sim_windows_removed.sum())} episodes, {E[E.usable_if_sim_windows_removed].clean_hours_excl_sim_windows.sum():.1f} h
  clean hours in the attack episode(s) after removing sim windows: {E[E.label=='attack_contaminated'].clean_hours_excl_sim_windows.sum():.1f} h
  anomalies logged: {len(anoms)}"""
print(summary)
readme = f"""# EpisodeMerge

Standby *episodes* built from the FINAL `System.evtx` (`FinalFinalSnapshot/FinalSnapshot`), so they do not depend on the
per-session collector, which skipped some sessions. Nothing outside this folder was modified.

## Method
1. Parse every Kernel-Power event 506 (enter S0) and 507 (exit S0) in **record order** (immune to the Oct-12 clock jump).
   A 506 is paired with the next 507 -> *segment*. Odd sequences are listed in `anomalies.csv`.
2. Drop segments whose records precede the clock correction (record {fix_rid}; clock was ~15 h fast before it). They are kept in `segments.csv` with status `excluded_pre_clock_fix`.
3. Merge consecutive segments whose awake gap is <= **{a.gap:.0f} s** into one *episode*. `sensitivity.csv` shows other thresholds.
   (Gaps in your data are bimodal: 106 of 123 are <= 90 s, the rest >= 183 s, so 120 s sits in the natural break.)
4. SRUM rows are attributed to an episode if stamped in (start, end + {a.srum_lag_min:.0f} min]. SRUM stamps rows at the first flush after a wake, so a window that stops at the exit time under-counts.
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
- `usable_for_baseline` excludes attack episodes, episodes overlapping the clock-ambiguous SRUM window ({fmt(bog_min)} - {fmt(bog_max)} UTC) and episodes with no SRUM rows. Use `effective_hours` / `effective_end_utc`, not `duration_h`, as the usable length: they differ only for episodes ended by an unclean reboot.
- Segments with no session folder are still real S0 time; their raw data is only in the final snapshot.
- **Reboots.** Some S0 periods end with no logged 507 because the machine shut down or crashed while in S0. `anomalies.csv` lists each one and
  what the log shows (clean restart, or Kernel-Power 41 / EventLog 6008 = unclean reboot, e.g. battery exhaustion or a hang). Those segments are closed
  at the first shutdown/boot evidence (`end_estimated=True`, an estimate), episodes are never merged across a reboot, and episodes that end in an unclean
  reboot are **trimmed**: SRUM rows after its last flush were never written, so the tail would look falsely quiet. `effective_end_utc` is the timestamp of the last SRUM row
  that reached the database before the reboot (`last_srum_row_utc`); `trimmed_off_hours` is what was removed (it includes any time the machine was dead before being
  restarted, since the crash time itself is not in the log; EventLog 6008 "last alive" stops updating once S0 begins, so it can't be used).

## Run summary
```
{summary}
```
"""
open(os.path.join(OUT, "README.md"), "w").write(readme)
