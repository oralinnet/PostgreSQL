# Create Multiple PostgreSQL Clusters on Ubuntu Server 24.04

Each cluster gets its own config directory, data directory, port, log file and systemd unit. Only the binaries are shared.

## 1. Prerequisites

Install the PostgreSQL 16 binaries without an automatic `main` cluster:

```bash
sudo apt update
sudo apt install -y postgresql-common
echo "create_main_cluster = false" | sudo tee -a /etc/postgresql-common/createcluster.conf
sudo apt install -y postgresql-16 postgresql-client-16 postgresql-contrib
pg_lsclusters    # should print nothing
```

If a `main` cluster already exists and holds no data you need:

```bash
sudo systemctl disable --now postgresql@16-main
sudo pg_dropcluster 16 main
```

## 2. Plan the layout

| Cluster | Port | Data directory          |
|---------|------|-------------------------|
| main    | 5432 | `/data/pgsql/16/main`   |
| app1    | 5433 | `/data/pgsql/16/app1`   |
| app2    | 5434 | `/data/pgsql/16/app2`   |

Rules:

- Every cluster needs a unique port.
- Every cluster needs its own data directory.
- Total `shared_buffers` of all clusters must fit within RAM (leave room for `work_mem` and OS cache).

## 3. Prepare data directories

```bash
sudo mkdir -p /data/pgsql/16/{main,app1,app2}
sudo chown -R postgres:postgres /data/pgsql
sudo chmod 700 /data/pgsql/16/{main,app1,app2}
```

## 4. Create the clusters

```bash
sudo pg_createcluster 16 main --port=5432 --datadir=/data/pgsql/16/main -- --data-checksums
sudo pg_createcluster 16 app1 --port=5433 --datadir=/data/pgsql/16/app1 -- --data-checksums
sudo pg_createcluster 16 app2 --port=5434 --datadir=/data/pgsql/16/app2 -- --data-checksums
```

Everything after `--` is passed to `initdb`. If `--port` is omitted, the next free port is chosen automatically.

## 5. Start and enable

```bash
sudo systemctl enable --now postgresql@16-main
sudo systemctl enable --now postgresql@16-app1
sudo systemctl enable --now postgresql@16-app2
pg_lsclusters
```

All clusters should show `online`.

## 6. What is created per cluster

| Item            | Path                                              |
|-----------------|---------------------------------------------------|
| Config dir      | `/etc/postgresql/16/<cluster>/`                   |
| postgresql.conf | `/etc/postgresql/16/<cluster>/postgresql.conf`    |
| pg_hba.conf     | `/etc/postgresql/16/<cluster>/pg_hba.conf`        |
| pg_ident.conf   | `/etc/postgresql/16/<cluster>/pg_ident.conf`      |
| start.conf      | `/etc/postgresql/16/<cluster>/start.conf`         |
| Data dir        | your `--datadir` (default `/var/lib/postgresql/16/<cluster>`) |
| Log             | `/var/log/postgresql/postgresql-16-<cluster>.log` |
| Systemd unit    | `postgresql@16-<cluster>`                         |
| Unix socket     | `/var/run/postgresql/.s.PGSQL.<port>`             |

Cluster-specific values written into each `postgresql.conf`:

```
data_directory = '/data/pgsql/16/app1'
hba_file = '/etc/postgresql/16/app1/pg_hba.conf'
ident_file = '/etc/postgresql/16/app1/pg_ident.conf'
external_pid_file = '/var/run/postgresql/16-app1.pid'
port = 5433
cluster_name = '16/app1'
```

## 7. Connect to a specific cluster

```bash
sudo -u postgres psql -p 5432
sudo -u postgres psql -p 5433
sudo -u postgres psql --cluster 16/app2
```

Set a default cluster for the postgres user in `~/.bash_profile`:

```bash
export PGCLUSTER=16/app1
```

## 8. Configure each cluster separately

```bash
sudo nano /etc/postgresql/16/app1/postgresql.conf
sudo nano /etc/postgresql/16/app1/pg_hba.conf
sudo systemctl restart postgresql@16-app1
```

Typical per-cluster settings:

```
listen_addresses = '*'
shared_buffers = 2GB
effective_cache_size = 6GB
work_mem = 16MB
maintenance_work_mem = 512MB
max_connections = 100
```

Remote access rule in `pg_hba.conf`:

```
host    appdb    appuser    10.0.0.0/24    scram-sha-256
```

`pg_hba.conf` changes need only a reload:

```bash
sudo systemctl reload postgresql@16-app1
```

## 9. Create users and databases per cluster

Roles and databases live inside each cluster. They are not shared.

```bash
sudo -u postgres psql -p 5433 -c "CREATE USER appuser WITH PASSWORD 'StrongPass';"
sudo -u postgres psql -p 5433 -c "CREATE DATABASE appdb OWNER appuser;"
```

## 10. Firewall

```bash
sudo ufw allow from 10.0.0.0/24 to any port 5433 proto tcp
```

## 11. Manage clusters

```bash
pg_lsclusters
sudo systemctl status postgresql@16-app1
sudo systemctl restart postgresql@16-app2
sudo pg_ctlcluster 16 app1 reload
tail -f /var/log/postgresql/postgresql-16-app1.log
```

## 12. Different major version on the same server

```bash
sudo apt install -y postgresql-15
sudo pg_createcluster 15 legacy --port=5435 --datadir=/data/pgsql/15/legacy -- --data-checksums
sudo systemctl enable --now postgresql@15-legacy
```

## 13. Remove a cluster

```bash
sudo systemctl disable --now postgresql@16-app1
sudo pg_dropcluster 16 app1
```

This deletes the cluster's config directory, data directory and log. Check twice before running it.

## 14. Troubleshooting

| Problem | Fix |
|---|---|
| `Error: cluster configuration already exists` | A cluster with that name and version exists. Use a different name or drop it first. |
| Address already in use | Two clusters share a port. Change `port` in the cluster's `postgresql.conf`. |
| Permission denied on data dir | Owner must be `postgres`, mode `700`. |
| Cluster will not start | Read `/var/log/postgresql/postgresql-16-<cluster>.log`. |
| Wrong cluster in client tools | Pass `-p <port>` or set `PGCLUSTER`. |
| Not starting after reboot | Check `/etc/postgresql/16/<cluster>/start.conf` is `auto` and the `/data` mount is in `/etc/fstab`. |
