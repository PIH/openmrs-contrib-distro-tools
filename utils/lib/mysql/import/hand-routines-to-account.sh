#!/usr/bin/env bash
# Run by MySQL's entrypoint after it imports a dump (mounted under a name that sorts after the
# dump's), or by mysqlsh-load.sh after a MySQL Shell load: hands the routines and triggers of the
# instance's database (MYSQL_DATABASE) from root to the instance's account (MYSQL_USER).
#
# Why: the entrypoint imports as root, and a dump taken with --strip-definers has no DEFINER
# clauses, so root becomes the definer of everything the dump creates. From MySQL 8.0.16 an account
# without SYSTEM_USER can't drop or replace an object whose definer has it, and OpenMRS's Liquibase
# re-creates its routines at every start, as the instance's account. MySQL 5.x and MariaDB have no
# such rule, so root@localhost's objects stay as they are there. Only root@localhost's routines and
# triggers change hands, and only in the instance's database: the account has no privileges in any
# other database a dump holds. Views root defined are left alone: replacing one works, and it keeps
# root's access (e.g. to another schema), which it would lose.
#
# HAND_OVER_ORPHANED_DEFINERS=1 (mysqlsh-load.sh sets it): also hands over the routines, triggers
# and views whose definer is an account the server doesn't have (none in mysql.user), on 5.7 too
# (not MariaDB, which a MySQL Shell load refuses). A MySQL Shell dump keeps the source's definers,
# and an object whose definer doesn't exist fails when it runs ("The user specified as a definer
# does not exist"): a function when called, a trigger on every insert into its table, a view when
# selected from. Unset, as for a mysqldump import: a dump taken with --strip-definers has no such
# definers, and one taken without keeps its objects as they were.
#
# It dumps those routines and triggers (no tables, no rows), names the account as their definer
# (root may name any), and loads them back; each view is altered in place, with its algorithm,
# SQL SECURITY and check option kept. The server runs without binary logging, so creating
# functions needs nothing more.
#
# The entrypoint runs it if it is executable and sources it otherwise, so the body is a subshell:
# its exit and shell options never reach the entrypoint. Its lines that start with "pihx-restore: "
# are printed by initialize; the rest of the log is kept, not printed. It names how many objects and
# old definers there are, never the objects' contents.
#
# With MYSQL_HOST set (and MYSQL_PORT, default 3306), it connects over TCP to that server instead of
# the entrypoint's socket: mysqlsh-load.sh runs it from a container of its own.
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
orphans=false
[ "${HAND_OVER_ORPHANED_DEFINERS:-}" = 1 ] && orphans=true
# root@localhost's routines and triggers change hands only where the SYSTEM_USER rule is (8.x).
# A missing definer fails on 5.7 too, so orphaned ones change hands there as well. MariaDB: nothing
# (a MySQL Shell load refuses it).
root_rule=true
case "$(as_root mysql -N -e 'SELECT VERSION()')" in
    *MariaDB*) exit 0 ;;
    5.*) $orphans || exit 0; root_rule=false ;;
esac

db=$MYSQL_DATABASE

# Which definers change hands, as SQL conditions on a `definer` column ('user@host'). An orphan is
# compared in one character set and binary collation: information_schema's and mysql.user's differ.
# Views change hands only when orphaned: one root@localhost defined can be replaced by the account,
# and keeps root's access (e.g. to another schema), which it would lose.
root_definer="definer = 'root@localhost'"
orphaned="CONVERT(definer USING utf8mb4) COLLATE utf8mb4_bin NOT IN
            (SELECT CONVERT(CONCAT(user, '@', host) USING utf8mb4) COLLATE utf8mb4_bin FROM mysql.user)"
if $orphans && $root_rule; then
    handed="($root_definer OR $orphaned)"
elif $orphans; then
    handed="$orphaned"
else
    handed="$root_definer"
fi

# The routines' and triggers' definers that change hands, one per line, as mysqldump writes them:
# DEFINER=`user`@`host`. (A definer is user@host; the host is after the last @.)
definers=$(as_root mysql -N -B -e "
    SELECT DISTINCT CONCAT('DEFINER=\`', LEFT(definer, CHAR_LENGTH(definer) - CHAR_LENGTH(SUBSTRING_INDEX(definer, '@', -1)) - 1),
                           '\`@\`', SUBSTRING_INDEX(definer, '@', -1), '\`')
      FROM (SELECT definer FROM information_schema.routines WHERE routine_schema = '$db' AND $handed
            UNION ALL
            SELECT definer FROM information_schema.triggers WHERE trigger_schema = '$db' AND $handed) d")
views=''
if $orphans; then
    views=$(as_root mysql -N -B -e "
        SELECT table_name FROM information_schema.views WHERE table_schema = '$db' AND $orphaned")
fi
[ -n "$definers" ] || [ -n "$views" ] || exit 0

if $orphans; then
    counts=$(as_root mysql -N -B -e "
        SELECT (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema = '$db' AND $handed)
             + (SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema = '$db' AND $handed)
             + (SELECT COUNT(*) FROM information_schema.views WHERE table_schema = '$db' AND $orphaned),
               (SELECT COUNT(DISTINCT definer) FROM (
                    SELECT definer FROM information_schema.routines WHERE routine_schema = '$db' AND $handed
                    UNION ALL SELECT definer FROM information_schema.triggers WHERE trigger_schema = '$db' AND $handed
                    UNION ALL SELECT definer FROM information_schema.views WHERE table_schema = '$db' AND $orphaned) d
                 WHERE definer <> 'root@localhost')")
    read -r count missing <<< "$counts"
    whose="whose definer is one of $missing account(s) this server doesn't have"
    if $root_rule; then
        whose="root@localhost's routines and triggers, and those and views $whose"
    fi
    echo "pihx-restore: Handing $count routines, triggers and views of $db to $MYSQL_USER ($whose)," \
        "so they run and it can replace them."
else
    count=$(as_root mysql -N -e "
        SELECT (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema = '$db' AND $handed)
             + (SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema = '$db' AND $handed)")
    echo "pihx-restore: Handing $count routines and triggers of $db from root to $MYSQL_USER," \
        "so it can replace them."
fi

# A value as an SQL string literal's contents, and as a quoted identifier's: view names come from
# the database, so a quote or backtick in one can't break the statements below.
sql_string() { local s=${1//\\/\\\\}; printf '%s' "${s//\'/\'\'}"; }
sql_name() { printf '%s' "${1//\`/\`\`}"; }

# First each view, altered as it is but for its definer: mysqldump below locks the views too, which
# fails on one whose definer doesn't exist. information_schema has no algorithm: it is read from
# SHOW CREATE VIEW, whose text starts "CREATE ALGORITHM=<algorithm> ". ALTER VIEW records the
# session's character_set_client and collation_connection as the view's, so each statement first
# sets the view's own, as mysqldump does (a 5.6 view's may be utf8 or latin1). On 8.x a view's own
# column list (`VIEW v (a, b) AS ...`) isn't in its view_definition, whose select keeps the names it
# would give, so the statement names the view's columns as information_schema.columns lists them
# (on 5.x, where the list is in the select already, they are the same names).
while IFS= read -r view; do
    [ -n "$view" ] || continue
    algorithm=$(as_root mysql -N -B -e "SHOW CREATE VIEW \`$(sql_name "$db")\`.\`$(sql_name "$view")\`" |
        sed -n 's/^[^\t]*\tCREATE ALGORITHM=\([A-Z]*\) .*/\1/p')
    as_root mysql -N -B --raw -e "
        SET SESSION group_concat_max_len = 1048576;
        SELECT CONCAT('SET character_set_client = ', QUOTE(v.character_set_client),
                      ', collation_connection = ', QUOTE(v.collation_connection), ';\n',
                      'ALTER ALGORITHM=${algorithm:-UNDEFINED} DEFINER=\`$(sql_string "$(sql_name "$MYSQL_USER")")\`@\`%\` SQL SECURITY ',
                      v.security_type, ' VIEW \`', REPLACE(v.table_schema, '\`', '\`\`'), '\`.\`',
                      REPLACE(v.table_name, '\`', '\`\`'), '\` ',
                      IFNULL((SELECT CONCAT('(', GROUP_CONCAT(CONCAT('\`', REPLACE(c.column_name, '\`', '\`\`'), '\`')
                                                              ORDER BY c.ordinal_position SEPARATOR ', '), ') ')
                                FROM information_schema.columns c
                               WHERE c.table_schema = v.table_schema AND c.table_name = v.table_name), ''),
                      'AS ', v.view_definition,
                      IF(v.check_option = 'NONE', '', CONCAT(' WITH ', v.check_option, ' CHECK OPTION')), ';')
          FROM information_schema.views v
         WHERE v.table_schema = '$(sql_string "$db")' AND v.table_name = '$(sql_string "$view")'" |
        as_root mysql "$db"
done <<< "$views"

if [ -n "$definers" ]; then
    # Each DEFINER clause that is one of $definers, compared as a string (no pattern), becomes the
    # account's; the others are written back as they were. No LOCK TABLES: nothing else writes
    # during a restore, and locking checks each view, which a view handed over above that reads
    # another schema the account has no rights in could fail on some servers.
    as_root mysqldump --no-data --no-create-info --routines --triggers --add-drop-trigger \
            --skip-comments --skip-lock-tables "$db" |
        awk -v new="DEFINER=\`$MYSQL_USER\`@\`%\`" '
            NR == FNR { old[$0] = 1; next }
            {
                out = ""
                while (match($0, /DEFINER=`[^`]*`@`[^`]*`/)) {
                    clause = substr($0, RSTART, RLENGTH)
                    out = out substr($0, 1, RSTART - 1) ((clause in old) ? new : clause)
                    $0 = substr($0, RSTART + RLENGTH)
                }
                print out $0
            }' <(printf '%s\n' "$definers") - |
        as_root mysql "$db"
fi
)
