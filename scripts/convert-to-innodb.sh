#!/bin/bash
# Converts MyISAM tables to InnoDB, one by one, on the active master. The slave follows through replication.
# Run it by hand on the server, not at every start. Make a backup first.
#
#   sudo bash convert-to-innodb.sh                    only show what would happen, changes nothing
#   sudo bash convert-to-innodb.sh --run              convert all tables that can be converted safely
#   sudo bash convert-to-innodb.sh --run shop blog.posts   only this database and this table
#   --fulltext   also tables with a FULLTEXT index. InnoDB can find other rows with the same search
#
# A table that can not be converted stays as it is. Applications can write during the conversion (LOCK=NONE).
# After every table it waits until the slave has converted it too. Ctrl+C is safe: just run it again.

NODES=${NODES:-"mariadb_master mariadb_slave1"}
SPARE_MB=${SPARE_MB:-1024}   # free disk space that must be left
RUN= FULLTEXT= ONLY=()
for arg; do
   case $arg in
      --run) RUN=1 ;;
      --fulltext) FULLTEXT=1 ;;
      -*) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 2 ;;
      *) ONLY+=("$arg") ;;
   esac
done

die() { echo "ERROR: $*" >&2; exit 1; }
container() { sudo docker ps -q -f "name=$1" | head -n1; }
query() {   # query <node> <sql>: as root. Tabs and line breaks in the result are escaped
   sudo docker exec -i "$(container "$1")" bash -c 'MYSQL_PWD=$(<$MARIADB_ROOT_PASSWORD_FILE) mariadb -uroot -NB --default-character-set=utf8mb4' <<< "$2"
}

find_nodes() {   # sets ACTIVE and SLAVE. Root can also write on a read-only node, that would make the nodes different
   local node state
   ACTIVE= SLAVE=
   for node in $NODES; do
      state=$(query "$node" 'select @@read_only' 2> /dev/null) || die "$node does not answer. Both nodes must run"
      if [ "$state" = 0 ]; then
         [ -z "$ACTIVE" ] || die "$ACTIVE and $node are both writable, so it is not clear which one is the active master"
         ACTIVE=$node
      else
         SLAVE=$node
      fi
   done
   [ -n "$ACTIVE" ] || die "no node is writable, there is no active master now"
}

replicating() {
   [ "$(query "$SLAVE" "select count(*) from information_schema.slave_status where slave_io_running = 'Yes' and slave_sql_running = 'Yes'")" = 1 ]
}

wait_for_slave() {   # until the slave has everything the active master has now
   local gtid stopped=0 told=
   gtid=$(query "$ACTIVE" 'select @@gtid_binlog_pos') && [ -n "$gtid" ] || die "can not read the position of $ACTIVE"
   until [ "$(query "$SLAVE" "select master_gtid_wait('$gtid', 5)" 2> /dev/null)" = 0 ]; do
      if replicating 2> /dev/null; then stopped=0; else stopped=$((stopped + 1)); sleep 5; fi
      [ $stopped -lt 12 ] || die "$SLAVE does not replicate, see: docker service logs $SLAVE. Nothing else is converted"
      [ -n "$told" ] || { echo "      waiting for $SLAVE..."; told=1; }
   done
}

free_mb() { sudo docker exec "$(container "$1")" df -Pm /var/lib/mysql | awk 'END { print $4 }'; }

# One line per MyISAM table: name as `database`.`table`, MB, 1 if it is partitioned, 1 if it has a FULLTEXT index
list_tables() {
   local item where=
   for item in ${ONLY[@]+"${ONLY[@]}"}; do
      item=${item//\\/\\\\}; item=${item//\'/\'\'}
      where+=" or t.table_schema = '$item' or concat(t.table_schema, '.', t.table_name) = '$item'"
   done
   query "$ACTIVE" "select concat('\`', replace(t.table_schema, '\`', '\`\`'), '\`.\`', replace(t.table_name, '\`', '\`\`'), '\`'),
         ceil((t.data_length + t.index_length) / 1048576), t.create_options like '%partitioned%',
         exists(select 1 from information_schema.statistics s
            where s.table_schema = t.table_schema and s.table_name = t.table_name and s.index_type = 'FULLTEXT')
      from information_schema.tables t
      where t.engine = 'MyISAM' and t.table_type = 'BASE TABLE'
         and t.table_schema not in ('mysql', 'sys', 'information_schema', 'performance_schema')
         and (${where:+0$where}${where:-1})
      order by t.data_length, 1"
}

rehearse() {   # rehearse <table>: converts an empty temporary copy, that only this connection can see and that is not replicated
   query "$ACTIVE" "set sql_log_bin = 0; create database if not exists \`$REHEARSAL\`;
      create temporary table \`$REHEARSAL\`.t like $1; alter table \`$REHEARSAL\`.t engine = InnoDB" 2>&1
}

convert() {   # convert <table>. The check for read_only is there for a failover in the meantime
   query "$ACTIVE" "delimiter //
begin not atomic
   if @@read_only then signal sqlstate '45000' set message_text = 'this node is not the active master anymore'; end if;
   set lock_wait_timeout = 30;
   alter table $1 engine = InnoDB, lock = none;
end //" 2>&1
}

### RUN ==============================================================================

find_nodes
echo "Active master: $ACTIVE, slave: $SLAVE"
replicating || die "$SLAVE does not replicate. Repair that first"
[ -n "$RUN" ] && wait_for_slave

tables=$(list_tables) || die "can not read the list of tables"
[ -n "$tables" ] || { echo "No MyISAM tables found, nothing to do"; exit 0; }

REHEARSAL=_convert_to_innodb
[ "$(query "$ACTIVE" "select count(*) from information_schema.schemata where schema_name = '$REHEARSAL'")" = 0 ] ||
   [ "$(query "$ACTIVE" "select count(*) from information_schema.tables where table_schema = '$REHEARSAL'")" = 0 ] ||
   die "the database $REHEARSAL is not empty, this script needs that name"
trap 'query "$ACTIVE" "set sql_log_bin = 0; drop database if exists \`$REHEARSAL\`" 2> /dev/null' EXIT
trap 'exit 130' INT TERM

converted=0 possible=0 skipped=0
skip() { echo "SKIP  $1: $2"; skipped=$((skipped + 1)); }

while IFS=$'\t' read -r -u 3 table mb partitioned fulltext; do
   table=$(printf '%b' "$table")
   if [ "$fulltext" = 1 ] && [ -z "$FULLTEXT" ]; then
      skip "$table" "has a FULLTEXT index, searching can give other results. Test it, then use --fulltext"; continue
   fi
   # A temporary table can not have partitions or a FULLTEXT index. When the real conversion fails, the table does not change
   if [ "$partitioned" = 0 ] && [ "$fulltext" = 0 ]; then
      error=$(rehearse "$table") || { skip "$table" "$(grep -m1 ERROR <<< "$error")"; continue; }
   fi
   # The new table exists next to the old one, InnoDB can need twice the space, and the nodes can share one disk
   for node in $ACTIVE $SLAVE; do
      free=$(free_mb "$node"); [ "${free:-0}" -ge $((mb * 4 + SPARE_MB)) ] || break
   done
   if [ "${free:-0}" -lt $((mb * 4 + SPARE_MB)) ]; then
      skip "$table" "not enough disk space on $node, needs $((mb * 4 + SPARE_MB)) MB free, has ${free:-0} MB"; continue
   fi
   if [ -z "$RUN" ]; then
      echo "OK    $table: $mb MB, can be converted"; possible=$((possible + 1)); continue
   fi
   echo "...   $table: $mb MB"
   start=$SECONDS
   if ! error=$(convert "$table"); then
      grep -q 'not the active master anymore' <<< "$error" && die "there was a failover, run this script again"
      [ -n "$(container "$ACTIVE")" ] || die "$ACTIVE went down, run this script again when both nodes are back"
      skip "$table" "$(grep -m1 ERROR <<< "$error")"; continue
   fi
   wait_for_slave
   echo "DONE  $table: $((SECONDS - start)) seconds"; converted=$((converted + 1))
done 3<<< "$tables"

echo
if [ -n "$RUN" ]; then
   echo "$converted converted, $skipped skipped"
else
   echo "$possible can be converted, $skipped skipped. Nothing was changed, use --run to convert"
fi
