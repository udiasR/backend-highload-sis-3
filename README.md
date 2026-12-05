# SIS 3 - Database tuning for the Like and View Counter


Moving from a naive schema to a composite primary key plus pre-aggregated counters took the like/view workload from 7 tps at p99 4.27 s to about 16,000 tps at p99 5.8 ms on the same 2-core PostgreSQL 16 server. PgBouncer then cut the 200-client p99 from 823 ms to 27 ms; partitioning and a read replica gave no throughput gain on this single machine, and the report says why.

## System design (from SIS #1)
<img width="997" height="427" alt="image" src="https://github.com/user-attachments/assets/e4a9c2ae-86f1-4a0e-a51e-aaa4c1deddf0" />

<hr>

## Setup and method

Every number comes from one sandbox: PostgreSQL 16.15 on 2 vCPU and 7 GB RAM, with pgbench running on the same machine over localhost TCP. The load generator competes with the database for CPU, so absolute figures are conservative; the claim is the ratio between steps.

- **Data:** 500,000 items, 3.40 M like rows, 2.4 M view events (scaled down from 50 M posts to fit the sandbox). Requests pick items with a Zipf(1.1) skew, so a few items are very hot.
- **Mix:** 70% GET counts, 3% like, 1% unlike, 26% view, matching the read to write ratio in the capacity notes (50k reads, 2k likes and 18k views per second).
- **Load:** closed loop, 16 clients unless stated. Latency at saturation therefore includes queueing, which is the same for every step at equal client count.
- **Measurement:** pgbench per-transaction logs; the first 10 s of each run are dropped; p50, p95 and p99 come from every remaining transaction. The window is 120 s for the baseline (849 transactions) and 60 s for every other run.
- **Configuration:** identical postgresql.conf for all runs (shared\_buffers 1 GB, synchronous\_commit on, JIT off). Only the schema, pooler and replica change between steps.

The baseline is deliberately naive: surrogate primary keys only, no index on (item\_id, user\_id), no uniqueness rule, and counts computed with count(\*) on every read.

## Before and after

At 16 clients the tuned schema serves about 2,250 times more requests per second (7.1 to 15,981 tps), and p99 falls 732 times, from 4,269 ms to 5.8 ms. All latencies are in milliseconds.

| Operation (share of mix) | Baseline p95 | Baseline p99 | Tuned p95 | Tuned p99 |
| --- | --- | --- | --- | --- |
| GET counts (70%) | 3,859 | 4,271 | 0.95 | 1.49 |
| PUT like (3%) | 4,639 | 5,168 | 5.13 | 9.60 |
| DELETE like (1%) | 2,646 | 2,696 | 1.21 | 1.84 |
| POST view (26%) | 1,847 | 2,042 | 4.96 | 9.51 |
| All operations | 3,816 | 4,269 | 2.96 | 5.83 |

Baseline like and unlike p99 rest on 22 and 11 transactions, so read those two cells as indicative. Tuned means step 2 below (indexes, counters and partitioning, no pooler, no replica).

Each tuning step, in order. Figures in brackets are an independent repeat run, which shows the run-to-run spread.

| Step | Clients | Throughput (tps) | p95 (ms) | p99 (ms) |
| --- | --- | --- | --- | --- |
| Baseline | 16 | 7.1 | 3,816 | 4,269 |
| 1. Composite primary key + pre-aggregated counters | 16 | 15,639 (16,736) | 3.02 (2.82) | 5.79 (5.47) |
| 2. Add hash and range partitioning | 16 | 15,981 (15,685) | 2.96 (3.02) | 5.83 (5.60) |
| 3a. Step 2 schema, direct connections | 200 | 7,896 (8,489) | 11.7 (13.6) | 823 (748) |
| 3b. Step 2 schema, through PgBouncer, pool of 16 | 200 | 12,893 (13,076) | 20.9 (22.1) | 26.5 (28.7) |
| 3c. New connection per request, direct | 32 | 364 | 80.8 | 97.1 |
| 3d. New connection per request, through PgBouncer | 32 | 4,099 | 9.6 | 13.2 |
| 4a. Readers on the primary, 8 clients | 8 | 19,736 | 0.80 | 1.23 |
| 4b. Readers on the replica, 8 clients | 8 | 19,289 | 0.88 | 1.44 |
| 4a. Writers while readers use the primary, 8 clients | 8 | 3,057 | 4.83 | 7.26 |
| 4b. Writers while readers use the replica, 8 clients | 8 | 2,742 | 5.46 | 8.07 |

Rows 3c and 3d report transaction latency only. The full request cycle including connect and disconnect averaged 87.6 ms direct and 7.9 ms through PgBouncer.

## Gain 1: schema, indexes and counters (about 2,200 times throughput)

The baseline answers every request by scanning a whole table, so one request costs 127 to 226 ms of CPU. EXPLAIN (ANALYZE, BUFFERS) on the same hot item shows why, and what replaced it.

| Request | Baseline plan | Time | Buffers | Tuned plan | Time | Buffers |
| --- | --- | --- | --- | --- | --- | --- |
| GET counts | 2 parallel seq scans (likes, views) | 225.8 ms | 45,981 | Index scan on item\_counters\_pkey | 0.051 ms | 4 |
| PUT like | Seq scan of likes for NOT EXISTS | 160.5 ms | 28,353 | Upsert on likes\_pkey, counter by key | 0.365 ms | 74 |
| DELETE like | Seq scan of likes | 197.3 ms | 28,342 | Index scan on likes\_p0\_pkey, counter by key | 0.140 ms | 26 |
| POST view | Seq scan of views with 24 h filter | 127.1 ms | 17,667 | Insert on view\_dedup key, counter by key | 0.324 ms | 53 |

Buffers are 8 KB pages read; the GET baseline touches about 360 MB per request. Why each change helps:

1. **Primary key on (item\_id, user\_id).** The baseline filters on columns with no index, so PostgreSQL discarded 3.4 M rows to find one. A B-tree lookup reads 4 to 6 pages, and its cost grows by one level when the table grows 100 times, where a scan grows 100 times.
2. **Pre-aggregated counters.** GET becomes a single key lookup instead of two aggregations. The work moves from reads (70% of traffic) to writes (30%), which is the right trade for a read-heavy counter.
3. **One statement per write.** The like, unlike and view paths are each a single CTE that changes the state row and bumps the counter together, so they commit atomically. The baseline needed an UPDATE and a NOT EXISTS insert, two scans per like.
4. **HOT updates.** The counter columns are not indexed and the table has fillfactor 70, so 99.7% to 100% of counter updates were heap-only tuples (1,753,498 of 1,758,689 on the partitioned run). That avoids index maintenance and keeps vacuum cheap.
5. **View de-duplication by key.** The timestamp-range scan became a unique insert on (item\_id, user\_id, window\_day). The window is a UTC calendar day, a fixed 24 h window rather than a rolling one, which is how the requirement's "1 window" was read.
6. **Index rejected.** An index on (user\_id, item\_id) for "my likes" is not in this workload, and it would make every like write a second index entry.

The cost is write work: the tuned runs wrote about 163 MB of WAL in 70 s at 15.6k tps, while the likes table with its key grew by 11 MB (294 to 305 MB) and the counters add 47 MB. That extra work is why like and view p99 (about 9.5 ms) sit above GET p99 (1.5 ms). The baseline also ran entirely from memory (every buffer a hit), so on a cold cache its scans would be slower still.

## Gain 2: partitioning (no throughput gain; 34 times faster expiry)

Partitioning did not change request latency or throughput on this data size. Its measured benefit is that expiring a day of old de-duplication rows becomes a metadata operation.

**What was partitioned.** The likes table is hash-partitioned on item\_id into 16 partitions. The view\_dedup table is range-partitioned by window day, one partition per day. The counters table is not partitioned: it is point lookups only, fits in cache at 47 MB, and splitting it would only add planning cost.

**Why no throughput gain.** Step 2 ran at 15,981 tps against 15,639 for step 1, but the independent repeats were 15,685 against 16,736. The spread between repeats (up to 7%) is larger than the difference between steps, and p99 was 5.8 ms in both. At 3.4 M rows the primary-key index is only a few levels deep and fits in memory, so there is nothing for pruning to save. Pruning does work: the unlike plan touched one partition, likes\_p0, and planning time stayed at 0.09 to 0.19 ms against 0.08 to 0.12 ms unpartitioned.

**Where it pays: retention.** One day of de-duplication rows (800,000) was expired both ways.

| Expiring 800k rows | Time | WAL written | Space afterwards |
| --- | --- | --- | --- |
| DELETE on the unpartitioned table | 528 ms, plus 211 ms VACUUM | 43 MB | 170 MB stays allocated to the table |
| DROP the expired partition | 15.6 ms | 13 kB | 71 MB returned to the system |

That is 34 times faster (47 times with the vacuum) and over 3,000 times less WAL. A rolling delete would also compete with the live write path for I/O and leave bloat; dropping a partition does neither. Hash partitioning also gives autovacuum 16 small tables instead of one large one, and it is the natural cut line for sharding.

One open point: at 200 direct connections the wait samples showed lock-manager waits. They were dominated by row-lock queues, so I did not attribute them to the 16 partitions, but I also did not rule that out.

## Gain 3: connection pooling (p99 26 to 31 times lower at 200 clients, 11 times more requests per second without a client pool)

PgBouncer in transaction mode cut the 200-client p99 from 748 ms to 29 ms and raised throughput by 54%. It also raises the median, by design.

**200 persistent clients.** The table uses the repeat runs, because those were sampled every 0.2 s for 25 s to see what active backends were waiting on. Samples are shares of active-backend observations, not counts of requests.

| Repeat run, step 2 schema | Direct, 200 backends | PgBouncer, 16 backends |
| --- | --- | --- |
| Throughput (tps) | 8,489 | 13,076 |
| p50 (ms) | 2.28 | 14.3 |
| p99 (ms) | 748 | 28.7 |
| p99 of like (ms) | 1,734 | 32.7 |
| p99 of view (ms) | 1,629 | 32.1 |
| Slowest request (ms) | 6,031 | 71 |
| Samples waiting on a row lock (transactionid) | 53% | 15% |
| Samples waiting on the lock manager | 38% | not seen |
| Samples waiting on WAL write | 4% | 66% |

Why direct connections go wrong. With the Zipf skew, a few counter rows receive a large share of the writes. With 200 backends on 2 cores, writers queue on those row locks behind a holder that is itself waiting for CPU. GET p99 stayed under 10 ms because reads take no row locks, while write p99 reached 1.6 to 1.7 s; that gap points to lock queues rather than general CPU starvation.

Why the pool fixes it. At most 16 transactions are in flight, so waiting happens in the pooler, where it is free, and lock holders get scheduled promptly. Under the pool, the dominant wait is WAL write, which is normal commit work. Throughput rose from 8,489 to 13,076 tps and the slowest request fell from 6.0 s to 71 ms.

The price is the median: 2.3 ms rises to 14.3 ms because 200 closed-loop clients now share 16 connections (200 clients at 13,076 tps is 15.3 ms each on average). This is a bounded, predictable wait traded for lock convoys.

**New connection for every request.** A stateless Counter Service that does not keep a client-side pool pays connection cost on every call. With 32 clients reconnecting per transaction, throughput went from 364 to 4,099 tps (11.3 times), the full request cycle from 87.6 ms to 7.9 ms, and transaction p99 from 97.1 ms to 13.2 ms. pgbench's connect call alone fell from 5.4 ms to 0.45 ms. The rest of the gap is consistent with backend start-up and teardown (a fork, cold catalog and plan caches) that PgBouncer's 16 warm server connections avoid; I did not isolate that part.

**Configuration.** pool\_mode transaction, default\_pool\_size 16, min\_pool\_size 16, max\_client\_conn 1000. The pool size is a starting point at 8 times the vCPU count and was not swept. Transaction mode forbids session state such as SET, advisory locks and LISTEN; these single-statement requests use none.

## Gain 4: read replica (no gain on one machine; staleness 32 ms at most)

On this 2-core machine the replica added no throughput and cost about 10% of write throughput. Its staleness is far inside the 2 s requirement, so the design still holds; the capacity benefit needs separate hardware.

**Setup.** An asynchronous streaming replica (hot standby, port 5433) was built with pg\_basebackup. Writers always used the primary. In the control run, 8 reader and 8 writer clients all used the primary; in the test run the 8 readers used the replica. Both ran concurrently for 70 s.

| 8 clients each | Control: all on primary | Readers on replica | Change |
| --- | --- | --- | --- |
| Reader throughput (tps) | 19,736 | 19,289 | -2.3% |
| Reader p95 / p99 (ms) | 0.80 / 1.23 | 0.88 / 1.44 | slightly worse |
| Writer throughput (tps) | 3,057 | 2,742 | -10.3% |
| Writer p95 / p99 (ms) | 4.83 / 7.26 | 5.46 / 8.07 | slightly worse |

**Why there is no gain.** The primary, the replica, the WAL sender, WAL replay and pgbench all share the same 2 vCPUs. A replica moves reads to another process but adds WAL shipping and replay on the same cores, so total work goes up, not capacity. A replica adds capacity only on its own hardware, which this sandbox cannot show. I did not isolate which part of the write slowdown is the WAL sender and which is replay.

**Staleness.** A probe wrote on the primary and polled the replica until the write appeared, 314 times during the loaded run.

| Replication delay | p50 | p95 | p99 | Max |
| --- | --- | --- | --- | --- |
| Commit on primary to visible on replica (ms) | 2.5 | 6.9 | 8.8 | 32 |

The requirement is a counter accurate within 2 s, so the margin is about 60 times at the worst sample. pg\_stat\_replication replay lag stayed at or under 10 ms in its one-second samples. After the run the replica's counter totals matched the primary exactly: 3,185,613 likes and 3,485,915 views.

**What it means for the design.** GET counts can be served from replicas under the eventual-consistency requirement. A user's own like state right after a write should be read from the primary or Redis for read-your-writes, and replay lag should be monitored so that reads fall back to the primary if it passes 2 s.

## Correctness checks

The speed-up does not cost accuracy: after every tuned run the counters matched the rows behind them, and the new key stops duplicate likes that the baseline allows.

| Check | Result |
| --- | --- |
| Like counter against actual true like rows, 500,000 items, after all tuned runs | 0 mismatches |
| Views counter growth against de-dup rows added, step 1 run | +278,978 against +278,978 |
| Views counter growth against de-dup rows added, runs 2, 3a and 3c on the step 2 schema | +434,469 against +434,469 |
| Duplicate (item, user) pairs in the tuned likes table at the end | 0 |
| Replica counter totals against primary after the replica run | identical |
| 16 clients liking the same item as the same user at once, 3 trials | Baseline stored 16 rows for that one like in every trial; tuned stored 1 row and its counter equalled the true like count |

The baseline benchmark itself created no duplicates (0 before, 0 after its 849 transactions), because a duplicate needs simultaneous identical requests. The race was therefore tested directly, and it shows that the baseline's check-then-insert is not safe under concurrency. In the tuned schema the primary key makes the like idempotent regardless of timing.

## Limits and next steps

The large ratios are solid; the absolute numbers belong to a 2-core sandbox and should not be read as production capacity.

**Limits of this evidence**

- The load generator shares the 2 vCPUs with the database, and the data is 500k items against the design's 50M posts. Partitioning and replicas matter more at the larger scale; only the retention benefit was shown here.
- Runs are closed loop at saturation, so latency includes queueing. There is no fixed-rate test; the baseline could not sustain even 10 requests per second.
- Baseline like and unlike percentiles rest on 22 and 11 transactions. Repeat runs of the tuned steps differ by 2% to 7% in throughput.
- Pool size (16) and partition count (16) were not swept. The explanation for the 200-client tail rests on wait-event samples, not on an isolated experiment.
- The first PgBouncer runs failed to log in because of a missing auth\_file; they were re-run after the fix, and only the re-runs are reported.

**Against the capacity target.** The step 2 server sustained about 4,800 writes per second (like, unlike and view) alongside about 11,200 GET per second while sharing CPU with the load generator. The target is 20k writes and 50k reads per second, so a single node of this size is several times short; that is an extrapolation, not a measurement. The sketch's Redis shards and aggregator cut database writes by the batching factor, which is the main lever.

**Next steps, not yet measured**

1. Hot counter rows. Row-lock waits dominate the unpooled run under the Zipf skew. Stripe each counter over several rows (sum on read) or batch increments in the aggregator, then re-measure p99 for like and view.
2. A fixed-rate test at the target rates, with the load generator on a separate machine.
3. A replica on its own hardware, to measure the read capacity it adds.
4. A pool-size sweep (8, 16, 32) to find the knee for the real core count.

## Reproduce

Everything is in the delivered bundle, sis3\_tuning\_bundle.zip. It needs PostgreSQL 16 with pgbench, PgBouncer, Python 3 with numpy and psycopg, and a Linux host. Raw per-transaction logs (312 MB) are left out; analyze.py rebuilds the percentiles from a fresh run.

| File | Purpose |
| --- | --- |
| setup\_pg.sh | Initialises and starts PostgreSQL 16 with the benchmark configuration |
| sql/01\_load\_base.sql | Baseline schema and data: 500k items, 3.4 M likes, 2.4 M views |
| sql/02\_tuned\_t1.sql | Step 1: composite key, counters, de-dup table |
| sql/03\_tuned\_t2.sql | Step 2: hash and range partitioning |
| sql/explain\_base.sql, sql/explain\_tuned.sql | EXPLAIN (ANALYZE, BUFFERS) for the four requests |
| bench/ | pgbench script for each request, baseline and tuned, and the concurrent-like race test |
| run\_phase\_a.sh, run\_pool\_retry.sh | Baseline, indexes, partitioning, pooling runs |
| run\_phase\_b.sh, lagprobe.py | Replica build, replica runs, staleness probe |
| run\_extra.sh, sql/retention\_test.sql | Repeat runs, wait-event sampling, retention test, race test |
| analyze.py | Throughput and p50, p95, p99 from the pgbench logs |
| results/ | summary.json, query plans, pgbench output and sample files for every run |
| conf/ | The postgresql.conf and pgbouncer.ini used |

Run order: setup\_pg.sh; the three SQL load files; run\_phase\_a.sh (its two PgBouncer runs need the auth\_file fix, then run\_pool\_retry.sh); run\_phase\_b.sh; run\_extra.sh; analyze.py.



# SIS 4 - Scale-out and resilience for the Like and View Counter

The SIS 3 database is now behind a stateless Counter Service that scales horizontally on Kubernetes. Reads are served from a Redis cache with a 1 s freshness bound, writes go through Kafka and are applied in batches by an aggregator, and every dependency can fail without taking the service down. Measured result: ___ rps at p95 ___ ms with ___ pods (baseline: ___ rps at p95 ___ ms on one pod).

## System design

```
client -> api pods (2-10, HPA) -- GET counts --> Redis (cache, 1 s) -- miss --> PgBouncer (pool 16) --> PostgreSQL (SIS 3 step-2 schema)
               |                                                                                              ^
               +-- PUT/DELETE like, POST view --> Kafka (key = item_id, 6 partitions) --> aggregator pods (3) --+
                                                                                          one batched SQL statement
```

The API is stateless, so scaling out means adding pods. The database schema is the tuned design from SIS 3 (composite keys, pre-aggregated counters, 16 hash partitions for likes, daily partitions for view de-duplication), reached through PgBouncer in transaction mode with a pool of 16, the setting that cut the 200-client p99 from 823 ms to 27 ms.

## What was added

| Requirement | Implementation | Why |
| --- | --- | --- |
| Caching | Redis cache-aside on `GET counts`. A value is fresh for 1.0 s plus up to 0.3 s jitter. One DB read per hot item per pod at a time. | Reads are 70% of traffic. The 1 s bound keeps the counter accurate within 2 s. |
| Asynchronous processing | Likes, unlikes and views return `202` once Kafka acknowledges. Events are keyed by `item_id`. The aggregator collapses a batch (200 ms window, up to 2,000 events) into one SQL statement with one counter UPDATE per item. | SIS 3 showed that hot counter rows and WAL writes limit throughput. Batching cuts commits and row-lock queues. |
| Resilience | Timeouts, retry with jittered backoff on reads, circuit breakers for Postgres and Kafka, `503` with `Retry-After` instead of hanging, stale values served when Postgres is down, idempotent consumer, dead-letter topic for events that keep failing. | Each failure has a defined behaviour, tested by fault injection. |
| Kubernetes | Deployments with probes and resource requests/limits, HPA on CPU 60% (2-10 pods), PodDisruptionBudget, graceful drain, PgBouncer, a CronJob that drops expired view partitions. | Autoscaling reacts to load, and rollouts and node drains do not cause downtime. |
| Load test | k6 open-model test with the SIS 3 mix (70% GET, 3% like, 1% unlike, 26% view) and skewed item popularity. A probe measures how long a write takes to become visible. | Same workload as SIS 3, so results are comparable. |

Correctness choices: likes are state-based (liking twice changes nothing), views de-duplicate on (item, user, day) with the day fixed when the event is created, and the consumer commits offsets only after the batch commits. A redelivered batch therefore changes nothing. Events for one item share a partition, so one worker owns each hot row.

## Setup and method

- Cluster: ___ (minikube or kind, ___ vCPU, ___ GB). Load generator: ___ (same machine or separate).
- Data: ___ items, counters starting at zero. Load: k6 `ramping-arrival-rate`, peak ___ rps, 6 minutes (1 min warm-up, 2 min ramp, 3 min plateau).
- One change per experiment. Each run records k6 latency percentiles, cache hit ratio, pod CPU, HPA replica count, consumer lag, PgBouncer and Postgres wait events, and the result of `sql/verify_counters.sql`.

## Before and after

| Step | Peak rps | p95 read (ms) | p95 write (ms) | Errors | API pods |
| --- | --- | --- | --- | --- | --- |
| E0 Baseline: one pod, no cache, synchronous writes | ___ | ___ | ___ | ___ | 1 |
| E1 + Redis cache (hit ratio ___%) | ___ | ___ | ___ | ___ | 1 |
| E2 + Kafka and aggregator | ___ | ___ | ___ | ___ | 1 |
| E3 + HPA | ___ | ___ | ___ | ___ | ___ |
| E3b E3 without PgBouncer | ___ | ___ | ___ | ___ | ___ |

## Bottleneck analysis

Where the limit moved at each step (fill from the measurements; the full method and hypotheses are in `docs/sis4-bottleneck-analysis.md`):

1. Baseline: ___ (expected: Postgres connections and hot-row locks, as in SIS 3).
2. After the cache: ___ (expected: API CPU of a single event loop).
3. After Kafka: ___ events per batch against ___ distinct items per batch, so ___ times fewer counter updates; WAL-write share of waits changed from ___ to ___.
4. After the HPA: throughput grew ___ times with ___ pods until ___ saturated.

## Resilience results

| Fault (60 s) | What clients saw | Recovery | Data check |
| --- | --- | --- | --- |
| Redis down | ___ | ___ | n/a |
| Kafka down | ___ | ___ | n/a |
| Aggregator down | ___ | lag drained in ___ s | `verify_counters.sql` = ___ |
| Postgres down | ___ | ___ | n/a |

## Freshness and correctness

- Write to visible, under load (50 trials): p50 ___ ms, p95 ___ ms, max ___ ms against the 2,000 ms requirement. Design budget is about 1,550 ms.
- Counter against row checks after all runs: ___ mismatches.

## Limits and next steps

- Likes are eventually consistent, so a user's own like can take up to about 1.5 s to show. Read-your-writes would need the user's like state from Redis or the primary.
- Postgres, Redis and Kafka are single replicas without persistence in this lab. Production needs replication.
- Capacity against the SIS 1 target (50k reads/s, 20k writes/s) is an extrapolation from a single machine, not a measurement.
- Next: autoscale the aggregator on consumer lag, test with a separate load generator, add a read replica on its own hardware.

## Reproduce

| File | Purpose |
| --- | --- |
| `service/app/` | API: cache, resilience, Kafka producer |
| `service/worker/worker.py` | Aggregator: batching, idempotent apply, dead-letter queue |
| `sql/10_service_schema.sql`, `sql/verify_counters.sql` | Schema from SIS 3 step 2 with partition maintenance, and the correctness checks |
| `k8s/` | Namespace and config, Postgres, PgBouncer, Redis, Kafka, schema Job and retention CronJob, API with HPA, aggregator |
| `deploy/pgbouncer.ini`, `deploy/userlist.txt` | PgBouncer configuration |
| `loadtest/k6.js`, `loadtest/freshness_probe.py` | Load test and write-to-visible probe |
| `docker-compose.yml` | Whole stack on one machine |
| `SIS4.md` | Step-by-step commands for deployment, load test and fault injection |
