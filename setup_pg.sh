#!/usr/bin/env bash
# Creates and starts the primary PostgreSQL 16 instance used for all benchmarks.
set -euo pipefail
PGBIN=/usr/lib/postgresql/16/bin
ROOT=/var/lib/sis3
as_pg() { runuser -u postgres -- "$@"; }

mkdir -p $ROOT/sock $ROOT/bouncer
chown -R postgres:postgres $ROOT

if [ ! -f $ROOT/primary/PG_VERSION ]; then
  as_pg $PGBIN/initdb -D $ROOT/primary -U postgres --auth=trust -E UTF8 --locale=C.UTF-8 >/dev/null
  cat >> $ROOT/primary/postgresql.conf <<EOF

# ---- SIS3 benchmark configuration (identical for every experiment) ----
listen_addresses = '127.0.0.1'
port = 5432
unix_socket_directories = '$ROOT/sock'
max_connections = 300
shared_buffers = 1GB
effective_cache_size = 5GB
work_mem = 16MB
maintenance_work_mem = 256MB
wal_level = replica
max_wal_senders = 5
hot_standby = on
wal_compression = on
checkpoint_timeout = 15min
max_wal_size = 4GB
random_page_cost = 1.1
effective_io_concurrency = 200
track_io_timing = on
jit = off
timezone = 'UTC'
log_timezone = 'UTC'
EOF
fi

as_pg $PGBIN/pg_ctl -D $ROOT/primary -l $ROOT/primary.log -w start
psql -X -h 127.0.0.1 -p 5432 -U postgres postgres -c "select version()"
