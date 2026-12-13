#!/usr/bin/env bash
# Run by MySQL's entrypoint after it imports a dump (mounted under a name that sorts after the
# dump's): hands the routines and triggers of the instance's database (MYSQL_DATABASE) from root to
# the instance's account (MYSQL_USER).
#
# Why: the entrypoint imports as root, and a dump taken with --strip-definers has no DEFINER
# clauses, so root becomes the definer of everything the dump creates. From MySQL 8.0.16 an account
# without SYSTEM_USER can't drop or replace an object whose definer has it, and OpenMRS's Liquibase
# re-creates its routines at every start, as the instance's account. MySQL 5.6 and MariaDB have no
# such rule, so there is nothing to do on them. Only root@localhost's objects change hands, and only
# in the instance's database: the account has no privileges in any other database a dump holds.
# Views are left alone: replacing a view root defined works.
#
# It dumps those routines and triggers (no tables, no rows), names the account as their definer
# (root may name any), and loads them back. The import runs without binary logging, so creating
# functions needs nothing more.
#
# The entrypoint runs it if it is executable and sources it otherwise, so the body is a subshell:
# its exit and shell options never reach the entrypoint. Its lines that start with "pihx-restore: "
# are printed by initialize; the rest of the log is kept, not printed.
#
# With MYSQL_HOST set (and MYSQL_PORT, default 3306), it connects over TCP to that server instead of
# the entrypoint's socket: mysqlsh-load.sh runs it from a container of its own after a MySQL Shell
# load, which keeps the dump's definers, root@localhost's among them.
(
set -euo pipefail

if [ -n "${MYSQL_HOST:-}" ]; then
    connection=(--protocol=tcp -h "$MYSQL_HOST" -P "${MYSQL_PORT:-3306}")
else
    connection=(--protocol=socket)
fi

# The root password goes in a defaults file on a pipe, as the entrypoint does, never on a command
# line.
as_root() { # <mysql|mysqldump> [args...]
    local client=$1; shift
    "$client" --defaults-extra-file=<(printf '[client]\npassword="%s"\n' "$MYSQL_ROOT_PASSWORD") \
        -uroot "${connection[@]}" "$@"
}

# MariaDB has no such rule either; its 11.x images have only the mariadb client, no mysql.
command -v mysql > /dev/null || exit 0
case "$(as_root mysql -N -e 'SELECT VERSION()')" in
    5.* | *MariaDB*) exit 0 ;;
esac

db=$MYSQL_DATABASE
count=$(as_root mysql -N -e "
    SELECT (SELECT COUNT(*) FROM information_schema.routines
             WHERE routine_schema = '$db' AND definer = 'root@localhost')
         + (SELECT COUNT(*) FROM information_schema.triggers
             WHERE trigger_schema = '$db' AND definer = 'root@localhost')")
[ "$count" -gt 0 ] || exit 0

echo "pihx-restore: Handing $count routines and triggers of $db from root to $MYSQL_USER," \
    "so it can replace them."
as_root mysqldump --no-data --no-create-info --routines --triggers --add-drop-trigger \
        --skip-comments "$db" |
    sed "s/DEFINER=\`root\`@\`localhost\`/DEFINER=\`$MYSQL_USER\`@\`%\`/" |
    as_root mysql "$db"
)
