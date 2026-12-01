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

# Resolve all cluster hosts to IPv4 (Railway private DNS resolves to IPv6,
# but Galera needs IPv4 for gcomm communication)
cluster_address=""
IFS=','
for host in $MARIADB_CLUSTER_ADDRESS; do
    host=$(echo "$host" | tr -d '[:space:]')
    [ -n "$host" ] || continue
    # Try to resolve to IPv4
    host_ip="$(getent ahostsv4 "${host}" 2>/dev/null | awk '/STREAM/ {print $1}' | head -1)"
    if [ -z "$host_ip" ]; then
        host_ip="$(getent hosts "${host}" 2>/dev/null | awk '{print $1}' | head -1)"
    fi
    if [ -n "$host_ip" ]; then
        if [ -z "$cluster_address" ]; then
            cluster_address="gcomm://${host_ip}"
        else
            cluster_address="${cluster_address},${host_ip}"
        fi
        echo "railway-entrypoint: resolved ${host} to ${host_ip}"
    else
        if [ -z "$cluster_address" ]; then
            cluster_address="gcomm://${host}"
        else
            cluster_address="${cluster_address},${host}"
        fi
        echo "railway-entrypoint: could not resolve ${host}, using hostname"
    fi
done
unset IFS

if [ -z "$cluster_address" ]; then
    echo "railway-entrypoint: MARIADB_CLUSTER_ADDRESS is empty" >&2
    exit 1
fi

# Determine this node's IPv4 address for Galera
SELF_HOST="${RAILWAY_PRIVATE_DOMAIN:-localhost}"
SELF_IP=""

if [ "$SELF_HOST" != "localhost" ]; then
    SELF_IP="$(getent ahostsv4 "${SELF_HOST}" 2>/dev/null | awk '/STREAM/ {print $1}' | head -1)"
    if [ -z "$SELF_IP" ]; then
        SELF_IP="$(getent hosts "${SELF_HOST}" 2>/dev/null | awk '{print $1}' | head -1)"
    fi
    # Pin hostname to IP if not already in /etc/hosts
    if [ -n "$SELF_IP" ] && ! grep -q " ${SELF_HOST}\$" /etc/hosts 2>/dev/null; then
        echo "${SELF_IP} ${SELF_HOST}" >> /etc/hosts
        echo "railway-entrypoint: pinned ${SELF_HOST} to ${SELF_IP} in /etc/hosts"
    fi
fi

echo "railway-entrypoint: node_id=${MARIADB_NODE_ID} cluster=${MARIADB_CLUSTER_NAME}"
echo "railway-entrypoint: cluster_address=${cluster_address}"
echo "railway-entrypoint: node_address=${SELF_IP:-$SELF_HOST}"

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
    # Resolve primary to IPv4
    PRIMARY_IP="$(getent ahostsv4 "${PRIMARY_HOST}" 2>/dev/null | awk '/STREAM/ {print $1}' | head -1)"
    if [ -z "$PRIMARY_IP" ]; then
        PRIMARY_IP="$(getent hosts "${PRIMARY_HOST}" 2>/dev/null | awk '{print $1}' | head -1)"
    fi
    if [ -n "$PRIMARY_IP" ]; then
        PRIMARY_HOST="$PRIMARY_IP"
        echo "railway-entrypoint: using primary IP ${PRIMARY_IP}"
    fi
    
    echo "railway-entrypoint: waiting for primary ${PRIMARY_HOST}:${PORT} to be reachable"
    for _ in $(seq 1 60); do
        if (exec 3<>"/dev/tcp/${PRIMARY_HOST}/${PORT}") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            echo "railway-entrypoint: primary ${PRIMARY_HOST}:${PORT} is reachable"
            break
        fi
        sleep 2
    done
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

# Write galera.cnf
cat > /etc/mysql/conf.d/galera.cnf <<EOF
# Generated at boot by entrypoint.sh. Edits here are lost on the next deploy.

[mariadb]
wsrep_on                 = ON
wsrep_provider           = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name       = ${MARIADB_CLUSTER_NAME}
wsrep_cluster_address    = ${cluster_address}
wsrep_node_address       = ${SELF_IP:-$SELF_HOST}
wsrep_sst_method         = mariabackup
wsrep_sst_auth           = root:${MARIADB_ROOT_PASSWORD}
binlog_format            = ROW
default_storage_engine   = InnoDB
innodb_autoinc_lock_mode = 2
bind-address             = ${SELF_IP:-::}

# Logging
log_error                = ${MARIADB_DATA_DIR}/mariadb.err
EOF

chown mysql:mysql /etc/mysql/conf.d/galera.cnf 2>/dev/null || true

# -------------------------------------------------------- export env for image --
export MARIADB_ROOT_PASSWORD
[ -n "$MARIADB_DATABASE" ] && export MARIADB_DATABASE
[ -n "$MARIADB_USER" ] && export MARIADB_USER
[ -n "$MARIADB_PASSWORD" ] && export MARIADB_PASSWORD

echo "railway-entrypoint: starting mariadbd ${BOOTSTRAP}"

# Hand over to the image's own entrypoint, passing bootstrap flag if needed.
exec docker-entrypoint.sh "$@" $BOOTSTRAP
