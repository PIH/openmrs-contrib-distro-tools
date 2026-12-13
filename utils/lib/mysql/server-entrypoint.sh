#!/bin/bash
# The entrypoint of a MySQL service's server container (MySQL or MariaDB image). Every variable named
# <MYSQL_OPT_PREFIX><option> becomes a --<option>=<value> server flag (`_` becomes `-`, which MySQL
# and MariaDB treat the same in option names); an empty value gives a bare --<option>, e.g.
# <prefix>skip_name_resolve=. Anything not set is the server's own default. The image's own
# entrypoint then does its usual first-boot setup.
#
#   MYSQL_OPT_PREFIX         the service's option prefix, e.g. OPENMRS_DB_OPT_ (required)
#   MYSQL_PASSWORD_VAR,      the names of the service's variables that set MYSQL_PASSWORD and
#   MYSQL_ROOT_PASSWORD_VAR  MYSQL_ROOT_PASSWORD, which messages name: they are what an operator sets
#   MYSQL_DATADIR            default /var/lib/mysql
# No set -u: mysql:5.6 has bash 4.3, where an empty "${args[@]}" counts as unset.
: "${MYSQL_OPT_PREFIX:?MYSQL_OPT_PREFIX must be set (the server option prefix of the service)}"

args=()
for var in $(compgen -v "$MYSQL_OPT_PREFIX" || true); do
    opt=${var#"$MYSQL_OPT_PREFIX"}
    opt=${opt//_/-}
    if [ -n "${!var}" ]; then args+=("--$opt=${!var}"); else args+=("--$opt"); fi
done
[ ${#args[@]} -gt 0 ] || echo "No ${MYSQL_OPT_PREFIX}* variables set: starting with the server's own defaults" >&2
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
