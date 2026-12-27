#!/bin/bash
# Entrypoint of the MariaDB nodes. It runs the official docker-entrypoint.sh and keeps this node
# identical to the active master, without manual steps:
#
#   empty data directory   -> copy all databases from the other node (mariadb-backup over TLS)
#   old master comes back  -> drop the transactions that were never confirmed to a client, so it can follow
#   still can not follow   -> save the transactions that exist only here, then copy all databases again
#   files are damaged      -> keep them, then copy all databases again
#   master is gone while   -> wait for it. This node would become the active master with old data,
#   this node is outdated     and then the newer data of the old master would be replaced
#   both nodes restarted   -> wait 2 minutes for the last active master, this node can not know if it has everything
#   CHANGE MASTER to a server that is not one of the nodes -> remove that connection, somebody has broken in
#
# MaxScale alone decides who the active master is: it is the only writable node (read_only = OFF).
# A node that is writable itself, or that sees no writable peer, never replaces its own data.
#
# To force a full copy of a slave: docker exec <slave> touch /var/lib/mysql/resync.request

DATADIR=/var/lib/mysql
SOCKET=/run/mysqld/mysqld.sock
LOCK=$DATADIR/.node.lock
REQUEST=$DATADIR/resync.request           # by a person: also when the other node holds different databases
UPDATE=$DATADIR/resync.update             # by scripts/active-master.sh
COPIED=$DATADIR/.copied-from              # exists on nodes that were filled by a copy
DATABASE_ID=$DATADIR/.database-id         # the same on all nodes that hold the same databases
FAILED_STARTS=$DATADIR/.failed-starts
SAVED=$DATADIR/.orphans-saved
WORK=$DATADIR/.resync                     # staging area on the same filesystem, so replacing the data is only renaming
REPLACED=$DATADIR/.replaced               # old files with transactions nobody could read or save. Delete them by hand
ORPHANS=/backup/orphaned-transactions
POSITION=/backup/.active-master           # name of the active master and the last GTID it has confirmed to clients
EVENTS=/backup/.enabled-events            # names of the scheduled events that are enabled on the active master
PEER_LOGIN=/etc/mysql/repl.cnf            # written by scripts/initdb.sh
COPY_PORT=4444

CHECK_INTERVAL=3                          # seconds between two checks
CONFIRMATIONS=3                           # failed checks in a row before the data is replaced
RETRY_DELAY=60                            # seconds to wait after a failed copy
COOLDOWN=600                              # seconds between two successful copies
FAILOVER_TIME=60                          # seconds MaxScale may need to promote this node
PATIENCE=120                              # seconds the last active master has to come back after a restart of both nodes

set -o pipefail
shopt -s nullglob dotglob

log() { echo "$(date '+%F %T') [node] $*" >&2; }
pause() { sleep "$1" & wait -n $! ${SERVER:+"$SERVER"}; }
retry_later() { [ -n "$STOPPING" ] || pause $RETRY_DELAY; }

ROOT_PASSWORD=${MARIADB_ROOT_PASSWORD:-$(<"$MARIADB_ROOT_PASSWORD_FILE")}
sql() { MYSQL_PWD=$ROOT_PASSWORD timeout 10 mariadb --no-defaults --socket="$SOCKET" -uroot -NBe "$1" "${@:2}"; }
peer_sql() { timeout 10 mariadb --defaults-file="$PEER_LOGIN" -h "${1%:*}" -P "${1#*:}" -NBe "$2"; }

### WHO IS WHO ========================================================================

active_master() {   # prints "host:port gtid" of the writable peer. Fails when there is none, or more than one
  local peer state found=()
  for peer in $NODE_PEERS; do
    state=$(peer_sql "$peer" 'select @@read_only, @@gtid_binlog_pos' 2>/dev/null)
    [[ $state == 0$'\t'* ]] && found+=("$peer ${state#*$'\t'}")
  done
  [ ${#found[@]} = 1 ] && echo "${found[0]}"
}

any_peer() {   # prints the first peer that answers
  local peer
  for peer in $NODE_PEERS; do
    peer_sql "$peer" 'select 1' &>/dev/null && { echo "$peer"; return; }
  done
  return 1
}

peer_exists() {   # another node is deployed, even if it does not answer. The dot at the end skips search domains
  local peer
  for peer in $NODE_PEERS; do getent hosts "${peer%:*}." >/dev/null && return; done
  return 1
}

ahead() {   # ahead <gtid list> <gtid list>: the first one is further in a domain both have
  awk -v mine="$1" -v theirs="$2" 'BEGIN {
    n = split(theirs, g, ","); for (i = 1; i <= n; i++) { split(g[i], p, "-"); if (p[3]+0 > max[p[1]]+0) max[p[1]] = p[3]+0 }
    n = split(mine, g, ",");   for (i = 1; i <= n; i++) { split(g[i], p, "-"); if (p[1] in max && p[3]+0 > max[p[1]]) exit 0 }
    exit 1 }'
}

slave_status() { STATUS=$(sql 'show all slaves status\G' --column-names); }
field() { sed -n "s/^ *$1: *//p" <<<"$STATUS" | head -n1; }

stopped() {   # replication was stopped by a command, not by an error
  # The IO thread needs seconds to stop when the master does not answer. Until then a failover of MaxScale is still busy
  [ "$(field Slave_SQL_Running)" = No ] && [ "$(field Last_SQL_Errno)" = 0 ] && [ "$(field Slave_IO_Running)" = No ]
}

received() { echo "$(sql 'select @@gtid_current_pos'),$(field Gtid_IO_Pos)"; }
misses() { ahead "$1" "$(received)"; }   # misses <gtid>: this node has not received everything up to there

outdated() {   # the last active master has transactions this node never received
  local node gtid
  read -r node gtid 2>/dev/null <"$POSITION" && [ "$node" != "$NODE_NAME" ] && misses "$gtid"
}

replication_error() {   # prints an error that does not go away by itself, nothing if there is none
  if [ "$(field Slave_SQL_Running)" = No ] && [ "$(field Last_SQL_Errno)" != 0 ]; then
    field Last_SQL_Error
  elif [ "$(field Slave_IO_Running)" = No ] && [ "$(field Last_IO_Errno)" = 1236 ]; then
    field Last_IO_Error
  fi
}

out_of_sync() {   # out_of_sync <master>: prints why this node can not follow it, nothing if it can
  local mine
  [ -e "$REQUEST" -o -e "$UPDATE" ] && { echo "a full copy was requested"; return; }
  [ -z "$STATUS" ] || { replication_error; return; }
  # MaxScale connects a standalone node by itself, unless the node has more transactions than the master
  mine=$(sql 'select @@gtid_current_pos')
  ahead "$mine" "$(peer_sql "$1" 'select @@gtid_binlog_pos')" && echo "this node is ahead of the master ($mine)"
}

### SAVE WHAT ONLY EXISTS HERE ========================================================

fork_point() {   # fork_point <my gtid state> <gtid state of the master>
  # Prints the last transaction both have in each domain, or "none" when the master has everything
  awk -v mine="$1" -v theirs="$2" 'BEGIN {
    n = split(theirs, g, ","); for (i = 1; i <= n; i++) { split(g[i], p, "-"); k = p[1] "-" p[2]; if (p[3]+0 > known[k]+0) known[k] = p[3]+0 }
    n = split(mine, g, ",")
    for (i = 1; i <= n; i++) {
      split(g[i], p, "-"); k = p[1] "-" p[2]; common = known[k]+0
      if (p[3]+0 > common) orphans = 1; else common = p[3]+0
      if (common > last[p[1]]+0) { last[p[1]] = common; gtid[p[1]] = k "-" common }
    }
    if (!orphans) { print "none"; exit }
    for (d in gtid) { printf "%s%s", sep, gtid[d]; sep = "," } }'
}

fork_from() {   # fork_from <peer>: the same for this node and that one
  local mine theirs
  mine=$(sql 'select @@gtid_binlog_state') && theirs=$(peer_sql "$1" "select concat_ws(',', @@gtid_binlog_state, @@gtid_slave_pos)") &&
    fork_point "$mine" "$theirs"
}

keep_files() {   # sets "keep": use_copy does not delete the old files of this node then
  [ ! -e "$REPLACED" ] || return   # only once, else they could fill the disk
  keep=$REPLACED/$(date +%Y%m%d-%H%M%S)
}

save_orphans() {   # save_orphans <master>: write the transactions the master never received to a file, or keep all files
  local fork state first file tmp=$ORPHANS/.$NODE_NAME.tmp
  fork=$(fork_from "$1") || return
  [ "$fork" != none ] || return 0
  state="$(sql 'select @@gtid_binlog_state') $fork" || return
  [ "$(cat "$SAVED" 2>/dev/null)" != "$state" ] || return 0   # by an earlier attempt
  file=$ORPHANS/$NODE_NAME-$(date +%Y%m%d-%H%M%S)-$(sql 'select @@gtid_binlog_pos').sql.gz
  first=$(sql 'show binary logs' | awk 'NR == 1 { print $1 }') || return
  read_binlog() {   # through the server, because the files are encrypted
    MYSQL_PWD=$ROOT_PASSWORD mariadb-binlog --no-defaults --read-from-remote-server --socket="$SOCKET" -uroot \
      --verbose --to-last-log "$@" "$first" | gzip > "$tmp"
  }
  complete() { [ -n "$fork" ] || [ "$(sql "select binlog_gtid_pos('$first', 4) = ''")" = 1 ]; }   # nothing in common: from the very first one
  if complete && mkdir -p -m 700 "$ORPHANS" && install -m 600 /dev/null "$tmp" && read_binlog ${fork:+--start-position="$fork"}; then
    mv "$tmp" "$file" && echo "$state" >"$SAVED" || return
    log "WARNING: this node has transactions ${1%:*} never received. They are saved in $file"
    return
  fi
  rm -f "$tmp"
  if ! keep_files; then
    log "ERROR: this node has transactions ${1%:*} never received. They can not be saved in a file, its binlogs have to go back to" \
      "${fork:-the first one} for that. The old files of another time are still there as well. To continue: delete $REPLACED"
    return 1
  fi
  log "WARNING: this node has transactions ${1%:*} never received. They can not be saved in a file, its binlogs have to go back to" \
    "${fork:-the first one} for that. All its files will be kept in $keep"
}

### COPY ==============================================================================

serve_copies() {   # every node can hand out a copy of itself to its peers
  while :; do
    socat "OPENSSL-LISTEN:$COPY_PORT,reuseaddr,fork,max-children=2,$CONNECTION" EXEC:"/bin/bash $0 send-copy"
    sleep 5
  done
}

send_copy() {   # stdout goes to the peer
  local host=$SOCAT_OPENSSL_X509_COMMONNAME tmp
  # client-cert.pem is signed by the same CA, but it is handed out to applications
  [[ " $NODE_PEERS" == *" $host:"* ]] || { log "refused to send a copy to '$host' ($SOCAT_PEERADDR)"; exit 1; }
  log "sending a copy of all databases to $host"
  [ -s "$DATABASE_ID" ] || cat /proc/sys/kernel/random/uuid > "$DATABASE_ID"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  echo "$(du -sk --exclude='mysql-bin.*' --exclude='mysql-relay-log.*' --exclude='.*' "$DATADIR" | cut -f1)" \
    "$(<"$DATABASE_ID") $(<"$DATADIR/mariadb_upgrade_info")"
  MYSQL_PWD=$ROOT_PASSWORD mariadb-backup --backup --stream=mbstream --target-dir="$tmp" --user=root --socket="$SOCKET" 2>"$tmp/log" ||
    { log "copy to $host failed: $(tail -n 3 "$tmp/log")"; exit 1; }
}

receive_copy() {   # receive_copy <host>: unpacks stdin
  local size id version free
  read -r size id version || return
  if [ -s "$DATABASE_ID" ] && [ "$(<"$DATABASE_ID")" != "$id" ] && [ ! -e "$REQUEST" ]; then
    # Real data must never be replaced by an installation from scratch
    log "ERROR: $1 does not hold the same databases as this node, it was installed separately." \
      "Not replacing the data. To do it anyway: touch $REQUEST"
    return 1
  fi
  free=$(df -Pk "$DATADIR" | awk 'NR == 2 { print $4 }')
  [ "$free" -gt $((size + size / 10 + 1048576)) ] ||
    { log "ERROR: not enough disk space for a copy of $((size / 1024)) MB, only $((free / 1024)) MB free"; return 1; }
  mbstream -x -C "$WORK/data" || return
  echo "$id" > "$WORK/data/${DATABASE_ID##*/}"
  printf %s "$version" > "$WORK/data/mariadb_upgrade_info"
}

test_start() {   # test_start <data directory> [option...]: does a server start with these databases? Without network and with little
  # memory, so nothing else matters
  local pid end=$((SECONDS + 3600))
  gosu mysql mariadbd "${SERVER_ARGS[@]}" --datadir="$1" --socket="$WORK/test.sock" --pid-file="$WORK/test.pid" \
    --skip-networking --skip-slave-start --event-scheduler=OFF --innodb-buffer-pool-size=128M "${@:2}" &>>"$WORK/log" &
  pid=$!
  until SOCKET=$WORK/test.sock sql 'select 1' &>/dev/null; do
    kill -0 $pid 2>/dev/null && [ $SECONDS -lt $end ] || { kill $pid 2>/dev/null; wait $pid; return 1; }
    sleep 1
  done
  kill $pid; wait $pid && sync
}

copy_from() {   # copy_from <host>: prepares a complete, tested copy in $WORK. It is used when "ready" exists
  local gtid
  rm -rf "$WORK"; mkdir -m 700 "$WORK" && mkdir "$WORK/data" || return
  log "copying all databases from $1"
  socat -u "OPENSSL:$1:$COPY_PORT,$CONNECTION,commonname=$1" STDOUT 2>"$WORK/log" | receive_copy "$1" &&
    mariadb-backup --prepare --target-dir="$WORK/data" &>>"$WORK/log" &&
    gtid=$(awk '{ print $3 }' "$WORK/data/mariadb_backup_binlog_info") && [ -n "$gtid" ] ||
    { log "copy from $1 failed: $(tail -n 3 "$WORK/log")"; rm -rf "$WORK/data"; return 1; }
  rm -f "$WORK"/data/{mariadb_backup_*,xtrabackup_*,backup-my.cnf}
  echo "$1 $gtid $(date '+%F %T')" > "$WORK/data/${COPIED##*/}"

  # First start on its own, without network: set the replication position and give this node its own root password back
  cat > "$WORK/init.sql" <<EOF
SET GLOBAL gtid_binlog_state = '$gtid';
SET GLOBAL gtid_slave_pos = '$gtid';
SET sql_log_bin = 0;
ALTER USER IF EXISTS 'root'@'localhost' IDENTIFIED BY '${ROOT_PASSWORD//\'/\'\'}';
EOF
  chown -R mysql:mysql "$WORK"
  test_start "$WORK/data" --init-file="$WORK/init.sql" ||
    { log "the copy from $1 does not start: $(tail -n 5 "$WORK/log")"; rm -rf "$WORK/data"; return 1; }
  log "all databases copied from $1, GTID $gtid"
}

use_copy() {   # lets replace_data put the copy in place
  [ -z "$keep" ] || echo "$keep" >"$WORK/keep"
  sync; touch "$WORK/ready"
}

replace_data() {   # puts a copy that is "ready" in place. Can be interrupted at any point, the next start continues
  local file old=$WORK/old
  # Without the databases this is what is left of a staging area that was being deleted
  [ -e "$WORK/ready" ] && [ -d "$WORK/data/mysql" -o -e "$WORK/old-is-aside" ] || { rm -rf "$WORK"; return; }
  [ ! -s "$WORK/keep" ] || old=$(<"$WORK/keep")
  move() { mv "$1" "$2" || { log "ERROR: can not move $1 to $2"; exit 1; }; }
  if [ ! -e "$WORK/old-is-aside" ]; then
    mkdir -p "$old"
    for file in "$DATADIR"/*; do
      [[ $file == "$WORK" || $file == "$REPLACED" || $file == "$LOCK" ]] || move "$file" "$old/"
    done
    touch "$WORK/old-is-aside"
  fi
  for file in "$WORK"/data/*; do move "$file" "$DATADIR/"; done
}

in_background() {   # keeps this script able to react to "docker stop"
  local result
  "$@" & JOB=$!
  wait $JOB; result=$?
  JOB=
  return $result
}

first_copy() {   # fills an empty data directory
  local source waiting
  while [ -z "$STOPPING" ]; do
    if source=$(active_master) || source=$(any_peer); then
      in_background copy_from "${source%:*}" && { use_copy; replace_data; return; }
      retry_later
    elif [ "$NODE_BOOTSTRAP" = true ] && ! peer_exists; then
      return   # the first node of a new cluster, docker-entrypoint.sh creates the databases
    else
      [ -n "$waiting" ] || log "the data directory is empty, waiting for another node to copy from: $NODE_PEERS"
      waiting=1
      pause 5
    fi
  done
}

### RUN ===============================================================================

stop_server() { kill -TERM "$SERVER" 2>/dev/null; }

start_server() {
  # Scheduled events belong on the active master only, watch_server turns them on there. It also allows the server to delete
  # old binlogs when this node is in sync: those of an old master can hold transactions that exist nowhere else
  local args=("${SERVER_ARGS[@]}" --event-scheduler=OFF --slave-connections-needed-for-purge=1)
  TRIM= HELD= PURGE=
  if ! active_master >/dev/null; then
    # MaxScale could promote this node at once. watch_server starts the replication when it is not outdated
    HELD=1; args+=(--skip-slave-start)
  elif [ -z "$NO_TRIM" ]; then
    # Another node is in charge. Crash recovery must drop unconfirmed transactions instead of committing them
    TRIM=1; args+=(--init-rpl-role=SLAVE)
  fi
  docker-entrypoint.sh "${args[@]}" &
  SERVER=$!
}

set_events() { [ "$events" = "$1" ] || sql "set global event_scheduler = $1"; }

EVENT="concat('\`', replace(event_schema, '\`', '\`\`'), '\`.\`', replace(event_name, '\`', '\`\`'), '\`')"

record_events() {
  local enabled
  enabled=$(sql "select $EVENT from information_schema.events where status = 'ENABLED' order by 1" --raw) && record "$EVENTS" "$enabled"
}

enable_events() {   # A slave disables all events, also in its table. On a new master MaxScale enables those it has seen on the old one
  local events name statement off=
  events=$(sql "select $EVENT, concat('set names ', character_set_client, ' collate ', collation_connection, '; alter definer = ',
      quote(left(definer, char_length(definer) - char_length(substring_index(definer, '@', -1)) - 1)), '@', quote(substring_index(definer, '@', -1)))
    from information_schema.events where status = 'SLAVESIDE_DISABLED'" --raw) || return
  while IFS=$'\t' read -r name statement; do
    [ -n "$name" ] || continue
    if grep -Fxq -- "$name" "$EVENTS" 2>/dev/null; then
      sql "set sql_log_bin = 0; $statement event $name enable" </dev/null && log "scheduled event $name enabled" || return
    else
      off+=" $name"
    fi
  done <<<"$events"
  [ -z "$off" ] || log "scheduled events that stay off:$off. To start one: alter event NAME enable"
}

remove_foreign_masters() {   # data only comes from the other nodes
  local peer peers= name address
  for peer in $NODE_PEERS; do peers+=",'${peer%:*}'"; done
  while IFS=$'\t' read -r name address; do
    [ -n "$name" ] || continue
    sql "stop slave $name; reset slave $name all" </dev/null &&
      log "WARNING: replication from $address was removed, it is not a node of this cluster. If this was not you, somebody has broken in:" \
        "check the users and the data, and change all passwords"
  done < <(sql "select quote(connection_name), concat(master_host, ':', master_port) from information_schema.slave_status
    where master_host not in ('' $peers)" --raw)
}

allow_purge() { [ -n "$PURGE" ] || { sql 'set global slave_connections_needed_for_purge = 0' && PURGE=1; }; }

record() {   # record <file> <text>: for the node that takes over
  [ "$(cat "$1" 2>/dev/null)" = "$2" ] || { echo "$2" >"$1.$NODE_NAME" && mv "$1.$NODE_NAME" "$1"; } 2>/dev/null
}

resync() {   # resync <master>
  local keep=
  save_orphans "$1" && copy_from "${1%:*}" && slave_status || return
  # Copying can take hours. Since then the master may be gone, or this node was promoted. When this node still works, it has to
  # keep its own data: MaxScale only promotes a slave, and with the copy it is not a slave until the master is back
  if [ "$(sql 'select @@read_only')" = 1 ]; then
    [[ $(active_master) == "$1 "* ]] || [ -z "$STATUS" ] || [ -n "$(replication_error)" ] ||
      misses "$(cut -d' ' -f2 "$WORK/data/${COPIED##*/}")" && { use_copy; return; }
  fi
  log "the copy is not used, ${1%:*} is not the active master anymore"
  rm -rf "$WORK"; return 1
}

files_work() {   # a server starts with the files of this node
  rm -rf "$WORK"; mkdir -m 700 "$WORK" && chown mysql "$WORK" || return
  test_start "$DATADIR" --init-rpl-role=SLAVE || test_start "$DATADIR"   # see start_server
}

replace_damaged() {   # for a server that does not start, or crashes soon after. Nobody can read the transactions in its files, so they are kept
  local source keep=
  echo >>"$FAILED_STARTS"
  [ -e "$REQUEST" ] || [ "$(wc -l <"$FAILED_STARTS")" -ge 3 ] || return
  mariadbd "${SERVER_ARGS[@]}" --verbose --help &>/dev/null && source=$(active_master) || return
  # Ended by a signal: InnoDB crashes when it reads a damaged page. But 137 is a lack of memory
  if [ "$RC" -lt 128 -o "$RC" = 137 ] && in_background files_work; then
    log "ERROR: the server fails, but not because of its files. Its log tells why"
    return 1
  fi
  [ -z "$STOPPING" ] || return
  if ! keep_files; then
    log "ERROR: the server fails, although its files were already replaced. Its log tells why. To replace them again: delete $REPLACED"
    return 1
  fi
  log "ERROR: the files of this node are damaged. Replacing its databases, the old files are kept in $keep"
  in_background copy_from "${source%:*}" && { use_copy; replace_data; return; }
  retry_later
  return 1
}

watch_server() {   # returns when mariadbd has stopped
  local state read_only events gtid waiting events_enabled master complete reason restarted requested active=0 alone=0 halted=0 failures=0 healthy=0
  READY=
  while kill -0 "$SERVER" 2>/dev/null; do
    pause $CHECK_INTERVAL
    [ -z "$STOPPING" ] || { stop_server; continue; }
    state=$(sql "select @@read_only, @@event_scheduler, @@gtid_binlog_pos; select variable_value
      from information_schema.global_status where variable_name = 'Rpl_semi_sync_master_wait_sessions'" 2>/dev/null) || continue
    { read -r read_only events gtid; read -r waiting; } <<<"$state"
    [ -n "$READY" ] || { READY=$SECONDS; NO_TRIM=; rm -rf "$WORK"; }
    [ $((SECONDS - READY)) -lt 60 ] || rm -f "$FAILED_STARTS"

    remove_foreign_masters
    if [ "$read_only" = 0 ]; then
      [ $((++active)) -gt 1 ] || log "this node is the active master"
      [ "$waiting" != 0 ] || record "$POSITION" "$NODE_NAME $gtid"   # else the last commits are not confirmed yet
      set_events "$EVENT_SCHEDULER"; allow_purge
      if [ -z "$events_enabled" ]; then
        [ $active -lt 3 ] || { enable_events && events_enabled=1; }   # after MaxScale
      elif [ $((active % 5)) = 0 ]; then
        record_events
      fi
      rm -f "$UPDATE"
      [ ! -e "$REQUEST" ] || { rm -f "$REQUEST"; log "ignored $REQUEST, this node is the active master"; }
      failures=0 complete=
      continue
    fi
    active=0 events_enabled=
    set_events OFF

    master=$(active_master); slave_status || continue
    if [ -z "$master" ]; then
      # MaxScale promotes a slave when it is trying to connect to the master that is gone
      alone=$((alone + 1))
      stopped && halted=$((halted + 1)) || halted=0
      if [ $SECONDS -ge "${complete:-0}" ] && outdated; then
        HELD=1; sql 'stop all slaves io_thread'
        [ $((alone % 100)) != 1 ] || log "WARNING: $(cut -d' ' -f1 "$POSITION") has transactions this node never received, waiting for it." \
          "If its data is lost: empty its data directory, then it copies all databases from this node"
      elif [ -n "$HELD" ] && [ $((SECONDS - READY)) -lt $PATIENCE ]; then
        # This node can lack transactions that were confirmed in the last seconds before it went down. Nobody has written that down
        [ $alone != 5 ] || [ -z "$STATUS" ] || log "waiting up to $PATIENCE seconds for the last active master, it can have newer data"
      elif [ $alone -ge 5 ] && { [ -n "$HELD" ] || [ $halted -ge 5 ]; }; then   # stopped: by a failover that did not finish
        HELD= alone=0 halted=0; sql 'start all slaves'
      fi
      continue
    fi
    alone=0
    if misses "${master#* }"; then
      complete=
    else
      # This node has everything the master confirmed. It may take over in the next minute, even if the old master is only
      # cut off from the network and still writes
      complete=$((SECONDS + FAILOVER_TIME))
      record "$POSITION" "${master%%:*} ${master#* }"
    fi
    master=${master% *}
    reason=$(out_of_sync "$master")
    if [ -z "$reason" ]; then
      [ $((++healthy)) -lt 6 ] || failures=0
      if [[ $STATUS == *_Running:\ No* ]]; then
        # MaxScale does not start it again, e.g. when its failover did not finish because the old master came back
        [ -n "$HELD$restarted" ] || log "replication was stopped, starting it again"
        HELD= restarted=1; sql 'start all slaves'
      else
        HELD= restarted=
        [ $healthy -lt 6 ] || [[ $STATUS != *Slave_IO_Running:\ Yes* ]] || allow_purge
      fi
      continue
    fi
    healthy=0
    if [ $((++failures)) = 1 ]; then
      log "not in sync with ${master%:*}: $reason"
      sql 'start all slaves' 2>/dev/null   # enough for a temporary error
    fi
    [ ! -e "$REQUEST" ] || [ -n "$requested" ] || { requested=1; NEXT_COPY=0; }
    [ $failures -ge $CONFIRMATIONS ] && [ $SECONDS -ge "${NEXT_COPY:-0}" ] || continue

    if in_background resync "$master"; then
      NEXT_COPY=$((SECONDS + COOLDOWN))
      stop_server
    elif [ -z "$STOPPING" ]; then
      NEXT_COPY=$((SECONDS + RETRY_DELAY))
      log "ERROR: still not in sync, next attempt in $RETRY_DELAY seconds"
    fi
  done
  wait "$SERVER"; RC=$?
}

main() {
  local arg
  SERVER_ARGS=("$@" "--ignore-db-dirs=${WORK##*/}" "--ignore-db-dirs=${REPLACED##*/}")   # else they are listed as databases
  CONNECTION=verify=1,openssl-min-proto-version=TLS1.2,keepalive,keepidle=10,keepintvl=5,keepcnt=3
  for arg; do
    case $arg in
      --ssl-ca=*) CONNECTION+=",cafile=${arg#*=}" ;;
      --ssl-cert=*) CONNECTION+=",cert=${arg#*=}" ;;
      --ssl-key=*) CONNECTION+=",key=${arg#*=}" ;;
    esac
  done
  EVENT_SCHEDULER=$(my_print_defaults mysqld server mariadb mariadbd | sed -n 's/^--event[-_]scheduler=//p' | tail -n1)
  [[ $EVENT_SCHEDULER =~ ^(ON|1)$ ]] && EVENT_SCHEDULER=ON || EVENT_SCHEDULER=OFF
  trap 'STOPPING=1; stop_server; [ -z "$JOB" ] || kill $JOB' TERM INT

  exec 9>"$LOCK"
  until flock -w 5 9; do   # mariadbd holds it as well, until it has really stopped
    [ -z "$STOPPING" ] || exit
    log "waiting for the previous container to stop"
  done
  serve_copies 9>&- &

  replace_data
  [ -d "$DATADIR/mysql" ] || first_copy
  while [ -z "$STOPPING" ]; do
    start_server
    watch_server
    if [ -e "$WORK/ready" ] && [ ! -e "$WORK/old-is-aside" ]; then
      replace_data
    elif [ -n "$TRIM" ] && [ -z "$READY" ]; then
      NO_TRIM=1   # not possible for every kind of transaction, e.g. CREATE TABLE
    elif [ -n "$STOPPING" ] || ! replace_damaged; then
      break
    fi
  done
  exit "${RC:-0}"
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
if [ "$1" = send-copy ]; then send_copy; else main "$@"; fi
