#!/bin/sh
# Before a MySQL service is restored from a MySQL Shell dump, and before any volume exists, so a
# refusal leaves nothing behind: refuses an instance that util.loadDump can't load into (MySQL
# before 5.7, or MariaDB), an entry that isn't one MySQL Shell dump, and a dump from a newer MySQL
# than the instance runs. Prints nothing when all is well. Run by the service's restore/prepare,
# which says which entry is a MySQL Shell dump and works out the image.
#
# Usage: mysqlsh-restore-check.sh --image=<the service's server image> --restore-path=<the entry>
#            [--restore-archive=<its name, for a .tar or .tar.gpg; empty for a directory>]
#   P7ZIP_IMAGE  from pihx's environment
#   PIHX_TOOLS, PIHX_IMAGE_BACKUP_TOOLS, ARCHIVE_PASSWORD  for a .tar.gpg: this repo, the image that decrypts it (it has gpg
#                and GNU tar), and the passphrase, which goes into that container by name, never on a
#                command line
#
# A dump is recognized by its @.json (MySQL Shell's metadata, util.dumpSchemas writes it), at the top
# of the entry or in its one top-level directory, as the restore will look for it. Its serverVersion
# is the MySQL the dump was taken from. Reading a .tar for it reads the archive once more before the
# restore does, and a .tar.gpg is decrypted once more as well (utils/lib/in-container/decrypt.sh, whose
# error line, "couldn't decrypt ... (is ARCHIVE_PASSWORD right?)", is passed on).
set -eu
image='' restore_path='' restore_archive=''
for arg in "$@"; do
    case "$arg" in
        --image=*) image=${arg#*=} ;;
        --restore-path=*) restore_path=${arg#*=} ;;
        --restore-archive=*) restore_archive=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
for v in image restore_path; do
    eval "[ -n \"\$$v\" ]" || { echo "error: --$(echo "$v" | tr _ -) is required" >&2; exit 2; }
done
case "$restore_archive" in
    ''|*.tar|*.tar.gpg) ;;
    *) echo "error: a MySQL Shell dump is a directory, a .tar or a .tar.gpg, not $restore_archive" >&2; exit 2 ;;
esac
# shellcheck source=../percona.sh
. "$(dirname "$0")/../percona.sh"
name=$(basename "$restore_path")

# A major version (5.7, 8.4) as a number that sorts: 5007, 8004.
major_number() { # <major>
    echo "$1" | awk -F. '{ printf "%d%03d\n", $1, $2 }'
}

# The instance's server version, from its image (nothing runs yet): the word after "Ver", which
# for MariaDB says so (10.11.6-MariaDB-...).
# shellcheck disable=SC2016 # expanded in the image's shell
instance_version=$(docker run --rm --entrypoint sh "$image" -c \
    'mysqld --version 2>/dev/null || mariadbd --version' | sed -n 's/.* Ver \([^ ]*\).*/\1/p')
if [ -z "$instance_version" ]; then
    echo "error: couldn't tell the MySQL version $image runs" >&2
    exit 1
fi
instance_major=$(mysql_major "$instance_version")
case "$instance_version" in
    *[Mm]aria[Dd][Bb]*) supported=false ;;
    *) if [ "$(major_number "$instance_major")" -ge 5007 ]; then supported=true; else supported=false; fi ;;
esac
if ! $supported; then
    echo "error: MySQL Shell dumps load only into MySQL 5.7 or later; $image runs $instance_version" >&2
    exit 1
fi

# The dump's @.json files, in P7ZIP_IMAGE (busybox tar), with the entry mounted as the restore
# mounts it: one line per @.json found, "dump <its serverVersion, if it has one>". A pattern tar
# doesn't find is no error here: what was found is counted after. -maxdepth 2: the top, or one
# directory down.
source_name=${restore_archive:-dump}
# shellcheck disable=SC2016 # expanded in the container
read_versions='
set -eu
src=$1
case "$src" in
    *.tar)
        mkdir /tmp/info && cd /tmp/info
        tar xf "$src" "@.json" "*/@.json" 2>/dev/null || true
        root=/tmp/info ;;
    *) root=$src ;;
esac
find "$root/" -maxdepth 2 -name "@.json" -type f | while read -r info; do
    echo "dump $(sed -n "s/.*\"serverVersion\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$info" | head -1)"
done
'
# A .tar.gpg is read in PIHX_IMAGE_BACKUP_TOOLS instead (it has gpg and GNU tar), through decrypt.sh,
# so tar reads the decrypted stream to its end and decrypt.sh's integrity check has run on all of
# it. tar is allowed to fail (an unwanted pattern, or no tar at all when decrypting failed): what
# decrypt.sh returned is what counts, and its error line goes to stderr as it is.
# shellcheck disable=SC2016 # expanded in the container
read_versions_gpg='
set -eu
src=$1 name=$2
mkdir /tmp/info /tmp/status && cd /tmp/info
{
    rc=0
    sh /decrypt.sh --passphrase-var=ARCHIVE_PASSWORD "--name=$name" "$src" || rc=$?
    echo "$rc" >/tmp/status/decrypt
} | tar --wildcards -x -f - "@.json" "*/@.json" 2>/dev/null || true
[ "$(cat /tmp/status/decrypt)" -eq 0 ] || exit 1
find /tmp/info/ -maxdepth 2 -name "@.json" -type f | while read -r info; do
    echo "dump $(sed -n "s/.*\"serverVersion\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$info" | head -1)"
done
'
case "$restore_archive" in
    *.tar.gpg)
        : "${PIHX_IMAGE_BACKUP_TOOLS:?PIHX_IMAGE_BACKUP_TOOLS must be set (pihx sets it)}" "${PIHX_TOOLS:?PIHX_TOOLS must be set}"
        # ARCHIVE_PASSWORD by name: its value is never on a command line.
        versions=$(docker run --rm -e ARCHIVE_PASSWORD \
            --mount "type=bind,\"source=$restore_path\",target=/source/$source_name,readonly" \
            --mount "type=bind,\"source=$PIHX_TOOLS/utils/lib/in-container/decrypt.sh\",target=/decrypt.sh,readonly" \
            "$PIHX_IMAGE_BACKUP_TOOLS" sh -c "$read_versions_gpg" sh "/source/$source_name" "$name") || exit 1
        ;;
    *)
        versions=$(docker run --rm \
            --mount "type=bind,\"source=$restore_path\",target=/source/$source_name,readonly" \
            "$P7ZIP_IMAGE" sh -c "$read_versions" sh "/source/$source_name")
        ;;
esac
found=$(printf '%s\n' "$versions" | grep -c '^dump' || true)
dump_version=$(printf '%s\n' "$versions" | sed -n 's/^dump *//p' | head -1)
if [ "$found" -eq 0 ]; then
    echo "error: $name isn't a MySQL Shell dump (no @.json)" >&2
    exit 1
fi
if [ "$found" -gt 1 ]; then
    echo "error: $name holds more than one MySQL Shell dump" >&2
    exit 1
fi
if [ -z "$dump_version" ]; then
    echo "error: $name isn't a MySQL Shell dump (no serverVersion in its @.json)" >&2
    exit 1
fi
dump_major=$(mysql_major "$dump_version")
if [ "$(major_number "$dump_major")" -gt "$(major_number "$instance_major")" ]; then
    echo "error: the dump is from MySQL $dump_major, newer than the instance's $instance_major" >&2
    exit 1
fi
