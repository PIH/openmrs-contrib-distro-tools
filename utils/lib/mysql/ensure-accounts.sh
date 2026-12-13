#!/bin/bash
# Runs inside a MySQL service's image, as its accounts container, once the server is healthy. For
# each account declared in the environment, with the service's prefix (MYSQL_ACCOUNT_PREFIX, e.g.
# OPENMRS_DB_ACCOUNT_), as
#   <prefix><ID>_USER       user name (account <user>@'%')
#   <prefix><ID>_PASSWORD   password, set on every run (so a rotated one, or a restored data
#                           directory's old one, is replaced)
#   <prefix><ID>_GRANTS     <privileges> ON <db>.<table>[;<privileges> ON <db>.<table>...]
#   <prefix><ID>_DATABASES  optional, space-separated databases, created if missing
# it creates the account if missing, sets its password, creates the databases and applies the
# grants. A declaration missing a value changes nothing; anything else wrong fails with MySQL's own
# error. Accounts not declared, and other hosts' accounts for the same user, are left alone.
# root and the service's own account (MYSQL_USER) can't be declared: their passwords are the
# instance's own, set by the image and a reset of the accounts.
#   MYSQL_ACCOUNT_PREFIX, MYSQL_ROOT_PASSWORD (root's password), DB_HOST (the server): required
#   MYSQL_USER                the service's own account (default: none reserved but root)
#   MYSQL_PASSWORD_VAR,       the names of the service's variables for MYSQL_PASSWORD and
#   MYSQL_ROOT_PASSWORD_VAR   MYSQL_ROOT_PASSWORD, which the refusal names
set -euo pipefail
source /mysql-accounts.sh

: "${MYSQL_ACCOUNT_PREFIX:?}" "${MYSQL_ROOT_PASSWORD:?}" "${DB_HOST:?}"
CLIENT=mysql; command -v mysql >/dev/null || CLIENT=mariadb
export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"   # not on the command line
HOST=$DB_HOST
sql() { "$CLIENT" -h "$HOST" -uroot -N -B -e "$1"; }
trim() { local v=$1; v=${v#"${v%%[![:space:]]*}"}; printf '%s' "${v%"${v##*[![:space:]]}"}"; }

ids=$(compgen -v "$MYSQL_ACCOUNT_PREFIX" | sed -n "s/^$MYSQL_ACCOUNT_PREFIX\(.*\)_\(USER\|PASSWORD\|GRANTS\|DATABASES\)\$/\1/p" | sort -u || true)
if [ -z "$ids" ]; then echo "No ${MYSQL_ACCOUNT_PREFIX}* accounts declared"; exit 0; fi

errors=()
for id in $ids; do
    p="${MYSQL_ACCOUNT_PREFIX}${id}"
    u="${p}_USER" pw="${p}_PASSWORD" g="${p}_GRANTS"
    [ -n "${!u:-}" ] || errors+=("$u must be set")
    [ -n "${!pw:-}" ] || errors+=("$pw must be set")
    [ -n "${!g:-}" ] || errors+=("$g must be set")
    case "${!u:-}" in
        root|"${MYSQL_USER:-root}")
            errors+=("$u can't be ${!u}: that account's password is the instance's own (${MYSQL_ROOT_PASSWORD_VAR:-MYSQL_ROOT_PASSWORD}, ${MYSQL_PASSWORD_VAR:-MYSQL_PASSWORD}). Use an account of its own") ;;
    esac
done
if [ ${#errors[@]} -gt 0 ]; then
    printf 'error: %s\n' "${errors[@]}" "nothing was changed" >&2
    exit 1
fi

if mysql_is_legacy "$(sql 'SELECT VERSION()')"; then legacy=true; else legacy=false; fi
existing=$(sql "SELECT user FROM mysql.user WHERE host = '%'")
statements=""
for id in $ids; do
    p="${MYSQL_ACCOUNT_PREFIX}${id}"
    u="${p}_USER" pw="${p}_PASSWORD" g="${p}_GRANTS" d="${p}_DATABASES"
    for db in ${!d:-}; do
        statements+=" CREATE DATABASE IF NOT EXISTS \`$db\` CHARACTER SET utf8;"
        echo "Database $db ready"
    done
    if grep -qxF "${!u}" <<< "$existing"; then
        statements+=" $(sql_set_password "${!u}" % "${!pw}" "$legacy")"
        echo "Set the password of ${!u}@%"
    else
        statements+=" $(sql_create_user "${!u}" "${!pw}" "$legacy")"
        echo "Created ${!u}@%"
    fi
    IFS=';' read -ra list <<< "${!g}"
    for x in "${list[@]}"; do statements+=" GRANT $(trim "$x") TO $(lit "${!u}")@'%';"; done
done
statements+=" FLUSH PRIVILEGES;"
"$CLIENT" -h "$HOST" -uroot <<< "$statements"   # on stdin: passwords stay off argv
