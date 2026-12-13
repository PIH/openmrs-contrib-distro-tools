#!/bin/bash
# Runs inside a MySQL/MariaDB image, with a stopped data directory at /var/lib/mysql (from
# utils/reset-mysql-accounts.sh, and services/openmrs-db/restore/reset-accounts.yaml). Starts the
# server with --skip-grant-tables --skip-networking (no password needed, and nothing can connect),
# then:
#   - sets the password of every root@<host> account, and creates root@'%' if missing;
#   - the same for RESET_DB_USER, created with all privileges on RESET_DB_NAME (a host-specific
#     account such as a legacy openmrs@localhost would otherwise win over '%' for local logins,
#     with its old password);
#   - removes anonymous accounts (''@<host>), which would also win over '%';
#   - keeps every other account, and lists them;
#   - leaves alone, and lists, accounts whose host is a host name (e.g. a legacy server's
#     root@<its name>): MySQL images run with skip-name-resolve, so the server never loads them,
#     can't change them, and no login can use them.
# Those are the accounts a new instance gets from the image's MYSQL_ROOT_PASSWORD and MYSQL_USER.
#
#   MYSQL_ROOT_PASSWORD, MYSQL_PASSWORD  the new passwords (required)
#   RESET_DB_USER, RESET_DB_NAME         the application account and its database (default: openmrs)
#   MESSAGE_PREFIX                       put before each of its own messages (reset-accounts.yaml sets
#                                        "pihx-restore: ", which initialize prints)
set -euo pipefail
source /mysql-accounts.sh

: "${MYSQL_ROOT_PASSWORD:?}" "${MYSQL_PASSWORD:?}"
DB_USER="${RESET_DB_USER:-openmrs}"
DB_NAME="${RESET_DB_NAME:-openmrs}"
SERVER=mysqld; command -v mariadbd >/dev/null && SERVER=mariadbd
CLIENT=mysql; command -v mysql >/dev/null || CLIENT=mariadb
SOCKET=/tmp/reset-mysql-accounts.sock

"$SERVER" --user=mysql --datadir=/var/lib/mysql --skip-grant-tables --skip-networking \
    --socket="$SOCKET" --pid-file=/tmp/reset-mysql-accounts.pid --log-error=/tmp/reset-mysql-accounts.err \
    >/dev/null 2>&1 &
PID=$!
# A large restored data directory can spend a long time in crash recovery first.
until "$CLIENT" --socket="$SOCKET" -uroot -e 'SELECT 1' >/dev/null 2>&1; do
    kill -0 "$PID" 2>/dev/null || { cat /tmp/reset-mysql-accounts.err >&2; echo "${MESSAGE_PREFIX:-}error: the server didn't start" >&2; exit 1; }
    sleep 1
done
sql() { "$CLIENT" --socket="$SOCKET" -uroot -N -B -e "$1"; }

# Everything is read first: once FLUSH PRIVILEGES loads the grant tables (which account statements
# need under --skip-grant-tables), new connections have to log in, so all the changes then run in
# that one session.
if mysql_is_legacy "$(sql 'SELECT VERSION()')"; then LEGACY=true; else LEGACY=false; fi
ACCOUNTS=$(sql 'SELECT user, host FROM mysql.user')
STATEMENTS="FLUSH PRIVILEGES;"
set_password() { # <user> <host> <password>
    STATEMENTS+=" $(sql_set_password "$1" "$2" "$3" "$LEGACY")"
    echo "${MESSAGE_PREFIX:-}Set the password of $1@$2"
}
ensure_account() { # <user> <password> <privileges ON object> [WITH GRANT OPTION]
    if grep -qxF "$1"$'\t%' <<< "$ACCOUNTS"; then
        STATEMENTS+=" GRANT $3 TO $(lit "$1")@'%' ${4:-};"
    elif $LEGACY; then
        STATEMENTS+=" GRANT $3 TO $(lit "$1")@'%' IDENTIFIED BY $(lit "$2") ${4:-};"
        echo "${MESSAGE_PREFIX:-}Created $1@%"
    else
        STATEMENTS+=" CREATE USER $(lit "$1")@'%' IDENTIFIED BY $(lit "$2"); GRANT $3 TO $(lit "$1")@'%' ${4:-};"
        echo "${MESSAGE_PREFIX:-}Created $1@%"
    fi
}
OTHERS=() UNRESOLVED=()
# MySQL's own test (hostname_requires_resolving): not localhost, not IPv6, and something other than
# digits and . _ % / (an IPv4 address, pattern or netmask).
needs_resolving() { # <host>
    case "$1" in localhost|*:*) return 1 ;; *[!0-9._%/]*) return 0 ;; *) return 1 ;; esac
}
# Split by hand: `read` with IFS=tab would drop an anonymous account's empty user name (tab is IFS
# whitespace, so a leading one is skipped).
while IFS= read -r line; do
    [ -n "$line" ] || continue
    user=${line%%$'\t'*} host=${line#*$'\t'}
    if needs_resolving "$host"; then UNRESOLVED+=("$user@$host"); continue; fi
    case "$user" in
        '') STATEMENTS+=" DROP USER ''@$(lit "$host");"; echo "${MESSAGE_PREFIX:-}Removed anonymous account ''@$host" ;;
        root) set_password root "$host" "$MYSQL_ROOT_PASSWORD" ;;
        "$DB_USER") set_password "$DB_USER" "$host" "$MYSQL_PASSWORD" ;;
        mysql.sys|mysql.session|mysql.infoschema|mariadb.sys) ;;
        *) OTHERS+=("$user@$host") ;;
    esac
done <<< "$ACCOUNTS"
ensure_account root "$MYSQL_ROOT_PASSWORD" 'ALL PRIVILEGES ON *.*' 'WITH GRANT OPTION'
ensure_account "$DB_USER" "$MYSQL_PASSWORD" "ALL PRIVILEGES ON \`${DB_NAME//\`/\`\`}\`.*"
STATEMENTS+=" FLUSH PRIVILEGES;"
# On stdin, so the passwords aren't in the client's command line.
"$CLIENT" --socket="$SOCKET" -uroot <<< "$STATEMENTS"
[ ${#OTHERS[@]} -eq 0 ] || echo "${MESSAGE_PREFIX:-}Kept the other accounts (remove any this instance doesn't need): ${OTHERS[*]}"
[ ${#UNRESOLVED[@]} -eq 0 ] || echo "${MESSAGE_PREFIX:-}Left alone, since the server doesn't resolve host names (no login can use them): ${UNRESOLVED[*]}"
kill "$PID" && wait "$PID" || true
