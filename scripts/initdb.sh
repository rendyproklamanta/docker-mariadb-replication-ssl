#!/bin/bash

sudo mkdir -p $BASE_DIR/scripts/initdb

# The user for applications can do everything with their data, except DELETE and DROP. It has no rights on the server itself, like
# CHANGE MASTER or creating users. The grant on mysql hides the passwords: MariaDB only uses the grant with the best matching name
APP_GRANTS="GRANT SELECT, INSERT, UPDATE, CREATE, ALTER, INDEX, REFERENCES, CREATE TEMPORARY TABLES, LOCK TABLES, EXECUTE,
      CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE, SHOW CREATE ROUTINE, EVENT, TRIGGER
   ON \`%\`.* TO '$SUPERUSER_USERNAME'@'%';
GRANT CREATE TEMPORARY TABLES ON mysql.* TO '$SUPERUSER_USERNAME'@'%';"

# Generate the init.sql file for user replica
sudo tee "$BASE_DIR/scripts/initdb/01-init.sql" > /dev/null <<EOF
-- Set the global time zone
SET GLOBAL time_zone = '$TIMEZONE';

-- Create replication user if it doesn't exist
CREATE USER IF NOT EXISTS '$REPL_USERNAME'@'%' IDENTIFIED BY '$REPL_PASSWORD' REQUIRE SSL;
ALTER USER '$REPL_USERNAME'@'%' IDENTIFIED BY '$REPL_PASSWORD';

-- Grant replication slave privileges to the user
GRANT REPLICATION SLAVE ON *.* TO '$REPL_USERNAME'@'%';

-- Create new user for super admin
CREATE USER IF NOT EXISTS '$SUPERADMIN_USERNAME'@'%' IDENTIFIED BY '$SUPERADMIN_PASSWORD' REQUIRE SSL;
GRANT ALL PRIVILEGES ON *.* TO '$SUPERADMIN_USERNAME'@'%' WITH GRANT OPTION;

-- Create new user for app and limit privilege
CREATE USER IF NOT EXISTS '$SUPERUSER_USERNAME'@'%' IDENTIFIED BY '$SUPERUSER_PASSWORD' REQUIRE SSL;
$APP_GRANTS

-- Lock user root for remote access for security
ALTER USER 'root'@'%' ACCOUNT LOCK;

-- Apply the privilege changes
FLUSH PRIVILEGES;
EOF

# The rights of MaxScale and the applications. Existing installations get them from scripts/active-master.sh, at every start
sudo tee "$BASE_DIR/scripts/initdb/02-rights.sql" > /dev/null <<EOF
-- This user can run CHANGE MASTER, so only MaxScale itself can log in with it, the password is not enough:
-- the nodes want the certificate that only its container has, and MaxScale does not accept clients that use ed25519
CREATE USER IF NOT EXISTS '$MAXSCALE_USERNAME'@'%';
ALTER USER '$MAXSCALE_USERNAME'@'%' IDENTIFIED VIA ed25519 USING PASSWORD('$MAXSCALE_PASSWORD') REQUIRE SUBJECT '/CN=mariadb_maxscale';
GRANT SELECT ON mysql.* TO '$MAXSCALE_USERNAME'@'%';
GRANT BINLOG ADMIN, BINLOG MONITOR, CONNECTION ADMIN, EVENT, PROCESS, READ_ONLY ADMIN, RELOAD, REPLICA MONITOR, REPLICATION MASTER ADMIN,
      REPLICATION REPLICA, REPLICATION REPLICA ADMIN, SET USER, SHOW DATABASES
   ON *.* TO '$MAXSCALE_USERNAME'@'%';

-- Before this version the user for applications was almost an administrator
DELIMITER //
BEGIN NOT ATOMIC
   IF EXISTS (SELECT 1 FROM information_schema.user_privileges WHERE grantee = "'$SUPERUSER_USERNAME'@'%'"
         AND privilege_type IN ('REPLICATION SLAVE ADMIN', 'SUPER', 'CREATE USER')) THEN
      REVOKE ALL PRIVILEGES, GRANT OPTION FROM '$SUPERUSER_USERNAME'@'%';
      $APP_GRANTS
   END IF;
END //
DELIMITER ;
EOF

echo -e "${YELLOW}**** init.sql file generated successfully to ${BASE_DIR}/scripts ****${NC}"

sudo rsync -a --delete $BASE_DIR/scripts/initdb/ $SECURE_DIR/initdb/ # Moving initdb to secure_dir

# How the nodes connect to each other (conf/node-entrypoint.sh)
sudo tee "$SECURE_DIR/conf/repl.cnf" > /dev/null <<EOF
[client]
user = $REPL_USERNAME
password = $REPL_PASSWORD
connect-timeout = 3
ssl-ca = /etc/my.cnf.d/tls/ca-cert.pem
ssl-cert = /etc/my.cnf.d/tls/client-cert.pem
ssl-key = /etc/my.cnf.d/tls/client-key.pem
ssl-verify-server-cert
EOF
sudo chmod 600 "$SECURE_DIR/conf/repl.cnf"

# Only a new cluster starts with empty databases. Later a master without data has to copy the slave
CLUSTER_EXISTS=false
if sudo test -d "$DATA_DIR/master/mysql" || sudo test -d "$DATA_DIR/slave1/mysql"; then
   CLUSTER_EXISTS=true
   sudo sed -i 's|NODE_BOOTSTRAP: "true"|NODE_BOOTSTRAP: "false"|' "$BASE_DIR/nodes/master/docker-compose.yaml"
fi
