#!/usr/bin/env python3
"""Extract Kernel-Power 506/507/566 events (with all data fields) from the final System.evtx -> kp_events.csv (read-only)."""
import os, re, csv, sys, time
import Evtx.Evtx as E
HERE = os.path.dirname(os.path.abspath(__file__))
EVTX = os.path.join(HERE, "..", "FinalFinalSnapshot", "FinalSnapshot", "System.evtx")
OUT = os.path.join(HERE, "kp_events.csv"); t0 = time.time(); rows = []; bad = 0
with E.Evtx(EVTX) as f:
    for rec in f.records():
        try: x = rec.xml()
        except Exception: bad += 1; continue
        if "Microsoft-Windows-Kernel-Power" not in x: continue
        eid = re.search(r"<EventID[^>]*>(\d+)<", x).group(1)
        if eid not in ("506", "507", "566"): continue
        row = {"record_id": re.search(r"<EventRecordID>(\d+)<", x).group(1), "time_utc": re.search(r'SystemTime="([^"]+)"', x).group(1), "event_id": eid}
        for k, v in re.findall(r'<Data Name="([^"]+)">([^<]*)<', x): row[k] = v
        rows.append(row)
cols = []
for r in rows:
    for k in r:
        if k not in cols: cols.append(k)
with open(OUT, "w", newline="") as fo:
    w = csv.DictWriter(fo, fieldnames=cols); w.writeheader(); w.writerows(rows)
print(len(rows), "events; unreadable records:", bad, "; %.0fs" % (time.time() - t0))
