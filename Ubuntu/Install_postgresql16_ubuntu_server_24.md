# Installing PostgreSQL 16 on Ubuntu

A step-by-step guide to installing **PostgreSQL 16** on Ubuntu and setting it up for real use: database users, a database, remote access, and an optional **custom data directory** (for example on a separate disk mounted at `/data`).

The guide has two ways to install:

| Method | Use it when |
|---|---|
| [A. Quick install](#method-a--quick-install-default-location) | You're fine with the default data location `/var/lib/postgresql/16/main`. |
| [B. Custom data directory](#method-b--install-with-a-custom-data-directory) | You want data (and optionally WAL) on a dedicated disk, with data checksums turned on. |

---

## Prerequisites

- Ubuntu **24.04 LTS** (Noble). Its standard repositories ship PostgreSQL 16.
- A user with `sudo` rights.
- Optional: a disk mounted at `/data` (and `/wal`) if you follow Method B.

> **On Ubuntu 22.04 or older?** The standard repositories there have an older major version (22.04 ships PostgreSQL 14). Add the official PostgreSQL (PGDG) repository first, then follow the steps below:
>
> ```bash
> sudo apt install -y postgresql-common
> sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh
> ```

---

## Method A — Quick install (default location)

### 1. Install the packages

```bash
sudo apt update
sudo apt install -y postgresql postgresql-contrib
```

- `postgresql`: the server, plus the client and a default cluster called `main`.
- `postgresql-contrib`: extra extensions such as `pg_stat_statements`, `uuid-ossp`, `pgcrypto`, `hstore` and others.

### 2. Check the installation

```bash
psql --version                     # expect: psql (PostgreSQL) 16.x
sudo systemctl status postgresql   # the service should be active
pg_lsclusters                      # lists clusters, their port, status and data directory
```

Example `pg_lsclusters` output:

```
Ver Cluster Port Status Owner    Data directory              Log file
16  main    5432 online postgres /var/lib/postgresql/16/main /var/log/postgresql/postgresql-16-main.log
```

### 3. (If needed) Create the cluster by hand

If `pg_lsclusters` prints nothing, no cluster was created. Create one and start it:

```bash
ls /etc/postgresql/                         # check which versions have config folders
sudo pg_createcluster 16 main
sudo systemctl enable --now postgresql@16-main
pg_lsclusters
ls /etc/postgresql/16/main/                 # postgresql.conf, pg_hba.conf, ...
```

Now go to [Create users and a database](#create-users-and-a-database).

---

## Method B — Install with a custom data directory

This method installs only the binaries, stops Ubuntu from creating the default cluster on its own, and then creates the cluster in a folder you choose with **data checksums** turned on.

### 1. Turn off automatic cluster creation

```bash
sudo apt update
sudo apt install -y postgresql-common
echo "create_main_cluster = false" | sudo tee -a /etc/postgresql-common/createcluster.conf
```

Check that the setting is active:

```bash
grep -v '^#' /etc/postgresql-common/createcluster.conf | grep create_main
# create_main_cluster = false
```

### 2. Install only the binaries

```bash
sudo apt install -y postgresql-16 postgresql-client-16 postgresql-contrib
pg_lsclusters
```

`pg_lsclusters` should print **nothing**. If a `main` cluster shows up anyway, and it holds **no data you need**, remove it:

```bash
sudo systemctl disable --now postgresql@16-main
sudo pg_dropcluster 16 main
```

> ⚠️ `pg_dropcluster` permanently deletes that cluster's data directory.

### 3. Prepare the new data location

```bash
sudo mkdir -p /data/pgsql/16/main
sudo chown -R postgres:postgres /data/pgsql
sudo chmod 700 /data/pgsql/16/main
```

PostgreSQL won't start unless the `postgres` user owns the data directory and its permissions are `700` (or `750`).

### 4. Create the cluster in the custom location

```bash
sudo pg_createcluster 16 main --datadir=/data/pgsql/16/main -- --data-checksums
sudo systemctl enable --now postgresql@16-main
pg_lsclusters
```

Anything after the `--` goes straight to `initdb`. `--data-checksums` turns on page checksums, which catch corruption on disk. You can only choose this when the cluster is created.

`pg_lsclusters` should now show `/data/pgsql/16/main` in the **Data directory** column.

#### Optional: put WAL on a separate (faster) disk

Do this **instead of** step 4 (or drop the cluster first) if you want the write-ahead log on its own disk:

```bash
sudo mkdir -p /wal/pgsql/16
sudo chown postgres:postgres /wal/pgsql/16
sudo chmod 700 /wal/pgsql/16

sudo pg_createcluster 16 main --datadir=/data/pgsql/16/main -- --data-checksums --waldir=/wal/pgsql/16/pg_wal
sudo systemctl enable --now postgresql@16-main
```

### 5. Check the result

```bash
sudo -u postgres psql -c "SHOW data_directory;"
sudo -u postgres psql -c "SHOW config_file;"
sudo -u postgres psql -c "SHOW data_checksums;"   # should say: on
```

### Where everything goes

| Item | Path |
|---|---|
| Data | `/data/pgsql/16/main` |
| Config (`postgresql.conf`, `pg_hba.conf`, `pg_ident.conf`) | `/etc/postgresql/16/main/` |
| Log | `/var/log/postgresql/postgresql-16-main.log` |
| WAL (if separate) | `/wal/pgsql/16/pg_wal` |

> On Debian/Ubuntu the config files sit in `/etc/postgresql/`, **not** in the data directory.

---

## Create users and a database

Open the PostgreSQL shell as the `postgres` superuser:

```bash
sudo -u postgres psql
```

Then run:

```sql
-- Set a password for the superuser
ALTER USER postgres PASSWORD 'StrongPassword';

-- Create an application user and a database it owns
CREATE USER appuser WITH PASSWORD 'AppPassword';
CREATE DATABASE appdb OWNER appuser;

\q
```

> 🔐 Replace `StrongPassword` and `AppPassword` with your own strong passwords. Never commit real passwords to a repository.

---

## Allow remote connections (optional)

Out of the box PostgreSQL listens only on `localhost`. To let other machines connect:

**1. Choose which addresses to listen on.** In `/etc/postgresql/16/main/postgresql.conf`:

```conf
listen_addresses = '*'        # or a specific server IP
```

**2. Allow clients to sign in.** Add a line to `/etc/postgresql/16/main/pg_hba.conf`:

```conf
# TYPE  DATABASE  USER     ADDRESS        METHOD
host    appdb     appuser  10.0.0.0/24    scram-sha-256
```

**3. Restart and open the firewall** (in this example only the `10.0.0.0/24` subnet is allowed):

```bash
sudo systemctl restart postgresql
sudo ufw allow from 10.0.0.0/24 to any port 5432 proto tcp
```

**4. Test from a client machine:**

```bash
psql -h <server-ip> -U appuser -d appdb
```

---

## Create Bash profile for postgresql 

```bash 
sudo -u postgres tee /var/lib/postgresql/.bash_profile > /dev/null <<'EOF'
# ~/.bash_profile for postgres user

# Load .bashrc if present
[ -f ~/.bashrc ] && . ~/.bashrc

# PostgreSQL environment
export PGVERSION=16
export PGBIN=/usr/lib/postgresql/$PGVERSION/bin
export PGDATA=/data/pgsql/16/main
export PGPORT=5432
export PGHOST=/var/run/postgresql
export PGDATABASE=postgres

export PATH=$PGBIN:$PATH

# Aliases
alias pgstatus='pg_lsclusters'
alias pgstart='sudo systemctl start postgresql@16-main'
alias pgstop='sudo systemctl stop postgresql@16-main'
alias pgrestart='sudo systemctl restart postgresql@16-main'
alias pgreload='sudo systemctl reload postgresql@16-main'
alias pglog='tail -f /var/log/postgresql/postgresql-16-main.log'
alias pgconf='cd /etc/postgresql/16/main'

# Prompt
export PS1='[\u@\h \W]\$ '
EOF
```
### Set ownership and permissions, then load it:

```bash 
sudo chown postgres:postgres /var/lib/postgresql/.bash_profile
sudo chmod 644 /var/lib/postgresql/.bash_profile
sudo su - postgres
```

### Verify inside the postgres shell
```bash 
echo $PGDATA
which psql
psql -c "SELECT version();"
```

## Useful commands

| Task | Command |
|---|---|
| List clusters | `pg_lsclusters` |
| Start / stop / restart a cluster | `sudo systemctl start\|stop\|restart postgresql@16-main` |
| Show the log | `sudo tail -f /var/log/postgresql/postgresql-16-main.log` |
| Open psql as superuser | `sudo -u postgres psql` |
| Reload config without a restart | `sudo -u postgres psql -c "SELECT pg_reload_conf();"` |

## Troubleshooting

- **`pg_lsclusters` prints nothing after install:** automatic creation is off (Method B) or it was skipped. Create the cluster with `pg_createcluster`.
- **Cluster won't start after moving the data directory:** check that `postgres` owns the folder and its permissions are `700`. Then read the log under `/var/log/postgresql/`.
- **Remote connection refused:** check `listen_addresses`, the matching `pg_hba.conf` line, the `ufw` rule, and that you restarted the service.

---

## Files in this repo

- [`Install_postgresql16_ubnutu.txt`](Install_postgresql16_ubnutu.txt): the original short command notes this guide is based on.
- `README.md`: this guide.
