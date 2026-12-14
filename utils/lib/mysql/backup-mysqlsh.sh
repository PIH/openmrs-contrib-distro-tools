#!/bin/bash
# A MySQL service's nightly backup as a MySQL Shell dump, run by the backups service through the
# service's own scripts/backup.sh (the alternative to backup-dump.sh): util.dumpSchemas of
# MYSQL_DATABASE, and of BACKUP_EXTRA_DATABASES, into a staging directory in the run, then
# $BACKUP_NAME.mysqlsh.tar.gpg in BACKUP_RUN_DIR: a tar of that one directory
# ($BACKUP_NAME.mysqlsh/), encrypted with /opt/backup-lib/encrypt.sh. It restores much faster than a
# mysqldump (docs/backups.md). The unencrypted dump is on disk, in the backups volume, from the start
# of the dump until the encrypted file has been checked; the staging directory is removed however the
# script ends. Its steps log to stderr (the run's backup.log), with their times and sizes.
#
#   DB_HOST                     the server (the service's name on the instance's network)
#   MYSQL_DATABASE              the database
#   MYSQL_ROOT_PASSWORD         root's password
#   BACKUP_NAME                 the file's name (<name>.mysqlsh.tar.gpg) and the log lines' prefix
#   BACKUP_EXTRA_DATABASES      optional, other databases for the same dump
#   BACKUP_EXTRA_DATABASES_VAR  the service's variable for them, which a refusal names
#   BACKUP_RUN_DIR, ARCHIVE_PASSWORD  from the backups service
#   BACKUP_MIN_FREE, BACKUP_PREFIX    from the backups service (its env.defaults and compose.yaml)
#   BACKUP_LIB_DIR              where encrypt.sh and decrypt.sh are (default /opt/backup-lib)
#
# The passwords never reach a command line: root's goes to mysqlsh on stdin (the size query below gets it
# as MYSQL_PWD in mysql's environment, as backup-dump.sh does), and the archive's to encrypt.sh and
# decrypt.sh through the environment.
set -euo pipefail
: "${DB_HOST:?}" "${MYSQL_DATABASE:?}" "${MYSQL_ROOT_PASSWORD:?}" "${BACKUP_NAME:?}"
: "${BACKUP_RUN_DIR:?}" "${ARCHIVE_PASSWORD:?}"
lib=${BACKUP_LIB_DIR:-/opt/backup-lib}

source "${BASH_SOURCE[0]%/*}/backup-databases.sh"

# An instance whose backups container is still on the image from before MySQL Shell backups.
if ! command -v mysqlsh >/dev/null || ! command -v gpg >/dev/null; then
    echo "error: $BACKUP_NAME: the backups container predates MySQL Shell backups (no mysqlsh or gpg): run pihx <instance> update to recreate it" >&2
    exit 1
fi

DATABASES=("$MYSQL_DATABASE" ${EXTRA[@]+"${EXTRA[@]}"})
OUTPUT="$BACKUP_RUN_DIR/$BACKUP_NAME.mysqlsh.tar.gpg"
# Inside the run, so that the next backup run, which empties a run left .partial, takes it too. Its
# leading dot keeps the backups service from counting it as the service's backup.
STAGING="$BACKUP_RUN_DIR/.$BACKUP_NAME.mysqlsh-staging"
DUMP_NAME=$BACKUP_NAME.mysqlsh

# Prints a byte count as a short size: 3.5 GB, 120 MB, 40 KB.
human_size() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1073741824) printf "%.1f GB", b / 1073741824
        else if (b >= 1048576) printf "%.0f MB", b / 1048576
        else printf "%.0f KB", b / 1024
    }'
}

# Free space needed beyond the run's own check (backups' backup.sh, which counts only the final files):
# the dump's size, the encrypted file's size and BACKUP_MIN_FREE. The two sizes are alike, since gpg
# doesn't compress and the dump already is (zstd).
# The estimate is the size of the newest earlier run's file, which the backups volume holds beside this
# run, or, with none, the databases' size in information_schema divided by 10 (the UHM-3175 dump of
# MySQL Shell's zstd chunks was 3.47 GB from a 34.5 GB database: 1:10).
backups_dir=${BACKUPS_DIR:-$(dirname "$BACKUP_RUN_DIR")}
estimate=''
if [ -n "${BACKUP_PREFIX:-}" ]; then
    for run in "$backups_dir/${BACKUP_PREFIX}"_*/; do
        name=$(basename "$run")
        # Keep in step with complete_runs in services/backups/scripts/lib.sh.
        if [[ "${name#"${BACKUP_PREFIX}_"}" =~ ^[0-9]{8}T[0-9]{6}Z$ && -f "$run$BACKUP_NAME.mysqlsh.tar.gpg" ]]; then
            previous=$run$BACKUP_NAME.mysqlsh.tar.gpg   # the names sort by time: the last is the newest
        fi
    done
fi
if [ -n "${previous:-}" ]; then
    estimate=$(stat -c %s "$previous")
else
    # The names are checked above (letters, digits, _ and -), so they are safe in the SQL.
    in_list="'${DATABASES[0]}'"
    for db in "${DATABASES[@]:1}"; do in_list="$in_list,'$db'"; done
    raw=$(MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --protocol=TCP -h "$DB_HOST" -u root -N -B -e \
        "SELECT COALESCE(SUM(data_length + index_length), 0) FROM information_schema.tables WHERE table_schema IN ($in_list)") || {
        echo "error: $BACKUP_NAME: couldn't read the databases' size from $DB_HOST" >&2
        exit 1
    }
    [[ "$raw" =~ ^[0-9]+$ ]] || { echo "error: $BACKUP_NAME: unexpected size from $DB_HOST: '$raw'" >&2; exit 1; }
    estimate=$((raw / 10))
fi
# BACKUP_MIN_FREE is bytes, or with a K, M or G suffix, as in backups' backup.sh (keep in step with its
# parsing of it, services/backups/scripts/backup.sh).
min_free=${BACKUP_MIN_FREE:-2G}
case "$min_free" in
    *[0-9]K) mult=1024 ;; *[0-9]M) mult=$((1024 ** 2)) ;; *[0-9]G) mult=$((1024 ** 3)) ;; *) mult=1 ;;
esac
digits=${min_free%[KMG]}
[[ "$digits" =~ ^[0-9]{1,12}$ ]] || { echo "error: $BACKUP_NAME: BACKUP_MIN_FREE must be a byte count, or one with a K, M or G suffix, not '$min_free'" >&2; exit 1; }
needed=$((2 * estimate + 10#$digits * mult))
free=$(df -PB1 "$BACKUP_RUN_DIR" | awk 'NR == 2 { print $4 }')
[[ "$free" =~ ^[0-9]+$ ]] || { echo "error: $BACKUP_NAME: couldn't determine the free space in $BACKUP_RUN_DIR" >&2; exit 1; }
if [ "$free" -lt "$needed" ]; then
    echo "error: $BACKUP_NAME: not enough free space for the MySQL Shell backup: $needed bytes are needed (the dump and its encrypted copy, about $estimate bytes each, plus BACKUP_MIN_FREE) and $free bytes are free in $BACKUP_RUN_DIR" >&2
    exit 1
fi

# However this ends, the unencrypted dump goes, and so does an encrypted file that wasn't checked.
succeeded=no
cleanup() {
    rm -rf "$STAGING"
    if [ "$succeeded" != yes ]; then rm -f "$OUTPUT"; fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM
mkdir "$STAGING"

# util.dumpSchemas makes the dump directory itself. The values reach the JS through the environment
# (os.getenv), never spliced into its text, as in mysqlsh-load.sh.
# - consistent: every table is dumped as of one moment. On every version it briefly takes FLUSH TABLES
#   WITH READ LOCK while its threads start their transactions: that waits for running statements to end
#   and blocks writes meanwhile. On 8.0+ it then takes LOCK INSTANCE FOR BACKUP (blocks only DDL) and
#   releases the global lock at once; 5.6 and 5.7 have no backup lock, so they hold it until every
#   thread has started (docs/backups.md).
# - checksum: the dump holds table checksums, which loadDump can check.
# - threads 2: the container's memory limit (BACKUP_MEMORY_LIMIT, 1g by default) is kept.
# - showProgress false: no progress bar in the log.
export PIHX_DUMP_DIR="$STAGING/$DUMP_NAME" PIHX_SCHEMAS="${DATABASES[*]}"
# MySQL Shell writes its own files (logs, history) to a directory that is also removed with the staging.
export MYSQLSH_USER_CONFIG_HOME="$STAGING/.mysqlsh"
mkdir "$MYSQLSH_USER_CONFIG_HOME"
# shellcheck disable=SC2016 # JS, not shell: its values come from the environment.
script='
util.dumpSchemas(os.getenv("PIHX_SCHEMAS").split(" "), os.getenv("PIHX_DUMP_DIR"),
                 {consistent: true, threads: 2, checksum: true, showProgress: false});
'
echo "$BACKUP_NAME: dumping ${DATABASES[*]}" >&2
start=$(date +%s)
# mysqlsh's output joins this script's stderr (the run's backup.log); the dump's rows go only to the
# files. It prints one line about a locale it can't set (en_US.UTF-8), whatever LC_ALL or LANG say; that
# line is harmless.
dump_status=0
printf '%s\n' "$MYSQL_ROOT_PASSWORD" |
    mysqlsh --js --passwords-from-stdin --uri "root@$DB_HOST:3306" -e "$script" >&2 ||
    dump_status=$?
# mysqlsh's password prompt has no newline; this ends its line before the next message.
echo >&2
if [ "$dump_status" -ne 0 ]; then
    echo "error: $BACKUP_NAME: util.dumpSchemas failed (see MySQL Shell's messages above)" >&2
    exit 1
fi
dumped=$(du -sb "$STAGING/$DUMP_NAME" | cut -f1)
echo "$BACKUP_NAME: dumped ${DATABASES[*]} in $(( $(date +%s) - start )) s ($(human_size "$dumped"))" >&2

start=$(date +%s)
if ! tar -C "$STAGING" -cf - "$DUMP_NAME" |
    sh "$lib/encrypt.sh" --passphrase-var=ARCHIVE_PASSWORD --output="$OUTPUT"; then
    echo "error: $BACKUP_NAME: encrypting the dump failed" >&2
    exit 1
fi
echo "$BACKUP_NAME: encrypted in $(( $(date +%s) - start )) s ($(human_size "$(stat -c %s "$OUTPUT")"))" >&2

# Reads the whole file back, which catches a damaged write and a passphrase gpg can't use again.
start=$(date +%s)
if ! sh "$lib/decrypt.sh" --passphrase-var=ARCHIVE_PASSWORD --name="$BACKUP_NAME.mysqlsh.tar.gpg" "$OUTPUT" |
    tar -tf - >/dev/null; then
    echo "error: $BACKUP_NAME: the encrypted backup can't be read back" >&2
    exit 1
fi
echo "$BACKUP_NAME: checked in $(( $(date +%s) - start )) s" >&2
succeeded=yes
