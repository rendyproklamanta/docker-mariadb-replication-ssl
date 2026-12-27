# MariaDB replication using MaxScale (SSL)

![img](tls-mariadb-maxscale.jpg)

## Prerequisite

- Ubuntu 22.04
- [Traefik](https://github.com/rendyproklamanta/docker-swarm-traefik) (optional: for domain pointing to service like PMA, maxscale)

## Stacks

- MariaDB 11.x
- Docker Swarm
- Maxscale 24.02
- PhpMyAdmin

## Extra Features

- ✅ [Encryption at Transport](https://mariadb.com/kb/en/securing-connections-for-client-and-server)
- ✅ [Encryption at Rest](https://mariadb.com/kb/en/data-at-rest-encryption-overview/)
- ✅ Backup scheduled by cron
- ✅ [Automatic failover, and the old master syncs itself when it comes back](#failover-and-sync)

## Optional Features

- [Backup to S3](https://github.com/rendyproklamanta/docker-mysql-backup-s3)
- [User password rotation](https://github.com/rendyproklamanta/docker-mysql-credential-rolling) - to prevent credential leaks

## Servers

- Master
- Slave1

## Steps

## Create Network
```sh
docker network create --driver overlay mariadb-network
```

## Create dir and clone

```shell
sudo mkdir -p /var/lib/mariadb
cd /var/lib/mariadb
sudo git clone https://github.com/rendyproklamanta/docker-mariadb-replication-ssl.git .
```

## Change domain PMA

```shell
sudo nano /var/lib/mariadb/services/pma/docker-compose.yaml 
```


## Move start.sh to safety place

```shell
cd /var/lib/mariadb
sudo mv mariadb-start.sh /etc/init.d/mariadb-start.sh
```

## Set permission and start the mariadb service

```shell
cd /etc/init.d
sudo chmod +x mariadb-start.sh && sudo ./mariadb-start.sh
```

- Test reboot :

```shell
sudo reboot
```

- Check service status after reboot :

```shell
sudo journalctl -u mariadb-repl.service
```

---


## Credential dirs

- Get the credential and certs to connect from client (required)

```sh
cd /etc/secure/mariadb
```

## Access

- Access database using PMA

> We recomend using domain for PMA to enable SSL with traefik

```shell
Link : http://[YOUR_IP_ADDRESS]:8000 OR https://pma.secure.domain.com 
user : super_adm
pass : SUPERADMIN_PASSWORD_SET
```

- Access using Mysql-client like workbench, navicat, etc..

```shell
host : [YOUR_IP_ADDRESS]
user : super_adm
pass : SUPERADMIN_PASSWORD_SET
port : 60330
```

- Access MaxScale web UI

```shell
Link : https://[YOUR_IP_ADDRESS]:58989
```

The address must start with `https://`. There is no domain, so the browser warns once that it does not know the certificate: choose "Advanced" and continue.

The browser asks for the login of basic auth first, then MaxScale asks for its own. Both are random and saved in one file:

```shell
sudo cat /etc/secure/mariadb/env/global/maxscale-gui.saved
```

To change a login, edit that file and run `mariadb-start.sh` again. Run `sudo chattr -R -a /etc/secure/mariadb` first, else the file can not be changed. Changes made in the GUI itself are temporary.

- Host & Port List

```shell
Maxscale
host : mariadb_maxscale
port : 60330
---------------------------
Master
host : mariadb_master
port : 3301
---------------------------
Slave1
host : mariadb_slave1
port : 3302
```

---

## Failover and sync

All of this happens by itself, there is no script to run:

| Situation | What happens |
| --- | --- |
| The master goes down | After about 15 seconds the slave becomes the active master. When the master does not crash but freezes, or its network drops everything, this takes about 45 seconds |
| The old master comes back | It starts read-only, follows the active master and catches up |
| It can not catch up, because its GTID differs or the binlogs it needs are gone | It saves the transactions that only it has to a file, then copies all databases from the active master |
| Its server does not start anymore, because a crash has damaged the files | It copies all databases from the active master. The damaged files stay in the folder `.replaced` of its data directory |
| A node has an empty data directory | It copies all databases from the other node |
| The master goes down while the slave is outdated, for example because it was down too | The slave waits for the master. It does not become the active master with old data |
| All nodes restart at the same time | The last active master becomes the active master again. If it is not back after 2 minutes, the slave takes over |

Good to know:

- **The active master is always right.** Transactions that exist only on the old master are not merged, they are saved in `/backup/mariadb/orphaned-transactions`. Show them with `zcat FILE | grep '^###'`
- A commit is confirmed to the application after the slave has received it. If the slave does not respond, the master waits up to 10 seconds and then continues alone. Only transactions from that period can end up in such a file, or the last ones before a crash of both nodes when the slave had to take over alone
- A copy needs free space on the data disk: the size of the databases + 10% + 1 GB. The old data is deleted after the copy has been tested
- When the binlogs of the old master do not go back far enough to save its transactions in a file, all its old files stay in the folder `.replaced` of its data directory, just like damaged files. Delete this folder when you do not need it anymore, a node keeps old files only once
- Scheduled events run on the active master only

Useful commands:

```shell
# Who is the active master, and is the slave in sync?
sudo bash -c 'source /etc/secure/mariadb/env/global/maxscale-gui.saved
  docker exec $(docker ps -q -f name=mariadb_maxscale) maxctrl -h 127.0.0.1:58989 -u $MAXSCALE_ADMIN_USERNAME -p $MAXSCALE_ADMIN_PASSWORD list servers'

# What did a node do by itself?
docker service logs mariadb_master 2>&1 | grep -F '[node]'

# Force a full copy on the slave (ignored by the active master)
docker exec $(docker ps -q -f name=mariadb_slave1) touch /var/lib/mysql/resync.request

# No active master after a restart? This tells which node the start script waits for
sudo journalctl -u mariadb-repl -n 20

# Choose the active master yourself, this restarts all services
sudo ACTIVE_MASTER=mariadb_slave1 /etc/init.d/mariadb-start.sh
```

A node never throws away data that exists nowhere else. When it can not go on without that, it waits, and its log tells what to do. An example is a master whose data is lost for good, while the slave is outdated and waits for it. This lets the master copy the slave, transactions the slave never received are gone then:

```shell
docker service scale mariadb_master=0
sudo mv /data/mariadb/master /data/mariadb/master.lost && sudo mkdir /data/mariadb/master
docker service scale mariadb_master=1
```

### Update an existing installation

`/etc/init.d/mariadb-start.sh` is a copy that does not update itself. Replace it and run it while the databases are running, so it can see which node is the active master:

```shell
# Make a backup first
sudo curl -fo /etc/init.d/mariadb-start.sh https://raw.githubusercontent.com/rendyproklamanta/docker-mariadb-replication-ssl/main/mariadb-start.sh
sudo chmod +x /etc/init.d/mariadb-start.sh
sudo /etc/init.d/mariadb-start.sh
```

The scripts in `/etc/secure/mariadb/env`, `tls` and `encryption` are not used anymore, they now run from the repo. The passwords, keys and certificates stay. If you have changed one of those scripts, it is kept as `.sh.old` and the output ends with a warning: make the same change in your repo.

The databases are down while the services restart. The active master keeps its data, the other node then makes a full copy once.

If both nodes have transactions the other one never received, and the log of MaxScale does not prove which node your applications have used, the script stops and asks. The databases stay read-only until you run it again with the command it prints.

### Convert MyISAM tables to InnoDB

A full copy blocks writes to MyISAM tables while it reads them, InnoDB tables stay writable. [scripts/convert-to-innodb.sh](scripts/convert-to-innodb.sh) converts them one by one on the active master, and waits for the slave after every table. Both nodes must run with this version. Make a backup first:

```shell
curl -fO https://raw.githubusercontent.com/rendyproklamanta/docker-mariadb-replication-ssl/main/scripts/convert-to-innodb.sh

# Only show what would happen
sudo bash convert-to-innodb.sh

# Convert one table or database, or everything that can be converted
sudo bash convert-to-innodb.sh --run shop.orders
sudo bash convert-to-innodb.sh --run
```

- Applications can write during the conversion. The slave can fall behind while it converts a big table
- These tables are skipped and stay as they are: rows that are too wide for InnoDB, an `AUTO_INCREMENT` column that is not the first one of an index, not enough disk space, and a `FULLTEXT` index. Convert the last kind with `--fulltext`, searching can give other results then
- Check your application first: MyISAM ignores transactions. Code that starts one and forgets the `COMMIT` loses its changes with InnoDB

### Test

[tests/failover-test.sh](tests/failover-test.sh) simulates crashes, network problems and lost disks with the files of this repository. It only needs Docker, and does not touch a running installation:

```shell
bash tests/failover-test.sh
```

---

## Security

| User | For | Rights |
| --- | --- | --- |
| `super_usr` | Applications | All data, but no `DELETE` and `DROP`, and nothing on the server itself like `CHANGE MASTER` or creating users |
| `super_adm` | Administrators and the backup | Everything |
| `max_usr` | MaxScale only | Failover. The nodes only accept it with the certificate of MaxScale, and MaxScale does not accept it from clients |
| `repl` | The nodes only | Replication |

- **Replication only comes from the other node.** Every 3 seconds a node looks for connections to another server, removes them and writes `WARNING: replication from ... was removed` to its log. When you see that and it was not you, somebody has the password of an administrator
- Passwords, certificates and keys are in `/etc/secure/mariadb` and backups in `/backup/mariadb`, only root can read them. A container only gets the files it needs, and never the key of the CA
- The ports of Docker ignore `ufw`. Close port `60330` in the firewall of your provider for everybody except your applications, and `58989` (the GUI of MaxScale) for everybody except your own addresses
- PMA: with a domain, remove the `ports` in `/var/lib/mariadb_services/pma/docker-compose.yaml`. Port 8000 has no https, and does not ask for basic auth

---

## How to connect from application to server using SSL

- Copy `ca-cert.pem`, `client-cert.pem` and `client-key.pem` to your application. Leave the other *.pem files on the server, the keys of the CA and the nodes are secret

- Example fo use (CI3 database.php)

```php
$db['default'] = array(
   ... # Other configs
   'encrypt' => array(
      'ssl_verify'  => FALSE,
      'ssl_ca'      => realpath('./application/third_party/db_certs/ca-cert.pem'),
      'ssl_key'     => realpath('./application/third_party/db_certs/client-key.pem'),
      'ssl_cert'    => realpath('./application/third_party/db_certs/client-cert.pem'),
    ),
)
```

## SQL Commands to check SSL

```shell
SHOW VARIABLES LIKE '%ssl%';
SHOW STATUS LIKE 'ssl_server_not%';
```

## Table encryption

- Encrypt table

```sql
ALTER TABLE table_name
ENCRYPTED=YES;
```

- Test encryption is ON

```sql
SELECT A.NAME, B.ENCRYPTION_SCHEME FROM information_schema.INNODB_TABLESPACES_ENCRYPTION B 
JOIN information_schema.INNODB_SYS_TABLES A ON A.SPACE = B.SPACE;
```
