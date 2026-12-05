"""Counter Service (SIS #1 design): GET counts, PUT/DELETE like, POST view.
Stateless -> scales horizontally behind a k8s Service + HPA."""
import asyncio
import datetime as dt
import json
import random
import time
from contextlib import asynccontextmanager

import asyncpg
import redis.asyncio as aioredis
from aiokafka import AIOKafkaProducer
from fastapi import FastAPI, HTTPException, Query, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from .config import settings
from .resilience import CircuitBreaker, CircuitOpenError, retry, with_timeout
from .sql import APPLY_BATCH, GET_COUNTS

CACHE = Counter("cache_requests_total", "Counts cache lookups", ["result"])  # hit | stale_refresh | miss
LATENCY = Histogram("http_request_seconds", "Request latency", ["method", "route", "status"],
                    buckets=(.002, .005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5))
DEGRADED = Counter("degraded_total", "Degraded-mode events", ["reason"])
PUBLISHED = Counter("events_published_total", "Events sent to Kafka", ["type"])

db_breaker = CircuitBreaker("postgres", fail_threshold=5, reset_timeout=5)
kafka_breaker = CircuitBreaker("kafka", fail_threshold=5, reset_timeout=5)
_inflight: dict[int, asyncio.Future] = {}  # single-flight: one DB read per hot item per pod


async def _connect_producer(app: FastAPI):
    """Kafka may still be starting: keep trying in the background; writes return 503 meanwhile."""
    while app.state.producer is None:
        p = AIOKafkaProducer(bootstrap_servers=settings.kafka_bootstrap, acks="all",
                             enable_idempotence=True, linger_ms=5, request_timeout_ms=3000)
        try:
            await with_timeout(p.start(), 10)
            app.state.producer = p
        except Exception:
            try:
                await p.stop()
            except Exception:
                pass
            await asyncio.sleep(3)


@asynccontextmanager
async def lifespan(app: FastAPI):
    # statement_cache_size=0: required behind PgBouncer in transaction mode (no server-side prepared statements)
    app.state.db = await asyncpg.create_pool(
        settings.database_url, min_size=settings.db_pool_min, max_size=settings.db_pool_max,
        statement_cache_size=0)
    app.state.redis = aioredis.from_url(settings.redis_url, socket_timeout=0.2,
                                        socket_connect_timeout=0.2, decode_responses=True)
    app.state.producer = None
    task = asyncio.create_task(_connect_producer(app)) if settings.async_writes else None
    yield
    if task:
        task.cancel()
    if app.state.producer:
        await app.state.producer.stop()
    await app.state.redis.aclose()
    await app.state.db.close()


app = FastAPI(title="Counter Service (SIS #4)", lifespan=lifespan)


@app.middleware("http")
async def timing(request: Request, call_next):
    start, status = time.perf_counter(), 500
    try:
        resp = await call_next(request)
        status = resp.status_code
        return resp
    finally:
        route = request.scope.get("route")
        LATENCY.labels(request.method, route.path if route else request.url.path, status
                       ).observe(time.perf_counter() - start)


@app.get("/healthz")
async def healthz():
    return {"ok": True}


@app.get("/readyz")
async def readyz(request: Request):
    try:
        async with request.app.state.db.acquire(timeout=0.5) as c:
            await c.fetchval("SELECT 1")
    except Exception:
        raise HTTPException(503, "db not ready")
    return {"ready": True}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


def _check_item(item_id: int):
    if not 1 <= item_id <= settings.max_item_id:
        raise HTTPException(404, "unknown item")


# ------------------------------------------------------------------ read path
async def _db_counts(pool, item_id: int):
    async def q():
        async with pool.acquire() as c:
            return await c.fetchrow(GET_COUNTS, item_id)
    return await with_timeout(q(), settings.db_timeout)


async def _cache_get(r, key):
    try:
        raw = await r.get(key)
    except Exception:
        DEGRADED.labels("redis_down").inc()
        return None
    return json.loads(raw) if raw else None


@app.get("/items/{item_id}/counts")
async def get_counts(item_id: int, request: Request, response: Response):
    """Cache-aside with a freshness bound. Redis keeps each value for stale_ttl_s, but a value is only
    'fresh' for cache_ttl_ms (+jitter), which is what enforces the 2 s accuracy requirement.
    If Postgres is unavailable we serve the stale value and say so in X-Stale."""
    _check_item(item_id)
    r, key = request.app.state.redis, f"counts:{item_id}"
    cached = None
    if settings.cache_enabled:
        cached = await _cache_get(r, key)
        if cached and (time.time() - cached["ts"]) * 1000 < cached["ttl"]:
            CACHE.labels("hit").inc()
            return {"item_id": item_id, "likes": cached["l"], "views": cached["v"]}
        CACHE.labels("stale_refresh" if cached else "miss").inc()

    # single-flight: concurrent misses for one item share one DB read
    fut = _inflight.get(item_id)
    if fut is not None:
        row = await fut
    else:
        fut = asyncio.get_running_loop().create_future()
        _inflight[item_id] = fut
        try:
            row = await db_breaker.call(retry, _db_counts, request.app.state.db, item_id, attempts=2,
                                        retry_on=(asyncio.TimeoutError, asyncpg.PostgresConnectionError, asyncpg.InterfaceError))
            fut.set_result(row)
        except (CircuitOpenError, asyncio.TimeoutError, asyncpg.PostgresError, asyncpg.InterfaceError, OSError) as e:
            fut.set_exception(e)
            fut.exception()  # mark retrieved: avoids 'never retrieved' warnings when nobody else waits
            DEGRADED.labels("db_unavailable").inc()
            if cached:  # graceful degradation: stale beats an error for a like counter
                response.headers["X-Stale"] = "1"
                return {"item_id": item_id, "likes": cached["l"], "views": cached["v"]}
            raise HTTPException(503, "database unavailable", headers={"Retry-After": "2"})
        finally:
            _inflight.pop(item_id, None)
    if row is None:
        raise HTTPException(404, "unknown item")
    likes, views = row["likes"], row["views"]
    if settings.cache_enabled:
        ttl = settings.cache_ttl_ms + random.randint(0, settings.cache_jitter_ms)  # jitter: de-synchronise expiry
        try:
            await r.set(key, json.dumps({"l": likes, "v": views, "ts": time.time(), "ttl": ttl}),
                        ex=settings.stale_ttl_s)
        except Exception:
            DEGRADED.labels("redis_down").inc()
    return {"item_id": item_id, "likes": likes, "views": views}


# ------------------------------------------------------------------ write path
async def _publish(request: Request, etype: str, item_id: int, user_id: int):
    _check_item(item_id)
    day = dt.datetime.now(dt.timezone.utc).date().isoformat()  # fixed at event time -> redelivery-safe dedup
    if not settings.async_writes:
        return await _apply_sync(request, etype, item_id, user_id, day)
    producer = request.app.state.producer
    if producer is None:
        DEGRADED.labels("kafka_down").inc()
        raise HTTPException(503, "queue unavailable", headers={"Retry-After": "2"})
    msg = json.dumps({"t": etype, "i": item_id, "u": user_id, "d": day}).encode()
    try:  # key=item_id: all events of an item go to one partition -> ordered, one worker per hot row
        await kafka_breaker.call(with_timeout, producer.send_and_wait(
            settings.events_topic, msg, key=str(item_id).encode()), settings.kafka_timeout)
    except Exception:
        DEGRADED.labels("kafka_down").inc()
        raise HTTPException(503, "queue unavailable", headers={"Retry-After": "2"})
    PUBLISHED.labels(etype).inc()
    return Response(status_code=202)


async def _apply_sync(request, etype, item_id, user_id, day):
    """Baseline write path (ASYNC_WRITES=false): same SQL as the worker, one event per statement."""
    one = [item_id], [user_id]
    v = ([item_id], [user_id], [dt.date.fromisoformat(day)]) if etype == "view" else ([], [], [])
    l = one if etype == "like" else ([], [])
    u = one if etype == "unlike" else ([], [])
    try:
        async with request.app.state.db.acquire(timeout=1) as c:
            await with_timeout(c.execute(APPLY_BATCH, *v, *l, *u), 2)
    except (asyncio.TimeoutError, asyncpg.PostgresError, asyncpg.InterfaceError, OSError):
        raise HTTPException(503, "database unavailable", headers={"Retry-After": "2"})
    return Response(status_code=204)


@app.put("/items/{item_id}/like")
async def like(item_id: int, request: Request, user_id: int = Query(ge=1)):
    return await _publish(request, "like", item_id, user_id)


@app.delete("/items/{item_id}/like")
async def unlike(item_id: int, request: Request, user_id: int = Query(ge=1)):
    return await _publish(request, "unlike", item_id, user_id)


@app.post("/items/{item_id}/view")
async def view(item_id: int, request: Request, user_id: int = Query(ge=1)):
    return await _publish(request, "view", item_id, user_id)
