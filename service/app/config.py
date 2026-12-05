import os


def _b(name, default):
    return os.getenv(name, default).lower() in ("1", "true", "yes")


class Settings:
    # App talks to PgBouncer (transaction mode, pool 16) exactly like SIS #3 step 3b.
    database_url = os.getenv("DATABASE_URL", "postgresql://app:app@localhost:6432/app")
    redis_url = os.getenv("REDIS_URL", "redis://localhost:6379/0")
    kafka_bootstrap = os.getenv("KAFKA_BOOTSTRAP", "localhost:9092")
    events_topic = os.getenv("EVENTS_TOPIC", "counter-events")
    dlq_topic = os.getenv("DLQ_TOPIC", "counter-events.dlq")

    # ---- feature flags: each SIS #4 mechanism can be switched off to measure its contribution ----
    cache_enabled = _b("CACHE_ENABLED", "true")
    async_writes = _b("ASYNC_WRITES", "true")   # false = synchronous single-statement writes (SIS #3 style)

    # Freshness budget (requirement: counter accurate within 2 s):
    #   cache TTL 1.0 s + jitter <= 0.3 s + worker batch window 0.2 s + Kafka/commit ~0.05 s  ~= 1.55 s
    cache_ttl_ms = int(os.getenv("CACHE_TTL_MS", "1000"))
    cache_jitter_ms = int(os.getenv("CACHE_JITTER_MS", "300"))
    stale_ttl_s = int(os.getenv("STALE_TTL_S", "300"))   # how long a value is kept for degraded mode
    max_item_id = int(os.getenv("MAX_ITEM_ID", "100000"))

    db_pool_min = int(os.getenv("DB_POOL_MIN", "2"))
    db_pool_max = int(os.getenv("DB_POOL_MAX", "10"))   # per pod; pods x this must stay under PgBouncer max_client_conn
    db_timeout = float(os.getenv("DB_TIMEOUT", "0.5"))
    kafka_timeout = float(os.getenv("KAFKA_TIMEOUT", "1.0"))

    # worker (aggregator)
    batch_window_ms = int(os.getenv("BATCH_WINDOW_MS", "200"))
    batch_max = int(os.getenv("BATCH_MAX", "2000"))


settings = Settings()
