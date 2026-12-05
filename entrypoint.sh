#!/bin/sh
# Render Galera config from environment, resolve IPv6, then hand over to
# the image's own entrypoint.
#
# Railway's private network is IPv6-only. Galera needs explicit IPv6 config:
#   - wsrep_node_address must be the node's IPv6 address in brackets
#   - gmcast.listen_addr must bind to [::]
#   - ist.recv_addr and wsrep_sst_receive_address must use IPv6
#   - [sst] sockopt forces socat to use IPv6
# Reference: https://binsec.wiki/en/infrastructure-security/high-availability/mariadb-ipv6-only-galera-cluster/
set -eu

MARIADB_ROOT_PASSWORD="${MARIADB_ROOT_PASSWORD:-}"
MARIADB_CLUSTER_NAME="${MARIADB_CLUSTER_NAME:-galera_cluster}"
MARIADB_NODE_ID="${MARIADB_NODE_ID:-1}"
MARIADB_CLUSTER_ADDRESS="${MARIADB_CLUSTER_ADDRESS:-mariadb-1.railway.internal,mariadb-2.railway.internal,mariadb-3.railway.internal}"
MARIADB_DATABASE="${MARIADB_DATABASE:-}"
MARIADB_USER="${MARIADB_USER:-}"
MARIADB_PASSWORD="${MARIADB_PASSWORD:-}"
MARIADB_DATA_DIR="${MARIADB_DATA_DIR:-/var/lib/mysql}"
PORT="${PORT:-3306}"

if [ -z "$MARIADB_ROOT_PASSWORD" ]; then
    MARIADB_ROOT_PASSWORD="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
    echo "railway-entrypoint: MARIADB_ROOT_PASSWORD was empty; generated one: ${MARIADB_ROOT_PASSWORD}"
fi

mkdir -p "$MARIADB_DATA_DIR" /etc/mysql/conf.d
chown mysql:mysql "$MARIADB_DATA_DIR" 2>/dev/null || true

# ---------------------------------------------------------------- node IPv6 --
# Resolve this node's Railway private domain to its IPv6 address.
# Railway DNS resolves *.railway.internal to fd12::/16 (IPv6 ULA).
SELF_HOST="${RAILWAY_PRIVATE_DOMAIN:-localhost}"
SELF_IP6=""

if [ "$SELF_HOST" != "localhost" ]; then
    # getent hosts returns the IPv6 address on Railway
    SELF_IP6="$(getent hosts "${SELF_HOST}" 2>/dev/null | awk '{print $1}' | head -1)"
    if [ -z "$SELF_IP6" ]; then
        # Fallback: read from /proc/net/if_inet6 (global fd00::/8 address)
        SELF_IP6="$(awk '$4 == "00" && $1 ~ /^fd/ { print $1; exit }' /proc/net/if_inet6 \
            | sed -E 's/.{4}/&:/g; s/:$//')"
    fi
    # Pin hostname to IPv6 in /etc/hosts so all tools (bash /dev/tcp, socat, Galera)
    # resolve consistently without racing Railway DNS.
    if [ -n "$SELF_IP6" ] && ! grep -q " ${SELF_HOST}\$" /etc/hosts 2>/dev/null; then
        echo "${SELF_IP6} ${SELF_HOST}" >> /etc/hosts
        echo "railway-entrypoint: pinned ${SELF_HOST} to ${SELF_IP6} in /etc/hosts"
    fi
fi

if [ -z "$SELF_IP6" ]; then
    echo "railway-entrypoint: FATAL: could not resolve IPv6 address for ${SELF_HOST}" >&2
    echo "railway-entrypoint: RAILWAY_PRIVATE_DOMAIN=${RAILWAY_PRIVATE_DOMAIN:-unset}" >&2
    exit 1
fi

echo "railway-entrypoint: node_id=${MARIADB_NODE_ID} cluster=${MARIADB_CLUSTER_NAME}"
echo "railway-entrypoint: node_address=${SELF_HOST} (IPv6: ${SELF_IP6})"

# ---------------------------------------------------------------- cluster --
# Cluster address uses hostnames — Railway DNS resolves them to IPv6,
# and Galera connects over IPv6 (matches our [::] listener).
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

echo "railway-entrypoint: cluster_address=${cluster_address}"

# ---------------------------------------------------------------- bootstrap --
# Node 1 bootstraps if no peer is reachable (first boot or full restart).
# Peer probes resolve via DNS on every attempt — never pinned, because Railway
# reassigns IPv6 addresses on every redeploy and a pinned address goes stale.
BOOTSTRAP=""
if [ "$MARIADB_NODE_ID" = "1" ]; then
    peer_reachable=no
    IFS=','
    for host in $MARIADB_CLUSTER_ADDRESS; do
        host=$(echo "$host" | tr -d '[:space:]')
        [ -n "$host" ] || continue
        case "$host" in "$SELF_HOST") continue ;; esac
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
        GRASTATE="${MARIADB_DATA_DIR}/grastate.dat"
        if [ -f "$GRASTATE" ] && grep -q "safe_to_bootstrap: 0" "$GRASTATE" 2>/dev/null; then
            sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' "$GRASTATE"
            echo "railway-entrypoint: set safe_to_bootstrap=1 in grastate.dat"
        fi
    fi
fi

# Non-bootstrap nodes: wait for the primary's Galera port (4567) to come up.
# Galera on node 1 only starts listening AFTER docker-entrypoint.sh finishes
# DB initialization (temp server -> init -> real server). Allow up to 5 min.
if [ "$MARIADB_NODE_ID" != "1" ]; then
    PRIMARY_HOST="$(echo "${MARIADB_CLUSTER_ADDRESS}" | cut -d, -f1 | tr -d '[:space:]')"

    # DO NOT pin peer hostnames to /etc/hosts: Railway assigns a fresh IPv6
    # address on every restart, so a pinned peer address goes stale the moment
    # the peer redeploys and connections die forever. Let DNS resolve the
    # hostname on every attempt instead — it always returns the live address.
    echo "railway-entrypoint: waiting for primary ${PRIMARY_HOST}:4567 (Galera, IPv6) to be reachable"
    primary_up=no
    for _ in $(seq 1 150); do
        if (exec 3<>"/dev/tcp/${PRIMARY_HOST}/4567") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            primary_up=yes
            echo "railway-entrypoint: primary ${PRIMARY_HOST}:4567 is reachable"
            break
        fi
        sleep 2
    done
    if [ "$primary_up" = "no" ]; then
        echo "railway-entrypoint: WARNING: primary ${PRIMARY_HOST}:4567 not reachable after 300s, starting anyway (Galera will retry)"
    fi

    # Only node 1 may bootstrap
    GRASTATE="${MARIADB_DATA_DIR}/grastate.dat"
    if [ -f "$GRASTATE" ] && grep -q "safe_to_bootstrap: 1" "$GRASTATE" 2>/dev/null; then
        sed -i 's/safe_to_bootstrap: 1/safe_to_bootstrap: 0/' "$GRASTATE"
        echo "railway-entrypoint: set safe_to_bootstrap=0 (non-bootstrap node)"
    fi
fi

# ---------------------------------------------------------------- galera.cnf --
cat > /etc/mysql/conf.d/galera.cnf <<EOF
# Generated at boot by entrypoint.sh. Edits here are lost on the next deploy.
# IPv6-only Galera cluster on Railway (private network is IPv6 fd12::/16).

[mariadb]
wsrep_on                 = ON
wsrep_provider           = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name       = ${MARIADB_CLUSTER_NAME}
wsrep_cluster_address    = ${cluster_address}
wsrep_node_address       = [${SELF_IP6}]
wsrep_provider_options   = "gmcast.listen_addr=tcp://[::]:4567; ist.recv_addr=[${SELF_IP6}]; evs.suspect_timeout=PT5S"
wsrep_sst_method         = mariabackup
wsrep_sst_auth           = root:${MARIADB_ROOT_PASSWORD}
wsrep_sst_receive_address = [${SELF_IP6}]:4444
binlog_format            = ROW
default_storage_engine   = InnoDB
innodb_autoinc_lock_mode = 2
bind-address             = ::

[sst]
# Force socat to use IPv6 for state snapshot transfers
sockopt=",pf=ip6"
EOF

chown mysql:mysql /etc/mysql/conf.d/galera.cnf 2>/dev/null || true

# -------------------------------------------------------- export env for image --
export MARIADB_ROOT_PASSWORD
[ -n "$MARIADB_DATABASE" ] && export MARIADB_DATABASE
[ -n "$MARIADB_USER" ] && export MARIADB_USER
[ -n "$MARIADB_PASSWORD" ] && export MARIADB_PASSWORD

# ---------------------------------------------------------------- self-check --
# Post-start verification (background): once mariadbd answers, log the Galera
# cluster state to stdout so Railway logs show it without shell access.
(
    for _ in $(seq 1 90); do
        if mariadb --connect-timeout=2 -u root -p"${MARIADB_ROOT_PASSWORD}" \
            -e "SELECT 1" >/dev/null 2>&1; then
            sleep 2
            SIZE="$(mariadb --connect-timeout=2 -u root -p"${MARIADB_ROOT_PASSWORD}" -N \
                -e "SHOW STATUS LIKE 'wsrep_cluster_size'" 2>/dev/null | awk '{print $2}')"
            STATUS="$(mariadb --connect-timeout=2 -u root -p"${MARIADB_ROOT_PASSWORD}" -N \
                -e "SHOW STATUS LIKE 'wsrep_cluster_status'" 2>/dev/null | awk '{print $2}')"
            STATE="$(mariadb --connect-timeout=2 -u root -p"${MARIADB_ROOT_PASSWORD}" -N \
                -e "SHOW STATUS LIKE 'wsrep_local_state_comment'" 2>/dev/null | awk '{print $2}')"
            INCOMING="$(mariadb --connect-timeout=2 -u root -p"${MARIADB_ROOT_PASSWORD}" -N \
                -e "SHOW STATUS LIKE 'wsrep_incoming_addresses'" 2>/dev/null | awk '{print $2}')"
            echo "railway-entrypoint: CLUSTER CHECK node=${MARIADB_NODE_ID} size=${SIZE:-?} status=${STATUS:-?} state=${STATE:-?} incoming=${INCOMING:-?}"
            exit 0
        fi
        sleep 5
    done
    echo "railway-entrypoint: WARNING: server not answering after 450s (node ${MARIADB_NODE_ID})"
) &

echo "railway-entrypoint: starting mariadbd ${BOOTSTRAP}"

exec docker-entrypoint.sh "$@" $BOOTSTRAP
