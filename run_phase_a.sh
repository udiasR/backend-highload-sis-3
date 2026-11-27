#!/usr/bin/env bash
# Phase A: baseline -> indexes -> partitioning -> pooling. Everything on a single primary.
set -uo pipefail
cd /home/claude/sis3
RES=$PWD/results; mkdir -p $RES
ITEMS=500000; USERS=2000000
PSQL="psql -X -q -h 127.0.0.1 -p 5432 -U postgres postgres"

run() { # name scriptdir clients secs port [extra pgbench args]
  local name=$1 dir=$2 c=$3 secs=$4 port=$5; shift 5
  local out=$RES/$name; rm -rf $out; mkdir -p $out
  $PSQL -c "CHECKPOINT" >/dev/null
  local l0; l0=$($PSQL -Atc "select pg_current_wal_lsn()")
  pgbench -n -h 127.0.0.1 -p $port -U postgres -c $c -j 2 -T $secs -l --log-prefix=$out/log -r \
    -D items=$ITEMS -D users=$USERS \
    -f bench/$dir/get.sql@70 -f bench/$dir/like.sql@3 -f bench/$dir/unlike.sql@1 -f bench/$dir/view.sql@26 "$@" postgres > $out/pgbench.txt 2>&1
  local l1; l1=$($PSQL -Atc "select pg_current_wal_lsn()")
  $PSQL -Atc "select pg_wal_lsn_diff('$l1','$l0')" > $out/wal_bytes.txt
  echo "[$(date +%T)] done $name: $(grep -E '^tps =' $out/pgbench.txt | head -1) wal_bytes=$(cat $out/wal_bytes.txt)"
}

drift_check() { # schema  initial_views_sum  initial_dedup_count
  local s=$1 v0=$2 d0=$3
  echo "--- counter consistency check for $s"
  $PSQL -Atc "select 'likes_counter_mismatch_rows', count(*) from $s.item_counters c left join (select item_id, count(*) n from $s.likes where status group by 1) l using (item_id) where c.likes <> coalesce(l.n,0)"
  $PSQL -Atc "select 'views_counter_delta', (select sum(views) from $s.item_counters) - $v0, 'dedup_rows_delta', (select count(*) from $s.view_dedup) - $d0"
}

# ---------- E0: baseline ----------
$PSQL -Atc "select 'dup_like_pairs_before', count(*) from (select 1 from base.likes group by item_id,user_id having count(*)>1) x" | tee $RES/base_dups_before.txt
run e0_baseline base 16 130 5432
$PSQL -Atc "select 'dup_like_pairs_after', count(*) from (select 1 from base.likes group by item_id,user_id having count(*)>1) x" | tee $RES/base_dups_after.txt

# ---------- E1: schema + indexes ----------
V1=$($PSQL -Atc "select sum(views) from t1.item_counters"); D1=$($PSQL -Atc "select count(*) from t1.view_dedup")
run e1_indexes t1 16 70 5432
drift_check t1 $V1 $D1 | tee $RES/drift_t1.txt

# ---------- E2: partitioning ----------
V2=$($PSQL -Atc "select sum(views) from t2.item_counters"); D2=$($PSQL -Atc "select count(*) from t2.view_dedup")
run e2_partitioned t2 16 70 5432

# ---------- E3/E4: pooling, 200 concurrent clients ----------
run e3_200c_direct t2 200 70 5432
runuser -u postgres -- pgbouncer -d /var/lib/sis3/bouncer/pgbouncer.ini
sleep 2
run e4_200c_pgbouncer t2 200 70 6432

# ---------- E5/E6: connection-per-request (stateless service, no client pool) ----------
run e5_connect_direct t2 32 70 5432 -C
run e6_connect_pgbouncer t2 32 70 6432 -C

drift_check t2 $V2 $D2 | tee $RES/drift_t2.txt
echo "PHASE A COMPLETE"
