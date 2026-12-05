#!/usr/bin/env python3
"""Measures the 'counter accurate within 2 s' requirement end to end (cache + Kafka + aggregator + DB).
Like lagprobe.py in SIS #3, but through the HTTP service. Run it WHILE k6 is loading the system.
  python3 loadtest/freshness_probe.py http://localhost:8080 [trials]
Uses items 99001.. which the skewed k6 load almost never touches."""
import json, random, statistics, sys, time, urllib.request

base = sys.argv[1].rstrip("/") if len(sys.argv) > 1 else "http://localhost:8000"
trials = int(sys.argv[2]) if len(sys.argv) > 2 else 50


def call(method, path):
    req = urllib.request.Request(base + path, method=method)
    with urllib.request.urlopen(req, timeout=5) as r:
        body = r.read()
        return json.loads(body) if body else None


delays, timeouts = [], 0
for n in range(trials):
    item, user = 99001 + n, random.randint(10**8, 10**9)
    c0 = call("GET", f"/items/{item}/counts")["likes"]   # warms the cache -> worst case: entry is fresh
    t0 = time.perf_counter()
    call("PUT", f"/items/{item}/like?user_id={user}")
    while True:
        if call("GET", f"/items/{item}/counts")["likes"] > c0:
            delays.append(time.perf_counter() - t0)
            break
        if time.perf_counter() - t0 > 5:
            timeouts += 1
            break
        time.sleep(0.02)
    time.sleep(0.1)

if delays:
    d = sorted(delays)
    q = lambda p: d[min(len(d) - 1, int(p * len(d)))] * 1000
    print(f"trials={trials} seen={len(d)} timeouts={timeouts}")
    print(f"write->visible ms: p50={q(.5):.0f} p95={q(.95):.0f} p99={q(.99):.0f} max={d[-1]*1000:.0f}")
    print("requirement (<2000 ms):", "PASS" if d[-1] < 2 and not timeouts else "FAIL")
else:
    print("no successful trials; is the service up?")
