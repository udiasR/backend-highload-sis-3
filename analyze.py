#!/usr/bin/env python3
"""Compute throughput and p50/p95/p99 from pgbench per-transaction logs (-l).
Log line: client_id transaction_no time_us script_no time_epoch time_us_fraction
The first WARMUP seconds of every run are discarded."""
import glob, json, sys, os
import numpy as np

WARMUP = 10
RES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "results")
MIX = ["get", "like", "unlike", "view"]
RUNS = {  # run dir -> script names in -f order
    "e0_baseline": MIX, "e1_indexes": MIX, "e2_partitioned": MIX,
    "e3_200c_direct": MIX, "e4_200c_pgbouncer": MIX,
    "e5_connect_direct": MIX, "e6_connect_pgbouncer": MIX,
    "e1b_indexes_repeat": MIX, "e2b_partitioned_repeat": MIX,
    "e3b_200c_direct": MIX, "e4b_200c_pgbouncer": MIX,
    "r0_ctl_writers": ["like", "unlike", "view"], "r0_ctl_readers": ["get"],
    "r1_repl_writers": ["like", "unlike", "view"], "r1_repl_readers": ["get"],
}

def load(d):
    rows = []
    for f in glob.glob(os.path.join(RES, d, "log.*")):
        with open(f) as fh:
            for line in fh:
                p = line.split()
                rows.append((int(p[3]), int(p[2]), int(p[4]) * 1_000_000 + int(p[5])))
    return np.array(rows, dtype=np.int64)

def stats(lat_us, secs):
    ms = lat_us / 1000.0
    return dict(n=int(len(ms)), tps=round(len(ms) / secs, 1),
                avg=round(float(ms.mean()), 3), p50=round(float(np.percentile(ms, 50)), 3),
                p95=round(float(np.percentile(ms, 95)), 3), p99=round(float(np.percentile(ms, 99)), 3),
                max=round(float(ms.max()), 3))

out = {}
for run, names in RUNS.items():
    if not os.path.isdir(os.path.join(RES, run)):
        continue
    a = load(run)
    if len(a) == 0:
        continue
    t0 = a[:, 2].min() + WARMUP * 1_000_000
    a = a[a[:, 2] >= t0]
    secs = (a[:, 2].max() - t0) / 1e6
    r = {"measured_seconds": round(secs, 1), "overall": stats(a[:, 1], secs)}
    for i, n in enumerate(names):
        sel = a[a[:, 0] == i]
        if len(sel):
            r[n] = stats(sel[:, 1], secs)
    wal = os.path.join(RES, run, "wal_bytes.txt")
    if os.path.exists(wal):
        r["wal_mb"] = round(float(open(wal).read().strip()) / 1e6, 1)
    out[run] = r

json.dump(out, open(os.path.join(RES, "summary.json"), "w"), indent=1)
hdr = f"{'run':24s}{'op':9s}{'n':>9s}{'tps':>9s}{'avg':>9s}{'p50':>9s}{'p95':>9s}{'p99':>9s}{'max':>10s}"
print(hdr)
for run, r in out.items():
    for op in ["overall"] + [k for k in r if k in ("get", "like", "unlike", "view")]:
        s = r[op]
        print(f"{run:24s}{op:9s}{s['n']:9d}{s['tps']:9.1f}{s['avg']:9.3f}{s['p50']:9.3f}{s['p95']:9.3f}{s['p99']:9.3f}{s['max']:10.3f}")
