#!/bin/bash
# Makes a new MySQL container, on another image (e.g. mysql:8.4, or mysql:5.6 for a tuning copy),
# holding a copy of one database of a running MySQL container. The source is only read: it is never
# written to or stopped. Run it on the host that runs the source container. A copy to 8.4 also
# rehearses a migration's dump and load.
#
# Usage: openmrs-utils copy-mysql --from=<container> --name=<new container> --port=<host port>
#            --password-file=<file> [--image=mysql:8.4] [--database=openmrs] [--threads=4]
#            [--buffer-pool=<size>] [--data-dir=<dir>] [--options-file=<file.cnf>] [--replace]
#   --from           the running source container
#   --name           the new container (not the source)
#   --port           the host port the new container's MySQL listens on, on 127.0.0.1 only (1-65535)
#   --password-file  a new file the copy's generated root password is written to (mode 0600)
#   --image          the copy's image, by a version tag such as 8.4 or 5.6.51 (default mysql:8.4;
#                    never latest, a digest or a bare name)
#   --database       the database to copy (default openmrs)
#   --threads        threads for the dump and the load (default 4)
#   --buffer-pool    the copy's innodb_buffer_pool_size (e.g. 4G; default: the source's)
#   --data-dir       a new host directory for the copy's data (default: <name>-data in the current
#                    directory), bind-mounted as its /var/lib/mysql
#   --options-file   server options (a .cnf file), mounted read-only in the copy's /etc/mysql/conf.d.
#                    Required when --image is neither 8.4 nor the source's own major version, which
#                    have tested options
#   --replace        remove an existing --name first, but only a copy of the same source, with its
#                    data directory if it is --data-dir; and overwrite --password-file
#   MYSQL_PASSWORD   the source's root password (required), as for check-mysql-upgrade
#
# Server options: openmrs-db's base options, then the toolkit's and openmrs-db's 8.4 options for an 8.4
# copy (lib/mysql/server-options.sh, for the image's version), then the buffer pool: the source's, or
# --buffer-pool. An 8.4 copy also gets --disable-log-bin and --innodb-flush-method=fsync. With
# --options-file, that file replaces the layered options: none are passed, and the buffer pool and the
# 8.4 flags still are. The file should set max_allowed_packet
# if the data needs it: copy-mysql no longer adds it. A 5.6 or 8.4 copy gets openmrs-db's base options
# (utf8, net timeouts, log_bin_trust_function_creators), like a real instance.
# A copy on the source's own major version needs nothing more (a tuning copy, or a
# 5.6 copy of a 5.6 source). Any other version needs --options-file.
#
# How: a copy on 5.7 or later is dumped with MySQL Shell (util.dumpSchemas, strip_definers) from
# MYSQL_CLIENT_IMAGE, as the nightly MySQL Shell backup is, and loaded with lib/mysql/mysqlsh-load.sh,
# as initialize loads one, with the change buffer on and merged by a slow shutdown, then the tables
# analyzed. A copy below 5.7, which util.loadDump can't load into, gets a mysqldump without definers.
# An 8.4 copy then has its zero-date column defaults dropped (lib/mysql/drop-zero-date-defaults.sql).
# The dump is kept in a directory beside --data-dir while it runs, and removed however the run ends;
# only a failed load's messages are kept, in <name>-load.log beside it (mode 0600; it can quote a row).
# The MySQL Shell dump (consistent: true) briefly takes FLUSH TABLES WITH READ LOCK on the source: it
# writes nothing, but can stall the source's writes behind a long-running query.
# Memory: the copy's buffer pool defaults to the source's, so with the source that is two full buffer
# pools; check `free`, or give --buffer-pool.
# The copy has the source's TZ, and carries the label org.pih.copy-of=<source container>, which
# --replace checks. Passwords reach the containers by name or on stdin, never on a command line.
#
# Output: on success, one line on stdout,
#   copied <source> (<version>) to <name> (<image>) on 127.0.0.1:<port> in <s>s
# and the copy running. Progress and errors go to stderr.
# Exit status: 0 when copied; 1 when it failed, after removing the container, data directory and
# password file it made (never anything of the source); 130, 143 or 129 when interrupted (INT, TERM,
# HUP), after the same cleanup; 2 for a usage error or a refusal, with
# nothing changed.

set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
. "$UTILS_DIR/lib/mysql.sh"

# A usage error or refusal: exit 2, nothing changed.
refuse() { echo "error: $*" >&2; _ERROR_REPORTED=true; exit 2; }

# Bash runs the EXIT trap on a fatal signal with status 0, which would skip the on_failure cleanup:
# a signal exits with its own non-zero status instead, so Ctrl-C removes the half-made copy too.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

START=$SECONDS
FROM='' NAME='' PORT='' PASSWORD_FILE='' OPTIONS_FILE='' BUFFER_POOL='' DATA_DIR=''
IMAGE=mysql:8.4
DATABASE=openmrs
THREADS=4
REPLACE=false
for arg in "$@"; do
    case "$arg" in
        --from=*) FROM="${arg#*=}" ;;
        --name=*) NAME="${arg#*=}" ;;
        --port=*) PORT="${arg#*=}" ;;
        --password-file=*) PASSWORD_FILE="${arg#*=}" ;;
        --image=*) IMAGE="${arg#*=}" ;;
        --database=*) DATABASE="${arg#*=}" ;;
        --threads=*) THREADS="${arg#*=}" ;;
        --buffer-pool=*) BUFFER_POOL="${arg#*=}" ;;
        --data-dir=*) DATA_DIR="${arg#*=}" ;;
        --options-file=*) OPTIONS_FILE="${arg#*=}" ;;
        --replace) REPLACE=true ;;
        *) refuse "unknown argument: $arg" ;;
    esac
done
[ -n "$FROM" ] || refuse "--from is required"
[ -n "$NAME" ] || refuse "--name is required"
[ -n "$PORT" ] || refuse "--port is required"
[ -n "$PASSWORD_FILE" ] || refuse "--password-file is required"
[ "$NAME" != "$FROM" ] || refuse "--name $NAME is the source: name the copy something else"
[[ $PORT =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || refuse "--port must be a number from 1 to 65535"
[[ $THREADS =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ] || refuse "--threads must be a positive number"
[ -z "$OPTIONS_FILE" ] || [ -r "$OPTIONS_FILE" ] || refuse "can't read --options-file $OPTIONS_FILE"
# Absolute, for docker -v and for messages.
DATA_DIR=$(abs_path "${DATA_DIR:-$NAME-data}")
PASSWORD_FILE=$(abs_path "$PASSWORD_FILE")
[ -z "$OPTIONS_FILE" ] || OPTIONS_FILE=$(abs_path "$OPTIONS_FILE")

# The image's tag, and its major version (8.4.3 -> 8.4). Content tags only: no digest, no bare name,
# nothing that isn't a version.
case $IMAGE in *@*) refuse "--image $IMAGE: use a version tag, not a digest" ;; esac
case "${IMAGE##*/}" in
    *:*) TAG=${IMAGE##*:} ;;
    *) refuse "--image $IMAGE needs a tag, e.g. mysql:8.4: images are used by content tag" ;;
esac
[[ $TAG =~ ^[0-9]+\.[0-9]+ ]] || refuse "--image $IMAGE: the tag must be a version like 8.4 or 5.6.51, not $TAG"
major() { echo "$1" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/'; }
IMAGE_MAJOR=$(major "$TAG")
# True if the copy's MySQL is older than 5.7, which util.loadDump can't load into.
below_57() { [ "$IMAGE_MAJOR" != 5.7 ] && [ "$(printf '%s\n5.7\n' "$IMAGE_MAJOR" | sort -V | head -n 1)" = "$IMAGE_MAJOR" ]; }

DB_CONTAINER=$FROM
[ -n "${MYSQL_PASSWORD:-}${MYSQL_ROOT_PASSWORD:-}" ] || refuse "MYSQL_PASSWORD must be set: the root password of $FROM"
mysql_password

# Docker: the source, and any existing --name, its data directory and the password file.
[ "$(docker container inspect -f '{{.State.Running}}' "$FROM" 2>/dev/null || true)" = true ] ||
    refuse "$FROM is not running: start it first"
REPLACING=false
OLD_DATA_DIR=''
if existing_label=$(docker container inspect -f '{{index .Config.Labels "org.pih.copy-of"}}' "$NAME" 2>/dev/null); then
    $REPLACE || refuse "container $NAME already exists: pass --replace to replace it, if it is a copy of $FROM"
    [ "$existing_label" = "$FROM" ] || refuse "container $NAME is not a copy of $FROM: won't replace it"
    REPLACING=true
    OLD_DATA_DIR=$(docker container inspect -f \
        '{{range .Mounts}}{{if eq .Destination "/var/lib/mysql"}}{{.Source}}{{end}}{{end}}' "$NAME" 2>/dev/null || true)
fi
[ ! -e "$PASSWORD_FILE" ] || $REPLACE || refuse "$PASSWORD_FILE already exists: pass --replace to overwrite it"
if [ -e "$DATA_DIR" ] && ! { $REPLACING && [ "$OLD_DATA_DIR" = "$DATA_DIR" ]; }; then
    refuse "$DATA_DIR already exists: give another --data-dir, or remove it (--replace removes only the data directory of the copy it replaces)"
fi

mysql_connect "$DB_PASSWORD"
SOURCE_VERSION=$(sql "SELECT SUBSTRING_INDEX(VERSION(), '-', 1)") || die "can't read the version of $FROM (is MYSQL_PASSWORD right?)"
SOURCE_MAJOR=$(major "$SOURCE_VERSION")
if [ -z "$OPTIONS_FILE" ] && [ "$IMAGE_MAJOR" != 8.4 ] && [ "$IMAGE_MAJOR" != "$SOURCE_MAJOR" ]; then
    refuse "no tested options for $IMAGE (MySQL $IMAGE_MAJOR) from a $SOURCE_MAJOR source: pass --options-file"
fi

# The layered server options (none with --options-file, which replaces them), read now so that a
# problem in them refuses before anything is made.
TOOLS_DIR=$(dirname "$UTILS_DIR")
if [ -z "$OPTIONS_FILE" ] && [ ! -d "$TOOLS_DIR/services/openmrs-db/options" ]; then
    refuse "$TOOLS_DIR/services/openmrs-db/options is missing: this tools directory is incomplete (or pass --options-file)"
fi
LAYERED_OPTIONS=''
if [ -z "$OPTIONS_FILE" ]; then
    LAYERED_OPTIONS=$("$UTILS_DIR/lib/mysql/server-options.sh" --engine=mysql --version="$IMAGE_MAJOR" \
        --service-options="$TOOLS_DIR/services/openmrs-db/options") ||
        refuse "can't read the server options for MySQL $IMAGE_MAJOR"
fi

# What the copy takes from the source: its TZ (none if it has none) and, unless given, its buffer pool.
SOURCE_TZ=$(docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$FROM" | sed -n 's/^TZ=//p')
if [ -z "$BUFFER_POOL" ]; then
    BUFFER_POOL=$(sql 'SELECT @@innodb_buffer_pool_size') || die "can't read the buffer pool size of $FROM"
fi

# --- Helpers for the copy --------------------------------------------------------------------------

# Empties and removes a directory the copy's server wrote (as its own user), in a container.
remove_dir() { # <dir>
    docker run --rm -v "$1:/t" "$ALPINE_IMAGE" find /t -mindepth 1 -delete >/dev/null 2>&1 || true
    rm -rf "$1"
}

# The mysql client in the copy, as root, with [args...] and stdin. The password reaches it as
# MYSQL_PWD, by name.
copy_mysql() { MYSQL_PWD=$COPY_PASSWORD docker exec -i -e MYSQL_PWD "$NAME" mysql -uroot "$@"; }

# The "pihx-restore: " lines of the restore scripts, on stderr; the rest (MySQL Shell's own output,
# which can quote a row in a warning) is left out.
restore_lines() { sed -n 's/^pihx-restore: //p' >&2; }

# Runs lib/mysql/import/<script> in the copy as MySQL's entrypoint runs it in a restore: in the
# server's container, over its socket, as root with the container's own MYSQL_ROOT_PASSWORD. Its body
# is one subshell, so bash has read all of stdin before it runs.
run_import_script() { # <script>
    docker exec -i "$NAME" bash -s < "$UTILS_DIR/lib/mysql/import/$1" | restore_lines ||
        die "$1 failed in $NAME"
}

# Waits for the copy's server to answer on TCP (its healthcheck), failing at once if it exits.
wait_for_copy() {
    if ! "$UTILS_DIR/wait-for-healthy.sh" --container="$NAME" --timeout=600; then
        docker logs --tail 30 "$NAME" >&2 || true
        die "$NAME didn't start (its last log lines are above)"
    fi
}

# --- The copy --------------------------------------------------------------------------------------

if $REPLACING; then
    note "Removing $NAME, the earlier copy of $FROM (--replace)."
    docker rm -f "$NAME" >/dev/null
    if [ "$OLD_DATA_DIR" = "$DATA_DIR" ]; then
        remove_dir "$DATA_DIR"
    elif [ -n "$OLD_DATA_DIR" ]; then
        note "Its data, $OLD_DATA_DIR, is not --data-dir: left as it is."
    fi
fi

# Cleanup on failure, which runs the latest registered first: the container, the password file, the
# data directory. The dump goes however the run ends. Nothing here names the source.
prepare_output_dir "$DATA_DIR"
COPY_PASSWORD=$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')
rm -f "$PASSWORD_FILE"
( umask 077; printf '%s\n' "$COPY_PASSWORD" > "$PASSWORD_FILE" )
on_failure "rm -f $(printf %q "$PASSWORD_FILE")"
# Unencrypted while it exists: mktemp makes it 0700.
WORK=$(mktemp -d "$(dirname "$DATA_DIR")/.$NAME-dump.XXXXXX")
on_exit "rm -rf $(printf %q "$WORK")"
# The load's own output (MySQL Shell's messages, with no password in it) is kept in $WORK; if the run
# fails, it is copied beside the data directory first (this runs before the line above), and named.
LOAD_LOG_KEPT="$(dirname "$DATA_DIR")/$NAME-load.log"
on_failure "[ ! -s $(printf %q "$WORK/load.log") ] || { ( umask 077; cp $(printf %q "$WORK/load.log") $(printf %q "$LOAD_LOG_KEPT") ) && note $(printf %q "The load's messages are in $LOAD_LOG_KEPT."); }"

# The dump. Client containers run as the caller, so the dump's files are the caller's.
note "Copying $DATABASE from $FROM (MySQL $SOURCE_VERSION) to $NAME ($IMAGE)."
if below_57; then
    note "Dumping $DATABASE with mysqldump."
    mysql_dump --single-transaction --routines --triggers --databases "$DATABASE" |
        strip_definers > "$WORK/dump.sql" || die "mysqldump of $DATABASE from $FROM failed"
else
    note "Dumping $DATABASE with MySQL Shell ($THREADS threads)."
    # As backup-mysqlsh.sh dumps: root's password on stdin, the values through the environment
    # (os.getenv), never spliced into the JS. strip_definers: the copy has none of the source's
    # accounts. On the source's own network namespace, so it needs no published port.
    export PIHX_DUMP_DIR=/work/dump PIHX_SCHEMA=$DATABASE PIHX_THREADS=$THREADS
    # shellcheck disable=SC2016 # JS, not shell: its values come from the environment.
    script='
util.dumpSchemas([os.getenv("PIHX_SCHEMA")], os.getenv("PIHX_DUMP_DIR"),
                 {threads: parseInt(os.getenv("PIHX_THREADS")), consistent: true, checksum: true,
                  compatibility: ["strip_definers"], showProgress: false});
'
    printf '%s\n' "$DB_PASSWORD" |
        docker run --rm -i --network "container:$FROM" --user "$(id -u):$(id -g)" \
            -e MYSQLSH_USER_CONFIG_HOME=/tmp -e PIHX_DUMP_DIR -e PIHX_SCHEMA -e PIHX_THREADS \
            -v "$WORK:/work" --entrypoint mysqlsh "$MYSQL_CLIENT_IMAGE" \
            --js --passwords-from-stdin --uri root@127.0.0.1:3306 -e "$script" >&2 ||
        die "util.dumpSchemas of $DATABASE from $FROM failed (see MySQL Shell's messages above)"
    # mysqlsh's password prompt has no newline.
    echo >&2
fi

# The copy's server.
# The buffer pool is the copy's own (below), so the layers' is dropped.
SERVER_FLAGS=()
while IFS= read -r option; do
    case "$option" in "" | --innodb-buffer-pool-size | --innodb-buffer-pool-size=*) continue ;; esac
    SERVER_FLAGS+=("$option")
done <<< "$LAYERED_OPTIONS"
SERVER_FLAGS+=("--innodb-buffer-pool-size=$BUFFER_POOL")
[ "$IMAGE_MAJOR" != 8.4 ] || SERVER_FLAGS+=(--disable-log-bin --innodb-flush-method=fsync)
# The healthcheck pings over TCP, which only the real server answers (not the image's first-boot
# one), and needs no password: mysqladmin ping succeeds on "access denied" too.
RUN_ARGS=(-d --name "$NAME" --label "org.pih.copy-of=$FROM" -p "127.0.0.1:$PORT:3306"
    -e MYSQL_ROOT_PASSWORD -v "$DATA_DIR:/var/lib/mysql"
    --health-cmd 'mysqladmin ping -h 127.0.0.1 --silent' --health-interval 2s --health-timeout 5s
    --health-retries 3 --health-start-period 10m)
if [ -n "$SOURCE_TZ" ]; then
    RUN_ARGS+=(-e "TZ=$SOURCE_TZ")
    # The host's time zone data, as the openmrs-db service mounts it: mysql:5.6's is out of date.
    [ ! -d /usr/share/zoneinfo ] || RUN_ARGS+=(-v /usr/share/zoneinfo:/usr/share/zoneinfo:ro)
fi
[ -z "$OPTIONS_FILE" ] || RUN_ARGS+=(-v "$OPTIONS_FILE:/etc/mysql/conf.d/copy-mysql.cnf:ro")
on_failure "docker rm -f $(printf %q "$NAME") >/dev/null 2>&1; note $(printf %q "Removed the incomplete copy $NAME.")"
note "Starting $NAME on 127.0.0.1:$PORT."
MYSQL_ROOT_PASSWORD=$COPY_PASSWORD docker run "${RUN_ARGS[@]}" "$IMAGE" "${SERVER_FLAGS[@]}" >/dev/null
wait_for_copy

# The load.
if below_57; then
    note "Loading the dump into $NAME."
    copy_mysql < "$WORK/dump.sql" || die "loading the dump into $NAME failed"
else
    # util.loadDump loads each chunk with LOAD DATA LOCAL INFILE; this lasts until the restart below.
    copy_mysql -N -B -e 'SET GLOBAL local_infile = 1'
    run_import_script change-buffer-on.sh
    # As the restore overlay services/openmrs-db/restore/mysqlsh.yaml runs it, on the copy's network
    # namespace. The copy has no application account: what changes hands goes to root.
    MYSQL_ROOT_PASSWORD=$COPY_PASSWORD docker run --rm --network "container:$NAME" --user "$(id -u):$(id -g)" \
        -e MYSQL_HOST=127.0.0.1 -e MYSQL_PORT=3306 -e MYSQL_ROOT_PASSWORD -e "MYSQL_DATABASE=$DATABASE" \
        -e MYSQL_USER=root -e MYSQLSH_USER_CONFIG_HOME=/tmp -v "$WORK:/work" \
        -v "$UTILS_DIR/lib/mysql/mysqlsh-load.sh:/mysqlsh-load.sh:ro" \
        -v "$UTILS_DIR/lib/mysql/import/hand-routines-to-account.sh:/hand-routines-to-account.sh:ro" \
        --entrypoint bash "$MYSQL_CLIENT_IMAGE" /mysqlsh-load.sh --dump-dir=/work/dump \
        --threads="$THREADS" --progress-file=/work/load-progress.json | tee "$WORK/load.log" | restore_lines ||
        die "loading the dump into $NAME failed (MySQL Shell's messages are in $LOAD_LOG_KEPT)"
    # Sets a slow shutdown, which merges the change buffer; the restart is that shutdown.
    run_import_script merge-change-buffer.sh
    note "Restarting $NAME."
    docker stop -t 3600 "$NAME" >/dev/null
    docker start "$NAME" >/dev/null
    wait_for_copy
fi
run_import_script analyze-tables.sh
if [ "$IMAGE_MAJOR" = 8.4 ]; then
    note "Dropping zero-date column defaults, which fail any ALTER TABLE on 8.4."
    copy_mysql "$DATABASE" < "$UTILS_DIR/lib/mysql/drop-zero-date-defaults.sql" >&2 ||
        die "drop-zero-date-defaults.sql failed in $NAME"
fi

echo "copied $FROM ($SOURCE_VERSION) to $NAME ($IMAGE) on 127.0.0.1:$PORT in $((SECONDS - START))s"
