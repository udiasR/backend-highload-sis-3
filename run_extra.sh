#!/usr/bin/env bash
# Supplementary experiments: noise estimate, wait-event evidence, partition retention, concurrency race.
set -uo pipefail
cd /home/claude/sis3
RES=$PWD/results
ITEMS=500000; USERS=2000000
PSQL="psql -X -q -h 127.0.0.1 -p 5432 -U postgres postgres"

run() { # name scriptdir clients secs port [extra pgbench args]
  local name=$1 dir=$2 c=$3 secs=$4 port=$5; shift 5
  local out=$RES/$name; rm -rf $out; mkdir -p $out
  $PSQL -c "CHECKPOINT" >/dev/null
  pgbench -n -h 127.0.0.1 -p $port -U postgres -c $c -j 2 -T $secs -l --log-prefix=$out/log -r \
    -D items=$ITEMS -D users=$USERS \
    -f bench/$dir/get.sql@70 -f bench/$dir/like.sql@3 -f bench/$dir/unlike.sql@1 -f bench/$dir/view.sql@26 "$@" postgres > $out/pgbench.txt 2>&1
  echo "[$(date +%T)] done $name: $(grep -E '^tps =' $out/pgbench.txt | head -1)"
}
sample_waits() { # outfile seconds
  for i in $(seq 1 $(( $2 * 5 ))); do
    $PSQL -Atc "select coalesce(wait_event_type,'none(on CPU)')||' : '||coalesce(wait_event,'-') from pg_stat_activity where datname='postgres' and state='active' and backend_type='client backend' and pid<>pg_backend_pid()"
    sleep 0.2
  done > $1
}

# the replica from phase B would steal CPU from these runs
runuser -u postgres -- /usr/lib/postgresql/16/bin/pg_ctl -D /var/lib/sis3/replica -m fast stop >/dev/null 2>&1
sleep 2

# 1. noise estimate: repeat E1 and E2
run e1b_indexes_repeat t1 16 70 5432
run e2b_partitioned_repeat t2 16 70 5432

# 2. wait-event evidence for the 200-client tail (direct vs PgBouncer), 40 s each, sampling 25 s in the middle
( sleep 10; sample_waits $RES/waits_direct.txt 25 ) &
run e3b_200c_direct t2 200 40 5432
wait
( sleep 10; sample_waits $RES/waits_pgbouncer.txt 25 ) &
run e4b_200c_pgbouncer t2 200 40 6432
wait

# 3. partition retention: DELETE vs DROP PARTITION
$PSQL -f sql/retention_test.sql > $RES/retention_test.txt 2>&1

# 4. concurrent like race on one (item,user) pair, 16 clients at once, 3 trials
: > $RES/race.txt
for trial in 1 2 3; do
  ri=$((424240 + trial)); ru=$((777777770 + trial))
  pgbench -n -h 127.0.0.1 -p 5432 -U postgres -c 16 -j 2 -t 1 -D ri=$ri -D ru=$ru -f bench/race_base.sql postgres >/dev/null 2>&1
  b=$($PSQL -Atc "select count(*) from base.likes where item_id=$ri and user_id=$ru")
  bc=$($PSQL -Atc "select count(*) from base.likes where item_id=$ri and status")
  pgbench -n -h 127.0.0.1 -p 5432 -U postgres -c 16 -j 2 -t 1 -D ri=$ri -D ru=$ru -f bench/race_t2.sql postgres >/dev/null 2>&1
  t=$($PSQL -Atc "select count(*) from t2.likes where item_id=$ri and user_id=$ru")
  tc=$($PSQL -Atc "select likes from t2.item_counters where item_id=$ri")
  tl=$($PSQL -Atc "select count(*) from t2.likes where item_id=$ri and status")
  echo "trial $trial item=$ri user=$ru | baseline: rows_for_pair=$b like_count_shown=$bc | tuned: rows_for_pair=$t true_likes=$tl counter_delta_check(counter=$tc)" | tee -a $RES/race.txt
done
echo "EXTRA COMPLETE"
