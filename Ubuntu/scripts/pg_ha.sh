#!/usr/bin/env bash
#
# pg_ha.sh - Switchover / failover / rejoin for PostgreSQL 16 streaming replication
#            (two-node setup described in replication.md, Ubuntu / Debian packaging)
#
# Usage (run as the postgres OS user):
#   pg_ha.sh status                       Show role and replication state of both nodes
#   pg_ha.sh switchover [--yes] [--sync]  Planned role swap.  Run on the CURRENT PRIMARY.
#   pg_ha.sh failover   [--yes] [--force] Promote this standby, primary is dead. Run on the STANDBY.
#   pg_ha.sh rejoin     [--yes] [--rebuild] [--sync]
#                                         Turn the old primary into a standby of the new one
#                                         (pg_rewind, or full pg_basebackup with --rebuild).
#                                         Run on the OLD PRIMARY after a failover.
#
# Options:
#   --yes       Do not ask for confirmation
#   --force     failover: promote even if the primary still answers on port 5432
#               (the old primary is stopped and fenced first, if reachable over SSH)
#   --rebuild   rejoin: skip pg_rewind and re-clone the data directory with pg_basebackup
#               (the old data directory is kept as <PGDATA>.old.<timestamp>)
#   --sync      After the standby is streaming, enable synchronous replication on the primary
#   --async     Leave the primary in asynchronous mode (default)
#
# Settings can be overridden in /etc/pg_ha.conf (sourced if present).

set -Eeuo pipefail

############################## CONFIG ##############################
PGVERSION=16
CLUSTER=main
PGBIN=/usr/lib/postgresql/$PGVERSION/bin
PGDATA=/data/pgsql/$PGVERSION/main
PGCONF_DIR=/etc/postgresql/$PGVERSION/$CLUSTER
PGPORT=5432
PGSOCK=/var/run/postgresql
SERVICE=postgresql@${PGVERSION}-${CLUSTER}
REPL_USER=replication

# Node IP -> node name. The name is used as application_name (what the primary sees in
# pg_stat_replication / synchronous_standby_names). Each node's replication slot on the
# other side is lowercase(name)_slot, e.g. Replica1 -> replica1_slot (as in replication.md).
declare -A NODE_NAME=(
  [192.168.10.25]=Primary
  [192.168.10.26]=Replica1
)

SYNC_MODE=async                      # async | sync
MAX_LAG_BYTES=$((16 * 1024 * 1024))  # switchover refuses if the standby is further behind
WAIT_TIMEOUT=120                     # seconds to wait for start / catch-up / streaming
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
LOG_FILE=/var/log/postgresql/pg_ha.log
####################################################################

[ -f /etc/pg_ha.conf ] && . /etc/pg_ha.conf

CMD=""
ASSUME_YES=false
FORCE=false
REBUILD=false
SELF=""
PEER=""

# ---------------------------------------------------------------- helpers

log()  { local m; m="$(date '+%F %T') [${CMD:-pg_ha}] $*"; echo "$m"; echo "$m" >>"$LOG_FILE" 2>/dev/null || true; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }
trap 'log "ERROR: command failed at line $LINENO: $BASH_COMMAND"' ERR

confirm() {
  $ASSUME_YES && return 0
  local a
  read -r -p "$1 [y/N] " a
  [[ $a =~ ^[Yy]$ ]] || die "Aborted by user"
}

# SQL is passed on stdin, so no shell quoting is needed for it.
lpsql() { "$PGBIN/psql" -X -At -q -v ON_ERROR_STOP=1 -h "$PGSOCK" -p "$PGPORT" -d postgres <<<"$1"; }
rpsql() { ssh "${SSH_OPTS[@]}" "postgres@$PEER" \
            "$PGBIN/psql -X -At -q -v ON_ERROR_STOP=1 -h $PGSOCK -p $PGPORT -d postgres" <<<"$1"; }
rcmd()  { ssh "${SSH_OPTS[@]}" "postgres@$PEER" "$@"; }

svc()   { sudo -n systemctl "$1" "$SERVICE"; }
rsvc()  { rcmd "sudo -n systemctl $1 $SERVICE"; }

local_up()  { "$PGBIN/pg_isready" -q -h "$PGSOCK" -p "$PGPORT"; }
remote_up() { "$PGBIN/pg_isready" -q -h "$PEER" -p "$PGPORT" -t 5; }

role_of() { case "$1" in t) echo standby ;; f) echo primary ;; *) echo unknown ;; esac; }
local_role()  { role_of "$(lpsql 'SELECT pg_is_in_recovery();' 2>/dev/null || true)"; }
remote_role() { role_of "$(rpsql 'SELECT pg_is_in_recovery();' 2>/dev/null || true)"; }

slot_of() { local n=${NODE_NAME[$1]}; echo "${n,,}_slot"; }

sql_ensure_slot() {
  echo "SELECT pg_create_physical_replication_slot('$1')
        WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = '$1');"
}
sql_drop_slot() {
  echo "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
        WHERE slot_name = '$1' AND NOT active;"
}
# Run on a freshly promoted node: forget the old upstream, and start in async mode so
# writes do not hang while no standby is connected.
SQL_AFTER_PROMOTE="ALTER SYSTEM RESET primary_conninfo;
ALTER SYSTEM RESET primary_slot_name;
ALTER SYSTEM SET synchronous_standby_names = '';
SELECT pg_reload_conf();"

detect_nodes() {
  [ "$(id -un)" = postgres ] || die "Run this script as the postgres OS user (sudo -iu postgres)"
  local ip
  for ip in "${!NODE_NAME[@]}"; do
    if hostname -I | tr ' ' '\n' | grep -qx "$ip"; then SELF=$ip; fi
  done
  [ -n "$SELF" ] || die "None of the configured node IPs (${!NODE_NAME[*]}) belong to this host"
  for ip in "${!NODE_NAME[@]}"; do
    [ "$ip" != "$SELF" ] && PEER=$ip
  done
  [ -n "$PEER" ] || die "Could not determine the peer node"
  [ -f "$HOME/.pgpass" ] || warn "$HOME/.pgpass not found - replication connections may ask for a password"
}

wait_local_up() {
  local i
  for ((i = 0; i < WAIT_TIMEOUT; i++)); do local_up && return 0; sleep 1; done
  return 1
}

wait_local_down() {
  local i
  for ((i = 0; i < WAIT_TIMEOUT; i++)); do local_up || return 0; sleep 1; done
  return 1
}

# Wait until the (remote) primary sees standby $1 streaming.
wait_streaming() {
  local i n
  for ((i = 0; i < WAIT_TIMEOUT; i++)); do
    n=$(rpsql "SELECT count(*) FROM pg_stat_replication
               WHERE application_name = '$1' AND state = 'streaming';" 2>/dev/null || echo 0)
    [ "${n:-0}" -ge 1 ] && return 0
    sleep 1
  done
  return 1
}

# Write standby settings into the local data directory (PostgreSQL must be stopped).
# postgresql.auto.conf overrides /etc/postgresql/.../postgresql.conf.
configure_local_standby() {
  local upstream=$1 auto="$PGDATA/postgresql.auto.conf"
  local name=${NODE_NAME[$SELF]} slot
  slot=$(slot_of "$SELF")
  touch "$auto"
  sed -i -E '/^[[:space:]]*(primary_conninfo|primary_slot_name|synchronous_standby_names)[[:space:]]*=/d' "$auto"
  cat >>"$auto" <<EOF
primary_conninfo = 'host=$upstream port=$PGPORT user=$REPL_USER application_name=$name'
primary_slot_name = '$slot'
EOF
  touch "$PGDATA/standby.signal"
  log "Configured $SELF as standby of $upstream (slot $slot)"
}

apply_sync_mode() {
  local standby_name=$1
  if [ "$SYNC_MODE" = sync ]; then
    rpsql "ALTER SYSTEM SET synchronous_standby_names = '$standby_name'; SELECT pg_reload_conf();" >/dev/null
    log "Synchronous replication enabled on $PEER (synchronous_standby_names = '$standby_name')"
  else
    log "Primary $PEER left in asynchronous mode (use --sync to enable synchronous replication)"
  fi
}

# ---------------------------------------------------------------- status

cmd_status() {
  detect_nodes
  local ip role
  for ip in "$SELF" "$PEER"; do
    if [ "$ip" = "$SELF" ]; then
      role=$(local_up && local_role || echo down)
    else
      if rcmd true 2>/dev/null; then
        role=$(remote_up && remote_role || echo down)
      else
        role="unreachable (ssh)"
      fi
    fi
    printf '%-15s %-10s %s\n' "$ip" "${NODE_NAME[$ip]}" "$role"
  done

  echo
  if local_up && [ "$(local_role)" = primary ]; then
    echo "Replication (from local primary $SELF):"
    lpsql "SELECT application_name, client_addr, state, sync_state,
                  pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS lag
           FROM pg_stat_replication;" | sed 's/^/  /'
  elif rcmd true 2>/dev/null && remote_up && [ "$(remote_role)" = primary ]; then
    echo "Replication (from remote primary $PEER):"
    rpsql "SELECT application_name, client_addr, state, sync_state,
                  pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS lag
           FROM pg_stat_replication;" | sed 's/^/  /'
  else
    echo "No reachable primary found."
  fi
  echo "  (columns: application_name | client_addr | state | sync_state | lag)"
}

# ---------------------------------------------------------------- switchover

cmd_switchover() {
  detect_nodes
  local self_name=${NODE_NAME[$SELF]} peer_name=${NODE_NAME[$PEER]}

  log "Pre-checks: switchover $SELF ($self_name) -> $PEER ($peer_name)"
  local_up || die "Local PostgreSQL is not running"
  [ "$(local_role)" = primary ] || die "This node is not the primary. Run switchover on the current primary."
  rcmd true || die "Cannot SSH to postgres@$PEER"
  [ "$(remote_role)" = standby ] || die "$PEER is not running as a standby"

  local streaming lag
  streaming=$(lpsql "SELECT count(*) FROM pg_stat_replication
                     WHERE application_name = '$peer_name' AND state = 'streaming';")
  [ "$streaming" -ge 1 ] || die "Standby '$peer_name' is not streaming from this primary"
  lag=$(lpsql "SELECT COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0)::bigint
               FROM pg_stat_replication WHERE application_name = '$peer_name' LIMIT 1;")
  [ "$lag" -le "$MAX_LAG_BYTES" ] || die "Standby lag is $lag bytes (limit $MAX_LAG_BYTES). Try again later."
  log "Standby is streaming, replay lag $lag bytes"

  confirm "Switch the primary role from $SELF to $PEER? Applications must reconnect to $PEER."

  # 1. Clean shutdown of the primary: the shutdown checkpoint is streamed to the standby.
  log "Step 1/5: stopping primary $SELF"
  lpsql "CHECKPOINT;"
  svc stop
  wait_local_down || die "PostgreSQL did not stop"
  local state ckpt
  state=$("$PGBIN/pg_controldata" "$PGDATA" | awk -F': +' '/^Database cluster state/ {print $2}')
  ckpt=$("$PGBIN/pg_controldata" "$PGDATA" | awk -F': +' '/^Latest checkpoint location/ {print $2}')
  if [ "$state" != "shut down" ]; then
    svc start
    die "Primary was not shut down cleanly (state: $state). Restarted it as primary."
  fi
  log "Primary stopped cleanly, shutdown checkpoint at $ckpt"

  # 2. Wait for the standby to replay the shutdown checkpoint (no data loss).
  log "Step 2/5: waiting for $PEER to replay up to $ckpt"
  local i caught=f
  for ((i = 0; i < WAIT_TIMEOUT; i++)); do
    caught=$(rpsql "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '$ckpt') >= 0;" 2>/dev/null || echo f)
    [ "$caught" = t ] && break
    sleep 1
  done
  if [ "$caught" != t ]; then
    svc start
    die "Standby did not catch up within ${WAIT_TIMEOUT}s. Restarted $SELF as primary; nothing changed."
  fi

  # 3. Promote the standby.
  log "Step 3/5: promoting $PEER"
  local promoted
  promoted=$(rpsql "SELECT pg_promote(true, 60);" 2>/dev/null || echo f)
  if [ "$promoted" != t ] || [ "$(remote_role)" != primary ]; then
    svc start
    die "Promotion of $PEER failed. Restarted $SELF as primary."
  fi
  rpsql "$SQL_AFTER_PROMOTE" >/dev/null
  rpsql "$(sql_ensure_slot "$(slot_of "$SELF")")" >/dev/null
  log "$PEER is now primary; slot $(slot_of "$SELF") ready for $SELF"

  # 4. Turn the old primary into a standby of the new one.
  log "Step 4/5: starting $SELF as standby of $PEER"
  configure_local_standby "$PEER"
  svc start
  wait_local_up || die "$SELF did not start as standby. Check /var/log/postgresql/postgresql-$PGVERSION-$CLUSTER.log"
  [ "$(local_role)" = standby ] || die "$SELF did not come up in recovery mode"
  lpsql "$(sql_drop_slot "$(slot_of "$PEER")")" >/dev/null || true

  # 5. Verify.
  log "Step 5/5: waiting for $self_name to stream from $PEER"
  if wait_streaming "$self_name"; then
    apply_sync_mode "$self_name"
    log "Switchover complete: primary = $PEER ($peer_name), standby = $SELF ($self_name)"
  else
    warn "$self_name is not streaming yet. Check the logs on both nodes. Primary stays in async mode."
  fi
  echo
  cmd_status
}

# ---------------------------------------------------------------- failover

cmd_failover() {
  detect_nodes
  local self_name=${NODE_NAME[$SELF]} peer_name=${NODE_NAME[$PEER]}

  log "Pre-checks: failover to $SELF ($self_name), old primary $PEER ($peer_name)"
  local_up || die "Local PostgreSQL is not running"
  [ "$(local_role)" = standby ] || die "This node is already a primary"

  if remote_up; then
    $FORCE || die "Primary $PEER still accepts connections on port $PGPORT. Use 'switchover' for a planned change, or --force."
    warn "Primary $PEER is still up; --force given, it will be stopped and fenced"
  fi

  log "Last replayed position on this standby:"
  lpsql "SELECT 'replay_lsn=' || pg_last_wal_replay_lsn()
             || '  last_replayed_tx=' || COALESCE(pg_last_xact_replay_timestamp()::text, 'n/a');"

  confirm "Promote $SELF to PRIMARY? Transactions not yet received from $PEER will be lost."

  # 1. Fence the old primary so it cannot come back as a second primary.
  log "Step 1/3: fencing old primary $PEER"
  if rcmd true 2>/dev/null; then
    rsvc stop || warn "Could not stop PostgreSQL on $PEER"
    rcmd "touch $PGDATA/standby.signal" || warn "Could not create standby.signal on $PEER"
    log "$PEER stopped; standby.signal created so it will start read-only"
  else
    warn "$PEER is unreachable over SSH and could NOT be fenced."
    warn "Before it comes back online, make sure it does not start as primary:"
    warn "  touch $PGDATA/standby.signal on $PEER, then run 'pg_ha.sh rejoin' there."
  fi

  # 2. Promote.
  log "Step 2/3: promoting $SELF"
  local promoted
  promoted=$(lpsql "SELECT pg_promote(true, 60);" || echo f)
  [ "$promoted" = t ] && [ "$(local_role)" = primary ] || die "Promotion failed"
  lpsql "$SQL_AFTER_PROMOTE" >/dev/null

  # 3. Done.
  log "Step 3/3: $SELF ($self_name) is now PRIMARY, running in async mode"
  log "Next steps:"
  log "  - Point applications / VIP / DNS to $SELF"
  log "  - When $PEER is back, run on $PEER:  pg_ha.sh rejoin"
}

# ---------------------------------------------------------------- rejoin

cmd_rejoin() {
  detect_nodes
  local self_name=${NODE_NAME[$SELF]} peer_name=${NODE_NAME[$PEER]} slot
  slot=$(slot_of "$SELF")

  log "Pre-checks: rejoin $SELF ($self_name) as standby of $PEER ($peer_name)"
  rcmd true || die "Cannot SSH to postgres@$PEER"
  [ "$(remote_role)" = primary ] || die "$PEER is not running as primary"

  if local_up; then
    if [ "$(local_role)" = standby ] && wait_streaming "$self_name"; then
      log "$SELF is already streaming from $PEER, nothing to do"
      return 0
    fi
    [ "$(local_role)" = primary ] && warn "$SELF is running as PRIMARY (split brain). Its divergent changes will be discarded."
  fi

  if $REBUILD; then
    confirm "Re-clone $SELF from $PEER with pg_basebackup? Current data dir is kept as ${PGDATA}.old.*"
  else
    confirm "Rewind $SELF to follow $PEER? Changes on $SELF not present on $PEER will be discarded."
  fi

  log "Step 1/4: stopping local PostgreSQL"
  svc stop || true
  wait_local_down || die "Local PostgreSQL did not stop"

  rpsql "$(sql_ensure_slot "$slot")" >/dev/null
  log "Slot $slot ready on $PEER"

  if $REBUILD; then
    log "Step 2/4: re-cloning data directory with pg_basebackup"
    local old="${PGDATA}.old.$(date +%Y%m%d%H%M%S)"
    mv "$PGDATA" "$old"
    log "Old data directory moved to $old (delete it once the standby is healthy)"
    mkdir -m 700 "$PGDATA"
    "$PGBIN/pg_basebackup" -h "$PEER" -p "$PGPORT" -U "$REPL_USER" -D "$PGDATA" \
      -X stream -S "$slot" -P -v
  else
    log "Step 2/4: running pg_rewind against $PEER"
    if ! "$PGBIN/pg_rewind" --target-pgdata="$PGDATA" \
          --source-server="host=$PEER port=$PGPORT user=$REPL_USER dbname=postgres" \
          --restore-target-wal --config-file="$PGCONF_DIR/postgresql.conf" --progress; then
      die "pg_rewind failed. Fix the cause (see replication.md section 8) or re-run with --rebuild."
    fi
  fi

  log "Step 3/4: starting $SELF as standby"
  configure_local_standby "$PEER"
  svc start
  wait_local_up || die "$SELF did not start. Check /var/log/postgresql/postgresql-$PGVERSION-$CLUSTER.log"
  [ "$(local_role)" = standby ] || die "$SELF did not come up in recovery mode"
  lpsql "$(sql_drop_slot "$(slot_of "$PEER")")" >/dev/null || true

  log "Step 4/4: waiting for $self_name to stream from $PEER"
  if wait_streaming "$self_name"; then
    apply_sync_mode "$self_name"
    log "Rejoin complete: primary = $PEER ($peer_name), standby = $SELF ($self_name)"
  else
    warn "$self_name is not streaming yet. Check the logs on both nodes."
  fi
  echo
  cmd_status
}

# ---------------------------------------------------------------- main

usage() { sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

[ $# -ge 1 ] || usage 1
CMD=$1
shift
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y)  ASSUME_YES=true ;;
    --force)   FORCE=true ;;
    --rebuild) REBUILD=true ;;
    --sync)    SYNC_MODE=sync ;;
    --async)   SYNC_MODE=async ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown option: $1" >&2; usage 1 ;;
  esac
  shift
done

case "$CMD" in
  status)     cmd_status ;;
  switchover) cmd_switchover ;;
  failover)   cmd_failover ;;
  rejoin)     cmd_rejoin ;;
  -h|--help|help) usage 0 ;;
  *) echo "Unknown command: $CMD" >&2; usage 1 ;;
esac
