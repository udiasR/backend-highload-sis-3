"""Aggregator: consumes counter events, applies them in batches.
 * at-least-once: offsets are committed only after the batch commits; every operation is idempotent
   (likes are state-based, views dedup on (item,user,day)).
 * coalescing: N events on one hot item become one counter UPDATE (fixes SIS #3's hot-row lock queues).
 * failure handling: retry batch -> fall back to per-event -> dead-letter topic."""
import asyncio
import datetime as dt
import json
import logging
import random
import signal

import asyncpg
from aiokafka import AIOKafkaConsumer, AIOKafkaProducer
from prometheus_client import Counter, Histogram, start_http_server

from app.config import settings
from app.sql import APPLY_BATCH

log = logging.getLogger("worker")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

EVENTS = Counter("worker_events_total", "Events consumed", ["type"])
STMTS = Counter("worker_batches_total", "Batches applied", ["outcome"])
BATCH_SIZE = Histogram("worker_batch_events", "Events per batch", buckets=(1, 10, 50, 100, 250, 500, 1000, 2000))
ITEMS_PER_BATCH = Histogram("worker_batch_distinct_items", "Counter rows updated per batch",
                            buckets=(1, 10, 50, 100, 250, 500, 1000, 2000))
FLUSH = Histogram("worker_flush_seconds", "DB time per batch", buckets=(.002, .005, .01, .025, .05, .1, .25, .5, 1, 2))
DLQ_COUNT = Counter("worker_dlq_total", "Events sent to the dead-letter topic")


def build_args(events: list[dict]):
    """Collapse to the final state per (item,user) for likes, dedup views, sort by item_id (stable lock order)."""
    last_like: dict[tuple, str] = {}
    views: set[tuple] = set()
    for e in events:
        if e["t"] in ("like", "unlike"):
            last_like[(e["i"], e["u"])] = e["t"]  # later event wins; same partition => in order
        else:
            views.add((e["i"], e["u"], e["d"]))
    v = sorted(views)
    lk = sorted(k for k, t in last_like.items() if t == "like")
    ul = sorted(k for k, t in last_like.items() if t == "unlike")
    items = {x[0] for x in v} | {k[0] for k in lk} | {k[0] for k in ul}
    args = ([x[0] for x in v], [x[1] for x in v], [dt.date.fromisoformat(x[2]) for x in v],
            [k[0] for k in lk], [k[1] for k in lk], [k[0] for k in ul], [k[1] for k in ul])
    return args, len(items)


async def apply(pool, events):
    args, n_items = build_args(events)
    with FLUSH.time():
        async with pool.acquire() as c:
            async with c.transaction():
                await c.execute(APPLY_BATCH, *args)
    ITEMS_PER_BATCH.observe(n_items)


def parse(raw: bytes):
    e = json.loads(raw)
    assert e["t"] in ("like", "unlike", "view") and int(e["i"]) > 0 and int(e["u"]) > 0
    e["i"], e["u"] = int(e["i"]), int(e["u"])
    dt.date.fromisoformat(e["d"])
    return e


async def process(pool, dlq, msgs):
    events, bad = [], []
    for m in msgs:
        try:
            e = parse(m.value)
            events.append(e)
            EVENTS.labels(e["t"]).inc()
        except Exception:
            bad.append(m)  # malformed -> DLQ immediately
    for attempt in range(1, 4):
        try:
            if events:
                await apply(pool, events)
            STMTS.labels("ok").inc()
            events = []
            break
        except Exception as ex:
            STMTS.labels("retry").inc()
            log.warning("batch of %d failed (attempt %d): %s", len(events), attempt, ex)
            await asyncio.sleep(random.uniform(0, 0.1 * 2 ** attempt))
    if events:  # still failing: isolate the poison event(s) one by one
        for e in events:
            try:
                await apply(pool, [e])
            except Exception as ex:
                log.error("event to DLQ: %s (%s)", e, ex)
                bad.append(e)
    for b in bad:
        payload = b.value if hasattr(b, "value") else json.dumps(b).encode()
        await dlq.send_and_wait(settings.dlq_topic, payload)
        DLQ_COUNT.inc()


async def main():
    start_http_server(9100)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for s in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(s, stop.set)

    pool = await asyncpg.create_pool(settings.database_url, min_size=1, max_size=4, statement_cache_size=0)
    consumer = AIOKafkaConsumer(settings.events_topic, bootstrap_servers=settings.kafka_bootstrap,
                                group_id="counter-aggregators", enable_auto_commit=False,
                                auto_offset_reset="earliest")
    dlq = AIOKafkaProducer(bootstrap_servers=settings.kafka_bootstrap, acks="all")
    while True:  # Kafka may not be up yet
        try:
            await consumer.start()
            await dlq.start()
            break
        except Exception as ex:
            log.warning("waiting for kafka: %s", ex)
            await asyncio.sleep(3)
    log.info("aggregator started")
    window = settings.batch_window_ms / 1000
    try:
        while not stop.is_set():
            msgs, deadline = [], loop.time() + window
            while len(msgs) < settings.batch_max and (left := deadline - loop.time()) > 0:
                got = await consumer.getmany(timeout_ms=max(1, int(left * 1000)),
                                             max_records=settings.batch_max - len(msgs))
                for batch in got.values():
                    msgs.extend(batch)
            if msgs:
                BATCH_SIZE.observe(len(msgs))
                await process(pool, dlq, msgs)
                await consumer.commit()
    finally:
        await consumer.stop()
        await dlq.stop()
        await pool.close()


if __name__ == "__main__":
    asyncio.run(main())
