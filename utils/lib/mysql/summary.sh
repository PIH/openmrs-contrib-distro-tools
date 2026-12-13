#!/bin/bash
# A MySQL service's `pihx <instance> summary`: the database's [server], [databases], [rows],
# [objects], [recent] and [accounts] sections (utils/fingerprint.sh). From the running container if
# there is one; otherwise from the stopped instance's data volume, started read-only with the
# service's own image and server options (<opt-prefix><option> variables, as its server entrypoint
# turns them into flags), so it reads as the running one does -- e.g. right after `initialize`. Run by
# the service's summary.sh, which sets what is the service's.
#
# Usage: summary.sh --container=<name> --volume=<data volume> --image=<image:tag> --database=<db>
#            --opt-prefix=<prefix>
#   MYSQL_ROOT_PASSWORD  root's password, for a running container
set -euo pipefail
container='' volume='' image='' database='' opt_prefix=''
for arg in "$@"; do
    case "$arg" in
        --container=*) container=${arg#*=} ;;
        --volume=*) volume=${arg#*=} ;;
        --image=*) image=${arg#*=} ;;
        --database=*) database=${arg#*=} ;;
        --opt-prefix=*) opt_prefix=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
for v in container volume image database opt_prefix; do
    [ -n "${!v}" ] || { echo "error: --${v//_/-} is required" >&2; exit 2; }
done
fingerprint="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/fingerprint.sh"

if [ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" = true ]; then
    MYSQL_PASSWORD="${MYSQL_ROOT_PASSWORD:?}" exec "$fingerprint" \
        --container="$container" --user=root --database="$database"
fi
docker volume inspect "$volume" >/dev/null 2>&1 || {
    echo "error: $volume doesn't exist -- nothing to summarize" >&2
    exit 1
}
args=(--db-volume="$volume" --image="$image" --database="$database")
for var in $(compgen -v "$opt_prefix" || true); do
    opt="${var#"$opt_prefix"}"
    opt="${opt//_/-}"
    if [ -n "${!var}" ]; then args+=(--server-opt="--$opt=${!var}"); else args+=(--server-opt="--$opt"); fi
done
exec "$fingerprint" "${args[@]}"
