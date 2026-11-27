#!/usr/bin/env bash
# Phase B: streaming read replica. Writers always hit the primary; readers hit the primary (control) or the replica.
set -uo pipefail
cd /home/claude/sis3
RES=$PWD/results
ITEMS=500000; USERS=2000000
PGBIN=/usr/lib/postgresql/16/bin; ROOT=/var/lib/sis3
PSQL="psql -X -q -h 127.0.0.1 -p 5432 -U postgres postgres"
RSQL="psql -X -q -h 127.0.0.1 -p 5433 -U postgres postgres"

# ---- build the replica from a base backup of the primary ----
$PSQL -c "create table if not exists t2.lag_probe(id int primary key, v bigint not null)" \
      -c "insert into t2.lag_probe values (1, 0) on conflict do nothing"
$PSQL -c "CHECKPOINT"
if [ ! -f $ROOT/replica/PG_VERSION ]; then
  runuser -u postgres -- $PGBIN/pg_basebackup -D $ROOT/replica -h 127.0.0.1 -p 5432 -U postgres -X stream -R -c fast
  runuser -u postgres -- bash -c "echo 'port = 5433' >> $ROOT/replica/postgresql.conf"
fi
runuser -u postgres -- $PGBIN/pg_ctl -D $ROOT/replica -l $ROOT/replica.log -w start
sleep 3
$RSQL -Atc "select 'replica_in_recovery', pg_is_in_recovery()"

pgb() { # outdir clients port pgbench-script-args...
  local out=$1 c=$2 port=$3; shift 3
  rm -rf $out; mkdir -p $out
  pgbench -n -h 127.0.0.1 -p $port -U postgres -c $c -j 1 -T 70 -l --log-prefix=$out/log -r \
    -D items=$ITEMS -D users=$USERS "$@" postgres > $out/pgbench.txt 2>&1
}
W="-f bench/t2/like.sql@3 -f bench/t2/unlike.sql@1 -f bench/t2/view.sql@26"
R="-f bench/t2/get.sql@1"

# ---- r0: control, all traffic on the primary ----
$PSQL -c "CHECKPOINT"
pgb $RES/r0_ctl_writers 8 5432 $W &
pgb $RES/r0_ctl_readers 8 5432 $R &
wait
echo "[$(date +%T)] r0 control done"

# ---- r1: readers on the replica, with staleness probe + lag sampling ----
$PSQL -c "CHECKPOINT"
( for i in $(seq 1 70); do $PSQL -Atc "select now()::time(0), coalesce(extract(epoch from replay_lag),0)*1000 as replay_lag_ms, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) as lag_bytes from pg_stat_replication"; sleep 1; done ) > $RES/r1_replication_lag_samples.txt &
pgb $RES/r1_repl_writers 8 5432 $W &
pgb $RES/r1_repl_readers 8 5433 $R &
python3 lagprobe.py 65 $RES/r1_lagprobe.json > $RES/r1_lagprobe.txt 2>&1 &
wait
echo "[$(date +%T)] r1 replica done"

# ---- consistency: replica must converge to the primary ----
sleep 3
echo "--- primary vs replica checksum"
$PSQL -Atc "select 'primary', sum(likes), sum(views) from t2.item_counters" | tee $RES/replica_checksum.txt
$RSQL -Atc "select 'replica', sum(likes), sum(views) from t2.item_counters" | tee -a $RES/replica_checksum.txt
echo "PHASE B COMPLETE"
