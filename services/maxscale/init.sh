#!/bin/bash

# Create log
echo -e "${YELLOW}**** Create log maxscale ****${NC}"
sudo mkdir -p /var/log/maxscale
sudo touch /var/log/maxscale/maxscale.log
sudo chmod -R 777 /var/log/maxscale/maxscale.log

# Log rotation (checked hourly so maxsize is enforced within the day)
echo -e "${YELLOW}**** Setup logrotate maxscale ****${NC}"
sudo install -o root -g root -m 0644 $SERVICE_DIR/maxscale/logrotate/maxscale /etc/logrotate.d/maxscale
echo "0 * * * * root /usr/sbin/logrotate /etc/logrotate.d/maxscale" | sudo tee /etc/cron.d/maxscale-logrotate > /dev/null
sudo chmod 0644 /etc/cron.d/maxscale-logrotate

# Replace text
echo -e "${YELLOW}**** Replace maxscale password ****${NC}"
sudo find "$BASE_DIR" -type f -exec sed -i "s|MAXSCALE_PASSWORD_SET|$MAXSCALE_PASSWORD|g" {} +
sudo find "$BASE_DIR" -type f -exec sed -i "s|MAXSCALE_PORT_SET|$MAXSCALE_PORT|g" {} +
sudo find "$BASE_DIR" -type f -exec sed -i "s|REPL_PASSWORD_SET|$REPL_PASSWORD|g" {} +

# Login of the MaxScale GUI and maxctrl. The default one (admin / mariadb) is known to everybody
echo -e "${YELLOW}**** Login of the MaxScale GUI ****${NC}"
GUI_ENV="$SECURE_DIR/env/global/maxscale-gui.saved"
if [ -f "$GUI_ENV" ]; then
   source "$GUI_ENV"
else
   random_password() { tr -dc 'A-Za-z0-9' < /dev/urandom | head -c32; }
   MAXSCALE_ADMIN_USERNAME=admin
   MAXSCALE_ADMIN_PASSWORD=$(random_password)
   MAXSCALE_GUI_AUTH_USERNAME=max_gui
   MAXSCALE_GUI_AUTH_PASSWORD=$(random_password)
fi
sudo tee "$GUI_ENV" > /dev/null <<EOF
# First the browser asks for this one (basic auth)
MAXSCALE_GUI_AUTH_USERNAME="$MAXSCALE_GUI_AUTH_USERNAME"
MAXSCALE_GUI_AUTH_PASSWORD="$MAXSCALE_GUI_AUTH_PASSWORD"
# Then the login form of MaxScale for this one, also for maxctrl
MAXSCALE_ADMIN_USERNAME="$MAXSCALE_ADMIN_USERNAME"
MAXSCALE_ADMIN_PASSWORD="$MAXSCALE_ADMIN_PASSWORD"
EOF
# "MXS" is the salt that MaxScale uses itself
sudo mkdir -p $DATA_DIR/maxscale
sudo tee "$DATA_DIR/maxscale/passwd" > /dev/null <<EOF
[{"name":"$MAXSCALE_ADMIN_USERNAME","account":"admin","password":"$(openssl passwd -6 -salt MXS -stdin <<< "$MAXSCALE_ADMIN_PASSWORD")"}]
EOF
sudo chown 997:995 "$DATA_DIR/maxscale/passwd" && sudo chmod 600 "$DATA_DIR/maxscale/passwd" # user maxscale in the container
# Its own certificate, because there is no domain. Browsers do not like one that is valid for longer than 825 days
GUI_DIR="$SECURE_DIR/maxscale_gui"
sudo mkdir -p "$GUI_DIR"
if ! sudo openssl x509 -in "$GUI_DIR/cert.pem" -noout -checkend $((90 * 86400)) &> /dev/null; then
   GUI_NAMES=$(for ip in $(hostname -I 2> /dev/null); do printf ',IP:%s' "$ip"; done)
   sudo openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=MaxScale GUI" -addext "subjectAltName=DNS:mariadb_maxscale$GUI_NAMES" \
      -addext "extendedKeyUsage=serverAuth" -keyout "$GUI_DIR/key.pem" -out "$GUI_DIR/cert.pem" 2> /dev/null
fi
sudo tee "$GUI_DIR/traefik.yaml" > /dev/null <<EOF
http:
  routers:
    gui:
      rule: PathPrefix(\`/\`)
      middlewares: [password]
      service: maxscale
      tls: {}
    # The login form of the GUI uses the same header as basic auth, so this one path can not have it. It only gives a cookie to
    # who knows the password of the GUI, and that is useless without basic auth
    login:
      rule: Path(\`/auth\`)
      priority: 100
      middlewares: [limit]
      service: maxscale
      tls: {}
  middlewares:
    password:
      basicAuth:
        users: ["$MAXSCALE_GUI_AUTH_USERNAME:$(openssl passwd -apr1 -stdin <<< "$MAXSCALE_GUI_AUTH_PASSWORD")"]
        removeHeader: true
    limit:
      rateLimit: { average: 10, period: 1m, burst: 10 }
  services:
    maxscale:
      loadBalancer:
        servers: [{ url: "http://mariadb_maxscale:58989" }]
tls:
  stores:
    default:
      defaultCertificate: { certFile: /etc/gui/cert.pem, keyFile: /etc/gui/key.pem }
EOF
sudo chmod -R go= "$GUI_DIR"

# Only root can read passwords and keys on this server. Containers do not need the directory itself, only the files they mount.
# The keys of the servers are only for their own user in the container. No container needs the key of the CA
sudo chmod 700 $SECURE_DIR
sudo chmod 600 $SECURE_DIR/tls/ca-key.pem $SECURE_DIR/tls/{master-server,slave1-server,maxscale}-key.pem
sudo chown 999:999 $SECURE_DIR/tls/{master-server,slave1-server}-key.pem
sudo chown 997:995 $SECURE_DIR/tls/maxscale-key.pem

# MOVE : Conf
echo -e "${YELLOW}**** Moving maxscale conf directory ****${NC}"
sudo rsync -a --delete $SERVICE_DIR/maxscale/conf/ $SECURE_DIR/conf/maxscale/

# All nodes started read-only
echo -e "${YELLOW}**** Open the active master ****${NC}"
source $BASE_DIR/scripts/active-master.sh
open_active_master
