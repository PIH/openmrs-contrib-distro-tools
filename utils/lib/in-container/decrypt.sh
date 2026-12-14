#!/bin/sh
# Runs inside an image with gpg (BACKUP_TOOLS, or any with POSIX sh): decrypts what encrypt.sh wrote,
# from <file> or stdin to stdout. Used by utils/decrypt.sh and the restore steps.
#
# Usage: decrypt.sh --passphrase-var=<NAME> [--name=<display name>] [<file>]
#   --passphrase-var  the NAME of an environment variable holding the passphrase; empty or unset is an
#                     error
#   --name            what the error message calls the input (default: the file's name, or "the input"
#                     for stdin)
#   MESSAGE_PREFIX    put before the error line (the restore overlays set "pihx-restore: ", which
#                     initialize prints)
#
# A wrong passphrase and a damaged or cut-short file (which gpg's integrity check catches) fail the
# same way, with one line and exit 1 (gpg's own messages are left out, since they can't tell the two
# apart for the reader). Any other gpg failure (a full disk, a closed pipe) says
# `error: couldn't decrypt <name>: <gpg's last error line>` (or, if gpg said nothing, that it stopped)
# and exits 1. Output may have been written before a failure is found, so a caller removes what it
# wrote when this fails.
set -eu

var='' name='' file=''
for arg in "$@"; do
    case "$arg" in
        --passphrase-var=*) var=${arg#*=} ;;
        --name=*) name=${arg#*=} ;;
        -*) echo "error: unknown argument: $arg" >&2; exit 2 ;;
        *) file=$arg ;;
    esac
done
[ -n "$var" ] || { echo "error: --passphrase-var is required" >&2; exit 2; }
case "$var" in
    [0-9]*|*[!A-Za-z0-9_]*) echo "error: not a variable name: $var" >&2; exit 2 ;;
esac
eval "pass=\${$var:-}"
[ -n "$pass" ] || { echo "error: $var must be set" >&2; exit 2; }
# gpg reads only the first line from fd 3, so a longer passphrase would silently be a shorter one.
nl=$(printf '\n_'); nl=${nl%_}
case "$pass" in *"$nl"*) echo "error: $var must be one line" >&2; exit 2 ;; esac
[ -z "$file" ] || [ -r "$file" ] || { echo "error: no such file: $file" >&2; exit 2; }
[ -n "$name" ] || { if [ -n "$file" ]; then name=${file##*/}; else name="the input"; fi; }

# A throwaway gpg home, as in encrypt.sh.
GNUPGHOME=$(mktemp -d)
export GNUPGHOME
cleanup() {
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf "$GNUPGHOME"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# The passphrase on fd 3, as in encrypt.sh. With no file, gpg reads stdin. gpg's stderr (no secret in
# it) is kept in the throwaway home, to tell a failure of the input from any other.
if [ -n "$file" ]; then set -- "$file"; else set --; fi
errs=$GNUPGHOME/gpg-stderr
rc=0
gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --no-symkey-cache --decrypt "$@" 2>"$errs" 3<<EOT || rc=$?
$pass
EOT
if [ "$rc" -ne 0 ]; then
    # What a wrong passphrase, or a damaged or cut-short file, makes gpg say.
    if grep -Eq 'decryption failed|manipulated|block_filter|no valid OpenPGP|invalid packet|unknown version' "$errs"; then
        echo "${MESSAGE_PREFIX:-}error: couldn't decrypt $name (is $var right?)" >&2
    else
        # Something else (a full disk, a closed pipe): gpg's last error line says what.
        reason=$(grep '^gpg: ' "$errs" | grep -v 'WARNING' | tail -n 1)
        reason=${reason#gpg: }
        # gpg killed by SIGPIPE (the reader exited early) prints nothing.
        : "${reason:=gpg stopped (exit $rc) before the end: whatever read its output stopped first}"
        echo "${MESSAGE_PREFIX:-}error: couldn't decrypt $name: $reason" >&2
    fi
    exit 1
fi
