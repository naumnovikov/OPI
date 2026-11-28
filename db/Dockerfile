FROM postgres:16-bookworm

RUN --mount=type=bind,target=/source \
    install -m 0644 /source/01_init.sql /source/02_bet_history.sql /docker-entrypoint-initdb.d/ \
    && install -m 0644 /source/pg_hba.conf /etc/postgresql/lab3-pg_hba.conf \
    && install -m 0755 /source/start-postgres.sh /usr/local/bin/start-postgres.sh

ENTRYPOINT ["/usr/local/bin/start-postgres.sh"]
