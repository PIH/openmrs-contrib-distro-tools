#!/usr/bin/env bash
# Run by MySQL's entrypoint after it imports a dump (mounted under a name that sorts after the
# dump's): counts the rows of every table the dump made (ANALYZE TABLE), so the server's first plans
# use real counts.
#
# Why: InnoDB counts a loaded table's rows in the background, some time after the load. The
# entrypoint stops its import server right after the last script here, which drops the counts not yet
# made, and a table loaded near the end keeps the count it had when empty. The optimizer then plans as
# if that table had no rows: a copy of Hinche restored this way had 0 for visit, and PETL extractions
# joining visit took minutes instead of seconds on 8.4. ANALYZE samples a few pages per index, so it
# takes seconds even for a large database. mysqlcheck --analyze would do the same, but the 8.4 image
# has no mysqlcheck.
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

statements=$(as_root -N -B -e "
    SELECT CONCAT('ANALYZE TABLE \`', table_schema, '\`.\`', table_name, '\`;')
    FROM information_schema.tables
    WHERE table_type = 'BASE TABLE'
      AND table_schema NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')")
[ -n "$statements" ] || exit 0

echo "pihx-restore: Counting the rows of $(wc -l <<< "$statements") tables, so the first queries are" \
    "planned on real counts."
as_root -N -B <<< "$statements" > /dev/null
)
