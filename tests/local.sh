#!/bin/bash
# Runs the complete installation on your own computer, to try it with a browser. It runs the real mariadb-start.sh, but inside one
# container with its own Docker Swarm: nothing changes in /etc, /data or your own Docker, and only this computer can reach the ports.
#
#   ./tests/local.sh up                  install with the files of this repo, then show the addresses and logins
#   ./tests/local.sh logins              show them again
#   ./tests/local.sh status              which node is the master, and are both the same?
#   ./tests/local.sh stop master         also: slave1, maxscale. Start it again with "start master"
#   ./tests/local.sh reboot              like a reboot of the server
#   ./tests/local.sh sql slave1 "select ..."   directly on a node, as root
#   ./tests/local.sh logs master         what did this node do by itself?
#   ./tests/local.sh update              run mariadb-start.sh again with the files of this repo, the data stays
#   ./tests/local.sh down                delete everything, also the data

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LAB=mariadb-local
IMAGES="mariadb:11 $(sed -n 's/^ *image: *\([^ #]*\).*/\1/p' "$REPO"/services/*/docker-compose.yaml | tr -d '\r' | sort -u | tr '\n' ' ')"

inside() { docker exec -i $LAB bash -c "$1" -- "${@:2}"; }
node() { [[ $1 =~ ^(master|slave1|maxscale)$ ]] || { echo "choose master, slave1 or maxscale"; exit 2; }; }
FUNCTIONS='
  container() { docker ps -q -f "name=mariadb_$1\." | head -n1; }
  sql() { docker exec -i "$(container "$1")" bash -c "MYSQL_PWD=\$(<\$MARIADB_ROOT_PASSWORD_FILE) mariadb -uroot --table" <<< "$2"; }
  servers() { ( source /etc/secure/mariadb/env/global/maxscale-gui.saved
    docker exec "$(container maxscale)" maxctrl -h 127.0.0.1:58989 -u $MAXSCALE_ADMIN_USERNAME -p $MAXSCALE_ADMIN_PASSWORD list servers "$@" ); }
'

install() {   # like "git clone" on the server, then mariadb-start.sh
  (cd "$REPO" && tar cf - --exclude=.git --exclude='*.jpg' --exclude=graphify-out .) | inside '
    rm -rf /var/lib/mariadb; mkdir -p /var/lib/mariadb; tar xf - -C /var/lib/mariadb
    find /var/lib/mariadb -type f -exec sed -i "s/\r$//" {} +; cp /var/lib/mariadb/mariadb-start.sh /etc/init.d/'
  echo "Running mariadb-start.sh, this takes about a minute..."
  inside 'bash /etc/init.d/mariadb-start.sh &> /var/log/mariadb-start.log'
  ready
}
ready() {
  inside "$FUNCTIONS"'
    for i in {1..90}; do [ "$(servers --tsv 2> /dev/null | grep -cE "Master, Running|Slave, Running")" = 2 ] && exit; sleep 1; done
    echo "The nodes are not in sync yet, look at: status, logs master, logs slave1"; exit 1'
}
logins() {
  inside 'source /etc/secure/mariadb/env/global/global-env.saved; source /etc/secure/mariadb/env/global/maxscale-gui.saved
    echo "phpMyAdmin    http://localhost:8000"
    echo "  admin       super_adm / $SUPERADMIN_PASSWORD"
    echo "  application super_usr / $SUPERUSER_PASSWORD"
    echo "MaxScale GUI  https://localhost:58989   (accept the warning about the certificate)"
    echo "  1. browser  $MAXSCALE_GUI_AUTH_USERNAME / $MAXSCALE_GUI_AUTH_PASSWORD"
    echo "  2. MaxScale $MAXSCALE_ADMIN_USERNAME / $MAXSCALE_ADMIN_PASSWORD"
    echo "Database      localhost:60330, with the certificates in /tmp/mariadb-local-tls"'
  mkdir -p /tmp/mariadb-local-tls && for f in ca-cert client-cert client-key; do
    inside "cat /etc/secure/mariadb/tls/$f.pem" > /tmp/mariadb-local-tls/$f.pem; done
}

case $1 in
  up)
    docker container inspect $LAB &> /dev/null && { echo "It exists already. Use: update, reboot or down"; exit 1; }
    for image in docker:dind $IMAGES; do docker image inspect "$image" &> /dev/null || docker pull "$image" || exit 1; done
    docker build -q -t $LAB - > /dev/null <<< "FROM docker:dind
RUN apk add --no-cache bash sudo rsync openssl e2fsprogs-extra coreutils findutils gawk util-linux grep sed" || exit 1
    # Without a registry Swarm uses the images that are loaded here, and does not download them again
    docker run -d --privileged --name $LAB --hostname $LAB --add-host registry-1.docker.io:127.0.0.1 --tmpfs /run \
      -p 127.0.0.1:8000:8000 -p 127.0.0.1:58989:58989 -p 127.0.0.1:60330:60330 \
      -v $LAB-docker:/var/lib/docker -v $LAB-etc:/etc/secure -v $LAB-data:/data -v $LAB-backup:/backup $LAB > /dev/null || exit 1
    inside 'for i in {1..60}; do docker info &> /dev/null && break; sleep 1; done; mkdir -p /etc/{init.d,cron.d,logrotate.d,systemd/system}'
    echo "Loading the images..."
    docker save $IMAGES | docker exec -i $LAB docker load -q > /dev/null
    install; logins ;;
  update) install; logins ;;
  logins) logins ;;
  status) inside "$FUNCTIONS"'servers
    for n in master slave1; do [ -n "$(container $n)" ] && echo "$n: read_only = $(sql $n "select @@read_only" | sed -n 4p | tr -d "| ")" || echo "$n: down"; done' ;;
  stop) node "$2"; inside 'docker service scale -d mariadb_$1=0 > /dev/null' "$2"; echo "$2 is stopped. A failover takes about 15 seconds, see: status" ;;
  start) node "$2"; inside 'docker service scale -d mariadb_$1=1 > /dev/null' "$2"; echo "$2 starts, see: status" ;;
  sql) node "$2"; inside "$FUNCTIONS"'sql "$1" "$2"' "$2" "$3" ;;
  logs) node "$2"; inside 'docker service logs mariadb_$1 2>&1 | grep -F "[node]" | sort -t"|" -k2 | cut -d"|" -f2- | tail -n 30' "$2" ;;
  reboot)
    docker restart -t 60 $LAB > /dev/null
    inside 'for i in {1..60}; do docker info &> /dev/null && break; sleep 1; done; bash -c "exit 0"'
    install; logins ;;
  down)
    inside 'chattr -R -a /etc/secure/mariadb' 2> /dev/null
    docker rm -f $LAB; docker volume rm $LAB-docker $LAB-etc $LAB-data $LAB-backup; docker rmi $LAB; rm -rf /tmp/mariadb-local-tls ;;
  *) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
