#!/bin/bash
# Sets a MySQL service's accounts to the passwords now in the env files: the body of the service's
# `reset-accounts` command, run by its commands/reset-accounts, which sets what is the service's. Run
# it after rotating them: MySQL takes the passwords only when it sets up an empty data directory. The
# instance is stopped for it and started again. Run through pihx, which holds the instance lock and
# sets the environment (pihx/script.py).
#
# Usage: reset-accounts.sh --volume=<data volume> --image=<image:tag> --user=<the service's account>
#            --database=<its database>
#   MYSQL_ROOT_PASSWORD, MYSQL_PASSWORD  the new passwords of root and --user
set -euo pipefail
volume='' image='' user='' database=''
for arg in "$@"; do
    case "$arg" in
        --volume=*) volume=${arg#*=} ;;
        --image=*) image=${arg#*=} ;;
        --user=*) user=${arg#*=} ;;
        --database=*) database=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
for v in volume image user database; do
    [ -n "${!v}" ] || { echo "error: --$v is required" >&2; exit 2; }
done
: "${MYSQL_ROOT_PASSWORD:?}" "${MYSQL_PASSWORD:?}"
docker volume inspect "$volume" >/dev/null 2>&1 || {
    echo "error: $volume doesn't exist -- nothing to reset" >&2
    exit 1
}
# All profiles, as pihx's stop: a job's kept container (PETL) would otherwise outlive the network
# it's attached to, and its next run fail.
docker compose --project-directory "$PIHX_INSTANCE_DIR" --profile '*' down --remove-orphans
"$PIHX_TOOLS/utils/reset-mysql-accounts.sh" --volume="$volume" --image="$image" --user="$user" \
    --database="$database"
# pihx's own start (without the lock, which this command holds): brings the instance up and checks
# every service's setup containers.
python3 -m pihx "$PIHX_INSTANCE" _start
