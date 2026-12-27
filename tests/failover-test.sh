#!/bin/bash
# Failover and rejoin tests. They run the real compose files, configuration and scripts of this repo with
# "docker compose" in throw-away labs: own network and volumes, no published ports, no Swarm, no sudo.
#
#   ./tests/failover-test.sh                 run every scenario
#   ./tests/failover-test.sh rejoin load     run only these
#   JOBS=2 KEEP=1 ./tests/failover-test.sh   labs running at the same time / keep the labs for inspection

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCENARIOS="rejoin outdated_slave unapplied last_seconds unconfirmed unconfirmed_ddl diverged expired partition frozen purged cold_start restart_stack
  first_start empty_start slow_copy_start slow_start new_maxscale forgotten_master started_twice damaged_start
  stopped_slave lost_disk lost_master reinstalled short_history other_history damaged crash_loop broken_setup events
  missed_events old_events interrupted cut_copy promoted source_died lost_source last_copy slow_dns
  unfinished_failover lost_maxscale load lagging new_clients binlog_space certificates convert convert_live rights hacked"

### LAB ==============================================================================

# The repo scripts call these. In a lab there is no sudo, "docker ps" only sees that lab and the data is in volumes
sudo() {
  while [[ $1 == -* ]]; do shift; done
  if [[ "$*" == *" data/maxscale/"* ]]; then
    docker volume inspect "${LAB}_data_maxscale" &> /dev/null || return
    set -- docker run --rm -v "${LAB}_data_maxscale:/data/maxscale" -w / mariadb:11 "$@"
  fi
  "$@"
}
docker() {
  if [ "$1" = ps ]; then shift; set -- ps -f "label=com.docker.compose.project=$LAB" "$@"; fi
  command docker "$@"
}
export -f sudo docker

compose() {
  command docker compose -p "$LAB" --progress quiet -f "$W/nodes/master/docker-compose.yaml" \
    -f "$W/nodes/slave1/docker-compose.yaml" -f "$W/services/maxscale/docker-compose.yaml" -f "$W/lab.yaml" "$@"
}

prepare() {
  export BASE_DIR=$W SECURE_DIR=$W/secure SERVICE_DIR=$W/services DATA_DIR=data
  (cd "$REPO" && tar cf - --exclude=.git --exclude='*.jpg' .) | tar xf - -C "$W"
  find "$W" -type f -exec sed -i 's/\r$//' {} +   # a working copy on Windows has CRLF
  sed -i '/^version:/d' "$W"/{nodes,services}/*/docker-compose.yaml
  sed -i "s|/var/log/maxscale/|$W/log/|" "$W/scripts/active-master.sh"
  mkdir -p "$SECURE_DIR" "$W/log"; touch "$W"/log/{general,slow,maxscale}.log; chmod -R 777 "$W/log"
  mv "$W/env" "$W/encryption" "$W/tls" "$SECURE_DIR/"
  cp -r "$W/conf" "$SECURE_DIR/conf"

  # Same placeholders as mariadb-start.sh, but named volumes instead of host directories
  find "$W/nodes" "$W/services" -type f -exec sed -i "s|DATA_DIR_SET/|data_|g; s|BACKUP_DIR_SET|data_backup|g
    s|SECURE_DIR_SET|$SECURE_DIR|g; s| SHARED_VOLUME_SET||g; s|- /var/log/[a-z]*:|- $W/log:|g" {} +
  sed -i 's/^\(innodb_buffer_pool_size *=\).*/\1 128M/; s/^\(innodb_log_file_size *=\).*/\1 64M/' "$SECURE_DIR/conf/mysql.cnf"

  source "$SECURE_DIR/env/global/global-env.sh"
  source "$SECURE_DIR/env/master/master-env.sh"
  source "$SECURE_DIR/env/slave1/slave1-env.sh"
  export -n BASH_ENV; YELLOW= NC=
  source "$W/scripts/initdb.sh"
  update-ca-certificates() { :; }
  (cd "$SECURE_DIR/encryption" && source ./generate.sh
   cd "$SECURE_DIR/tls" && for cert in ca client master slave1 maxscale; do source ./generate-$cert.sh; done) &> "$W/log/certs.log"
  mkdir -p "$SECURE_DIR/conf/maxscale"
  sed "s|MAXSCALE_PASSWORD_SET|$MAXSCALE_PASSWORD|g; s|MAXSCALE_PORT_SET|$MAXSCALE_PORT|g; s|REPL_PASSWORD_SET|$REPL_PASSWORD|g" \
    "$SERVICE_DIR/maxscale/conf/maxscale.cnf" > "$SECURE_DIR/conf/maxscale/maxscale.cnf"
  touch "$SECURE_DIR/conf/maxscale/blacklist-rules.txt"
  echo "$MASTER_ROOT_PASSWORD" > "$W/master.paswd"; echo "$SLAVE1_ROOT_PASSWORD" > "$W/slave1.paswd"

  # Fixed addresses, like the virtual IP every service has in Swarm
  cat > "$W/lab.yaml" <<EOF
services:
  master:
    container_name: $LAB-mariadb_master
    networks: !override { mariadb-network: { aliases: [mariadb_master], ipv4_address: $NET.11 } }
  slave1:
    container_name: $LAB-mariadb_slave1
    networks: !override { mariadb-network: { aliases: [mariadb_slave1], ipv4_address: $NET.12 } }
  maxscale:
    container_name: $LAB-mariadb_maxscale
    ports: !reset []
    networks: !override { mariadb-network: { aliases: [mariadb_maxscale], ipv4_address: $NET.13 } }
  client:
    image: mariadb:11
    container_name: $LAB-client
    entrypoint: [sleep, infinity]
    init: true
    tmpfs: /var/lib/mysql   # else every lab leaves an anonymous volume behind
    volumes: ["$SECURE_DIR/tls:/tls:ro"]
    networks: { mariadb-network: { ipv4_address: $NET.14 } }
secrets:
  db_master_paswd: !override { file: $W/master.paswd }
  db_slave1_paswd: !override { file: $W/slave1.paswd }
networks:
  mariadb-network: !override { ipam: { config: [{ subnet: $NET.0/24 }] } }
volumes: { data_master: , data_slave1: , data_maxscale: , data_backup: }
EOF
  sed -i "s|MAXSCALE_PORT_SET|$MAXSCALE_PORT|g" "$SERVICE_DIR/maxscale/docker-compose.yaml"
}

deploy() {   # same order as mariadb-start.sh
  local START_ID
  if [ -z "$(command docker volume ls -q -f "name=${LAB}_data_master" -f "name=${LAB}_data_slave1")" ]; then
    compose up -d client master && within 60 answers master || return 1
  else
    CLUSTER_EXISTS=true   # like initdb.sh
    sed -i 's|NODE_BOOTSTRAP: "true"|NODE_BOOTSTRAP: "false"|' "$W/nodes/master/docker-compose.yaml"
  fi
  compose up -d client master slave1 || return 1
  set -k   # like the mariadb-start.sh of older versions
  source "$BASE_DIR/scripts/active-master.sh"
  open_active_master
  compose up -d maxscale
}

### HELPERS ==========================================================================

node_sql() {   # node_sql <master|slave1> <sql>: directly on a node
  local pass=$MASTER_ROOT_PASSWORD; [ "$1" = slave1 ] && pass=$SLAVE1_ROOT_PASSWORD
  command docker exec -e MYSQL_PWD="$pass" "$LAB-mariadb_$1" mariadb -uroot -NBe "$2" "${@:3}"
}
slave_status() { node_sql "$1" 'show all slaves status\G' --column-names; }
CLIENT="mariadb -h mariadb_maxscale --connect-timeout=5 --ssl-ca=/tls/ca-cert.pem --ssl-cert=/tls/client-cert.pem --ssl-key=/tls/client-key.pem -NB"
app() {   # app <sql>: the way an application connects, through MaxScale
  command docker exec -e MYSQL_PWD="$SUPERADMIN_PASSWORD" "$LAB-client" $CLIENT -P "$MAXSCALE_PORT" -u "$SUPERADMIN_USERNAME" -e "$1"
}
damage() { command docker run --rm -v "${LAB}_data_$1:/d" mariadb:11 bash -c 'head -c 300000 /dev/urandom | dd of=/d/ibdata1 conv=notrunc status=none'; }
crash() { local n; for n; do command docker kill "$LAB-mariadb_$n"; done >/dev/null; }
start() { local n; for n; do command docker start "$LAB-mariadb_$n"; done >/dev/null; }
unplug() { command docker network disconnect "${LAB}_mariadb-network" "$LAB-mariadb_$1"; }
plug() {
  local ip=$NET.11; [ "$1" = slave1 ] && ip=$NET.12
  command docker network connect --ip $ip --alias "mariadb_$1" "${LAB}_mariadb-network" "$LAB-mariadb_$1"
}
within() {   # within <seconds> <command...>: retry until it succeeds
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 0.5; done 2>/dev/null
}
check() {   # check <description> <command...>
  local text=$1; shift
  if "$@"; then echo "  ok    $text"; else echo "  FAIL  $text"; FAILED=1; fi
}

answers() { [ "$(node_sql "$1" 'select @@skip_networking')" = 0 ]; }
active() { [ "$(app 'select @@server_id, @@read_only from dual for update')" = "$([ "$1" = master ] && echo 1 || echo 2)	0" ]; }
replicates() {   # what the node itself says. MaxScale reports [Slave] even when the connection is refused
  local status; status=$(slave_status "$1")
  grep -q 'Slave_IO_Running: Yes' <<<"$status" && grep -q 'Slave_SQL_Running: Yes' <<<"$status"
}
dump() {   # every database, table and row of a node, plus the accounts
  local tables; tables=$(node_sql "$1" "select coalesce(group_concat(concat('\`',table_schema,'\`.\`',replace(table_name,'\`','\`\`'),'\`') order by 1), 'mysql.db') from information_schema.tables
    where table_type='BASE TABLE' and table_schema not in ('mysql','sys','information_schema','performance_schema')")
  node_sql "$1" "show databases; checksum table $tables; select user,host from mysql.user order by 1,2"
}
same_data() { local a b; a=$(dump master) && b=$(dump slave1) && [ -n "$a" ] && [ "$a" = "$b" ]; }
rows() { app "select group_concat(v order by id) from app1.t"; }
logs() { command docker logs "$LAB-mariadb_$1" 2>&1; }
copied() { logs "$1" | grep -q 'all databases copied'; }
orphans() { command docker exec "$LAB-mariadb_$1" bash -c "zcat /backup/orphaned-transactions/mariadb_$1-*.sql.gz" 2>/dev/null; }
seed() { app "create database app1; create table app1.t(id int auto_increment primary key, v varchar(60)); insert into app1.t(v) values('before')"; }

write_all_the_time() {   # write_all_the_time [clients]: they write without a pause. Every confirmed id goes to a file
  app "create table app1.w(id bigint primary key)"
  command docker exec -d -e MYSQL_PWD="$SUPERADMIN_PASSWORD" "$LAB-client" bash -c "
    for w in {1..${1:-4}}; do ( for round in {100..999}; do i=\$((w * 100000000 + round * 100000))
      while echo \"insert into app1.w values(\$i); select \$i;\"; do i=\$((i + 1)); done 2>/dev/null |
        $CLIENT --unbuffered -P $MAXSCALE_PORT -u $SUPERADMIN_USERNAME >> /tmp/ok.\$w 2>/dev/null; sleep 0.2; done ) & done; wait"
}
stop_writing() { command docker restart -t 0 "$LAB-client" >/dev/null; }
slow_copy() {   # slow_copy <node> <--backup|--prepare> <seconds>: that step of a copy takes longer on that node
  command docker exec "$LAB-mariadb_$1" bash -c "mv /usr/bin/mariadb-backup /usr/bin/mb; chmod +x /usr/bin/mb
    printf '#!/bin/sh\ncase \"\$*\" in *$2*) sleep $3 ;; esac; exec mb \"\$@\"\n' > /usr/bin/mariadb-backup; chmod +x /usr/bin/mariadb-backup"
}
nothing_lost() {
  local confirmed; confirmed=$(command docker exec "$LAB-client" bash -c 'cat /tmp/ok.* | sort')
  echo "        $(wc -l <<<"$confirmed") commits were confirmed"
  [ -z "$(comm -23 <(echo "$confirmed") <(app 'select id from app1.w' | sort))" ]
}

### SCENARIOS ========================================================================

rejoin() {
  seed
  crash master;  check "slave takes over" within 30 active slave1
  app "insert into app1.t(v) values('while master was down'); create database app2; create table app2.t(id int primary key)"
  start master;  check "master comes back as a slave" within 30 replicates master
  check "all databases are the same" within 15 same_data
  crash slave1;  check "master takes over again" within 30 active master
  app "insert into app1.t(v) values('while slave was down'); create database app3; create table app3.t(id int primary key)"
  start slave1;  check "slave comes back as a slave" within 30 replicates slave1
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,while master was down,while slave was down" ]
  check "catching up was enough, no full copy" eval '! copied master && [ "$(logs slave1 | grep -c "all databases copied")" = 1 ]'
}

outdated_slave() {   # the slave was down while the master went on, then the master goes down as well
  seed; within 10 same_data; crash slave1
  app "insert into app1.t(v) values('while slave was down')"; sleep 5
  crash master; start slave1
  check "slave does not take over with old data" eval '! within 40 active slave1'
  start master;  check "master is active again" within 40 active master
  check "slave comes back as a slave" within 30 replicates slave1
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,while slave was down" ]
  crash slave1; sleep 5; crash master; start slave1
  check "slave takes over when it misses nothing and the master does not come back" within 170 active slave1
}

unapplied() {   # unapplied [command]: the slave has confirmed commits it did not apply yet, then all nodes go down. A restart drops its relay log
  seed; write_all_the_time 16; sleep 2; node_sql slave1 "flush tables with read lock; select sleep(60)" &> /dev/null & sleep 7
  crash master slave1; "${@:-true}"; start slave1
  check "slave does not take over with old data" eval '! within 40 active slave1'
  start master;  check "master is active again" within 40 active master
  stop_writing;  check "slave comes back as a slave" within 30 replicates slave1
  check "all databases are the same" within 20 same_data
  check "every confirmed commit is still there" nothing_lost
}

last_seconds() {   # the same, but these commits came in after the last time that a node has written down the position of the master
  forget() { command docker run --rm -v "${LAB}_data_backup:/backup" mariadb:11 sed -i 's/[0-9]*$/1/' /backup/.active-master; }
  unapplied forget
}

unconfirmed() {   # the commit that hits the crash: written by the master, never received by the slave
  seed; within 10 same_data; unplug slave1
  app "insert into app1.t(v) values('never confirmed')" &> /dev/null & sleep 2
  crash master; check "client got no OK for the unconfirmed commit" eval '! wait $!'
  plug slave1;   check "slave takes over" within 40 active slave1
  app "insert into app1.t(v) values('after failover')"
  start master;  check "master comes back as a slave" within 30 replicates master
  check "all databases are the same" within 15 same_data
  check "only confirmed data is left" [ "$(rows)" = "before,after failover" ]
  check "no full copy was needed" eval '! copied master'
}

unconfirmed_ddl() {   # like unconfirmed, but crash recovery can not drop it because of the CREATE TABLE behind it
  seed; within 10 same_data; unplug slave1
  app "insert into app1.t(v) values('never confirmed')" &> /dev/null & sleep 1
  app "create table app1.never_confirmed(id int)" &> /dev/null & sleep 1
  crash master; plug slave1; within 40 active slave1
  app "insert into app1.t(v) values('after failover')"
  start master;  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
}

diverge() {   # diverge <n>: the master confirms n commits while the slave is unreachable, and dies right after the last one
  seed; within 10 same_data; unplug slave1
  for i in $(seq "$1"); do app "insert into app1.t(v) values('only on old master')"; done
  command docker exec "$LAB-mariadb_master" bash -c 'export MYSQL_PWD=$(<$MARIADB_ROOT_PASSWORD_FILE); pid=$(pidof mariadbd)
    mariadb -uroot -e "insert into app1.t(v) values(\"last one of old master\")" && kill -9 $pid'
  crash master; command docker exec "$LAB-mariadb_slave1" rm -f /backup/.active-master   # as if it died before it could tell
  plug slave1; within 40 active slave1
  app "insert into app1.t(v) values('after failover'); create database app2"
}

diverged() {
  diverge 1
  # From an earlier failover on the same day. GTIDs of transactions that were dropped are used again
  command docker exec "$LAB-mariadb_slave1" bash -c 'mkdir -p /backup/orphaned-transactions; cd /backup/orphaned-transactions
    for i in {1..60}; do echo | gzip > "mariadb_master-$(date +%Y%m%d)-0-1-$i.sql.gz"; done'
  start master;  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "the transactions only the old master had are saved" eval 'orphans master | grep -q "only on old master"'
  check "also the last one" eval 'orphans master | grep -q "last one of old master"'
  check "nothing else is reported as lost" eval '! orphans master | grep -q "before"'
}

expired() {   # the old master was away for so long that its binlogs expire at the moment it starts
  diverge 3; sed -i 's/^expire_logs_days .*/binlog_expire_logs_seconds = 1/' "$SECURE_DIR/conf/mysql.cnf"; start master
  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "the transactions only the old master had are saved" eval 'orphans master | grep -q "last one of old master"'
}

partition() {   # the master never crashes, it is only cut off, and keeps writing
  seed; within 10 same_data; unplug master
  check "slave takes over" within 40 active slave1
  app "insert into app1.t(v) values('after failover')"
  node_sql master "insert into app1.t(v) values('only on old master')"
  plug master;   check "old master becomes a slave" within 60 replicates master
  check "old master is read-only" [ "$(node_sql master 'select @@read_only')" = 1 ]
  check "all databases are the same" within 15 same_data
  check "the transaction only the old master had is saved" eval 'orphans master | grep -q "only on old master"'
}

frozen() {   # the master does not answer anymore, but its connections stay open. Stopping replication on the slave takes long then
  seed; within 10 same_data; command docker pause "$LAB-mariadb_master" > /dev/null; SECONDS=0
  check "slave takes over" within 75 active slave1; echo "        after $SECONDS seconds"
  check "at the first attempt" eval '! grep -q "Failover .* failed" "$W/log/maxscale.log"'
  app "insert into app1.t(v) values('after failover')"; command docker unpause "$LAB-mariadb_master" > /dev/null
  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
}

purged() {   # the master was away for so long that the binlogs it needs are gone
  seed; within 10 same_data; crash master; within 30 active slave1
  app "create database app2; create table app2.t(id int primary key); insert into app2.t values(1)"
  local log; log=$(node_sql slave1 'flush binary logs; show master status' | cut -f1)
  gone() { node_sql slave1 "purge binary logs to '$log'"; [ "$(node_sql slave1 'show binary logs' | head -1 | cut -f1)" = "$log" ]; }
  check "binlogs are purged" within 20 gone
  start master;  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "catching up was impossible, it needed a full copy" copied master
  check "no transaction is reported as lost" eval '[ -z "$(orphans master)" ]'
}

cold_start() {   # all containers restart at once, without mariadb-start.sh. The outdated master has the longer history
  diverge 5; crash slave1; compose rm -sf maxscale; start master slave1; compose up -d maxscale
  check "the last active master is active again" within 40 active slave1
  check "the outdated one follows" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
}

restart_stack() {   # the same with mariadb-start.sh
  diverge 5; compose down; deploy
  check "the last active master is active again" within 40 active slave1
  check "the outdated one follows" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
  compose down; ACTIVE_MASTER=mariadb_master deploy
  check "ACTIVE_MASTER overrules the choice" within 40 active master
  check "the other one follows" within 60 replicates slave1
}

first_start() {   # with this version. The outdated master has the longer history, and there is no journal yet
  diverge 5; check "MaxScale tells who the active master is" [ "$(find_active_master)" = mariadb_slave1 ]
  compose down; command docker volume rm "${LAB}_data_maxscale" > /dev/null; deploy
  check "its log does it as well" within 40 active slave1
  check "the outdated one follows" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
}

empty_start() {   # the data directory of the active master was emptied, then mariadb-start.sh runs
  seed; within 10 same_data; compose down; command docker volume rm "${LAB}_data_master" > /dev/null; deploy
  check "a node is active" within 40 app "select 1 from dual for update"
  check "it has the databases of the slave" [ "$(rows)" = before ]
  check "all databases are the same" within 60 same_data
}

slow_start() {   # both nodes need minutes to start after a power failure, at a moment when MaxScale does not remember the active master yet
  seed; within 10 same_data; crash master; within 30 active slave1; app "insert into app1.t(v) values('after failover')"
  compose down; command docker volume rm "${LAB}_data_maxscale" > /dev/null
  sed -i '2i [ "$1" = send-copy ] || sleep 150' "$SECURE_DIR/conf/node-entrypoint.sh"
  deploy; check "it is active again" within 40 active slave1
  check "the other one follows" within 60 replicates master
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
}

new_maxscale() {   # the same, MaxScale has a journal but does not read it, because another version has written it
  seed; within 10 same_data; crash master; within 30 active slave1; app "insert into app1.t(v) values('after failover')"
  compose down; sed -i '2i [ "$1" = send-copy ] || sleep 150' "$SECURE_DIR/conf/node-entrypoint.sh"
  sudo sed -i 's/"maxscale_version": [0-9]*/"maxscale_version": 230801/' data/maxscale/MariaDB-Monitor_journal.json
  deploy; check "it is active again" within 40 active slave1
  check "the other one follows" within 60 replicates master
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
}

forgotten_master() {   # the MaxScale of older versions forgot the active master when it restarted, and could open the outdated node
  local before; diverge 5; compose down; command docker volume rm "${LAB}_data_maxscale" > /dev/null; before=$(< "$W/log/maxscale.log")
  opened() { local at; at=$(date -u -d "$1 ago" '+%F %T.000'); echo "$before
$at   notice : [mariadbmon] Setting 'server1' as primary.
$at   notice : Server changed state: server1[mariadb_master:3301]: master_up. [Down] -> [Master, Running]"; }
  opened '3 days' > "$W/log/maxscale.log"
  check "it asks when the applications have used both since" eval '! (deploy) &> "$W/log/start.log" && grep -q "^ERROR: nobody knows" "$W/log/start.log"'
  check "it tells when they did" grep -q "^   $(date -u -d '3 days ago' +%F) .* mariadb_master" "$W/log/start.log"
  check "no node accepts writes" [ "$(node_sql master 'select @@read_only')$(node_sql slave1 'select @@read_only')" = 11 ]
  opened '1 minute' > "$W/log/maxscale.log"; deploy; check "it does not ask when that was just now" within 40 active slave1
  check "the outdated one follows" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "nothing was lost" [ "$(rows)" = "before,after failover" ]
}

started_twice() {   # the active master does not come back, so the operator chooses the other node while the first start still waits
  seed; within 10 same_data; compose down; command docker volume rm "${LAB}_data_maxscale" > /dev/null
  sed -i '2i [ "$NODE_NAME" != mariadb_master ] || [ "$1" = send-copy ] || sleep 60' "$SECURE_DIR/conf/node-entrypoint.sh"
  deploy > "$W/log/first-start.log" 2>&1 & within 40 answers slave1; sleep 5
  ACTIVE_MASTER=mariadb_slave1 deploy; check "the chosen node is active" within 40 active slave1
  check "the other one follows when it is back" within 90 replicates master
  wait $!; check "the first start did not open it" eval '! grep -q "mariadb_master is the active master" "$W/log/first-start.log"'
}

slow_copy_start() {   # the slave is empty, and copying the databases takes hours. Here it never even starts to copy
  seed; within 10 same_data; compose down; command docker volume rm "${LAB}_data_slave1" "${LAB}_data_maxscale" > /dev/null; : > "$W/log/maxscale.log"
  sed -i 's/NODE_PEERS: .*/NODE_PEERS: "mariadb_nowhere:3301"/' "$W/nodes/slave1/docker-compose.yaml"
  local start=$SECONDS; deploy
  check "the master does not wait for it" [ $((SECONDS - start)) -lt 60 ]
  check "the master is active" within 40 active master
}

damaged_start() {   # a power failure has damaged the files of the active master, then mariadb-start.sh runs
  seed; within 10 same_data; crash master slave1 maxscale; damage master; compose down; deploy
  check "slave takes over" within 40 active slave1
  check "master comes back as a slave" within 120 replicates master   # Docker waits up to a minute between restarts
  check "all databases are the same" within 15 same_data
}

stopped_slave() {   # by a command, or by a failover that did not finish while the old master came back
  seed; within 10 same_data; node_sql slave1 "stop all slaves"; app "insert into app1.t(v) values('while replication was stopped')"
  check "slave replicates again" within 30 replicates slave1
  check "all databases are the same" within 15 same_data
  check "its log tells it" eval 'logs slave1 | grep -q "replication was stopped"'
}

lost_disk() {
  seed; within 10 same_data; crash master; within 30 active slave1
  app "insert into app1.t(v) values('after failover')"
  compose rm -sf master; command docker volume rm "${LAB}_data_master" > /dev/null; compose up -d master
  check "node with an empty data directory becomes a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "its own root password still works" answers master
}

lost_master() {   # the disk of the active master is lost while the slave is outdated
  seed; within 10 same_data; crash slave1; app "insert into app1.t(v) values('while slave was down')"; sleep 5
  crash master; start slave1
  check "slave waits for the master" within 30 eval 'logs slave1 | grep -q "has transactions this node never received"'
  compose rm -sf master; command docker volume rm "${LAB}_data_master" > /dev/null; compose up -d master
  check "a master with an empty data directory is active again" within 60 active master
  check "slave follows" within 30 replicates slave1
  check "all databases are the same" within 15 same_data
  check "the data of the slave is used" [ "$(rows)" = before ]
}

reinstalled() {   # an empty installation became the active master, that must never wipe the node with the real data
  seed; within 10 same_data; compose down; command docker volume rm "${LAB}_data_master" > /dev/null
  compose up -d client master; within 60 answers master
  ACTIVE_MASTER=mariadb_master deploy
  check "the empty node is active" within 40 active master
  check "the other one refuses to copy it" within 40 eval 'logs slave1 | grep -q "does not hold the same databases"'
  check "the real data is still there" [ "$(node_sql slave1 "select v from app1.t")" = before ]
  command docker exec "$LAB-mariadb_slave1" touch /var/lib/mysql/resync.request
  check "unless it is told to" within 90 replicates slave1
  check "all databases are the same" within 15 same_data
}

old_files() {   # old_files <node> <sql>: starts a server with the files that node had before, and asks it something
  command docker exec "$LAB-mariadb_$1" bash -c 'd=$(ls -d /var/lib/mysql/.replaced/*); s=/tmp/old-files; mkdir -p $s; chown mysql $s
    gosu mysql mariadbd --datadir=$d --socket=$s/sock --pid-file=$s/pid --skip-networking --skip-slave-start --innodb-buffer-pool-size=64M &> $s/log & pid=$!
    export MYSQL_PWD=$(<$MARIADB_ROOT_PASSWORD_FILE); for i in {1..60}; do mariadb -uroot -S $s/sock -NBe "$1" 2>/dev/null && break; sleep 0.5; done; kill $pid; wait $pid' - "$2"
}
cut_history() {   # the old master has transactions of its own, but its binlogs do not go back to where both were the same
  diverge 1; [ -z "$1" ] || { node_sql slave1 "$1"; app "insert into app1.t(v) values('after reset')"; }
  start master; within 30 answers master
  node_sql master "flush binary logs"; node_sql master "purge binary logs to '$(node_sql master 'show master status' | cut -f1)'"
}
short_history() {
  cut_history
  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  check "its old files are kept, with the transactions only it had" eval 'old_files master "select v from app1.t" | grep -q "last one of old master"'
  check "no half-written file is left behind" [ -z "$(command docker exec "$LAB-mariadb_master" ls -A /backup/orphaned-transactions)" ]
}
other_history() {   # the nodes do not have a single transaction in common, and the old files of another time are still there
  cut_history "reset master; set global gtid_slave_pos = ''"; command docker exec "$LAB-mariadb_master" mkdir /var/lib/mysql/.replaced
  check "it does not replace what it can not keep" within 60 eval 'logs master | grep -q "delete /var/lib/mysql/.replaced"'
  sleep 5; check "its data is still there" eval 'node_sql master "select v from app1.t" | grep -q "last one of old master"'
  command docker exec "$LAB-mariadb_master" rmdir /var/lib/mysql/.replaced
  check "it goes on when they are deleted" within 100 replicates master
  check "all databases are the same" within 15 same_data
  check "the new old files are kept" eval 'old_files master "select v from app1.t" | grep -q "last one of old master"'
}

damaged() {   # the crash has damaged the files of the old master, its server does not start anymore
  seed; within 10 same_data; crash master; within 30 active slave1; app "insert into app1.t(v) values('after failover')"
  damage master; start master;  check "master comes back as a slave" within 120 replicates master
  check "all databases are the same" within 15 same_data
  check "the damaged files are kept" eval 'command docker exec "$LAB-mariadb_master" bash -c "ls /var/lib/mysql/.replaced/*/ibdata1" > /dev/null'
}

crash_loop() {   # the server starts, but soon hits a damaged page and crashes, every time
  seed; within 10 same_data; crash master; within 30 active slave1; start master
  crashes() { for i in 1 2 3; do
    within 60 answers master; sleep 4; command docker exec "$LAB-mariadb_master" bash -c 'kill -ABRT $(pidof mariadbd)'; sleep 2
  done; }
  crashes; check "it gets new files" within 90 eval 'logs master | grep -q "all databases copied"'
  check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
  crashes; check "it says that new files do not help" within 60 eval 'logs master | grep -q "already replaced"'
  check "it does not copy again" [ "$(logs master | grep -c 'all databases copied')" = 1 ]
}

broken_setup() {   # the server does not start, but its files are not the reason: it wants more memory than there is
  seed; within 10 same_data; crash master; within 30 active slave1
  sed -i 's/^\(innodb_buffer_pool_size *=\).*/\1 900T/' "$SECURE_DIR/conf/mysql.cnf"; start master
  check "it says that the files are not the reason" within 150 eval 'logs master | grep -q "not because of its files"'
  sed -i 's/^\(innodb_buffer_pool_size *=\).*/\1 128M/' "$SECURE_DIR/conf/mysql.cnf"
  check "master comes back as a slave when it is repaired" within 120 replicates master
  check "all databases are the same" within 15 same_data
  check "its files were not replaced" eval '! copied master'
}

ticks() { [ "$(app "select count(*) > 2 from app1.ticks where node=$1 and id > ${mark:-0}")" = 1 ]; }   # event app1.tick runs on node 1 or 2

events() {
  seed; app "create table app1.ticks(id int auto_increment primary key, node int)
    ; create event app1.tick on schedule every 1 second do insert into app1.ticks(node) values(@@server_id)"
  check "event runs on the master" within 15 ticks 1
  sleep 3; crash master; within 30 active slave1   # MaxScale looks every 2 seconds which events there are
  check "event continues on the new master" within 20 ticks 2
  start master;  check "master comes back as a slave" within 30 replicates master
  sleep 5; app "alter event app1.tick disable"
  check "all databases are the same" within 15 same_data
  check "the event did not run on the slave" eval '! copied master'
}

missed_events() {   # on a new master MaxScale starts the events that it has seen on the old one, and no others
  seed; app "create table app1.ticks(id int auto_increment primary key, node int)
    ; create event app1.tick on schedule every 1 second do insert into app1.ticks(node) values(@@server_id)
    ; create event app1.off on schedule every 1 second disable do insert into app1.ticks(node) values(-1)"
  settings() { node_sql $1 "select definer, character_set_client, collation_connection, sql_mode, event_definition from information_schema.events where event_name='tick'"; }
  local mark=0 old; within 10 replicates slave1; old=$(settings master)
  check "the master tells which ones are enabled" within 40 eval '[ "$(command docker exec "$LAB-mariadb_master" cat /backup/.enabled-events)" = "\`app1\`.\`tick\`" ]'
  crash master maxscale; start maxscale; within 40 active slave1
  check "event continues when MaxScale went down as well" within 25 ticks 2
  check "it is still the same event" [ "$(settings slave1)" = "$old" ]
  check "its log tells which ones stay off" eval 'logs slave1 | grep -q "stay off: .app1.\..off.\. "'
  start master; within 60 replicates master; compose down; mark=1000000; ACTIVE_MASTER=mariadb_master deploy; within 40 active master
  mark=$(app "select max(id) from app1.ticks"); check "event continues on a master that was chosen" within 25 ticks 1
  check "an event that was turned off is still off" [ "$(app 'select count(*) from app1.ticks where node=-1')" = 0 ]
  app "alter event app1.tick disable"; check "all databases are the same" within 30 same_data
}

old_events() {   # the first start with this version. The old version had no right to start the events after a failover
  seed; app "create table app1.ticks(id int auto_increment primary key, node int)
    ; create event app1.tick on schedule every 1 second do insert into app1.ticks(node) values(@@server_id)"
  within 10 replicates slave1; crash master; within 30 active slave1
  node_sql slave1 "set sql_log_bin = 0; alter event app1.tick disable on slave"
  compose down; command docker volume rm "${LAB}_data_maxscale" > /dev/null
  command docker run --rm -v "${LAB}_data_backup:/b" mariadb:11 rm -f /b/.enabled-events
  deploy; within 40 active slave1; check "event runs on the active master" within 30 ticks 2
  app "alter event app1.tick disable"; check "the other one follows" within 60 replicates master
  check "all databases are the same" within 15 same_data
}

interrupted() {
  diverge 5; start master
  within 40 eval 'logs master | grep -q "copying all databases"'; crash master; start master
  check "crash during the copy: master still becomes a slave" within 90 replicates master
  check "all databases are the same" within 15 same_data
  check "the transaction only the old master had is saved" eval 'orphans master | grep -q "only on old master"'
  crash master   # while the old databases were being deleted, half of the staging area is gone
  command docker run --rm -v "${LAB}_data_master:/d" mariadb:11 bash -c 'mkdir -p /d/.resync/data /d/.resync/old; touch /d/.resync/ready'; start master
  check "crash during the cleanup: master becomes a slave" within 40 replicates master
  check "with the databases it already had" [ "$(logs master | grep -c "all databases copied")" = 1 ]
}

cut_copy() {   # the network fails during a copy, and nothing tells the receiver that the other side has given up
  diverge 1; slow_copy slave1 --backup 5; start master
  within 40 eval 'logs master | grep -q "copying all databases"'; sleep 2; unplug master; sleep 25; plug master
  check "master comes back as a slave" within 130 replicates master
  check "all databases are the same" within 15 same_data
}

forced_copy() {   # forced_copy <node>: returns when the node has received the copy and prepares it, that takes 10 seconds
  slow_copy "$1" --prepare 10; command docker exec "$LAB-mariadb_$1" touch /var/lib/mysql/resync.request
  within 40 eval '[ "$(logs '"$1"' | grep -c "copying all databases")" = 2 ]'; sleep 4
}

promoted() {   # a node is made the active master while it is still copying the other one
  seed; within 10 same_data; crash maxscale; forced_copy slave1; node_sql master 'set global read_only=1'
  node_sql slave1 "stop slave; reset slave all; set global read_only=0; insert into app1.t(v) values('written during the copy')"
  within 40 eval 'logs slave1 | grep -q "the copy is not used"'; sleep 6
  check "its data is not replaced" [ "$(node_sql slave1 'select group_concat(v order by id) from app1.t')" = "before,written during the copy" ]
}

source_died() {   # the master dies while the slave prepares a copy of it. The slave went on, so it has newer data than the copy
  seed; within 10 same_data; crash maxscale; forced_copy slave1; node_sql master "insert into app1.t(v) values('written during the copy')"
  check "others can not read the files of the copy" eval '[ "$(command docker exec "$LAB-mariadb_slave1" stat -c %a /var/lib/mysql/.resync)" = 700 ]'
  check "they are not listed as a database" eval '! node_sql slave1 "show databases" | grep -F .resync'
  crash master; within 40 eval 'logs slave1 | grep -q "the copy is not used"'; sleep 6
  check "its data is not replaced" [ "$(node_sql slave1 'select group_concat(v order by id) from app1.t')" = "before,written during the copy" ]
}

lost_source() {   # the same, but the slave has nothing newer. With the copy it would not be a slave anymore, and MaxScale only promotes a slave
  seed; within 10 same_data; forced_copy slave1; crash master
  check "slave takes over" within 60 active slave1
  start master; check "master comes back as a slave" within 60 replicates master
  check "all databases are the same" within 15 same_data
}

last_copy() {   # the active master dies while the old one, that can not follow it, prepares a copy. This is the best data there is then
  diverge 1; start master; within 30 answers master; slow_copy master --prepare 10
  within 40 eval 'logs master | grep -q "copying all databases"'; sleep 4; crash slave1
  check "the copy is used" within 60 eval 'node_sql master "select v from app1.t" | grep -q "after failover"'
  start slave1; check "slave1 is active again" within 60 active slave1; check "the old master follows" within 60 replicates master
}

setup_slow_dns() {   # an external DNS server that never answers, while a stopped node has no name anymore
  sed -i "s/^  \(master\|slave1\|maxscale\):\$/&\n    dns: [$NET.14]/; s/entrypoint: \[sleep, infinity\]/entrypoint: [socat, -u, 'UDP-RECV:53', 'OPEN:\/dev\/null']/" "$W/lab.yaml"
}
slow_dns() {
  seed; within 10 same_data
  crash master;  check "slave takes over" within 40 active slave1
  start master;  check "master comes back as a slave" within 40 replicates master
  check "all databases are the same" within 15 same_data
  crash slave1 maxscale; start maxscale; check "master takes over, although MaxScale went down as well" within 40 active master
}

unfinished_failover() {   # MaxScale stopped replication on the slave, but did not get to promoting it
  seed; within 10 same_data; crash master; node_sql slave1 "stop slave"
  check "slave still takes over" within 60 active slave1
}

lost_maxscale() {   # MaxScale goes down together with the master
  seed; within 10 same_data; crash master maxscale; start maxscale
  check "slave takes over" within 35 active slave1
  start master;  check "master comes back as a slave" within 60 replicates master
}

load() {
  seed; write_all_the_time; sleep 4; crash master; within 30 active slave1; sleep 3; start master
  check "master comes back as a slave under load" within 60 replicates master
  stop_writing;  check "all databases are the same" within 20 same_data
  check "every confirmed commit is still there" nothing_lost
}

lagging() {   # the slave has received everything, but is seconds behind with applying it when the master dies
  seed; write_all_the_time 16; sleep 3; node_sql slave1 "flush tables with read lock; select sleep(12)" &> /dev/null & sleep 11
  crash master;  check "slave takes over after it has applied everything" within 60 active slave1
  sleep 3; start master;  check "master comes back as a slave" within 60 replicates master
  stop_writing;  check "all databases are the same" within 30 same_data
  check "every confirmed commit is still there" nothing_lost
}

new_clients() {   # the slave disappears while clients write. The master waits up to 10 seconds for it, others must not wait with it
  seed; write_all_the_time; sleep 3; unplug slave1; sleep 1; local start=$SECONDS; answers master
  check "new clients can connect to the master" [ $((SECONDS - start)) -lt 4 ]
}

binlog_space() {   # old binlogs have to go, also on a node that nobody replicates from
  seed; app "create table app1.big(id int auto_increment primary key, v varchar(200))"
  for n in master slave1; do node_sql $n 'set global max_binlog_size=1048576, global max_binlog_total_size=3145728'; done
  for i in {1..12}; do app "insert into app1.big(v) select repeat('x',200) from app1.seq_1_to_5000"; done; sleep 20   # a node must be in sync for a while
  for i in {1..3}; do app "insert into app1.big(v) select repeat('x',200) from app1.seq_1_to_5000"; sleep 1; done
  small() { [ "$(node_sql "$1" 'show binary logs' | awk '{ s += $2 } END { print int(s / 1048576) }')" -le 5 ]; }
  check "master deletes old binlogs" within 15 small master
  check "slave deletes old binlogs" within 15 small slave1
}

certificates() {   # applications get client-cert.pem, that must not be enough to download the databases
  fetch() { command docker exec "$LAB-client" bash -c "socat -u OPENSSL:mariadb_master:4444,cert=/tls/$1-cert.pem,key=/tls/$1-key.pem,cafile=/tls/ca-cert.pem,verify=1 STDOUT 2>/dev/null | head -c 1000 | wc -c"; }
  check "a node certificate gets a copy" [ "$(fetch slave1-server)" = 1000 ]
  check "an application certificate gets nothing" [ "$(fetch client)" = 0 ]
}

convert() {   # scripts/convert-to-innodb.sh
  tool() { bash "$W/scripts/convert-to-innodb.sh" "$@" 2>&1 < /dev/null; }
  engines() { node_sql "$1" "select group_concat(concat(table_schema, '.', table_name, '=', engine) order by 1) from information_schema.tables where table_schema in ('app1','app-2')"; }
  app "create database app1; create database \`app-2\`;
    use app1;
    create table t(id int auto_increment primary key, v varchar(60)) engine=myisam; insert into t(v) values('before');
    create table big(id int auto_increment primary key, a char(200)) engine=myisam;
    insert into big(a) select sha2(seq,512) from seq_1_to_300000;
    create table counter(grp int, id int auto_increment, primary key(grp,id)) engine=myisam; insert into counter(grp) values(1),(1),(2);
    create table search(id int primary key, body text, fulltext(body)) engine=myisam; insert into search values(1,'red dog');
    create table wide($(printf 'c%s char(255) character set latin1 not null,' {1..60}) id int primary key) engine=myisam;
    create table parts(id int primary key) engine=myisam partition by hash(id) partitions 3; insert into parts values(1),(2);
    create table \`app-2\`.\`odd \`\`na'me é\`(id int primary key) engine=myisam; insert into \`app-2\`.\`odd \`\`na'me é\` values(7)" ||
    check "test tables" false
  within 30 same_data; local before out; before=$(dump master); out=$(engines master)
  check "without --run it only reports" eval 'tool | grep -q "4 can be converted, 3 skipped. Nothing was changed"'
  check "and changes nothing" [ "$(engines master)" = "$out" ]
  check "one table only" eval 'tool --run app1.parts | grep -q "1 converted, 0 skipped"'
  out=$(tool --run)
  check "converts the tables that are safe" eval 'grep -q "3 converted, 3 skipped" <<< "$out" || { echo "$out"; false; }'
  check "tells why a table is skipped" eval 'grep -q "wide.*Row size too large" <<< "$out" && grep -q "counter.*auto column" <<< "$out" && grep -q "search.*FULLTEXT" <<< "$out"'
  local want='app-2.odd `na'"'"'me é=InnoDB,app1.big=InnoDB,app1.counter=MyISAM,app1.parts=InnoDB,app1.search=MyISAM,app1.t=InnoDB,app1.wide=MyISAM'
  check "engines on the master" eval '[ "$(engines master)" = "$want" ] || { engines master; false; }'
  check "same engines on the slave" eval '[ "$(engines slave1)" = "$want" ] || { engines slave1; false; }'
  check "no row has changed" [ "$(dump master)" = "$before" ]
  check "--fulltext converts that one too" eval 'tool --run --fulltext | grep -q "1 converted, 2 skipped"'
  check "nothing is left behind" eval '! node_sql master "show databases" | grep -q _convert'
  check "needs enough disk space" eval 'app "create table app1.late(id int primary key) engine=myisam"; sleep 1; SPARE_MB=99999999 tool --run app1.late | grep -q "SKIP.*not enough disk space"'
}

convert_live() {   # the same script while clients write, without a slave, and after a failover
  tool() { bash "$W/scripts/convert-to-innodb.sh" "$@" 2>&1 < /dev/null; }
  app "create database app1; create table app1.big(id int auto_increment primary key, a char(200)) engine=myisam;
    insert into app1.big(a) select sha2(seq,512) from app1.seq_1_to_300000"
  within 30 same_data; write_all_the_time 2; sleep 1
  check "converts while clients write" eval 'tool --run app1.big | grep -q "1 converted"'
  stop_writing; check "every confirmed commit is still there" nothing_lost
  crash slave1; check "refuses without a slave" eval 'tool --run | grep -q "ERROR: mariadb_slave1 does not answer"'
  start slave1; within 30 replicates slave1; check "all databases are the same" within 20 same_data
  crash master; within 40 active slave1; start master; within 30 replicates master
  app "create table app1.late(id int primary key) engine=myisam"
  check "uses the node that is active after a failover" eval 'tool --run | grep -q "Active master: mariadb_slave1"'
  check "all databases are the same" within 15 same_data
  check "the slave still replicates" replicates master
  # A failover between two tables: the node it was using is read-only now
  app "create table app1.later(id int primary key) engine=myisam"; within 15 same_data
  check "never changes a node that is not active anymore" eval '(
    source <(sed -n "/^container()/,/^}/p; /^convert()/,/^}/p" "$W/scripts/convert-to-innodb.sh"); ACTIVE=mariadb_master
    convert "app1.later" | grep -q "not the active master anymore") && node_sql master "show create table app1.later" | grep -q MyISAM'
}

CHANGE="change master 'x' to master_host='203.0.113.9', master_user='x', master_password='x'"
as() {   # as <user> <password> <sql> [host] [port]: from the client container, prints the error as well
  command docker exec -e MYSQL_PWD="$2" "$LAB-client" ${CLIENT/mariadb_maxscale/${4:-mariadb_maxscale}} -P "${5:-$MAXSCALE_PORT}" -u "$1" -e "$3" 2>&1
}

rights() {   # setup_rights gives the users what they had before this version. Then mariadb-start.sh runs
  seed
  node_sql master "alter user max_usr@'%' identified by '$MAXSCALE_PASSWORD' require ssl;
    grant all on *.* to super_usr@'%' with grant option; revoke delete, drop on *.* from super_usr@'%'"
  within 10 same_data; compose stop maxscale; deploy; within 40 active master
  check "MaxScale works with its new user" within 40 replicates slave1
  check "max_usr can not log in through MaxScale" eval 'as max_usr "$MAXSCALE_PASSWORD" "select 1" | grep -q "ERROR.*ed25519"'
  check "nor directly on a node" eval 'as max_usr "$MAXSCALE_PASSWORD" "select 1" mariadb_master 3301 | grep -q "Access denied"'
  local app=(as super_usr "$SUPERUSER_PASSWORD")
  check "applications can still work" eval '[ "$("${app[@]}" "create database app3; create table app3.t(id int primary key, v int); insert into app3.t values(1,1); update app3.t set v=2;
    alter table app3.t add w int; create view app3.v as select v from app3.t; start transaction; select v from app3.v; commit")" = 2 ]'
  check "also in databases that existed" eval '[ -z "$("${app[@]}" "insert into app1.t(v) values(1)")" ]'
  local sql
  for sql in "delete from app3.t" "drop table app3.t" "truncate app3.t" "$CHANGE" "stop all slaves" "set global read_only=1" "create user x" \
    "grant select on app3.* to x" "select * from mysql.global_priv" "update mysql.global_priv set priv='{}'" "insert into mysql.db(db) values('x')" \
    "flush privileges" "select 1 into outfile '/tmp/x'" "shutdown"; do
    check "applications can not: $sql" eval '"${app[@]}" "$sql" | grep -qiE "denied|need"'
  done
  crash master; check "failover works" within 40 active slave1
  start master; check "master comes back as a slave" within 40 replicates master
  check "all databases are the same" within 15 same_data
}

hacked() {   # somebody with enough rights lets the nodes replicate from another server
  gone() { [ "$(node_sql "$1" "select count(*) from information_schema.slave_status where master_host not like 'mariadb%'")" = 0 ]; }
  seed; within 10 same_data
  command docker exec -d "$LAB-client" bash -c "mariadb-install-db --user=mysql --auth-root-authentication-method=normal &> /dev/null
    exec mariadbd --user=mysql --server-id=9 --log-bin=x --gtid-domain-id=9 --port=3306"
  within 20 command docker exec "$LAB-client" mariadb --no-defaults -uroot -e "create user x identified by 'x'; grant replication slave on *.* to x"
  app "change master 'x' to master_host='$NET.14', master_user='x', master_password='x', master_ssl=0, master_ssl_verify_server_cert=0; start slave 'x'"
  check "the other server was connected" within 8 eval 'logs master | grep -q "connected to master .x@$NET.14:3306"'
  check "removed on the active master" within 8 gone master
  node_sql slave1 "stop all slaves; change master to master_host='203.0.113.9'; start slave"   # does not answer, so stopping takes longer
  check "removed on the slave" within 30 gone slave1
  check "the log tells it" eval 'logs slave1 | grep -q "WARNING: replication from 203.0.113.9:.* was removed"'
  check "the slave follows the active master again" within 40 replicates slave1
  app "insert into app1.t(v) values('after')"; check "all databases are the same" within 15 same_data
}

### RUN ==============================================================================

run() {   # run <number> <scenario>
  LAB=mrt$1 NET=198.18.$1 FAILED=
  export LAB
  W=$(mktemp -d)
  remove_lab() {
    local kind mine="label=com.docker.compose.project=$LAB"
    command docker ps -aq -f "$mine" | xargs -r docker rm -f
    for kind in volume network; do command docker $kind ls -q -f "$mine" | xargs -r docker $kind rm; done
  }
  cleanup() {
    [ -n "$KEEP" ] && { echo "  kept: project $LAB, files $W"; return; }
    remove_lab &> /dev/null; rm -rf "$W"
  }
  trap cleanup EXIT
  remove_lab &> /dev/null   # a run that was interrupted can leave a lab with this number
  prepare > "$W/prepare.log" 2>&1
  [ "$(type -t "setup_$2")" != function ] || "setup_$2"
  if deploy && within 30 active master && within 30 replicates slave1; then "$2"; else check "deploy" false; fi
  if [ -n "$FAILED" ]; then
    for n in master slave1; do echo "  --- $n"; logs $n | grep -F '[node]' | tail -15; slave_status $n | grep -E 'Running:|Error: .'; done 2>&1 | cut -c1-300
    echo "  --- maxscale"; grep -E 'mariadbmon|error' "$W/log/maxscale.log" | grep -vE 'route query|valid master connection' | tail -20 | cut -c1-300
  fi
  [ -z "$FAILED" ]
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
for scenario; do [ "$(type -t "$scenario")" = function ] || { echo "unknown scenario: $scenario"; exit 2; }; done
out=$(mktemp -d); number=0; result=0
for scenario in ${*:-$SCENARIOS}; do
  number=$((number + 1))
  while [ "$(jobs -rp | wc -l)" -ge "${JOBS:-5}" ]; do wait -n; done
  ( run $number "$scenario" ) > "$out/$scenario" 2>&1 && touch "$out/$scenario.passed" &
done
wait
for scenario in ${*:-$SCENARIOS}; do
  [ -e "$out/$scenario.passed" ] && echo "PASS $scenario" || { echo "FAIL $scenario"; result=1; }
  cat "$out/$scenario"
done
rm -rf "$out"
exit $result
