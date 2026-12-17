#!/bin/bash
# The entrypoint of a MySQL service's server container (MySQL or MariaDB image). The server's
# options are layered by server-options.sh next to this script (see its header): the toolkit's options
# files, the service's (MYSQL_SERVICE_OPTIONS_DIR), then every variable named <MYSQL_OPT_PREFIX><option>,
# each becoming a --<option>=<value> server flag. Anything not set is the server's own default. The
# image's own entrypoint then does its usual first-boot setup.
#
#   MYSQL_OPT_PREFIX         the service's option prefix, e.g. OPENMRS_DB_OPT_ (required)
#   MYSQL_SERVICE_OPTIONS_DIR  the service's options files (optional)
#   MYSQL_PASSWORD_VAR,      the names of the service's variables that set MYSQL_PASSWORD and
#   MYSQL_ROOT_PASSWORD_VAR  MYSQL_ROOT_PASSWORD, which messages name: they are what an operator sets
#   MYSQL_DATADIR            default /var/lib/mysql
# No set -u: mysql:5.6 has bash 4.3, where an empty "${args[@]}" counts as unset.
: "${MYSQL_OPT_PREFIX:?MYSQL_OPT_PREFIX must be set (the server option prefix of the service)}"

# The flags come from server-options.sh, which sits next to this script: the toolkit's and the
# service's options files, then the service's variables. Without them, the server must not start with
# a partial set, so a failure stops the container.
opts_args=(--detect --prefix="$MYSQL_OPT_PREFIX" --log)
[ -z "${MYSQL_SERVICE_OPTIONS_DIR:-}" ] || opts_args+=(--service-options="$MYSQL_SERVICE_OPTIONS_DIR")
args=()
options_script="$(dirname "$0")/server-options.sh"
if [ -e "$options_script" ]; then
    if ! flags=$(bash "$options_script" "${opts_args[@]}"); then
        echo "error: the server's options could not be read (see above): not starting the server" >&2
        exit 1
    fi
    while IFS= read -r flag; do
        [ -z "$flag" ] || args+=("$flag")
    done <<< "$flags"
else
    # A container created before server-options.sh existed binds only this script, at /. After a
    # tools update, a restart without a recreate runs the new script there. Start it as the old
    # one did (every <prefix><option> variable is a flag) rather than crash-loop.
    echo "warning: server-options.sh is not mounted: this container was created by an older pihx. Starting with its <prefix> variables only; recreate it with 'pihx <instance> start'." >&2
    while IFS= read -r name; do
        option=${name#"$MYSQL_OPT_PREFIX"}
        [ -n "$option" ] || continue
        value=${!name}
        option=${option//_/-}
        if [ -n "$value" ]; then args+=("--$option=$value"); else args+=("--$option"); fi
    done < <(compgen -v "$MYSQL_OPT_PREFIX" | LC_ALL=C sort)
fi
server=mariadbd
command -v mariadbd >/dev/null || server=mysqld

# Before a mysql image sets up an empty data directory: it puts the passwords into SQL unescaped (a
# backslash in the root password fails the setup, and the application's user gets a different
# password). MariaDB's images escape them. An existing data directory isn't checked: its accounts
# were set by other means (e.g. a reset of the accounts).
datadir=${MYSQL_DATADIR:-/var/lib/mysql}
if [ "$server" = mysqld ] && [ -z "$(ls -A "$datadir" 2>/dev/null)" ]; then
    bad=
    case "${MYSQL_PASSWORD:-}" in *\\*) bad=${MYSQL_PASSWORD_VAR:-MYSQL_PASSWORD} ;; esac
    case "${MYSQL_ROOT_PASSWORD:-}" in *\\*) bad=${MYSQL_ROOT_PASSWORD_VAR:-MYSQL_ROOT_PASSWORD} ;; esac
    if [ -n "$bad" ]; then
        echo "error: $bad contains a backslash, which this MySQL image's first setup gets wrong. Choose a password without one, or use a MariaDB image." >&2
        exit 1
    fi
fi
exec docker-entrypoint.sh "$server" "${args[@]}"
