#!/bin/bash
# openmrs-db's backup, run by the backups service (its with-backups.yaml mounts it): the MySQL
# toolkit's dump (utils/lib/mysql/backup-dump.sh) of the openmrs database, and of
# OPENMRS_DB_BACKUP_EXTRA_DATABASES, into openmrs-db.sql.7z. Needs OPENMRS_DB_ROOT_PASSWORD,
# BACKUP_RUN_DIR and ARCHIVE_PASSWORD.
set -euo pipefail
: "${OPENMRS_DB_ROOT_PASSWORD:?}"
export DB_HOST=openmrs-db MYSQL_DATABASE=openmrs MYSQL_ROOT_PASSWORD="$OPENMRS_DB_ROOT_PASSWORD" \
    BACKUP_NAME=openmrs-db BACKUP_EXTRA_DATABASES="${OPENMRS_DB_BACKUP_EXTRA_DATABASES:-}" \
    BACKUP_EXTRA_DATABASES_VAR=OPENMRS_DB_BACKUP_EXTRA_DATABASES
exec bash /opt/backup-mysql/backup-dump.sh
