#!/usr/bin/env bash
# Run by MySQL's entrypoint last, after the dump and the other scripts (mounted under a name that
# sorts after theirs): makes the import server's shutdown a slow one, which merges everything in
# InnoDB's change buffer into the indexes before the server stops. The instance then starts with the
# change buffer empty, whatever its own setting.
#
# Why: the import buffers index changes (change-buffer-on.sh), and a normal shutdown leaves them to be
# merged later, while the instance is in service. MariaDB removed the change buffer as a source of
# hard-to-reproduce corruption, and MySQL's tuning guide warns about it during recovery and bulk loads;
# the known corruption paths need buffered changes to be merged after a crash, a restart or an index
# rebuild. Merging them all here, in the import, leaves none of that for service. The entrypoint stops
# its import server itself, which gives the merge more time than pihx's own stop would. MySQL 8's
# entrypoint (mysqladmin shutdown) waits up to an hour (mysqladmin's shutdown-timeout, 3600 s) and
# fails the import if the server hasn't stopped by then; 5.6's waits without a limit. The merge also
# counts against PIHX_INITIALIZE_TIMEOUT, which covers the whole import. A slow shutdown also finishes
# purging, which after an import is little.
#
# Only where the change buffer is on during the import (MySQL 5.6, 8.x with change-buffer-on.sh); not
# on MariaDB 11, which has none.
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
[ -n "$setting" ] && [ "$setting" != none ] || exit 0
as_root -e "SET GLOBAL innodb_fast_shutdown = 0"
echo "pihx-restore: Merging InnoDB's change buffer into the indexes as the import server stops" \
    "(a slow shutdown; for a large database, minutes)."
)
