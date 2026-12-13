#!/bin/sh
# Shows how far `initialize` has got restoring a MySQL service, every 30 seconds until Ctrl-C: the
# body of the service's `restore-progress` command, run by its commands/restore-progress (which says
# `pihx: no-lock`).
#
# Usage: restore-progress.sh --service=<svc> -- [<seconds between lines> [<seconds of rate>]]
#
# Run it in a second terminal while `pihx <instance> initialize` restores the service. It reads file
# offsets and sizes in the restore's containers, and a MySQL Shell dump's @.done.json (sizes and
# counts), never the rows:
#   a dump (.sql, .sql.gz, or one extracted from .sql.7z/.zip, shown while it is extracted): how
#     much of the file MySQL has read, as pv would (for a .sql.gz, of the compressed file), and
#     about how long is left at the rate of the last <seconds of rate> (default 300): an import
#     slows as its tables grow, so the rate since the start would say too little
#   a Percona backup: how much has been extracted, then how much of it is copied into db-data
#   a MySQL Shell dump: how much has been extracted, then how big db-data is while it loads, beside
#     the size of the dump's rows (dataBytes in its @.done.json, uncompressed): db-data ends larger
#     than that, with the indexes, so it says roughly how far the load has got, not when it ends
set -eu

service=''
while [ $# -gt 0 ]; do
    case "$1" in
        --service=*) service=${1#*=} ;;
        --) shift; break ;;
        *) echo "error: unknown argument: $1 (the user's arguments follow --)" >&2; exit 2 ;;
    esac
    shift
done
[ -n "$service" ] || { echo "error: --service is required" >&2; exit 2; }

interval=${1:-30}
window=${2:-300}
for n in "$interval" "$window"; do
    case "$n" in
        ''|*[!0-9]*|0) echo "usage: pihx $PIHX_INSTANCE $service restore-progress [<seconds> [<seconds of rate>]]" >&2; exit 2 ;;
    esac
done

# The size in bytes of each path given, in container $1 if it's running.
sizes() {
    container=$1; shift
    docker exec "$container" du -sk "$@" 2>/dev/null | while read -r kb _; do echo $((kb * 1024)); done
}
# The size of a MySQL Shell dump's rows, uncompressed (dataBytes, the first line of its @.done.json
# that names it), if its loader is running.
mysqlsh_data_bytes() {
    docker exec "$SERVICE_NAME-load-mysqlsh-dump" cat /staging/dump/@.done.json 2>/dev/null \
        | sed -n 's/^ *"dataBytes": *\([0-9][0-9]*\).*/\1/p' | head -1
}
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
human() { awk -v b="$1" 'BEGIN { if (b >= 1073741824) printf "%.1fG", b / 1073741824; else printf "%.0fM", b / 1048576 }'; }

# "<offset> <size>" of the dump under /docker-entrypoint-initdb.d that a process in the service is
# reading: gunzip for a .sql.gz, mysql for a .sql (MySQL's entrypoint imports it on first start).
# The restore's .sh scripts there (change buffer, routines, ANALYZE) are open while they run: not
# the dump, so skipped.
# Privileged and as root: the entrypoint switched to the mysql user, which makes its processes'
# open files readable only with ptrace rights. The exec reads /proc and nothing else.
dump_read() {
    # shellcheck disable=SC2016 # expanded in the container
    docker exec --privileged -u 0 "$SERVICE_NAME-$service" sh -c '
        for fd in /proc/[0-9]*/fd/*; do
            file=$(readlink "$fd" 2>/dev/null) || continue
            case "$file" in
                /docker-entrypoint-initdb.d/*.sh) continue ;;
                /docker-entrypoint-initdb.d/*) ;;
                *) continue ;;
            esac
            info=$(echo "$fd" | sed "s|/fd/|/fdinfo/|")
            echo "$(sed -n "s/^pos:[[:space:]]*//p" "$info") $(stat -L -c %s "$file")"
            exit 0
        done' 2>/dev/null || true
}

# Said before anything is measured, so a slow first measurement doesn't look like nothing happening.
echo "Watching $SERVICE_NAME's $service restore every ${interval}s (Ctrl-C to stop)."
start=$(date +%s)
recent=""   # "<time> <offset>" readings of the last <window> seconds: the time left is from their rate
while true; do
    now=$(date +%s)
    stamp="+$(( (now - start) / 60 ))m"
    read_pos=$(dump_read)
    if [ -n "$read_pos" ]; then
        set -- $read_pos
        recent=$(printf '%s\n%s %s\n' "$recent" "$now" "$1" | awk -v since=$((now - window)) 'NF == 2 && $1 >= since')
        oldest_time=${recent%% *}
        oldest_pos=$(echo "$recent" | head -1 | cut -d" " -f2)
        left=""
        if [ "$1" -gt "$oldest_pos" ]; then
            left=", about $(( ($2 - $1) * (now - oldest_time) / ($1 - oldest_pos) / 60 ))m left"
        fi
        echo "$stamp dump import: $(human "$1") of $(human "$2") read ($(( $1 * 100 / $2 ))%)$left"
    else
        # Two sizes while the copy-back runs (the backup, then db-data); one while it's extracted.
        copy_back=$(sizes "$SERVICE_NAME-restore-mysql-volume" /staging/backup /var/lib/mysql)
        extracted=$(sizes "$SERVICE_NAME-extract-percona-backup" /staging)
        # A .sql.7z or .sql.zip, extracted into db-init before the service starts.
        extracted_dump=$(sizes "$SERVICE_NAME-restore-mysql-dump-archive" /target)
        # A MySQL Shell dump, copied or extracted into its staging volume before the server starts.
        extracted_mysqlsh=$(sizes "$SERVICE_NAME-extract-mysqlsh-dump" /staging)
        set -- $copy_back
        if [ $# -eq 2 ]; then
            echo "$stamp Percona copy-back: $(human "$2") of $(human "$1") in db-data ($(( $2 * 100 / $1 ))%)"
        elif [ -n "$extracted" ]; then
            echo "$stamp extracting the Percona backup: $(human "$extracted") so far"
        elif [ -n "$extracted_dump" ]; then
            echo "$stamp extracting the dump archive: $(human "$extracted_dump") so far"
        elif [ -n "$extracted_mysqlsh" ]; then
            echo "$stamp extracting the MySQL Shell dump: $(human "$extracted_mysqlsh") so far"
        elif running "$SERVICE_NAME-load-mysqlsh-dump"; then
            # The server's data directory, as the loader fills it.
            db_data=$(sizes "$SERVICE_NAME-$service" /var/lib/mysql)
            data_bytes=$(mysqlsh_data_bytes)
            of=""
            [ -z "$data_bytes" ] || of=" of about $(human "$data_bytes") of data"
            echo "$stamp MySQL Shell load: db-data $(human "${db_data:-0}")$of"
        elif running "$SERVICE_NAME-$service"; then
            # After a copy-back, or once a dump is imported, initialize finishes with the server itself.
            echo "$stamp $service is running: no restore step is (initialize is finishing, or has finished)"
        else
            echo "$stamp nothing of $service's restore is running"
        fi
    fi
    sleep "$interval"
done
