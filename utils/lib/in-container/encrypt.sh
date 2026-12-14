#!/bin/sh
# Runs inside an image with gpg (BACKUP_TOOLS, or any with POSIX sh): encrypts stdin with a passphrase
# (symmetric gpg) to stdout, or to --output. Used by utils/encrypt.sh and the backups' scripts. This and
# decrypt.sh hold the only gpg command lines in the repo, so the encryption is one thing in one place,
# whatever archive format it is applied to.
#
# Usage: encrypt.sh --passphrase-var=<NAME> [--output=<file>]
#   --passphrase-var  the NAME of an environment variable holding the passphrase (never the passphrase
#                     itself, which would be on a command line); empty or unset is an error
#   --output          a file to write, which must not exist (default: stdout)
#
# The output is plain gpg symmetric encryption (AES256 with an integrity check), which gpg 2.2 or newer
# decrypts on any machine: `gpg --decrypt <file>` asks for the passphrase.
#
# It doesn't compress (--compress-algo none): what callers encrypt is usually already compressed (a
# .tar.gz, a MySQL Shell dump), where gpg's compression only costs time. A caller that wants a
# compressed stream compresses first, as `gzip | encrypt.sh`.
set -eu

var='' out=''
for arg in "$@"; do
    case "$arg" in
        --passphrase-var=*) var=${arg#*=} ;;
        --output=*) out=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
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
[ -z "$out" ] || [ ! -e "$out" ] || { echo "error: $out already exists" >&2; exit 2; }

# gpg wants a home directory for its keyring and agent files; a throwaway one keeps it out of the
# caller's, and its agent (which gpg may start) is stopped before it's removed.
GNUPGHOME=$(mktemp -d)
export GNUPGHOME
cleanup() {
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf "$GNUPGHOME"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# The passphrase goes to gpg on fd 3, from a here-document: not on its command line (which `ps` shows),
# and stdin stays free for the data.
if [ -n "$out" ]; then
    gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --no-symkey-cache --symmetric \
        --cipher-algo AES256 --compress-algo none > "$out" 3<<EOT || { rm -f "$out"; exit 1; }
$pass
EOT
else
    gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --no-symkey-cache --symmetric \
        --cipher-algo AES256 --compress-algo none 3<<EOT
$pass
EOT
fi
