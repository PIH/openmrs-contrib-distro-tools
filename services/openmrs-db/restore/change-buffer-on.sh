#!/usr/bin/env bash
# Run by MySQL's entrypoint before it imports a dump (mounted under a name that sorts before the
# dump's): turns on InnoDB's change buffer for the import. merge-change-buffer.sh, after the import,
# has the import server merge it all before it stops, so the instance starts with it empty.
#
# Why: MySQL 8.4 has the change buffer off by default (5.6 has it on, and 9.5 turned it back on).
# Without it, once a big table's indexes don't fit in the buffer pool, each index entry the import
# inserts is a random read: a synthetic import of 6 million obs rows took 1638 s on 8.4 with a 256M
# buffer pool, and 426 s with the change buffer on (5.6: 446 s). SET GLOBAL lasts only while the
# import server runs; the instance's own setting applies from its next start. MariaDB 11 has no change
# buffer, so there is nothing to do there.
#
# The entrypoint runs it if it is executable and sources it otherwise, so the body is a subshell:
# its exit and shell options never reach the entrypoint. Its lines that start with "pihx-restore: "
# are printed by initialize; the rest of the log is kept, not printed.
(
set -euo pipefail

# MariaDB's 11.x images have only the mariadb client, no mysql.
client=mysql
command -v mysql > /dev/null || client=mariadb

# The root password goes in a defaults file on a pipe, as the entrypoint does, never on a command
# line.
as_root() { # [args...]
    "$client" --defaults-extra-file=<(printf '[client]\npassword="%s"\n' "$MYSQL_ROOT_PASSWORD") \
        -uroot --protocol=socket "$@"
}

setting=$(as_root -N -B -e "SHOW GLOBAL VARIABLES LIKE 'innodb_change_buffering'" | cut -f2)
[ -n "$setting" ] || exit 0
if [ "$setting" = none ]; then
    as_root -e "SET GLOBAL innodb_change_buffering = 'all'"
    echo "pihx-restore: Importing with InnoDB's change buffer on (merged before the import server stops)."
fi
)
