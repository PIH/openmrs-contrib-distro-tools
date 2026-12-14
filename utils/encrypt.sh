#!/bin/bash
# Encrypts a file, or a directory (tarred first), with a passphrase (gpg symmetric encryption), to a new
# file. Decrypt it with decrypt, or on any machine with `gpg --decrypt <file>`.
#
# Usage: openmrs-utils encrypt <path> --to=<file>
#   <path>            a file, encrypted as it is, or a directory, tarred (one top-level entry, the
#                     directory's name) and then encrypted. Neither is compressed: compress a file first
#                     if you want that
#   --to              the encrypted file to write, e.g. data.tar.gpg; must not exist
#   ARCHIVE_PASSWORD  the passphrase (without it, you're asked twice on the terminal)
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

SRC=
TO=
for arg in "$@"; do
    case "$arg" in
        --to=*) TO="${arg#*=}" ;;
        --*) die "unknown argument: $arg" ;;
        *) [ -z "$SRC" ] || die "only one path is allowed"; SRC=$arg ;;
    esac
done
[ -n "$SRC" ] && [ -n "$TO" ] || usage
[ -e "$SRC" ] || die "no such file or directory: $SRC"
TO=$(abs_path "$TO")
IMAGE=$(backup_tools_image)

if [ -z "${ARCHIVE_PASSWORD:-}" ]; then
    { : < /dev/tty; } 2>/dev/null || die "ARCHIVE_PASSWORD must be set (there is no terminal to ask on)"
    read -r -s -p "Passphrase: " ARCHIVE_PASSWORD < /dev/tty >&2; echo >&2
    read -r -s -p "Again: " again < /dev/tty >&2; echo >&2
    [ "$ARCHIVE_PASSWORD" = "$again" ] || die "the passphrases differ"
    export ARCHIVE_PASSWORD
fi
[ -n "$ARCHIVE_PASSWORD" ] || die "the passphrase must not be empty"

prepare_output_file "$TO"
note "Encrypting $SRC to $TO..."
ENCRYPT=(docker run -i --rm -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD
    -v "$UTILS_DIR/lib/in-container/encrypt.sh:/encrypt.sh:ro" --entrypoint sh "$IMAGE"
    /encrypt.sh --passphrase-var=ARCHIVE_PASSWORD)
if [ -d "$SRC" ]; then
    SRC=$(cd "$SRC" && pwd)
    docker run --rm -u "$(id -u):$(id -g)" -v "$(dirname "$SRC"):/in:ro" --entrypoint tar "$IMAGE" \
        -C /in -cf - "$(basename "$SRC")" | "${ENCRYPT[@]}" > "$TO"
else
    "${ENCRYPT[@]}" < "$SRC" > "$TO"
fi
note "Encrypted $SRC to $TO."
