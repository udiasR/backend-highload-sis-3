# SIS #4 Bottleneck analysis

> Everything marked `___` must come from **your** runs. Hypotheses (H1–H5) are derived from the SIS #3 report; confirm or refute each with data.

## 1. System under test
- Cluster: ___ (minikube/kind, ___ vCPU, ___ GB). Load generator location: ___ (same host? then say so, as in SIS #3).
- Data: ___ items (default 100,000), counters seeded 0, empty likes/views at start.
- Pods: API requests 100m / limits 500m CPU, HPA CPU 60%, 2–10. Aggregator 3 pods, topic 6 partitions. PgBouncer pool 16 (transaction mode). Postgres settings as in SIS #3 (`synchronous_commit=on`).
- Workload: SIS #3 mix 70% GET / 3% like / 1% unlike / 26% view, skewed item popularity, open-model arrival rate, peak ___ rps.
- Targets from SIS #1: 50k reads/s, 2k likes/s, 18k views/s (single laptop will not reach this; see §6), counter accuracy within 2 s.

## 2. What SIS #3 already tells us (evidence the new design is built on)
| SIS #3 finding | Number | Consequence for SIS #4 |
|---|---|---|
| Tuned schema, 16 clients | ~16k tps, p99 5.8 ms | The DB is not slow per statement; the problem is **concurrency**. |
| 200 direct connections | 7.9–8.5k tps, p99 748–823 ms; 53% of samples on row locks, 38% lock manager | Many writers on few hot rows queue. → H2 |
| 200 clients via PgBouncer (pool 16) | 12.9–13.1k tps, p99 27–29 ms; waits: 66% WAL write, 15% row lock | With a pool the limit becomes **commit/WAL work per transaction**. → H3 |
| Replica on the same 2 vCPUs | no gain, −10% write tps | Do not count on a replica for capacity without its own hardware. |
| Next step 1 | "batch increments in the aggregator" | Implemented in `worker.py` + `APPLY_BATCH`. → H3 |

## 3. Method
One change per experiment, identical k6 script. For each run record RED (rate, errors, duration) and USE (utilisation, saturation, errors) per component.

| Signal | How |
|---|---|
| rps, p50/p95/p99, error % per kind | k6 summary (`kind:read`, `kind:write`) |
| Cache hit ratio | `/metrics`: `cache_requests_total{result}` (hit / stale_refresh / miss) |
| Degraded mode | `degraded_total{reason}` |
| Pod CPU, replica count over time | `kubectl top pods`, `kubectl get hpa -w` (note timestamps of scale-up) |
| DB saturation | `pg_stat_activity` wait events, `SHOW POOLS` on PgBouncer (`cl_waiting`, `maxwait`) |
| Queue | consumer lag (`kafka-consumer-groups.sh`), `worker_batch_events`, `worker_batch_distinct_items`, `worker_flush_seconds` |
| Freshness | `loadtest/freshness_probe.py` while k6 runs |
| Correctness | `sql/verify_counters.sql` = 0 after lag = 0 |

Staleness budget (design): cache ≤ 1.0 s + 0.3 s jitter, aggregator window 0.2 s, Kafka + commit ≈ 0.05 s → **≈ 1.55 s worst case < 2 s**. Verify with the probe; report p50/p95/max.

## 4. Experiments

| # | Configuration | Peak sustained rps | p95 read (ms) | p95 write (ms) | Error % | API pods (max) | Notes |
|---|---|---|---|---|---|---|---|
| E0 | Baseline: 1 API pod, `CACHE_ENABLED=false`, `ASYNC_WRITES=false` | ___ | ___ | ___ | ___ | 1 | DB wait events: ___ |
| E1 | + cache | ___ | ___ | ___ | ___ | 1 | hit ratio ___% |
| E2 | + Kafka + aggregator | ___ | ___ | ___ | ___ | 1 | lag peak ___, events/batch ___, distinct items/batch ___ |
| E3 | + HPA (2–10 pods) | ___ | ___ | ___ | ___ | ___ | time to first scale-up ___ s |
| E3b | E3 without PgBouncer (`DATABASE_URL` → `postgres:5432`) | ___ | ___ | ___ | ___ | ___ | repeats SIS #3 gain 3 inside k8s |
| F1 | Kill Redis for 60 s | ___ | ___ | ___ | ___ | ___ | |
| F2 | Kill Kafka for 60 s | ___ | ___ | ___ | ___ | ___ | breaker opened after ___ s |
| F3 | Kill aggregator for 60 s, restore | ___ | ___ | ___ | ___ | ___ | lag drain time ___ s; verify = ___ |
| F4 | Kill Postgres for 30 s | ___ | ___ | ___ | ___ | ___ | stale served: ___ |

Repeat each of E0–E3 at least twice and report the spread (SIS #3 saw 2–7% between repeats; do not claim differences inside your noise).

## 5. Hypotheses and how to judge them
- **H1: E0 is limited by Postgres, not by the API.** Expect app CPU low, DB active backends and PgBouncer `cl_waiting` high, latency growing with arrival rate. Evidence: ___
- **H2: Hot items dominate write latency.** Under the skew a few counter rows take most updates (row-lock queues in SIS #3). Evidence: share of waits on `transactionid` in E0 vs E2: ___
- **H3: Batching removes most of the commit and row-lock work.** The aggregator turns N events into ~1 commit per batch and 1 UPDATE per distinct item. Expect `events/batch ≫ distinct items/batch` when the skew is strong. Compute coalescing ratio = events ÷ distinct items = ___; commits/s before vs after = ___; WAL-write share of waits before vs after = ___. If the ratio is ≈ 1 your skew is too weak to benefit; say so.
- **H4: After the cache, the API CPU becomes the limit** (one asyncio event loop per pod), and the HPA lifts it until the next shared resource saturates. Evidence: pod CPU at limit before E3, rps scaling with pod count ___; the first minute of a spike runs on too few pods (metrics delay + stabilisation + startup).
- **H5: After scaling out, the next ceiling is a single-node dependency**: Postgres CPU/WAL, the single Kafka broker, single Redis, or the load generator itself. Name which one in your run: ___ (evidence ___).

## 6. Capacity against the SIS #1 target
Measured: ___ reads/s and ___ writes/s at p95 within threshold. Target: 50k reads/s and 20k writes/s. Gap: ___×. State plainly that the single-node numbers are an extrapolation basis, not a production capacity. What closes the gap (not measured here): Postgres on dedicated hardware, read replicas with their own CPU (SIS #3 gain 4), sharding on `item_id` (hash partitioning is already the cut line), more Kafka brokers/partitions and aggregator pods, Redis cluster.

## 7. Resilience results
For each fault in F1–F4: what the client saw (status codes, latency), what the metrics showed, how long recovery took, any data loss/duplication (`verify_counters.sql`). Expected behaviour by design: Redis down → no errors; Kafka down → writes 503 with `Retry-After`, reads fine; aggregator down → writes still accepted, counters lag then catch up exactly; Postgres down → cached values served with `X-Stale`, misses fail fast.

## 8. Known limitations and next steps
- Likes are eventually consistent: a user's own like is not visible for up to ~1.5 s. For read-your-writes, return the user's like state from Redis/primary (SIS #3 recommendation); not implemented.
- Item existence is checked only by range (`MAX_ITEM_ID`).
- Kafka, Redis, Postgres are single replicas without persistence in this lab. Production needs replication (RF 3, Redis replicas, Postgres standby).
- Aggregator scaling is by static replicas; autoscale on consumer lag (KEDA) is the better signal than CPU.
- If Kafka is down, writes fail (503). A bounded synchronous fallback to the DB is possible but could overload it during the outage.

## 9. Conclusion
___ (3–4 sentences: peak throughput before/after, which component limits now, whether the 2 s freshness and zero-mismatch checks held, and the next change you would make.)
