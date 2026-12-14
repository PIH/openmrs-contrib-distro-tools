#!/usr/bin/env bash
# Runs in MYSQL_CLIENT_IMAGE (mysql:8.4, which has mysqlsh, mysql and mysqldump): loads a MySQL Shell
# dump (util.dumpSchemas' directory), its data files checked first (zstd or gzip -t), into the
# server at MYSQL_HOST with util.loadDump, as root, then hands the routines, triggers and views that
# an account the server lacks defines (and on 8.x root@localhost's routines and triggers) to the
# service's account
# (import/hand-routines-to-account.sh, mounted beside it as /hand-routines-to-account.sh, or found
# next to this script). Run by a service's restore overlay, against a server started for the load.
#
# Usage: mysqlsh-load.sh --dump-dir=<dir> --threads=<n> --progress-file=<path> [--schema=<name>]
#   --schema  loads the dump's one schema under this name (default: the name it was dumped with)
# Environment:
#   MYSQL_HOST, MYSQL_PORT (default 3306), MYSQL_ROOT_PASSWORD  the server, and root's password
#   MYSQL_DATABASE, MYSQL_USER  the schema whose objects change hands, and the account they go to
#   MYSQLSH_USER_CONFIG_HOME    a writable directory for mysqlsh's own files (e.g. /tmp)
#
# Its lines that start with "pihx-restore: " are printed by initialize; MySQL Shell's own output
# stays in the log it keeps. The root password goes to mysqlsh on stdin (--passwords-from-stdin),
# never on a command line, and the values reach the JS through the environment (os.getenv), never
# spliced into its text, so no name or path can change what it runs.
set -euo pipefail

dump_dir='' threads='' progress_file='' schema=''
for arg in "$@"; do
    case "$arg" in
        --dump-dir=*) dump_dir=${arg#*=} ;;
        --threads=*) threads=${arg#*=} ;;
        --progress-file=*) progress_file=${arg#*=} ;;
        --schema=*) schema=${arg#*=} ;;
        *) echo "pihx-restore: error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
[ -n "$dump_dir" ] || { echo "pihx-restore: error: --dump-dir is required" >&2; exit 2; }
[ -n "$progress_file" ] || { echo "pihx-restore: error: --progress-file is required" >&2; exit 2; }
case "$threads" in
    ''|*[!0-9]*) echo "pihx-restore: error: --threads must be a number: $threads" >&2; exit 2 ;;
esac
: "${MYSQL_HOST:?MYSQL_HOST must be set}"
: "${MYSQL_ROOT_PASSWORD:?MYSQL_ROOT_PASSWORD must be set}"
: "${MYSQL_DATABASE:?MYSQL_DATABASE must be set}"
: "${MYSQL_USER:?MYSQL_USER must be set}"
port=${MYSQL_PORT:-3306}

start=$(date +%s)

# util.loadDump loads a data file that is cut short (e.g. by a copy that stopped part way) as far
# as it goes and reports success, with the table's other rows missing. So every compressed data file
# (zstd, MySQL Shell's default, or gzip) is read through first, one at a time. zstd shortens the
# names it prints to their last 20 characters, so this names a damaged file itself: its name only,
# never its rows (zstd's or gzip's own message stays in the log). An uncompressed dump
# (compression: "none") can't be checked this way.
echo "pihx-restore: Checking the dump's data files"
damaged=0
while IFS= read -r -d '' file; do
    case "$file" in
        *.zst) zstd -tq "$file" && continue ;;
        *) gzip -t "$file" && continue ;;
    esac
    echo "pihx-restore: error: ${file#"$dump_dir"/} is cut short or damaged"
    damaged=1
done < <(find "$dump_dir" -type f \( -name '*.zst' -o -name '*.gz' \) -print0)
if [ "$damaged" -ne 0 ]; then
    echo "pihx-restore: error: a data file of the dump is cut short or damaged: copy the dump again" >&2
    exit 1
fi

echo "pihx-restore: Loading the MySQL Shell dump with $threads threads"

# The options, for each run and why:
# - deferTableIndexes 'all': secondary indexes are built after the rows, in one sort per index,
#   rather than updated row by row (the fastest in the UHM-3175 trials).
# - skipBinlog: the load isn't written to binary logs (the server also runs with skip_log_bin).
# - analyzeTables 'on': counts the rows of every table, so the first queries are planned on real
#   counts (as import/analyze-tables.sh does after a mysqldump import).
# - ignoreVersion: a dump from 5.6 or 5.7 loads into 8.4 (the restore's prepare has already refused
#   one from a newer MySQL).
# - progressFile: where a load resumes from, and what its progress is read from.
# - showProgress false: no progress bar in the log initialize keeps.
# - checksum, when the dump has checksums (its @.json says so; util.dumpSchemas' checksum: true, as
#   the nightly backup makes): after the load, each table's rows are checked against the dump's
#   checksums, and a mismatch fails the load. loadDump refuses the option for a dump without them.
#   Not with schema: MySQL Shell 8.4.10 then looks for the dump's own schema name and fails.
#   The JS prints which it did on a line of its own ("pihx-checksum: on|none|renamed"), for the
#   lines below.
export PIHX_DUMP_DIR=$dump_dir PIHX_THREADS=$threads PIHX_PROGRESS_FILE=$progress_file \
    PIHX_SCHEMA=$schema
# shellcheck disable=SC2016 # JS, not shell: its values come from the environment.
script='
var options = {threads: parseInt(os.getenv("PIHX_THREADS")), deferTableIndexes: "all",
               skipBinlog: true, analyzeTables: "on", ignoreVersion: true,
               progressFile: os.getenv("PIHX_PROGRESS_FILE"), showProgress: false};
if (os.getenv("PIHX_SCHEMA")) options.schema = os.getenv("PIHX_SCHEMA");
var meta = JSON.parse(os.loadTextFile(os.getenv("PIHX_DUMP_DIR") + "/@.json"));
var checksum = !meta.checksum ? "none" : options.schema ? "renamed" : "on";
if (checksum == "on") options.checksum = true;
println("\npihx-checksum: " + checksum);
util.loadDump(os.getenv("PIHX_DUMP_DIR"), options);
'
# MySQL Shell's output, both streams in one, is also copied to a file in this container, for the
# warning count below (only the count is printed). In one stream, mysqlsh's password prompt
# ("Please provide the password for ...: "), which it writes with no newline, is followed on its line
# by its first message.
mysqlsh_output=$(mktemp)
trap 'rm -f "$mysqlsh_output"' EXIT
load_status=0
printf '%s\n' "$MYSQL_ROOT_PASSWORD" |
    mysqlsh --js --passwords-from-stdin --uri "root@$MYSQL_HOST:$port" -e "$script" 2>&1 |
    tee "$mysqlsh_output" || load_status=$?
# Docker's log splits the output into lines, so the next line this container writes to stdout would
# continue the last one mysqlsh left open (the prompt's, if it wrote nothing else), and initialize,
# which shows only lines that start with "pihx-restore: ", wouldn't show it. This ends that line.
echo
if [ "$load_status" -ne 0 ]; then
    if grep -q 'Checksum verification failed' "$mysqlsh_output"; then
        echo "pihx-restore: error: the loaded rows don't match the dump's checksums (a data file was" \
            "changed after the dump was made); MySQL Shell's messages are in this container's log" >&2
    else
        echo "pihx-restore: error: util.loadDump failed; MySQL Shell's messages are in this container's log" >&2
    fi
    exit 1
fi
case "$(grep -o '^pihx-checksum: [a-z]*' "$mysqlsh_output" | tail -n 1)" in
    'pihx-checksum: on')
        echo "pihx-restore: The loaded rows match the dump's checksums" ;;
    'pihx-checksum: none')
        echo "pihx-restore: The dump has no checksums, so the loaded rows weren't checked against it" ;;
    'pihx-checksum: renamed')
        echo "pihx-restore: The loaded rows weren't checked against the dump's checksums: MySQL Shell" \
            "can't check them when it loads a schema under another name" ;;
esac
# util.loadDump loads each chunk with LOAD DATA ... REPLACE: a row whose key is already there
# replaces it, and a value cut to fit its column is a warning, not an error. Its last lines count
# the warnings ("<n> warnings were reported during the load."): that number is printed, never a
# warning's text, which can quote a row. Nothing is printed if MySQL Shell words it otherwise.
warnings=$(grep -o '[0-9][0-9]* warnings* were reported' "$mysqlsh_output" | tail -n 1 |
    grep -o '^[0-9]*' || true)
if [ -n "$warnings" ]; then
    echo "pihx-restore: util.loadDump reported $warnings warning(s); MySQL Shell's messages are in" \
        "this container's log"
fi

# The dump keeps its definers: root@localhost's routines and triggers are the instance account's to
# replace, and those of an account the server doesn't have wouldn't run (hand-routines-to-account.sh
# says why). Over TCP to MYSQL_HOST.
hand_over=/hand-routines-to-account.sh
[ -f "$hand_over" ] || hand_over="$(dirname "$0")/import/hand-routines-to-account.sh"
if ! MYSQL_PORT=$port HAND_OVER_ORPHANED_DEFINERS=1 bash "$hand_over"; then
    echo "pihx-restore: error: handing the loaded routines, triggers and views to $MYSQL_USER failed;" \
        "the messages are in this container's log" >&2
    exit 1
fi

# The time from the start of the check to the end of the hand-over: seconds under a minute, then
# minutes, rounded.
seconds=$(( $(date +%s) - start ))
if [ "$seconds" -lt 60 ]; then
    echo "pihx-restore: Loaded in $seconds s"
else
    echo "pihx-restore: Loaded in $(( (seconds + 30) / 60 )) min"
fi
