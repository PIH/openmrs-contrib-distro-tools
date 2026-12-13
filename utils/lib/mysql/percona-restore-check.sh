#!/bin/sh
# Before a MySQL service is restored from a Percona backup, and before any volume exists, so a
# mismatch leaves nothing behind: refuses a backup from another MySQL version than the service's
# image runs, and prints <print-as>=<the XtraBackup image for that version> (utils/lib/percona.sh),
# for the service's restore overlay. Run by the service's restore/prepare, which says which entry is
# a Percona backup and works out the image.
#
# Usage: percona-restore-check.sh --image=<the service's server image> --restore-path=<the entry>
#            [--restore-archive=<its name, for an archive; empty for a directory>] --print-as=<VAR>
#   P7ZIP_IMAGE, PERCONA_IMAGE, PERCONA_IMAGE_84  from pihx's environment; ARCHIVE_PASSWORD if set
#
# The backup's version is server_version in its xtrabackup_info, read from the entry as the restore
# will read it: at its top or in its one top-level directory, in an archive or not. That reads the
# archive once more before the restore does (all of a .tar.gz).
set -eu
image='' restore_path='' restore_archive='' print_as=''
for arg in "$@"; do
    case "$arg" in
        --image=*) image=${arg#*=} ;;
        --restore-path=*) restore_path=${arg#*=} ;;
        --restore-archive=*) restore_archive=${arg#*=} ;;
        --print-as=*) print_as=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
for v in image restore_path print_as; do
    eval "[ -n \"\$$v\" ]" || { echo "error: --$(echo "$v" | tr _ -) is required" >&2; exit 2; }
done
# shellcheck source=../percona.sh
. "$(dirname "$0")/../percona.sh"

# The instance's server version, from its image (nothing runs yet).
# shellcheck disable=SC2016 # expanded in the image's shell
instance_version=$(docker run --rm --entrypoint sh "$image" -c \
    'mysqld --version 2>/dev/null || mariadbd --version' | sed -n 's/.* Ver \([0-9][0-9.]*\).*/\1/p')
if [ -z "$instance_version" ]; then
    echo "error: couldn't tell the MySQL version $image runs" >&2
    exit 1
fi

# The backup's, in P7ZIP_IMAGE (7-Zip and busybox tar), with the entry mounted as the restore
# mounts it. A pattern tar doesn't find is no error here: what was found is looked for after.
source_name=${restore_archive:-backup}
# shellcheck disable=SC2016 # expanded in the container
read_info='
set -eu
src=$1
mkdir /tmp/info && cd /tmp/info
case "$src" in
    *.7z|*.zip)
        printf "%s\n" "${ARCHIVE_PASSWORD:-}" | 7z e -y -r "$src" xtrabackup_info >/dev/null 2>&1 ||
            { echo "error: couldn'"'"'t read $(basename "$src") (is ARCHIVE_PASSWORD right?)" >&2; exit 1; } ;;
    *.tar.gz|*.tgz) tar xzf "$src" xtrabackup_info "*/xtrabackup_info" 2>/dev/null || true ;;
    *.tar) tar xf "$src" xtrabackup_info "*/xtrabackup_info" 2>/dev/null || true ;;
    *) cp "$src"/xtrabackup_info "$src"/*/xtrabackup_info . 2>/dev/null || true ;;
esac
info=$(find . -name xtrabackup_info | head -1)
[ -z "$info" ] || sed -n "s/^server_version = //p" "$info"
'
backup_version=$(docker run --rm -e ARCHIVE_PASSWORD \
    --mount "type=bind,\"source=$restore_path\",target=/source/$source_name,readonly" \
    "$P7ZIP_IMAGE" sh -c "$read_info" sh "/source/$source_name")

instance_major=$(mysql_major "$instance_version")
if [ -z "$backup_version" ]; then
    # From an XtraBackup older than 2.2 (or not a backup at all, which the restore refuses): 5.6's.
    case "$instance_major" in
        8.*|9.*)
            echo "error: percona backup has no xtrabackup_info server_version (so is from before MySQL 8), instance runs $instance_major" >&2
            exit 1 ;;
    esac
    echo "$print_as=$PERCONA_IMAGE"
    exit 0
fi
backup_major=$(mysql_major "$backup_version")
if [ "$backup_major" != "$instance_major" ]; then
    echo "error: percona backup is from MySQL $backup_major, instance runs $instance_major" >&2
    exit 1
fi
if ! percona_image=$(percona_image_for "$backup_version"); then
    echo "error: percona backup is from MySQL $backup_version, which no XtraBackup here takes (5.6 and 8.4 do)" >&2
    exit 1
fi
echo "$print_as=$percona_image"
