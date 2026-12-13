#!/bin/bash
# Turns a prepared XtraBackup backup directory, from backup-percona or a legacy nightly backup, into a
# MySQL data directory (--copy-back), usable as the openmrs-db.datadir entry of initialize --from.
# Prints the data directory's path. The XtraBackup is the one for the backup's MySQL version, from
# its xtrabackup_info (lib/percona.sh: 2.4 for 5.6, or a backup without one; 8.4 for 8.4).
#
# Usage: openmrs-utils convert-percona-backup --backup-dir=<dir> --output-dir=<new dir>
#   The output is written as root: reclaim it (chown) before removing it as another user.
#   SKIP_DISK_SPACE_CHECK=true  skips the free-space check
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/disk-space.sh
. "$UTILS_DIR/lib/disk-space.sh"
# shellcheck source=lib/percona.sh
. "$UTILS_DIR/lib/percona.sh"

BACKUP_DIR=
OUTPUT_DIR=
for arg in "$@"; do
    case "$arg" in
        --backup-dir=*) BACKUP_DIR="${arg#*=}" ;;
        --output-dir=*) OUTPUT_DIR="${arg#*=}" ;;
        *) die "unknown argument: $arg" ;;
    esac
done
[ -n "$BACKUP_DIR" ] && [ -n "$OUTPUT_DIR" ] || usage
[ -d "$BACKUP_DIR" ] || die "no such directory: $BACKUP_DIR"
[ ! -e "$OUTPUT_DIR" ] || die "$OUTPUT_DIR already exists"
BACKUP_DIR=$(cd "$BACKUP_DIR" && pwd)
OUTPUT_DIR=$(abs_path "$OUTPUT_DIR")
disk_space_require "converting $BACKUP_DIR (a full copy)" "$(disk_space_size_of "$BACKUP_DIR")" \
    "$(disk_space_free_at "$OUTPUT_DIR")" "the filesystem of $OUTPUT_DIR"

# Read in a container: a legacy backup's files may be root's alone.
BACKUP_VERSION=$(docker run --rm -v "$BACKUP_DIR:/opt/backup:ro" "$ALPINE_IMAGE" \
    sh -c 'sed -n "s/^server_version = //p" /opt/backup/xtrabackup_info 2>/dev/null || true')
XTRABACKUP_IMAGE=$(percona_image_for "${BACKUP_VERSION:-5.6}") ||
    die "$BACKUP_DIR is a backup of MySQL $BACKUP_VERSION: convert-percona-backup takes backups of MySQL 5.6 (XtraBackup 2.4) or 8.4 (XtraBackup 8.4)"
prepare_output_dir "$OUTPUT_DIR"

note "Converting $BACKUP_DIR (MySQL ${BACKUP_VERSION:-version not recorded}) into a MySQL data directory at $OUTPUT_DIR..."
if [ "$XTRABACKUP_IMAGE" = "$PERCONA_IMAGE_84" ]; then
    # As root, as 2.4 runs: the image's own user (1001) can't write the output.
    docker run --rm -u 0 -v "$BACKUP_DIR:/opt/backup:ro" -v "$OUTPUT_DIR:/var/lib/mysql" "$XTRABACKUP_IMAGE" \
        xtrabackup --copy-back --target-dir=/opt/backup --datadir=/var/lib/mysql >&2
else
    # --copy-back, not --move-back: the backup is mounted read-only, and --move-back would print a
    # spurious "Error: unlink ... failed" for every file.
    docker run --rm -v "$BACKUP_DIR:/opt/backup:ro" -v "$OUTPUT_DIR:/var/lib/mysql" "$XTRABACKUP_IMAGE" \
        innobackupex --copy-back --datadir=/var/lib/mysql /opt/backup >&2
fi
echo "$OUTPUT_DIR"
