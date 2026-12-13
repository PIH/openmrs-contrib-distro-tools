#!/bin/bash
# Runs SQL on the stopped instance's database, with nothing else of the instance running.
#
# Usage: pihx <instance> openmrs-db sql                   a mysql prompt, at a terminal
#        pihx <instance> openmrs-db sql -e '<statements>'  e.g. a query or an update
#        pihx <instance> openmrs-db sql < script.sql       a script, stopping at its first error
#
# Statements given with -e (or --execute=) are on pihx's command line, so the host's ps and your
# shell history show them: anything sensitive (a password, a patient's details) goes in a script on
# standard input instead.
#
# For changes that must be made before OpenMRS starts, e.g. on a restored copy of another instance:
# turning off its scheduled tasks and integrations, or de-identifying it
# (docs/copying-an-instance.md). `pihx <instance> start` always starts OpenMRS too, which would start
# sending and serving whatever the database holds.
#
# The instance must be stopped, openmrs-db included: OpenMRS wouldn't see changes made under it (on a
# running instance, `pihx <instance> compose exec openmrs-db ...` reaches the database). openmrs-db is
# started alone, as the instance's own compose service (its image, server options and volume), mysql
# runs in it as root on the openmrs database, and openmrs-db is stopped again, also after an error or
# Ctrl-C: the instance is left stopped. The root password reaches mysql as MYSQL_PWD, never on a
# command line. Run through pihx, which holds the instance lock, waits for this script's clean-up
# when interrupted, and sets the environment (pihx/script.py).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }
compose() { docker compose --project-directory "$PIHX_INSTANCE_DIR" "$@"; }

usage="usage: pihx $PIHX_INSTANCE openmrs-db sql [-e '<statements>' | < script.sql]"
statements=""
case $# in
    0) ;;
    1) case "$1" in
           --execute=?*) statements="${1#--execute=}" ;;
           *) die "$usage" ;;
       esac ;;
    2) [ "$1" = -e ] && [ -n "$2" ] || die "$usage"
       statements="$2" ;;
    *) die "$usage" ;;
esac

volume="${SERVICE_NAME}_db-data"
docker volume inspect "$volume" >/dev/null 2>&1 ||
    die "$volume doesn't exist -- no database to work on (initialize or start the instance first)"

# Any container of the instance that isn't stopped: running, restarting (e.g. an OpenMRS in a crash
# loop, between its attempts), paused or being removed.
db="$SERVICE_NAME-openmrs-db"
active=$(docker ps -a --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --format '{{.Names}} {{.State}}' | awk '$2 != "exited" && $2 != "created" && $2 != "dead" {print $1}')
if [ -n "$active" ]; then
    die "the instance is running ($(echo "$active" | tr '\n' ' ' | sed 's/ $//')): stop it first (pihx $PIHX_INSTANCE stop). To work on its running database instead: pihx $PIHX_INSTANCE compose exec openmrs-db ..."
fi

# Whatever happens from here, the instance is brought down again (as pihx stop does: openmrs-db's
# container and the network it started on), with a long timeout: InnoDB writes everything out on a
# clean shutdown, and a large database can take a while. Further Ctrl-Cs (and SIGTERM, SIGHUP) can't
# cut the stop short: this script ignores them from here, and docker compose, which would turn them
# back on, runs in a session of its own (setsid), out of reach of the terminal and of pihx, which
# signal this script's process group. If anything of the instance is still there after it, it says so
# and fails.
stop_db() {
    local status=$?
    trap '' INT TERM HUP
    echo "Stopping openmrs-db" >&2
    setsid docker compose --project-directory "$PIHX_INSTANCE_DIR" --profile '*' down --remove-orphans \
        --timeout 300 >/dev/null 2>&1 || true
    if [ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME")" ]; then
        echo "error: $db wasn't stopped: run pihx $PIHX_INSTANCE stop before anything else" >&2
        [ "$status" -ne 0 ] || status=1
    fi
    exit "$status"
}
trap stop_db EXIT
# SIGTERM and SIGHUP wait for what's running to finish, then stop the database: bash would otherwise
# run stop_db at once, with docker compose or the client still going. Without a terminal, pihx sends
# them to everything this runs too, so that's soon; at a terminal it sends them to this script alone,
# which then waits for the start-up or the SQL to finish (docker stop needs a long --time for that).
trap 'exit 143' TERM
trap 'exit 129' HUP

# For when the database doesn't start: what docker compose said (e.g. that the port is taken) and the
# database's own log, which goes with its container when this exits. Kept in the instance directory,
# readable by its owner only (a database's errors can quote rows), and not printed.
fail_with_log() { # <message> [docker compose's output] [a hint]
    local log="$PIHX_INSTANCE_DIR/openmrs-db-sql.log"
    (
        umask 077
        {
            echo "--- docker compose up ---"
            printf '%s\n' "${2:-}"
            echo "--- openmrs-db's log ---"
            docker logs "$db" 2>&1
        } > "$log"
    ) || true
    die "$1 (its log is in $log)${3:+. $3}"
}

echo "Starting openmrs-db alone" >&2
up_output=$(compose up -d --no-deps openmrs-db 2>&1) || fail_with_log "couldn't start openmrs-db" "$up_output"
# A large data directory can spend a long time in crash recovery first.
unhealthy_hint="If OPENMRS_DB_PASSWORD has changed since the database was set up, its healthcheck can't"
unhealthy_hint+=" log in: run pihx $PIHX_INSTANCE openmrs-db reset-accounts"
echo "Waiting for openmrs-db to be ready (up to an hour; Ctrl-C to give up)" >&2
"$PIHX_TOOLS/utils/wait-for-healthy.sh" --container="$db" --timeout=3600 >/dev/null ||
    fail_with_log "$db didn't become healthy" "" "$unhealthy_hint"

# The client in the database's image (MariaDB 11+ images have only mariadb), in the server's
# character set when the instance sets one, so text in a script arrives as written.
client_args=(-uroot)
[ -z "${OPENMRS_DB_OPT_character_set_server:-}" ] ||
    client_args+=("--default-character-set=$OPENMRS_DB_OPT_character_set_server")
export MYSQL_PWD="$OPENMRS_DB_ROOT_PASSWORD"
# Its process id is kept in the container, so an interrupted run can end it (below).
client='echo $$ > /tmp/pihx-sql.pid; client=$(command -v mysql || command -v mariadb); exec "$client" "$@" openmrs'

if [ -z "$statements" ] && [ -t 0 ]; then
    # At a terminal, Ctrl-C belongs to the mysql prompt (it cancels the statement being typed).
    # SIGTERM or SIGHUP stops the database at once (stop_db), which ends the prompt: waiting for the
    # prompt to end could mean forever, e.g. once an SSH connection has dropped and pihx's container
    # is stopped to recover.
    trap - TERM HUP
    status=0
    docker exec -it -e MYSQL_PWD "$db" sh -c "$client" sh "${client_args[@]}" || status=$?
    exit "$status"
fi

# Statements or a script, in batch mode, which stops at the first error with a non-zero status.
# Ctrl-C ends the docker exec client (it reaches it from the terminal, or from pihx, which passes it
# to this script's whole process group; SIGTERM and SIGHUP likewise, without a terminal). That doesn't
# reach mysql in the container, which would go on with the statements it already has until the
# database stops: so it's ended here first. A statement it was running may still finish.
interrupted=
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
trap 'interrupted=129' HUP
status=0
if [ -n "$statements" ]; then
    printf '%s\n' "$statements" | docker exec -i -e MYSQL_PWD "$db" sh -c "$client" sh "${client_args[@]}" || status=$?
else
    docker exec -i -e MYSQL_PWD "$db" sh -c "$client" sh "${client_args[@]}" || status=$?
fi
if [ -n "$interrupted" ]; then
    docker exec "$db" sh -c 'kill -9 "$(cat /tmp/pihx-sql.pid)"' >/dev/null 2>&1 || true
    echo "error: interrupted; the statements that had finished were applied, and the one running may have been" >&2
    exit "$interrupted"
fi
[ "$status" -eq 0 ] || echo "error: the SQL failed (exit $status); statements before the failing one were applied" >&2
exit "$status"
