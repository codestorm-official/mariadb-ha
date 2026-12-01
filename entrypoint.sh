#!/bin/sh
# Render Galera config from environment, determine bootstrap, then hand over to
# the image's own entrypoint.
set -eu

MARIADB_ROOT_PASSWORD="${MARIADB_ROOT_PASSWORD:-}"
MARIADB_CLUSTER_NAME="${MARIADB_CLUSTER_NAME:-galera_cluster}"
MARIADB_NODE_ID="${MARIADB_NODE_ID:-1}"
MARIADB_CLUSTER_ADDRESS="${MARIADB_CLUSTER_ADDRESS:-mariadb-1.railway.internal,mariadb-2.railway.internal,mariadb-3.railway.internal}"
MARIADB_DATABASE="${MARIADB_DATABASE:-}"
MARIADB_USER="${MARIADB_USER:-}"
MARIADB_PASSWORD="${MARIADB_PASSWORD:-}"
MARIADB_LOG_LEVEL="${MARIADB_LOG_LEVEL:-2}"
MARIADB_DATA_DIR="${MARIADB_DATA_DIR:-/var/lib/mysql}"
PORT="${PORT:-3306}"

if [ -z "$MARIADB_ROOT_PASSWORD" ]; then
    MARIADB_ROOT_PASSWORD="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
    echo "railway-entrypoint: MARIADB_ROOT_PASSWORD was empty; generated one: ${MARIADB_ROOT_PASSWORD}"
    echo "railway-entrypoint: set MARIADB_ROOT_PASSWORD to control it — this only applies on a first boot"
fi

mkdir -p "$MARIADB_DATA_DIR" /etc/mysql/conf.d
chown mysql:mysql "$MARIADB_DATA_DIR" 2>/dev/null || true

# ---------------------------------------------------------------- galera.cnf --
cluster_address=""
IFS=','
for host in $MARIADB_CLUSTER_ADDRESS; do
    host=$(echo "$host" | tr -d '[:space:]')
    [ -n "$host" ] || continue
    if [ -z "$cluster_address" ]; then
        cluster_address="gcomm://${host}"
    else
        cluster_address="${cluster_address},${host}"
    fi
done
unset IFS

if [ -z "$cluster_address" ]; then
    echo "railway-entrypoint: MARIADB_CLUSTER_ADDRESS is empty" >&2
    exit 1
fi

# Node 1 bootstraps if no peer is reachable (first boot or full cluster restart).
# Other nodes always join normally.
BOOTSTRAP=""
if [ "$MARIADB_NODE_ID" = "1" ]; then
    peer_reachable=no
    IFS=','
    for host in $MARIADB_CLUSTER_ADDRESS; do
        host=$(echo "$host" | tr -d '[:space:]')
        [ -n "$host" ] || continue
        # Skip self
        [ "$host" = "mariadb-1.railway.internal" ] && continue
        if (exec 3<>"/dev/tcp/${host}/${PORT}") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            peer_reachable=yes
            echo "railway-entrypoint: peer ${host}:${PORT} is reachable — joining cluster"
            break
        fi
    done
    unset IFS

    if [ "$peer_reachable" = "no" ]; then
        echo "railway-entrypoint: no peers reachable — bootstrapping new cluster"
        BOOTSTRAP="--wsrep-new-cluster"

        # Ensure grastate.dat allows bootstrap (handles crash recovery)
        GRASTATE="${MARIADB_DATA_DIR}/grastate.dat"
        if [ -f "$GRASTATE" ]; then
            if grep -q "safe_to_bootstrap: 0" "$GRASTATE" 2>/dev/null; then
                sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' "$GRASTATE"
                echo "railway-entrypoint: set safe_to_bootstrap=1 in grastate.dat"
            fi
        fi
    fi
fi

# Non-bootstrap nodes: wait for primary to be reachable before starting
if [ "$MARIADB_NODE_ID" != "1" ]; then
    PRIMARY_HOST="mariadb-1.railway.internal"
    echo "railway-entrypoint: waiting for primary ${PRIMARY_HOST}:${PORT} to be reachable"
    for _ in $(seq 1 60); do
        if (exec 3<>"/dev/tcp/${PRIMARY_HOST}/${PORT}") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            echo "railway-entrypoint: primary ${PRIMARY_HOST}:${PORT} is reachable"
            break
        fi
        sleep 2
    done
    
    # Also wait for Galera port 4567 to be ready
    echo "railway-entrypoint: waiting for primary ${PRIMARY_HOST}:4567 (Galera) to be reachable"
    for _ in $(seq 1 60); do
        if (exec 3<>"/dev/tcp/${PRIMARY_HOST}/4567") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            echo "railway-entrypoint: primary ${PRIMARY_HOST}:4567 (Galera) is reachable"
            break
        fi
        sleep 2
    done
fi

# Determine this node's address for Galera
# Resolve IPv6 address from Railway private domain
SELF_HOST="${RAILWAY_PRIVATE_DOMAIN:-localhost}"
SELF_IP6=""

if [ "$SELF_HOST" != "localhost" ]; then
    # Try to get IPv6 address
    SELF_IP6="$(getent ahosts "${SELF_HOST}" 2>/dev/null | awk '/STREAM/ {print $1}' | head -1)"
    if [ -z "$SELF_IP6" ]; then
        SELF_IP6="$(getent hosts "${SELF_HOST}" 2>/dev/null | awk '{print $1}' | head -1)"
    fi
    # Pin hostname to IP if not already in /etc/hosts
    if [ -n "$SELF_IP6" ] && ! grep -q " ${SELF_HOST}\$" /etc/hosts 2>/dev/null; then
        echo "${SELF_IP6} ${SELF_HOST}" >> /etc/hosts
        echo "railway-entrypoint: pinned ${SELF_HOST} to ${SELF_IP6} in /etc/hosts"
    fi
fi

# Set safe_to_bootstrap=0 on non-bootstrap nodes (only node 1 can bootstrap)
if [ "$MARIADB_NODE_ID" != "1" ]; then
    GRASTATE="${MARIADB_DATA_DIR}/grastate.dat"
    if [ -f "$GRASTATE" ]; then
        if grep -q "safe_to_bootstrap: 1" "$GRASTATE" 2>/dev/null; then
            sed -i 's/safe_to_bootstrap: 1/safe_to_bootstrap: 0/' "$GRASTATE"
            echo "railway-entrypoint: set safe_to_bootstrap=0 in grastate.dat (non-bootstrap node)"
        fi
    fi
fi

cat > /etc/mysql/conf.d/galera.cnf <<EOF
# Generated at boot by entrypoint.sh. Edits here are lost on the next deploy.

[mariadb]
wsrep_on                 = ON
wsrep_provider           = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name       = ${MARIADB_CLUSTER_NAME}
wsrep_cluster_address    = ${cluster_address}
wsrep_node_address       = ${SELF_HOST}
wsrep_provider_options   = "gmcast.listen_addr=tcp://[::]:4567"
wsrep_sst_method         = mariabackup
wsrep_sst_auth           = root:${MARIADB_ROOT_PASSWORD}
binlog_format            = ROW
default_storage_engine   = InnoDB
innodb_autoinc_lock_mode = 2
bind-address             = ::

# Logging — use /dev/stderr (Railway captures stdout/stderr)
# Note: MariaDB appends .err to log_error path, so we use a file in data dir
log_error                = ${MARIADB_DATA_DIR}/mariadb.err
EOF

chown mysql:mysql /etc/mysql/conf.d/galera.cnf 2>/dev/null || true

echo "railway-entrypoint: node_id=${MARIADB_NODE_ID} cluster=${MARIADB_CLUSTER_NAME}"
echo "railway-entrypoint: cluster_address=${cluster_address}"
echo "railway-entrypoint: node_address=${SELF_HOST}"

# -------------------------------------------------------- export env for image --
export MARIADB_ROOT_PASSWORD
[ -n "$MARIADB_DATABASE" ] && export MARIADB_DATABASE
[ -n "$MARIADB_USER" ] && export MARIADB_USER
[ -n "$MARIADB_PASSWORD" ] && export MARIADB_PASSWORD

echo "railway-entrypoint: starting mariadbd ${BOOTSTRAP}"

# Hand over to the image's own entrypoint, passing bootstrap flag if needed.
exec docker-entrypoint.sh "$@" $BOOTSTRAP
