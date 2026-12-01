# PostgreSQL 16 Streaming Replication Setup (Primary → Replica)

A step-by-step guide to setting up physical streaming replication with WAL archiving between two PostgreSQL 16 servers on Ubuntu/Debian, with optional synchronous replication.

## Table of Contents

- [Environment](#environment)
- [1. Prerequisites (Both Servers)](#1-prerequisites-both-servers)
  - [1.1 Optional: sudo for the postgres user](#11-optional-sudo-for-the-postgres-user)
  - [1.2 Install rsync and SSH](#12-install-rsync-and-ssh)
- [2. Install PostgreSQL Binaries on the Replica](#2-install-postgresql-binaries-on-the-replica)
- [3. Firewall](#3-firewall)
- [4. SSH Key-Based Authentication](#4-ssh-key-based-authentication)
- [5. Primary Server Configuration](#5-primary-server-configuration)
- [6. Replica Server Configuration](#6-replica-server-configuration)
- [7. Switch from Async to Sync Replication](#7-switch-from-async-to-sync-replication)
- [8. Switchover and Failover Script](#8-switchover-and-failover-script)
- [Notes](#notes)

---

## Environment

| Role    | IP Address      |
|---------|-----------------|
| Primary | `192.168.10.25` |
| Replica | `192.168.10.26` |

- PostgreSQL version: **16**
- Data directory: `/data/pgsql/16/main`
- WAL archive directory: `/data/pgsql/16/archivelog`
- Config directory: `/etc/postgresql/16/main`

---

## 1. Prerequisites (Both Servers)

### 1.1 Optional: sudo for the postgres user

If you want to give the `postgres` OS user sudo privileges, log in as `root` on **both servers** and run:

```bash
visudo
```

Add **one** of these lines:

```text
postgres ALL=(ALL) ALL                 # sudo with password
postgres ALL=(ALL) NOPASSWD: ALL       # sudo without password
```

Save and exit (`:x`), then verify:

```bash
su - postgres
sudo -i
```

### 1.2 Install rsync and SSH

On **both servers**:

```bash
sudo apt install -y rsync openssh-server
```

---

## 2. Install PostgreSQL Binaries on the Replica

On the **replica**, install only the PostgreSQL binaries (without creating the default cluster) and create the data directory:

```bash
sudo apt update
sudo apt install -y postgresql-common
echo "create_main_cluster = false" | sudo tee -a /etc/postgresql-common/createcluster.conf
sudo apt install -y postgresql-16 postgresql-client-16 postgresql-contrib
pg_lsclusters
```

Create the data directory:

```bash
sudo mkdir -p /data/pgsql/16/main
sudo chown -R postgres:postgres /data/pgsql
sudo chmod 700 /data/pgsql/16/main
```

---

## 3. Firewall

Open port `5432`:

```bash
sudo ufw allow 5432/tcp
sudo ufw status numbered
```

Or restrict access to a specific host / subnet:

```bash
sudo ufw allow from 192.168.10.25 to any port 5432 proto tcp
sudo ufw allow from 192.168.10.0/24 to any port 5432 proto tcp
```

---

## 4. SSH Key-Based Authentication

Set a password for the `postgres` OS user on **both servers**:

```bash
sudo passwd postgres
```

**On the primary:**

```bash
sudo su - postgres
ssh-keygen
ssh-copy-id postgres@192.168.10.26
ssh postgres@192.168.10.26    # test
```

**On the replica** (only needed if you plan to do switchover):

```bash
ssh-keygen
ssh-copy-id postgres@192.168.10.25
ssh postgres@192.168.10.25    # test
```

---

## 5. Primary Server Configuration

### 5.1 Create the replication role and slot

```bash
psql
```

```sql
CREATE ROLE replication WITH REPLICATION PASSWORD 'hello' LOGIN;
SELECT pg_create_physical_replication_slot('replica1_slot');
SHOW archive_mode;
\q
```

> [!WARNING]
> Replace `'hello'` with a strong password in production.

Create the archive directory:

```bash
mkdir -p /data/pgsql/16/archivelog
```

Find the location of `postgresql.conf`:

```bash
psql -c "SHOW config_file;"
```

### 5.2 Edit `postgresql.conf`

```bash
vim /etc/postgresql/16/main/postgresql.conf
```

```ini
cluster_name = 'Primary'
listen_addresses = '*'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
hot_standby = on

archive_mode = on
archive_timeout = 300
archive_command = 'rsync -a -e "ssh -o BatchMode=yes -o ConnectTimeout=10" %p postgres@192.168.10.26:/data/pgsql/16/archivelog/%f'

# For WAL cleanup (used when this node runs as a standby)
restore_command = 'cp /data/pgsql/16/archivelog/%f %p'
archive_cleanup_command = '/usr/lib/postgresql/16/bin/pg_archivecleanup /data/pgsql/wal_archive %r'

primary_conninfo = 'host=192.168.10.26 port=5432 user=replication'
```

### 5.3 Edit `pg_hba.conf`

```bash
vim /etc/postgresql/16/main/pg_hba.conf
```

```text
host    replication    replication    192.168.10.26/32    scram-sha-256
```

### 5.4 Restart PostgreSQL

```bash
sudo systemctl restart postgresql.service
```

---

## 6. Replica Server Configuration

### 6.1 Create the cluster, then clear its data directory

```bash
sudo pg_createcluster 16 main --datadir=/data/pgsql/16/main -- --data-checksums
sudo systemctl stop postgresql@16-main
sudo rm -rf /data/pgsql/16/main/*
mkdir -p /data/pgsql/16/archivelog
```

### 6.2 Set up the postgres user's environment

```bash
sudo -u postgres tee /var/lib/postgresql/.bash_profile > /dev/null <<'EOF'
# ~/.bash_profile for postgres user

# Load .bashrc if present
[ -f ~/.bashrc ] && . ~/.bashrc

# PostgreSQL environment
export PGVERSION=16
export PGBIN=/usr/lib/postgresql/$PGVERSION/bin
export PGCONFIG=/etc/postgresql/16/main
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

### 6.3 Take a base backup from the primary

Stop the PostgreSQL service:

```bash
sudo systemctl stop postgresql.service
```

Run the base backup and mark the node as a standby:

```bash
pg_basebackup -h 192.168.10.25 -U replication -D /data/pgsql/16/main/ -v -P --wal-method=stream --write-recovery-conf
touch /data/pgsql/16/main/standby.signal
```

### 6.4 Copy config files from the primary

Back up the replica's original config files:

```bash
cd $PGCONFIG
mv pg_hba.conf pg_hba.conf.org
mv postgresql.conf postgresql.conf.org
```

Copy them from the primary:

```bash
scp postgres@192.168.10.25:/etc/postgresql/16/main/pg_hba.conf /etc/postgresql/16/main/pg_hba.conf
scp postgres@192.168.10.25:/etc/postgresql/16/main/postgresql.conf /etc/postgresql/16/main/postgresql.conf
```

### 6.5 Adjust config for the replica

**`pg_hba.conf`:**

```bash
vim pg_hba.conf
```

```text
host    replication    replication    192.168.10.25/32    scram-sha-256
```

**`postgresql.conf`:**

```bash
vim postgresql.conf
```

```ini
cluster_name = 'Replica1'
primary_slot_name = 'replica1_slot'
archive_command = 'rsync -a -e "ssh -o BatchMode=yes -o ConnectTimeout=10" %p postgres@192.168.10.25:/data/pgsql/16/archivelog/%f'
primary_conninfo = 'host=192.168.10.26 port=5432 user=replication'
```

### 6.6 Start the replica

```bash
sudo systemctl start postgresql.service
sudo systemctl status postgresql.service
```

---

## 7. Switch from Async to Sync Replication

With synchronous replication, a commit on the primary waits until the replica confirms it. If the replica goes down, **every write on the primary hangs** until the replica comes back. 

### 7.1 On the primary

```bash
vim $PGCONFIG/postgresql.conf
```

```ini
synchronous_commit = remote_apply
synchronous_standby_names = 'Replica1'
```

```bash
sudo systemctl restart postgresql.service
```

### 7.2 On the replica

You don't need to change anything. The replica identifies itself to the primary by its `cluster_name`, which must match `synchronous_standby_names` on the primary:

```ini
cluster_name = 'Replica1'
```

Check this from the primary. The `application_name` column must show `Replica1`:

```sql
SELECT application_name, client_addr, state, sync_state FROM pg_stat_replication;
```

### 7.3 sync to async 

```bash
vim $PGCONFIG/postgresql.conf
```

```ini
## Remove or comment this line 
# synchronous_commit = remote_apply
# synchronous_standby_names = 'Replica1'
```

```bash
sudo systemctl reload postgresql.service
```

---

## 8. Switchover and Failover Script

[`scripts/pg_ha.sh`](scripts/pg_ha.sh) automates role changes between the two nodes. Install it on **both** servers and always run it as the `postgres` user.

| Command | Run on | When | What it does |
|---------|--------|------|--------------|
| `pg_ha.sh status` | either node | any time | Shows the role of both nodes and the replication state/lag |
| `pg_ha.sh switchover` | current **primary** | planned maintenance | Swaps roles **with no data loss**: clean shutdown of the primary → waits for the standby to replay everything → promotes the standby → restarts the old primary as the new standby |
| `pg_ha.sh failover` | current **standby** | primary has crashed | Fences the old primary (if it's reachable) → promotes this standby |
| `pg_ha.sh rejoin` | **old primary** | after a failover | Rewinds the old primary with `pg_rewind` (or re-clones it with `--rebuild`) and starts it as a standby of the new primary |

The script works out which node it's on from the IPs in its `CONFIG` block (`192.168.10.25 = Primary`, `192.168.10.26 = Replica1`). Each node's slot on the other server is named `<name>_slot`, which gives `primary_slot` and `replica1_slot` (the slot created in section 5.1).

### 8.1 One-time preparation (both servers)

**1. Allow `postgres` to control the service without a password.** The script uses `sudo -n systemctl`. If you didn't use the `NOPASSWD: ALL` line from section 1.1, add only these lines with `visudo`:

```text
postgres ALL=(root) NOPASSWD: /usr/bin/systemctl start postgresql@16-main, /usr/bin/systemctl stop postgresql@16-main, /usr/bin/systemctl restart postgresql@16-main, /usr/bin/systemctl reload postgresql@16-main
```

**2. Store the replication password in `~/.pgpass`.** `pg_basebackup`, `pg_rewind` and the standby all connect without prompting:

```bash
sudo -u postgres tee /var/lib/postgresql/.pgpass > /dev/null <<'EOF'
192.168.10.25:5432:*:replication:hello
192.168.10.26:5432:*:replication:hello
EOF
sudo chmod 600 /var/lib/postgresql/.pgpass
```

**3. Enable `wal_log_hints`.** `pg_rewind` needs this, unless the cluster has data checksums. Check with `SHOW data_checksums;`. The replica was created with `--data-checksums`, but the primary's default cluster usually wasn't. Add this to `postgresql.conf` on both servers, then **restart**:

```ini
wal_log_hints = on
```

**4. Let the `replication` role run `pg_rewind`.** Run this on the **primary** only; it replicates to the standby:

```sql
GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_dir(text, boolean, boolean) TO replication;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_file(text, boolean) TO replication;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text) TO replication;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text, bigint, bigint, boolean) TO replication;
```

**5. Update `pg_hba.conf` on both servers so each node accepts the other** for replication *and* for the `pg_rewind` connection, then reload:

```text
# on 192.168.10.25
host    replication    replication    192.168.10.26/32    scram-sha-256
host    postgres       replication    192.168.10.26/32    scram-sha-256

# on 192.168.10.26
host    replication    replication    192.168.10.25/32    scram-sha-256
host    postgres       replication    192.168.10.25/32    scram-sha-256
```

**6. Set up SSH keys in both directions** (section 4, including the "replica" part).

**7. Install the script:**

```bash
sudo install -o postgres -g postgres -m 750 pg_ha.sh /usr/local/bin/pg_ha.sh
sudo -iu postgres pg_ha.sh status
```

> [!TIP]
> To change IPs, names, paths or timeouts without editing the script, put the overrides in `/etc/pg_ha.conf`. The script sources this file if it exists.

### 8.2 Planned switchover

Run on the **current primary**:

```bash
sudo -iu postgres
pg_ha.sh status
pg_ha.sh switchover            # add --sync to re-enable synchronous replication afterwards
```

The switchover refuses to start if the standby isn't streaming, or if it lags by more than 16 MB. If the standby doesn't catch up, or promotion fails, the old primary is restarted as primary and nothing changes. After it finishes, point your applications at the new primary.

### 8.3 Failover (primary is down)

Run on the **standby**:

```bash
sudo -iu postgres
pg_ha.sh failover
```

- It refuses to run while the old primary still accepts connections. Use `switchover` in that case, or `--force` if you really mean it.
- If the old primary's host is reachable over SSH, the script stops PostgreSQL there and creates `standby.signal`. That way the old primary can only start read-only, which prevents split brain.
- The new primary starts in **async** mode, so writes don't hang while no standby is connected.

> [!CAUTION]
> If the old primary was **unreachable** during failover, it wasn't fenced. Before that server comes back online, create `/data/pgsql/16/main/standby.signal` on it, or keep PostgreSQL from starting, so it can't come up as a second primary.

### 8.4 Bring the old primary back as a standby

Run on the **old primary** once it's back:

```bash
sudo -iu postgres
pg_ha.sh rejoin                # pg_rewind (fast)
pg_ha.sh rejoin --rebuild      # full re-clone with pg_basebackup if pg_rewind fails
```

`--rebuild` keeps the previous data directory as `/data/pgsql/16/main.old.<timestamp>`. Delete it once the standby is healthy.

### 8.5 Logs

All actions are logged to `/var/log/postgresql/pg_ha.log`.

---

## 9 Replication Monitoring 

### 8.1 From Primary server 

```bash
-- 1. Role: f = primary, t = replica
SELECT pg_is_in_recovery();

-- 2. Replication status and lag
SELECT application_name, client_addr, state, sync_state,
       sent_lsn, replay_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn))   AS send_lag,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS total_lag,
       write_lag, flush_lag, replay_lag
FROM pg_stat_replication;

-- 3. Replication slots
SELECT slot_name, active, wal_status,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS kept_wal,
       pg_size_pretty(safe_wal_size) AS safe_wal_left
FROM pg_replication_slots;

-- 4. WAL archive status
SELECT archived_count, last_archived_wal, last_archived_time,
       failed_count, last_failed_wal, last_failed_time
FROM pg_stat_archiver;

-- 5. pg_wal size
SELECT pg_size_pretty(sum(size)) AS pg_wal_size
FROM pg_ls_waldir();

-- 6. Sync settings
SELECT name, setting
FROM pg_settings
WHERE name IN ('synchronous_commit', 'synchronous_standby_names');

-- 7. Transactions waiting for the sync replica
SELECT pid, usename, datname, state,
       now() - xact_start AS transaction_age, query
FROM pg_stat_activity
WHERE wait_event = 'SyncRep';
```

### 8.2 From Replica Server 

```bash 
-- 1. Role: f = primary, t = replica
SELECT pg_is_in_recovery();

-- 2. Connection to the primary
SELECT status, sender_host, sender_port, slot_name,
       received_tli, flushed_lsn, latest_end_lsn, latest_end_time
FROM pg_stat_wal_receiver;

-- 3. Received WAL waiting to be replayed
SELECT pg_last_wal_receive_lsn() AS received_lsn,
       pg_last_wal_replay_lsn()  AS replayed_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_last_wal_receive_lsn(),
                                      pg_last_wal_replay_lsn())) AS replay_pending;

-- 4. Age of the last replayed transaction (also grows when the primary is idle)
SELECT pg_last_xact_replay_timestamp()         AS last_replayed_tx,
       now() - pg_last_xact_replay_timestamp() AS last_tx_age;

-- 5. Is replay paused? f = normal
SELECT pg_is_wal_replay_paused();

-- 6. Queries cancelled because of replay conflicts
SELECT datname, confl_tablespace, confl_lock, confl_snapshot,
       confl_bufferpin, confl_deadlock
FROM pg_stat_database_conflicts;
```

## Notes

> [!NOTE]
> A few values in the original notes are worth double-checking before use:
>
> - **`primary_conninfo` hosts look swapped.** Each node's `primary_conninfo` normally points at the *other* server (on the replica it should be `host=192.168.10.25`). The replica still works as written because `pg_basebackup --write-recovery-conf` puts the correct `primary_conninfo` in `postgresql.auto.conf`, which overrides `postgresql.conf`.
> - **`archive_cleanup_command` path** uses `/data/pgsql/wal_archive`, while the archive directory everywhere else is `/data/pgsql/16/archivelog`.
> - **Verify replication** on the primary with:
>   ```sql
>   SELECT client_addr, state, sync_state FROM pg_stat_replication;
>   ```
