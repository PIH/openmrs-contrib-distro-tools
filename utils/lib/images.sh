# The images the utils/ scripts run their tools in (also the services' restore overlays, which
# initialize passes them to). Sourced, not run.
# shellcheck disable=SC2034

ALPINE_IMAGE=alpine:3.21
# 7-Zip 24.08, which reads a password from stdin when it asks for one (see archive.sh). By digest:
# the image has only moving tags (latest, main).
P7ZIP_IMAGE=partnersinhealth/p7zip@sha256:cbfe95bf41ae3af04f952902e61c5891fc07f428373ca47f95977c7730c3e2c7
# Percona XtraBackup 2.4's innobackupex, for MySQL 5.6 data directories.
PERCONA_IMAGE=partnersinhealth/percona-0.1-4
# Percona XtraBackup 8.4's xtrabackup, for MySQL 8.4 data directories (lib/percona.sh chooses). The
# 8.4 line's tag, as mysql:8.4 is (XtraBackup 8.4.0-8 backs up MySQL 8.4.13).
PERCONA_IMAGE_84=percona/percona-xtrabackup:8.4
# The client (mysql, mysqldump) the utils/ scripts run for a server they reach with --host, unless
# --client-image says otherwise. 8.4 talks to 5.6 through 8.4 servers. Not MariaDB: Oracle's mysqldump 8.x fails on it
# without --column-statistics=0 (see utils/lib/mysql/backup-dump.sh), so for a MariaDB server
# give --client-image a MariaDB (or 5.6) client.
MYSQL_CLIENT_IMAGE=mysql:8.4
# The backup-tools image (images/backup-tools: gpg, MySQL Shell, 7z, ...) at this checkout's content
# tag, as pihx names it (BACKUP_TOOLS_IMAGE overrides it, e.g. for a test that needs only gpg). A
# function, so only the utilities that use it pay for hashing the directory.
backup_tools_image() {
    local root
    root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
    echo "${BACKUP_TOOLS_IMAGE:-partnersinhealth/backup-tools:$("$root/utils/hash-directory.sh" "$root/images/backup-tools")}"
}
