#!/bin/bash
# A MySQL service's `pihx <instance> summary`: the database's [server], [databases], [rows],
# [objects], [recent] and [accounts] sections (utils/fingerprint.sh). From the running container if
# there is one; otherwise from the stopped instance's data volume, started read-only with the
# service's own image and server options (the toolkit's and the service's options files, then the
# <opt-prefix><option> variables, layered by server-options.sh as the service's server entrypoint does),
# so it reads as the running one does -- e.g. right after `initialize`. Run by the service's
# summary.sh, which sets what is the service's.
#
# Usage: summary.sh --container=<name> --volume=<data volume> --image=<image:tag> --database=<db>
#            --opt-prefix=<prefix> --service-options=<dir>
#   --service-options  the service's options files directory, on the host
#   MYSQL_ROOT_PASSWORD  root's password, for a running container
set -euo pipefail
container='' volume='' image='' database='' opt_prefix='' service_options=''
for arg in "$@"; do
    case "$arg" in
        --container=*) container=${arg#*=} ;;
        --volume=*) volume=${arg#*=} ;;
        --image=*) image=${arg#*=} ;;
        --database=*) database=${arg#*=} ;;
        --opt-prefix=*) opt_prefix=${arg#*=} ;;
        --service-options=*) service_options=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
for v in container volume image database opt_prefix service_options; do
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
# The flags the running server gets: server-options.sh, run in a throwaway container of the same
# image (it reads the server version there), with the toolkit's and the service's options mounted as
# in the service's compose file and the service's variables passed by name, so values stay off the
# command line. A failure stops the summary: a partial set would fingerprint a different server.
toolkit="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
run_args=(--rm --network none --entrypoint bash -v "$toolkit:/pihx-mysql:ro" -v "$service_options:/pihx-mysql-service:ro")
for var in $(compgen -v "$opt_prefix" || true); do run_args+=(-e "$var"); done
flags=$(docker run "${run_args[@]}" "$image" /pihx-mysql/server-options.sh --detect \
    --service-options=/pihx-mysql-service --prefix="$opt_prefix") ||
    { echo "error: the server's options could not be read (see above)" >&2; exit 1; }
while IFS= read -r flag; do
    [ -z "$flag" ] || args+=(--server-opt="$flag")
done <<< "$flags"
exec "$fingerprint" "${args[@]}"
