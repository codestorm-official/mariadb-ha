# MariaDB Galera Cluster — 3-node multi-master replication.
#
# The official MariaDB image already contains the Galera library and runs as root
# (chowns the data directory and drops to mysql user), so a Railway volume needs
# no RAILWAY_RUN_UID. This wrapper renders the wsrep config and handles
# cluster bootstrap on first boot.
FROM mariadb:11.8-noble

COPY entrypoint.sh /usr/local/bin/mariadb-railway-entrypoint.sh
RUN chmod +x /usr/local/bin/mariadb-railway-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/mariadb-railway-entrypoint.sh"]
CMD ["mariadbd"]
