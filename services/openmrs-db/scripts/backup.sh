#!/bin/bash
# openmrs-db's backup, run by the backups service (its with-backups.yaml mounts it): the MySQL
# toolkit's dump (utils/lib/mysql/backup-dump.sh) of the openmrs database, and of
# OPENMRS_DB_BACKUP_EXTRA_DATABASES, into openmrs-db.sql.7z. Needs OPENMRS_DB_ROOT_PASSWORD,
# BACKUP_RUN_DIR and ARCHIVE_PASSWORD. BACKUP_MYSQL_DIR (default /opt/backup-mysql) is where
# with-backups.yaml mounts the toolkit.
set -euo pipefail
: "${OPENMRS_DB_ROOT_PASSWORD:?}"
export DB_HOST=openmrs-db MYSQL_DATABASE=openmrs MYSQL_ROOT_PASSWORD="$OPENMRS_DB_ROOT_PASSWORD" \
    BACKUP_NAME=openmrs-db BACKUP_EXTRA_DATABASES="${OPENMRS_DB_BACKUP_EXTRA_DATABASES:-}" \
    BACKUP_EXTRA_DATABASES_VAR=OPENMRS_DB_BACKUP_EXTRA_DATABASES
# A backups container made before with-backups.yaml mounted the toolkit (the tools pulled, the
# instance not yet updated) sees this script but not the toolkit.
toolkit=${BACKUP_MYSQL_DIR:-/opt/backup-mysql}
if [ ! -f "$toolkit/backup-dump.sh" ]; then
    echo "error: openmrs-db: the backups container predates these tools (no $toolkit/backup-dump.sh): run pihx <instance> update to recreate it" >&2
    exit 1
fi
exec bash "$toolkit/backup-dump.sh"
