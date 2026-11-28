FROM postgres:16-bookworm

COPY --chmod=0644 01_init.sql /docker-entrypoint-initdb.d/01_init.sql
COPY --chmod=0644 pg_hba.conf /etc/postgresql/lab3-pg_hba.conf
