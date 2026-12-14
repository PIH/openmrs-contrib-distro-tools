#!/bin/bash
# openmrs-db's backup, run by the backups service (its with-backups.yaml mounts it): the MySQL
# toolkit's dump of the openmrs database, and of OPENMRS_DB_BACKUP_EXTRA_DATABASES, by
# OPENMRS_DB_BACKUP_FORMAT: sql (the default) is utils/lib/mysql/backup-dump.sh, into
# openmrs-db.sql.7z; mysqlsh is utils/lib/mysql/backup-mysqlsh.sh, a MySQL Shell dump into
# openmrs-db.mysqlsh.tar.gpg. Needs OPENMRS_DB_ROOT_PASSWORD, BACKUP_RUN_DIR and ARCHIVE_PASSWORD.
# BACKUP_MYSQL_DIR (default /opt/backup-mysql) is where with-backups.yaml mounts the toolkit.
set -euo pipefail
: "${OPENMRS_DB_ROOT_PASSWORD:?}"
format=${OPENMRS_DB_BACKUP_FORMAT:-sql}
case "$format" in
    sql) script=backup-dump.sh ;;
    mysqlsh) script=backup-mysqlsh.sh ;;
    *) echo "error: OPENMRS_DB_BACKUP_FORMAT must be sql or mysqlsh, not '$format'" >&2; exit 1 ;;
esac
export DB_HOST=openmrs-db MYSQL_DATABASE=openmrs MYSQL_ROOT_PASSWORD="$OPENMRS_DB_ROOT_PASSWORD" \
    BACKUP_NAME=openmrs-db BACKUP_EXTRA_DATABASES="${OPENMRS_DB_BACKUP_EXTRA_DATABASES:-}" \
    BACKUP_EXTRA_DATABASES_VAR=OPENMRS_DB_BACKUP_EXTRA_DATABASES
# A backups container made before with-backups.yaml mounted the toolkit (the tools pulled, the
# instance not yet updated) sees this script but not the toolkit.
toolkit=${BACKUP_MYSQL_DIR:-/opt/backup-mysql}
if [ ! -f "$toolkit/$script" ]; then
    echo "error: openmrs-db: the backups container predates these tools (no $toolkit/$script): run pihx <instance> update to recreate it" >&2
    exit 1
fi
exec bash "$toolkit/$script"
