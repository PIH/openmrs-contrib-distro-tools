#!/bin/bash
# Makes a new MySQL container, on another image (e.g. mysql:8.4, or mysql:5.6 for a tuning copy),
# holding a copy of one database of a running MySQL container. The source is only read: it is never
# written to or stopped. Run it on the host that runs the source container.
#
# Usage: openmrs-utils copy-mysql --from=<container> --name=<new container> --port=<host port>
#            --password-file=<file> [--image=mysql:8.4] [--database=openmrs] [--threads=4]
#            [--buffer-pool=<size>] [--data-dir=<dir>] [--options-file=<file.cnf>] [--replace]
#   --from           the running source container
#   --name           the new container
#   --port           the host port the new container's MySQL listens on (1-65535)
#   --password-file  the file the copy's generated root password is written to
#   --image          the copy's image, by a content tag (default mysql:8.4; never a bare name)
#   --database       the database to copy (default openmrs)
#   --threads        threads for the dump and the load (default 4)
#   --buffer-pool    the copy's innodb_buffer_pool_size (e.g. 4G)
#   --data-dir       a host directory for the copy's data (default: a Docker volume)
#   --options-file   server options (a .cnf file) for the copy. Required when --image is neither 8.4
#                    nor the source's own major version, which have tested options
#   --replace        remove an existing --name first, but only a copy of the same source
#   MYSQL_PASSWORD   the source's root password (required), as for check-mysql-upgrade
#
# Server options: an 8.4 copy gets lib/mysql/8.4.options. A copy on the source's own major version
# gets none (a tuning copy, or a 5.6 copy of a 5.6 source). Any other version needs --options-file.
# (This refines the design's builder-check call: 5.6 copies are now a goal.)
#
# The copy carries the label org.pih.copy-of=<source container>, which --replace checks.
#
# Exit status: 0 when copied; 1 when it failed and cleaned up; 2 for a usage error or a refusal, with
# nothing changed.

# shellcheck disable=SC2034 # options the copy step uses
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
. "$UTILS_DIR/lib/mysql.sh"

# A usage error or refusal: exit 2, nothing changed.
refuse() { echo "error: $*" >&2; _ERROR_REPORTED=true; exit 2; }

FROM='' NAME='' PORT='' PASSWORD_FILE='' OPTIONS_FILE='' BUFFER_POOL='' DATA_DIR=''
IMAGE=mysql:8.4
DATABASE=openmrs
THREADS=4
REPLACE=false
for arg in "$@"; do
    case "$arg" in
        --from=*) FROM="${arg#*=}" ;;
        --name=*) NAME="${arg#*=}" ;;
        --port=*) PORT="${arg#*=}" ;;
        --password-file=*) PASSWORD_FILE="${arg#*=}" ;;
        --image=*) IMAGE="${arg#*=}" ;;
        --database=*) DATABASE="${arg#*=}" ;;
        --threads=*) THREADS="${arg#*=}" ;;
        --buffer-pool=*) BUFFER_POOL="${arg#*=}" ;;
        --data-dir=*) DATA_DIR="${arg#*=}" ;;
        --options-file=*) OPTIONS_FILE="${arg#*=}" ;;
        --replace) REPLACE=true ;;
        *) refuse "unknown argument: $arg" ;;
    esac
done
[ -n "$FROM" ] || refuse "--from is required"
[ -n "$NAME" ] || refuse "--name is required"
[ -n "$PORT" ] || refuse "--port is required"
[ -n "$PASSWORD_FILE" ] || refuse "--password-file is required"
[[ $PORT =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || refuse "--port must be a number from 1 to 65535"
[[ $THREADS =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ] || refuse "--threads must be a positive number"
[ -z "$OPTIONS_FILE" ] || [ -r "$OPTIONS_FILE" ] || refuse "can't read --options-file $OPTIONS_FILE"

# The image's tag, and its major version (8.4.3 -> 8.4). Content tags only: no digest, no bare name,
# nothing that isn't a version.
case $IMAGE in *@*) refuse "--image $IMAGE: use a version tag, not a digest" ;; esac
case "${IMAGE##*/}" in
    *:*) TAG=${IMAGE##*:} ;;
    *) refuse "--image $IMAGE needs a tag, e.g. mysql:8.4: images are used by content tag" ;;
esac
[[ $TAG =~ ^[0-9]+\.[0-9]+ ]] || refuse "--image $IMAGE: the tag must be a version like 8.4 or 5.6.51, not $TAG"
major() { echo "$1" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/'; }
IMAGE_MAJOR=$(major "$TAG")

DB_CONTAINER=$FROM
[ -n "${MYSQL_PASSWORD:-}${MYSQL_ROOT_PASSWORD:-}" ] || refuse "MYSQL_PASSWORD must be set: the root password of $FROM"
mysql_password

# Docker: the source, and any existing --name.
[ "$(docker container inspect -f '{{.State.Running}}' "$FROM" 2>/dev/null || true)" = true ] ||
    refuse "$FROM is not running: start it first"
if existing_label=$(docker container inspect -f '{{index .Config.Labels "org.pih.copy-of"}}' "$NAME" 2>/dev/null); then
    $REPLACE || refuse "container $NAME already exists: pass --replace to replace it, if it is a copy of $FROM"
    [ "$existing_label" = "$FROM" ] || refuse "container $NAME is not a copy of $FROM: won't replace it"
fi

mysql_connect "$DB_PASSWORD"
SOURCE_VERSION=$(sql 'SELECT VERSION()') || die "can't read the version of $FROM (is MYSQL_PASSWORD right?)"
SOURCE_MAJOR=$(major "$SOURCE_VERSION")
if [ -z "$OPTIONS_FILE" ] && [ "$IMAGE_MAJOR" != 8.4 ] && [ "$IMAGE_MAJOR" != "$SOURCE_MAJOR" ]; then
    refuse "no tested options for $IMAGE (MySQL $IMAGE_MAJOR) from a $SOURCE_MAJOR source: pass --options-file"
fi
