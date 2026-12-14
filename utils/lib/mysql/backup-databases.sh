# shellcheck shell=bash
# Sourced by backup-dump.sh and backup-mysqlsh.sh: sets EXTRA to the databases named in
# BACKUP_EXTRA_DATABASES (space-separated), refusing, with the same error for both formats, a name that
# isn't a database to add to a backup: the service's own database, a system one, or anything with
# characters beyond letters, digits, _ and -.
#   MYSQL_DATABASE, BACKUP_EXTRA_DATABASES, BACKUP_EXTRA_DATABASES_VAR  as backup-dump.sh describes them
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
