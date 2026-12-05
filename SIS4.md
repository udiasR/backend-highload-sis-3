# SIS #4: Scale-out and resilience for the Like and View Counter

SIS #3 tuned the **database** (composite keys, counters, partitioning, PgBouncer, replica). SIS #4 wraps it in the
**Counter Service** from the SIS #1 design and makes it scale out and survive failures:
caching, Kafka-based asynchronous processing, resilience patterns, Kubernetes with an HPA, a load test and a bottleneck analysis.

```
 client ──► [api pods x2..10, HPA] ──GET──► Redis cache (1 s freshness) ──miss──► PgBouncer ──► PostgreSQL (SIS #3 'step 2' schema)
                  │                                                                   ▲
                  └──PUT/DELETE like, POST view──► Kafka (key = item_id, 6 partitions) ─► [aggregator pods x3] ─ batched SQL ┘
```

| Requirement | Where | Design decision, tied to SIS #3 |
|---|---|---|
| Caching | `service/app/main.py` `get_counts` | Cache-aside on `GET counts` (70% of traffic). **Freshness-bounded**: an entry is fresh for 1.0 s + up to 0.3 s jitter, because the requirement is "accurate within 2 s". Single-flight per item, Redis outage falls back to the DB, DB outage serves the stale value (`X-Stale: 1`). |
| Async processing (Kafka) | API producer + `service/worker/worker.py` | Writes return `202` after the broker acks. Events are keyed by `item_id`, so one worker owns each item. The aggregator applies a batch in **one SQL statement** with **one counter UPDATE per item**: this is the "batch increments in the aggregator" next step from the SIS #3 report, aimed at the hot-row lock queues and the WAL-write wait it measured. |
| Resilience | `service/app/resilience.py`, worker | Timeouts, retry with jittered backoff (reads only), circuit breakers (Postgres, Kafka), `503 + Retry-After` instead of hanging, idempotent consumer (at-least-once is safe), batch retry → per-event fallback → dead-letter topic. |
| Kubernetes + HPA | `k8s/` | API: probes, requests/limits, PDB, graceful drain, HPA 2–10 pods on CPU 60%. Aggregator: 3 pods (≤ 6 partitions). PgBouncer reused from SIS #3 (transaction mode, pool 16). CronJob runs the partition retention from SIS #3. |
| Load test | `loadtest/k6.js`, `loadtest/freshness_probe.py` | The SIS #3 mix (70/3/1/26) with skewed item popularity, open-model arrival rate. The probe measures write→visible delay under load, the way `lagprobe.py` did for the replica. |
| Bottleneck analysis | `docs/sis4-bottleneck-analysis.md` | Method, experiment matrix, hypotheses derived from your SIS #3 numbers. **Fill in with your own measurements.** |

API (`user_id` is a query parameter here; in production it would come from auth):
`GET /items/{id}/counts` · `PUT /items/{id}/like?user_id=` · `DELETE /items/{id}/like?user_id=` · `POST /items/{id}/view?user_id=` · `/healthz` `/readyz` `/metrics`.

Feature flags (ConfigMap `app-config`): `CACHE_ENABLED`, `ASYNC_WRITES`. Turning them off gives the baseline for each experiment.

## Run locally
```bash
docker compose up --build            # postgres, pgbouncer, redis, kafka, schema init, api :8000, worker
curl localhost:8000/items/1/counts
curl -XPUT  'localhost:8000/items/1/like?user_id=7'     # 202
sleep 2; curl localhost:8000/items/1/counts             # likes: 1
```

## Deploy to Kubernetes (minikube)
```bash
minikube start --cpus=4 --memory=7g
minikube addons enable metrics-server                    # the HPA needs it
eval $(minikube docker-env) && docker build -t counter-service:latest service/ && eval $(minikube docker-env -u)
#   kind: docker build -t counter-service:latest service/ && kind load docker-image counter-service:latest

kubectl apply -f k8s/00-namespace-config.yaml
kubectl -n sis4 create configmap pgbouncer-conf --from-file=deploy/pgbouncer.ini --from-file=deploy/userlist.txt
kubectl -n sis4 create configmap schema-sql --from-file=sql/10_service_schema.sql
kubectl apply -f k8s/10-infra.yaml
kubectl -n sis4 wait --for=condition=ready pod -l app=kafka --timeout=240s
kubectl apply -f k8s/15-schema-jobs.yaml
kubectl -n sis4 wait --for=condition=complete job/schema-init --timeout=300s
kubectl apply -f k8s/20-app.yaml
kubectl -n sis4 get pods,hpa
kubectl -n sis4 port-forward svc/api 8080:80
```

## Load test and observation
```bash
k6 run -e BASE_URL=http://localhost:8080 -e PEAK=1500 loadtest/k6.js
python3 loadtest/freshness_probe.py http://localhost:8080 50          # in parallel with k6
watch kubectl -n sis4 get hpa,pods ; kubectl -n sis4 top pods
# consumer lag
kubectl -n sis4 exec deploy/kafka -- /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group counter-aggregators
# PgBouncer saturation (cl_waiting, maxwait) and DB wait events (same idea as SIS #3's wait sampling)
kubectl -n sis4 exec deploy/postgres -- psql -U app -d app -c "SELECT wait_event_type, wait_event, count(*) FROM pg_stat_activity WHERE state='active' GROUP BY 1,2 ORDER BY 3 DESC"
# correctness after the aggregator has drained
kubectl -n sis4 exec -i deploy/postgres -- psql -U app -d app < sql/verify_counters.sql
```
`kubectl port-forward` can itself cap throughput; for the final run use a NodePort / `minikube service`, or run k6 inside the cluster (as in SIS #3, keep the load generator off the system under test if you can).

## Fault injection
```bash
kubectl -n sis4 scale deploy/redis --replicas=0        # expect: 0 errors, latency rises to DB level, degraded_total{reason="redis_down"} grows
kubectl -n sis4 scale deploy/kafka --replicas=0        # expect: writes 503 + Retry-After after the breaker opens; reads unaffected
kubectl -n sis4 scale deploy/worker --replicas=0       # expect: 202s continue, lag grows, counters catch up when restored, verify_counters = 0
kubectl -n sis4 scale deploy/postgres --replicas=0     # expect: cache hits served, stale values with X-Stale, misses 503 fast
```
Baselines for the report: edit `app-config` (`CACHE_ENABLED=false`, `ASYNC_WRITES=false`) then `kubectl -n sis4 rollout restart deploy/api`.

## What was tested here
SQL, API and worker logic were run against a real PostgreSQL 16 and Redis (idempotent replay, collapse of like/unlike, view dedup per day,
cache TTL and freshness, stale fallback, breaker, poison event → DLQ, partition expiry). **Kafka, PgBouncer and the Kubernetes manifests
were not executed in my environment** (manifests are YAML-validated only), so expect to fix small environment issues on the first `kubectl apply`.
