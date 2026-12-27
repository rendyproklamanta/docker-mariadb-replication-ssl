#!/bin/bash

# Define color codes
YELLOW='\033[0;33m'
NC='\033[0m' # No Color (reset to default)

# Define the absolute path to the data directory
BASE_DIR="/var/lib/mariadb"
NODES_DIR="/var/lib/mariadb/nodes"
SERVICE_DIR="/var/lib/mariadb/services"
SERVICE_ALT_DIR="/var/lib/mariadb_services"
MARIADB_LOG_DIR="/var/log/mariadb"

DATA_DIR="/data/mariadb"
BACKUP_DIR="/backup/mariadb"
SECURE_DIR="/etc/secure/mariadb"
SHARED_VOLUME="" # Add ":z" if you using shared volume like /mnt blockstorage

# adding port to firewall
sudo ufw allow 60330
sudo ufw allow 58989

# init docker swarm
sudo docker swarm init

# Create network
sudo docker network create --driver overlay mariadb-network
sudo docker network create --driver overlay traefik-network

# CLONE : Check if the destination file/directory is exists (mariadb)
if [ -e "$BASE_DIR" ]; then
   echo "Error: Destination '$BASE_DIR' already exists. Move operation aborted. (OK)"
else
   sudo mkdir -p $BASE_DIR
   cd $BASE_DIR
   sudo git clone https://github.com/rendyproklamanta/docker-mariadb-replication-ssl.git . && [ -f scripts/active-master.sh ] || {
      echo "ERROR: could not clone the repo, or it is an older version than this script. The databases keep running as they are"
      cd / && sudo rm -rf $BASE_DIR # else the next start would not clone again
      exit 1
   }
fi

# Change atrributes
echo -e "${YELLOW}**** Changing attributes ****${NC}"
sudo chattr -R -a $SECURE_DIR

# Create Directory
echo -e "${YELLOW}**** Creating directory ****${NC}"
sudo mkdir -p $DATA_DIR && sudo chmod -R 755 $DATA_DIR
sudo mkdir -p $BACKUP_DIR && sudo chmod 700 $BACKUP_DIR # All data, only for root
sudo mkdir -p $SECURE_DIR && sudo chmod 700 $SECURE_DIR # Passwords and keys, only for root
sudo mkdir -p $SERVICE_ALT_DIR && sudo chmod -R 755 $SERVICE_ALT_DIR

# Create Directory MariaDB Log
sudo mkdir -p $MARIADB_LOG_DIR
sudo touch $MARIADB_LOG_DIR/general.log
sudo touch $MARIADB_LOG_DIR/slow.log
sudo chmod -R 777 $MARIADB_LOG_DIR

# Set directory
echo -e "${YELLOW}**** Setting directory ****${NC}"
sudo find "$BASE_DIR" -type f -exec sed -i "s|DATA_DIR_SET|$DATA_DIR|g" {} +
sudo find "$BASE_DIR" -type f -exec sed -i "s|BACKUP_DIR_SET|$BACKUP_DIR|g" {} +
sudo find "$BASE_DIR" -type f -exec sed -i "s|SECURE_DIR_SET|$SECURE_DIR|g" {} +
sudo find "$BASE_DIR" -type f -exec sed -i "s| SHARED_VOLUME_SET|$SHARED_VOLUME|g" {} +

# The secure directory only holds data: passwords, keys and certificates. The scripts that create them run from the repo.
# Earlier versions had copies of the scripts there, which were never updated
echo -e "${YELLOW}**** Preparing secure directory ****${NC}"
sudo mkdir -p $SECURE_DIR/env/{global,master,slave1} $SECURE_DIR/encryption $SECURE_DIR/tls
CHANGED_SCRIPTS=""
while read -r script; do
   if [ ! -f "$BASE_DIR/$script" ] || sudo cmp -s "$BASE_DIR/$script" "$SECURE_DIR/$script"; then
      sudo rm -f "$SECURE_DIR/$script"
   else
      sudo mv "$SECURE_DIR/$script" "$SECURE_DIR/$script.old"
      [[ $script != env/* ]] || CHANGED_SCRIPTS+=" $SECURE_DIR/$script.old" # the others only create what is missing
   fi
done < <(cd $SECURE_DIR && sudo find env encryption tls -name "*.sh" -type f)

# MOVE : Conf
echo -e "${YELLOW}**** Moving conf directory ****${NC}"
sudo rsync -a --delete $BASE_DIR/conf/ $SECURE_DIR/conf/

# load env file into the script's environment.
echo -e "${YELLOW}**** Set Up Environment ****${NC}"
source $BASE_DIR/env/global/global-env.sh
source $BASE_DIR/env/master/master-env.sh
source $BASE_DIR/env/slave1/slave1-env.sh

# Stopping all services
echo -e "${YELLOW}**** Stopping all services ****${NC}"
source $BASE_DIR/scripts/active-master.sh
ACTIVE_MASTER=${ACTIVE_MASTER:-$(find_active_master)} # The active master stays the same after the restart
sudo docker stack rm mariadb
for i in {1..90}; do
   [ -z "$(sudo docker ps -q -f "label=com.docker.stack.namespace=mariadb")" ] && break
   sleep 1
done

### !!IF YOUR TLS/SSL EXPIRED!!
### -----------------------------------------------------
### Generate a new one by uncomment below and do sudo ./start again

# ----------
#cd $SECURE_DIR/tls && sudo bash $BASE_DIR/tls/generate-new.sh
# ----------

# And execute start.sh
# cd /etc/init.d
# sudo ./start.sh

### After that commented again to prevent generate new SSL
# nano /etc/init.d/start.sh
# and execute sudo ./start.sh again
### ------------------------------------------------------


### GENERATE =======================================================================
# Initdb
echo -e "${YELLOW}**** Executing initdb ****${NC}"
source $BASE_DIR/scripts/initdb.sh

# Create sudo docker global-secret
echo -e "${YELLOW}**** Executing global-secret.sh ****${NC}"
source $BASE_DIR/env/global/global-secret.sh

# Generate encryption
echo -e "${YELLOW}**** Generating encryption ****${NC}"
cd $SECURE_DIR/encryption && source $BASE_DIR/encryption/generate.sh

# Set permission to directory TLS
sudo chmod -R 755 $SECURE_DIR/tls

# Generate CA certificate
echo -e "${YELLOW}**** Generating CA cert ****${NC}"
cd $SECURE_DIR/tls && source $BASE_DIR/tls/generate-ca.sh

# Generate CLIENT certificate
echo -e "${YELLOW}**** Generating Client cert ****${NC}"
cd $SECURE_DIR/tls && source $BASE_DIR/tls/generate-client.sh


### DEPLOY NODES =====================================================================
# In a new cluster the master starts alone and creates the databases. Later the nodes do not wait for each other:
# one that is damaged must not keep the other one down

# Deploy master
echo -e "${YELLOW}**** Deploy container ${HOST_MASTER} ****${NC}"
source $BASE_DIR/env/master/master-secret.sh
cd $SECURE_DIR/tls && source $BASE_DIR/tls/generate-master.sh
sudo mkdir -p $DATA_DIR/master && sudo chmod -R 755 $DATA_DIR/master  # Create directory data
sudo docker stack deploy --compose-file $NODES_DIR/master/docker-compose.yaml --detach=$CLUSTER_EXISTS mariadb

# Deploy slave1
echo -e "${YELLOW}**** Deploy container ${HOST_SLAVE1} ****${NC}"
source $BASE_DIR/env/slave1/slave1-secret.sh
cd $SECURE_DIR/tls && source $BASE_DIR/tls/generate-slave1.sh
sudo mkdir -p $DATA_DIR/slave1 && sudo chmod -R 755 $DATA_DIR/slave1  # Create directory data
sudo docker stack deploy --compose-file $NODES_DIR/slave1/docker-compose.yaml --detach=$CLUSTER_EXISTS mariadb


### DEPLOY SERVICES ===================================================================
echo '**** Deploy services ****'

# Deploy MaxScale. It connects the slave to the active master
echo -e "${YELLOW}**** Deploy maxscale container ****${NC}"
cd $SECURE_DIR/tls && source $BASE_DIR/tls/generate-maxscale.sh
source $SERVICE_DIR/maxscale/init.sh
sudo docker stack deploy --compose-file $SERVICE_DIR/maxscale/docker-compose.yaml --detach=false mariadb

# Deploy PMA
echo -e "${YELLOW}**** Deploy PMA container ****${NC}"
if [ -e "$SERVICE_ALT_DIR/pma" ]; then
   echo "Error: Destination '$SERVICE_ALT_DIR/pma' already exists. Move operation aborted. (OK)"
else
   sudo mv "$BASE_DIR/services/pma" "$SERVICE_ALT_DIR/pma"
   echo "Moved '$BASE_DIR/services/pma' to '$SERVICE_ALT_DIR/pma'."
fi
sudo docker stack deploy --compose-file $SERVICE_ALT_DIR/pma/docker-compose.yaml --detach=false mariadb

# Deploy backup
echo -e "${YELLOW}**** Deploy backup container ****${NC}"
sudo docker stack deploy --compose-file $SERVICE_DIR/backup/docker-compose.yaml --detach=false mariadb


### ADDITIONAL COMMANDS ===================================================================
# Enable startup service
echo -e "${YELLOW}**** Set auto startup mariadb service ****${NC}"
sudo rsync -a --delete $BASE_DIR/mariadb-repl.service /etc/systemd/system/mariadb-repl.service
sudo systemctl daemon-reload
sudo systemctl enable mariadb-repl.service

# Removing unnecessary files
echo -e "${YELLOW}**** Removing files ****${NC}"
sudo rm -rf $BASE_DIR

# Change atrributes
echo -e "${YELLOW}**** Changing attributes ****${NC}"
sudo chattr -R +a $SECURE_DIR

## Show list secrets
echo -e "${YELLOW}**** Secrets list ****${NC}"
sudo docker secret ls

# Changes that were made in the old copies do not count anymore
[ -z "$CHANGED_SCRIPTS" ] || echo "WARNING: these scripts differ from the repo and are not used anymore:$CHANGED_SCRIPTS"
