#!/usr/bin/env bash
set -Eeuo pipefail

source /usr/local/bin/docker-entrypoint.sh

if [[ "${1:-}" == -* ]]; then
    set -- postgres "$@"
fi

# The standard entrypoint applies the same migration on a fresh volume.
if [[ "${1:-}" == postgres && -s "$PGDATA/PG_VERSION" ]] && ! _pg_want_help "$@"; then
    if [[ "$(id -u)" == 0 ]]; then
        exec gosu postgres "$0" "$@"
    fi

    docker_setup_env
    export PGPASSWORD="${PGPASSWORD:-$POSTGRES_PASSWORD}"
    docker_temp_server_start "$@"
    trap docker_temp_server_stop EXIT
    docker_process_sql -f /docker-entrypoint-initdb.d/02_bet_history.sql
    docker_temp_server_stop
    trap - EXIT
    unset PGPASSWORD
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
