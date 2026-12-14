#!/bin/bash
# Decrypts a file that encrypt (or gpg's symmetric encryption) made, to a new file. It doesn't untar:
# for a directory, extract-archive extracts the .tar it writes.
#
# Usage: openmrs-utils decrypt <file> --to=<file>
#   --to              the decrypted file to write, e.g. data.tar; must not exist
#   ARCHIVE_PASSWORD  the passphrase (without it, you're asked on the terminal)
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

SRC=
TO=
for arg in "$@"; do
    case "$arg" in
        --to=*) TO="${arg#*=}" ;;
        --*) die "unknown argument: $arg" ;;
        *) [ -z "$SRC" ] || die "only one file is allowed"; SRC=$arg ;;
    esac
done
[ -n "$SRC" ] && [ -n "$TO" ] || usage
[ -f "$SRC" ] || die "no such file: $SRC"
TO=$(abs_path "$TO")
IMAGE=$(backup_tools_image)

if [ -z "${ARCHIVE_PASSWORD:-}" ]; then
    { : < /dev/tty; } 2>/dev/null || die "ARCHIVE_PASSWORD must be set (there is no terminal to ask on)"
    read -r -s -p "Passphrase: " ARCHIVE_PASSWORD < /dev/tty >&2; echo >&2
    export ARCHIVE_PASSWORD
fi
[ -n "$ARCHIVE_PASSWORD" ] || die "the passphrase must not be empty"

prepare_output_file "$TO"
note "Decrypting $SRC to $TO..."
docker run -i --rm -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
    -v "$UTILS_DIR/lib/in-container/decrypt.sh:/decrypt.sh:ro" --entrypoint sh "$IMAGE" \
    /decrypt.sh --passphrase-var=ARCHIVE_PASSWORD --name="$(basename "$SRC")" < "$SRC" > "$TO" || {
    # The script already printed the reason; the generic line would only repeat it.
    _ERROR_REPORTED=true
    exit 1
}
note "Decrypted $SRC to $TO."
