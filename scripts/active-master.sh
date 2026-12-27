#!/bin/bash
# Which node is the active master? All nodes start read-only, so an old master that comes back can not accept writes.
# While MaxScale runs, it opens and closes the nodes. When the stack starts, open_active_master does it once.
#
# To overrule the choice: sudo ACTIVE_MASTER=mariadb_slave1 ./mariadb-start.sh

set +k # The mariadb-start.sh of older versions turns it on, "local x=1" does not work with it

JOURNAL="$DATA_DIR/maxscale/MariaDB-Monitor_journal.json"
MAXSCALE_LOG=/var/log/maxscale/maxscale.log

# An earlier run can still be waiting for a node, only the last one may open one
START_FILE="$BASE_DIR/.start"
[ -n "$START_ID" ] || { START_ID=$$-$RANDOM; echo "$START_ID" | sudo tee "$START_FILE" > /dev/null; }

in_node() {   # in_node <host> <command>: runs it in the container of that node
   sudo docker exec -i "$(sudo docker ps -q -f "name=$1" | head -n1)" bash -c "$2"
}

query_node() {   # query_node <host>: runs the SQL from stdin as root
   in_node "$1" 'MYSQL_PWD=$(<$MARIADB_ROOT_PASSWORD_FILE) mariadb -uroot -NB'
}

empty() { in_node "$1" '[ ! -d /var/lib/mysql/mysql ]' < /dev/null 2> /dev/null; }

wait_for() {   # wait_for <host> [seconds]: until it accepts clients. Fails after that time, or at once when it has no databases:
               # it copies the other node then, that can take hours
   local waited=0
   while [ "$(cat "$START_FILE" 2> /dev/null)" = "$START_ID" ]; do
      # Networking is off while docker-entrypoint.sh creates or upgrades the databases
      [ "$(query_node "$1" <<< 'SELECT @@skip_networking' 2> /dev/null)" = 0 ] && return
      [ "$CLUSTER_EXISTS" = true ] && empty "$1" && return 1
      [ "$waited" = "$2" ] && return 1
      [ $waited = 0 ] && echo "Waiting for $1 to be ready..."
      [ $waited = 120 ] && echo "$1 does not answer. The databases stay read-only until it does, it could have the latest data." \
         "To choose the active master yourself: sudo ACTIVE_MASTER=$HOST_SLAVE1 /etc/init.d/mariadb-start.sh (or $HOST_MASTER)"
      sleep 2; waited=$((waited + 2))
   done
   echo "mariadb-start.sh was started again, this run stops here"
   exit 1
}

maxscale_log() { sudo sh -c "zcat -f \$(ls -tr $MAXSCALE_LOG*)" < /dev/null 2> /dev/null; } # Also the rotated ones

find_active_master() {   # asks MaxScale which node gets the writes of the applications. Prints nothing if it does not run
   local host port
   # The version before this one had no journal. After a restart its MaxScale could open the outdated node
   sudo test -e "$JOURNAL" || [ -z "$(maxscale_log | grep "MaxScale .* started")" ] || return
   for host in $HOST_MASTER $HOST_SLAVE1; do # From the container of any node that runs
      port=$(in_node "$host" "read -r MYSQL_PWD; export MYSQL_PWD; cd /etc/my.cnf.d/tls && timeout 10 mariadb -h mariadb_maxscale \
         -P $MAXSCALE_PORT -u $SUPERADMIN_USERNAME --ssl-ca=ca-cert.pem --ssl-cert=client-cert.pem --ssl-key=client-key.pem \
         -NBe 'SELECT @@port FROM dual FOR UPDATE'" <<< "$SUPERADMIN_PASSWORD" 2> /dev/null) && break
   done
   case $port in
      "$PORT_MASTER") echo "$HOST_MASTER" ;;
      "$PORT_SLAVE1") echo "$HOST_SLAVE1" ;;
   esac
}

address() { [ -n "$1" ] && sudo sed -n "/^\[$1\]/,/^\[/s/^address *= *//p" "$SECURE_DIR/conf/maxscale/maxscale.cnf"; }

reads_journal() {   # MaxScale does not read the journal of another version
   local version=$(awk -F '[:.-]' '/image: mariadb\/maxscale:/ { printf "%d%02d%02d", $3, $4, $5 }' "$SERVICE_DIR/maxscale/docker-compose.yaml")
   sudo grep -q "\"maxscale_version\": *$version," "$JOURNAL" 2> /dev/null
}

journal_master() {   # prints the active master that MaxScale has written down
   address "$(sudo sed -n 's/.*"master_server": *"\([^"]*\)".*/\1/p' "$JOURNAL" 2> /dev/null)"
}

logged_master() {   # the target of its last failover, from the log. After a restart without a journal MaxScale can open the other node. That
                    # does not count when it was just now. If it was earlier, applications have used both since, and nobody knows
   address "$(maxscale_log | awk -F "'" -v just_now="$(date -u -d '10 minutes ago' '+%F %T')" '
      /(Failover|Switchover) .* performed\./ { node = $4; other = 0 }
      /Server changed state: .*-> \[Master,/ && !index($0, " " node "[") && substr($0, 1, 19) < just_now { other = 1 }
      END { if (!other) print node }')"
}

has_own_transactions() {   # has_own_transactions <host>: the other node never received them
   [ "$(in_node "$1" 'source /usr/local/bin/node-entrypoint.sh; for peer in $NODE_PEERS; do fork_from "$peer"; done' < /dev/null 2> /dev/null)" != none ]
}

choose_master() {   # nobody knows it: the node that has everything the other one has
   local host hosts=() own=()
   for host in $HOST_MASTER $HOST_SLAVE1; do
      wait_for "$host" && hosts+=("$host") # Not when it is empty
   done
   for host in "${hosts[@]}"; do
      has_own_transactions "$host" && own+=("$host")
   done
   master=${own:-$hosts}
   [ ${#hosts[@]} -gt 0 ] && [ ${#own[@]} -lt 2 ] && return
   echo "ERROR: nobody knows which node is the active master, and both have transactions the other one never received." \
      "The databases stay read-only. Choose the node that your applications have used, the other one becomes its copy:" \
      "sudo ACTIVE_MASTER=$HOST_SLAVE1 /etc/init.d/mariadb-start.sh (or $HOST_MASTER)"
   echo "The last times that MaxScale opened a node for them (UTC):"
   maxscale_log | sed -nE 's/^([^ ]* [0-9:]*).*Server changed state: [^[]*\[([^:]*):.*-> \[Master,.*/   \1 \2/p' | tail -n 5
   exit 1
}

open_active_master() {
   local host first_start= patience= journal=$(journal_master)
   local master=${ACTIVE_MASTER:-${journal:-$(logged_master)}}
   sudo test -e "$JOURNAL" || first_start=1 # of a new installation, or of this version
   [ "$CLUSTER_EXISTS" = true ] || master=${ACTIVE_MASTER:-$HOST_MASTER} # It creates the databases

   if [ -n "$master" ] && [ "$master" = "$journal" ] && reads_journal; then
      patience=120
   elif [ -z "$master" ] || ! wait_for "$master"; then
      choose_master
   fi
   until wait_for "$master" $patience && query_node "$master" <<< 'STOP ALL SLAVES; RESET SLAVE ALL; SET GLOBAL read_only = 0;'; do
      [ -n "$patience" ] && echo "MaxScale opens $master when it is back, or promotes its slave" && return
      sleep 2
   done
   echo "$master is the active master"
   query_node "$master" < "$SECURE_DIR/initdb/02-rights.sql"
   [ "$master" = "$journal" ] || sudo rm -f "$JOURNAL" # MaxScale would prefer the master it remembers

   # A node from before this version can differ in ways replication does not notice. It can also be the only one that knows which
   # scheduled events have to run
   if [ -n "$first_start" ]; then
      for host in $HOST_MASTER $HOST_SLAVE1; do
         [ "$host" = "$master" ] || in_node "$host" 'source /usr/local/bin/node-entrypoint.sh; [ -e "$EVENTS" ] || record_events
            [ ! -d "$DATADIR/mysql" -o -e "$COPIED" ] || touch "$UPDATE"' < /dev/null
      done
   fi
}
