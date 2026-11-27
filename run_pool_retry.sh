#!/usr/bin/env bash
# Re-run of the two PgBouncer experiments after adding auth_file (first attempt in run_phase_a.sh failed to log in).
set -uo pipefail
cd /home/claude/sis3
RES=$PWD/results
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

pkill pgbouncer; sleep 1
runuser -u postgres -- pgbouncer -d /var/lib/sis3/bouncer/pgbouncer.ini
sleep 2
run e4_200c_pgbouncer t2 200 70 6432
run e6_connect_pgbouncer t2 32 70 6432 -C
echo "POOL RETRY COMPLETE"
