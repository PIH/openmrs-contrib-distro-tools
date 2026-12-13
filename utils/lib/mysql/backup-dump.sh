#!/bin/bash
# A MySQL service's nightly backup, run by the backups service through the service's own
# scripts/backup.sh, which sets what is the service's: a consistent dump of MYSQL_DATABASE (as
# backup-mysqldump makes) streamed into $BACKUP_NAME.sql.7z in BACKUP_RUN_DIR, never on disk
# unencrypted. With BACKUP_EXTRA_DATABASES (space-separated names) it dumps those databases too, in
# the same dump (--databases): its CREATE DATABASE and USE lines put each back when it's restored. The
# 7z command line holds the password while it runs, which the host's `ps` shows to every host user
# (docs/backups.md): the data is on stdin, and 7z reads part of it with a password given there too,
# and stores a named pipe as a pipe rather than reading it.
#
#   DB_HOST                     the server (the service's name on the instance's network)
#   MYSQL_DATABASE              the database
#   MYSQL_ROOT_PASSWORD         root's password
#   BACKUP_NAME                 the archive's name (<name>.sql.7z) and the log lines' prefix
#   BACKUP_EXTRA_DATABASES      optional, other databases for the same dump
#   BACKUP_EXTRA_DATABASES_VAR  the service's variable for them, which a refusal names
#   BACKUP_RUN_DIR, ARCHIVE_PASSWORD  from the backups service
set -euo pipefail
source /opt/backup-lib/mysqldump-options.sh
: "${DB_HOST:?}" "${MYSQL_DATABASE:?}" "${MYSQL_ROOT_PASSWORD:?}" "${BACKUP_NAME:?}"
: "${BACKUP_RUN_DIR:?}" "${ARCHIVE_PASSWORD:?}"

# TCP: the client's default for a host name.
# --column-statistics=0: Oracle's 8.x mysqldump otherwise reads information_schema.COLUMN_STATISTICS,
# which MariaDB lacks (the dump fails) and MySQL 5.6/5.7 lack (a warning).
# The databases: MYSQL_DATABASE alone, or with the extra ones.
DATABASES=("$MYSQL_DATABASE")
EXTRA=()
for db in ${BACKUP_EXTRA_DATABASES:-}; do
    case "$db" in
        "$MYSQL_DATABASE"|mysql|information_schema|performance_schema|sys) ok=no ;;
        *) if [[ "$db" =~ ^[A-Za-z0-9_-]+$ ]]; then ok=yes; else ok=no; fi ;;
    esac
    if [ "$ok" = no ]; then
        echo "error: ${BACKUP_EXTRA_DATABASES_VAR:-BACKUP_EXTRA_DATABASES}: '$db' isn't a database to add to the dump" >&2
        exit 1
    fi
    EXTRA+=("$db")
done
if [ ${#EXTRA[@]} -gt 0 ]; then
    DATABASES=(--databases "$MYSQL_DATABASE" "${EXTRA[@]}")
fi

export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"   # not on the command line
echo "$BACKUP_NAME: dumping $MYSQL_DATABASE${EXTRA[*]:+ ${EXTRA[*]}}" >&2
# shellcheck disable=SC2086 # the options are words
mysqldump --protocol=TCP --column-statistics=0 -h "$DB_HOST" -u root $MYSQLDUMP_BACKUP_OPTIONS "${DATABASES[@]}" |
    7z a -si"$BACKUP_NAME.sql" -p"$ARCHIVE_PASSWORD" -mx5 -mmt2 -t7z "$BACKUP_RUN_DIR/$BACKUP_NAME.sql.7z" >/dev/null
