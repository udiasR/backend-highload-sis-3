#!/usr/bin/env python3
"""Replica staleness probe: write on the primary, poll the replica until the write is visible.
Reports the time between the primary's commit acknowledgement and visibility on the replica."""
import json, sys, time
import numpy as np
import psycopg

dur, out = int(sys.argv[1]), sys.argv[2]
p = psycopg.connect("host=127.0.0.1 port=5432 user=postgres dbname=postgres", autocommit=True)
r = psycopg.connect("host=127.0.0.1 port=5433 user=postgres dbname=postgres", autocommit=True)
lat = []
end = time.time() + dur
while time.time() < end:
    v = p.execute("UPDATE t2.lag_probe SET v = v + 1 WHERE id = 1 RETURNING v").fetchone()[0]
    t0 = time.perf_counter()
    while r.execute("SELECT v FROM t2.lag_probe WHERE id = 1").fetchone()[0] < v:
        time.sleep(0.0005)
    lat.append((time.perf_counter() - t0) * 1000)
    time.sleep(0.2)
a = np.array(lat)
res = dict(samples=len(a), p50_ms=round(float(np.percentile(a, 50)), 2), p95_ms=round(float(np.percentile(a, 95)), 2),
           p99_ms=round(float(np.percentile(a, 99)), 2), max_ms=round(float(a.max()), 2))
json.dump(res, open(out, "w"), indent=1)
print(res)
