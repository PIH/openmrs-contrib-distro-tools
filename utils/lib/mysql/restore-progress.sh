#!/bin/sh
# Shows how far `initialize` has got restoring a MySQL service, every 30 seconds until Ctrl-C: the
# body of the service's `restore-progress` command, run by its commands/restore-progress (which says
# `pihx: no-lock`).
#
# Usage: restore-progress.sh --service=<svc> -- [<seconds between lines> [<seconds of rate>]]
#
# Run it in a second terminal while `pihx <instance> initialize` restores the service. It reads file
# offsets and sizes in the restore's containers, never the data:
#   a dump (.sql, .sql.gz, or one extracted from .sql.7z/.zip, shown while it is extracted): how
#     much of the file MySQL has read, as pv would (for a .sql.gz, of the compressed file), and
#     about how long is left at the rate of the last <seconds of rate> (default 300): an import
#     slows as its tables grow, so the rate since the start would say too little
#   a Percona backup: how much has been extracted, then how much of it is copied into db-data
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
        set -- $copy_back
        if [ $# -eq 2 ]; then
            echo "$stamp Percona copy-back: $(human "$2") of $(human "$1") in db-data ($(( $2 * 100 / $1 ))%)"
        elif [ -n "$extracted" ]; then
            echo "$stamp extracting the Percona backup: $(human "$extracted") so far"
        elif [ -n "$extracted_dump" ]; then
            echo "$stamp extracting the dump archive: $(human "$extracted_dump") so far"
        elif [ "$(docker inspect -f '{{.State.Running}}' "$SERVICE_NAME-$service" 2>/dev/null)" = true ]; then
            # After a copy-back, or once a dump is imported, initialize finishes with the server itself.
            echo "$stamp $service is running: no restore step is (initialize is finishing, or has finished)"
        else
            echo "$stamp nothing of $service's restore is running"
        fi
    fi
    sleep "$interval"
done
