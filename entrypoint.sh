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
# One <node> per comma-separated host.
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

cat > /etc/mysql/conf.d/galera.cnf <<EOF
# Generated at boot by entrypoint.sh. Edits here are lost on the next deploy.

[mariadb]
wsrep_on                 = ON
wsrep_provider           = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name       = ${MARIADB_CLUSTER_NAME}
wsrep_cluster_address    = ${cluster_address}
wsrep_sst_method         = mariabackup
wsrep_sst_auth           = root:${MARIADB_ROOT_PASSWORD}
binlog_format            = ROW
default_storage_engine   = InnoDB
innodb_autoinc_lock_mode = 2
bind-address             = ::

# Logging
log_error                = /dev/stderr
EOF

chown mysql:mysql /etc/mysql/conf.d/galera.cnf 2>/dev/null || true

echo "railway-entrypoint: node_id=${MARIADB_NODE_ID} cluster=${MARIADB_CLUSTER_NAME}"
echo "railway-entrypoint: cluster_address=${cluster_address}"

# ------------------------------------------------------- bootstrap detection --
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
        if (exec 3<>/dev/tcp/"${host}"/"${PORT}") 2>/dev/null; then
            exec 3>&- 3<&-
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

# -------------------------------------------------------- export env for image --
# The official image reads these env vars for initialization.
export MARIADB_ROOT_PASSWORD
[ -n "$MARIADB_DATABASE" ] && export MARIADB_DATABASE
[ -n "$MARIADB_USER" ] && export MARIADB_USER
[ -n "$MARIADB_PASSWORD" ] && export MARIADB_PASSWORD

echo "railway-entrypoint: starting mariadbd ${BOOTSTRAP}"

# Hand over to the image's own entrypoint, passing bootstrap flag if needed.
exec docker-entrypoint.sh "$@" $BOOTSTRAP
