#!/bin/bash
# Reports data and objects in a MySQL 5.6 database that MySQL 8.4 (with the strict sql_mode the
# openmrs-db service sets) rejects or treats differently. Run it on a copy of a production database
# before each migration. It reports, it doesn't judge, and it never changes anything. No row values
# are written, only counts and schema object names.
#
# Usage: openmrs-utils check-mysql-upgrade (--container=<name> | --host=<host> [--port=3306]
#            [--client-image=<MYSQL_CLIENT_IMAGE>] [--user=root]) [--database=openmrs] [--skip-utf8]
#   --database    the OpenMRS database to check (default openmrs)
#   --skip-utf8   leave out invalid_utf8, which reads every character column and can take a long
#                 time on a large database
#   MYSQL_PASSWORD  password for --user (required)
#
# Output, on stdout, one finding per line: <check><TAB><count><TAB><detail>. A check that finds
# nothing prints one line, <check><TAB>0<TAB>-, so a clean database shows every check at 0. Detail is
# a schema object name, never a value. Checks, in this order:
#   zero_dates         per DATE, DATETIME or TIMESTAMP column, the rows holding 0000-00-00 or a zero
#                      month or day. 8.4 loads them, but writing one back (an UPDATE of the row,
#                      as Hibernate does) fails with error 1292. Detail: table.column
#   zero_defaults      per column of those types whose DEFAULT is 0000-00-00 (with or without a time)
#                      or has a zero month or day. A dumped table keeps the default, and on 8.4 any
#                      later ALTER TABLE of that table fails with error 1067 (Invalid default
#                      value). Detail: table.column
#   non_innodb_tables  tables not in InnoDB (MyISAM has no transactions; 8.4's system tables are
#                      InnoDB only). Count 1 per table. Detail: table engine
#   definers           per DEFINER of the views, routines, triggers and events, how many objects.
#                      Restoring where that account doesn't exist leaves them failing.
#                      Detail: user@host
#   broken_views       views that fail `SELECT ... LIMIT 0` (a dropped table, column or definer).
#                      Count 1 per view. Detail: view
#   invalid_utf8       per utf8 column, the rows whose bytes aren't valid UTF-8. Detail:
#                      table.column. Slow on big databases: --skip-utf8
#   reserved_names     tables, views, columns, routines and triggers named with a word MySQL
#                      5.7 or 8.x reserves and 5.6 doesn't, which any SQL using the name unquoted
#                      (including a module's) can no longer parse. Count 1 per name. Detail: <kind> <name>
#   disk               count: MB short of three times the database's size, free at Docker's root
#                      (0 if enough). Detail: free_mb=<n> needed_mb=<n> database_mb=<n>. The free
#                      space is on the machine running this utility, not on the --host server: with
#                      --host, it says nothing about the server's own disk
#
# A check whose queries fail (a table the user can't read, a damaged table) prints
# <check><TAB>ERROR<TAB>- instead, with no message from the server (it can quote data), and the
# run goes on: the findings of the other checks stand, and that check needs another look.
#
# On stderr: each check as it starts and how long it took. invalid_utf8 first says about how many
# rows it reads, then every CHECK_PROGRESS_SECONDS (default 60) how many it has read so far: the
# server's InnoDB rows read, against the tables' row estimates, so both are approximate.
#
# Exit 0 whenever the run completes, findings or not; non-zero for a usage error or a server it
# can't reach (an ERROR line is not one). Works against an 8.4 server too (the findings are then 0).
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/mysql.sh
. "$UTILS_DIR/lib/mysql.sh"

DATABASE=openmrs
SKIP_UTF8=false
for arg in "$@"; do
    case "$arg" in
        --client-image=*) DB_CLIENT_IMAGE="${arg#*=}" ;;
        --user=*) DB_USER="${arg#*=}" ;;
        --database=*) DATABASE="${arg#*=}" ;;
        --skip-utf8) SKIP_UTF8=true ;;
        *) mysql_source_arg "$arg" || die "unknown argument: $arg" ;;
    esac
done
mysql_source_given || usage
mysql_password
mysql_connect "$DB_PASSWORD"

# Words that 5.6 accepts as names and 5.7 or 8.x reserve: GENERATED, OPTIMIZER_COSTS, STORED and
# VIRTUAL became reserved in 5.7, the rest in 8.0 or 8.4. They are the "(R)" entries of the
# "Keywords and Reserved Words" lists that 5.6 doesn't have (dev.mysql.com/doc/refman/8.4/en/keywords.html).
# Not every database uses them: they're checked in names only, case-insensitively.
RESERVED_WORDS="ARRAY CUBE CUME_DIST DENSE_RANK EMPTY EXCEPT FIRST_VALUE FUNCTION GENERATED GROUPING GROUPS
    INTERSECT JSON_TABLE LAG LAST_VALUE LATERAL LEAD MANUAL MEMBER NTH_VALUE NTILE OF OPTIMIZER_COSTS
    OVER PARALLEL PERCENT_RANK QUALIFY RANK RECURSIVE ROW ROWS ROW_NUMBER STORED SYSTEM TABLESAMPLE
    VIRTUAL WINDOW"

# Both quotings assume ordinary names: no backslash, "&", tab or newline.
ident() { printf '`%s`' "${1//\`/\`\`}"; }   # a quoted SQL identifier
literal() { printf "'%s'" "${1//\'/\'\'}"; } # a quoted SQL string (backslash-free names only)

# Reads "<count><TAB><detail>" lines on stdin and prints them as <check> lines, or one 0 line if
# there are none.
report() { # <check>
    local check=$1 line found=false
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        printf '%s\t%s\n' "$check" "$line"
        found=true
    done
    $found || printf '%s\t0\t-\n' "$check"
}

# Runs, for each (table, column) pair on stdin, "SELECT COUNT(*), '<table>.<column>' FROM <table>
# WHERE <condition>" -- the condition is <where> with COL standing for the column -- and prints the
# counts above 0. The queries run in one statement, under sql_mode '' so that comparing a zero date
# doesn't itself fail.
count_per_column() { # <where>
    local where=$1 queries="" table column cond
    while IFS=$'\t' read -r table column; do
        [ -n "$table" ] || continue
        cond=${where//COL/$(ident "$column")}
        queries+="${queries:+ UNION ALL }SELECT COUNT(*), $(literal "$table.$column") FROM $(ident "$DATABASE").$(ident "$table") WHERE $cond"
    done
    [ -z "$queries" ] || sql "SET SESSION sql_mode = ''; $queries" | awk -F'\t' '$1 > 0'
}

# Base tables' columns of the given information_schema data types, as table<TAB>column.
columns_of_type() { # <'type', 'type'...> [extra condition]
    sql "SELECT c.table_name, c.column_name FROM information_schema.columns c
         JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
         WHERE c.table_schema = $(literal "$DATABASE") AND t.table_type = 'BASE TABLE'
           AND c.data_type IN ($1) ${2:-} ORDER BY c.table_name, c.ordinal_position"
}

sql "SELECT 1" > /dev/null 2>&1 || die "can't connect to $MYSQL_SOURCE as $DB_USER (is MYSQL_PASSWORD right?)"
[ -n "$(sql "SELECT 1 FROM information_schema.schemata WHERE schema_name = $(literal "$DATABASE")" 2>/dev/null)" ] ||
    die "no database $DATABASE on $MYSQL_SOURCE"
note "Checking $DATABASE on $MYSQL_SOURCE (MySQL $(sql 'SELECT VERSION()' 2>/dev/null))."

DB_LIT=$(literal "$DATABASE")

# Runs the function <check> (named for its check), which prints "<count><TAB><detail>" lines, and
# reports them. If it fails, prints "<check><TAB>ERROR<TAB>-" and goes on with the next check. The
# server's own message is never shown: it can quote a name or value from the data. A check function
# has to return non-zero itself when a query fails, as `set -e` doesn't apply inside the `if`.
# On stderr, it says which check is starting (<what>, or "Checking <check>...") and how long it took.
run_check() { # <check> [what]
    local check=$1 out start=$SECONDS
    note "${2:-Checking $check...}"
    if out=$("$check" 2>/dev/null); then
        report "$check" <<< "$out"
    else
        printf '%s\tERROR\t-\n' "$check"
    fi
    note "$check took $(elapsed $((SECONDS - start)))."
}

zero_dates() {
    columns_of_type "'date', 'datetime', 'timestamp'" |
        count_per_column "COL IS NOT NULL AND (MONTH(COL) = 0 OR DAY(COL) = 0)"
}

zero_defaults() {
    # The default is kept as text in column_default; an expression default (CURRENT_TIMESTAMP) never
    # matches. Characters 6-7 are the month and 9-10 the day of YYYY-MM-DD.
    sql "SELECT 1, CONCAT(c.table_name, '.', c.column_name) FROM information_schema.columns c
         JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
         WHERE c.table_schema = $DB_LIT AND t.table_type = 'BASE TABLE'
           AND c.data_type IN ('date', 'datetime', 'timestamp') AND c.column_default REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
           AND (SUBSTRING(c.column_default, 6, 2) = '00' OR SUBSTRING(c.column_default, 9, 2) = '00')
         ORDER BY c.table_name, c.ordinal_position"
}

non_innodb_tables() {
    sql "SELECT 1, CONCAT(table_name, ' ', engine) FROM information_schema.tables
         WHERE table_schema = $DB_LIT AND table_type = 'BASE TABLE' AND engine <> 'InnoDB'
         ORDER BY table_name"
}

definers() {
    sql "SELECT COUNT(*), definer FROM (
             SELECT definer FROM information_schema.views WHERE table_schema = $DB_LIT
             UNION ALL SELECT definer FROM information_schema.routines WHERE routine_schema = $DB_LIT
             UNION ALL SELECT definer FROM information_schema.triggers WHERE trigger_schema = $DB_LIT
             UNION ALL SELECT definer FROM information_schema.events WHERE event_schema = $DB_LIT) o
         GROUP BY definer ORDER BY definer"
}

broken_views() {
    local views view
    views=$(sql "SELECT table_name FROM information_schema.views WHERE table_schema = $DB_LIT ORDER BY table_name") || return 1
    while IFS= read -r view; do
        [ -n "$view" ] || continue
        sql "SELECT 1 FROM $(ident "$DATABASE").$(ident "$view") LIMIT 0" > /dev/null 2>&1 || printf '1\t%s\n' "$view"
    done <<< "$views"
}

UTF8_TYPES="'char', 'varchar', 'tinytext', 'text', 'mediumtext', 'longtext'"

invalid_utf8() {
    # The stored bytes, converted as if UTF-8 and back: anything that isn't valid UTF-8 is replaced
    # in the conversion (with '?' under the sql_mode '' set here, or NULL), so the two differ.
    columns_of_type "$UTF8_TYPES" "AND c.character_set_name IN ('utf8', 'utf8mb3')" |
        count_per_column "COL IS NOT NULL AND (CONVERT(CAST(COL AS BINARY) USING utf8mb3) IS NULL
            OR CAST(COL AS BINARY) <> CAST(CONVERT(CAST(COL AS BINARY) USING utf8mb3) AS BINARY))"
}

reserved_names() {
    local in_list="" word
    for word in $RESERVED_WORDS; do in_list+="${in_list:+, }'$word'"; done
    sql "SELECT 1, CONCAT(kind, ' ', name) FROM (
             SELECT 'table' AS kind, table_name AS name FROM information_schema.tables
                 WHERE table_schema = $DB_LIT AND table_type = 'BASE TABLE'
             UNION ALL SELECT 'view', table_name FROM information_schema.views WHERE table_schema = $DB_LIT
             UNION ALL SELECT 'column', CONCAT(table_name, '.', column_name) FROM information_schema.columns
                 WHERE table_schema = $DB_LIT AND UPPER(column_name) IN ($in_list)
             UNION ALL SELECT LOWER(routine_type), routine_name FROM information_schema.routines
                 WHERE routine_schema = $DB_LIT
             UNION ALL SELECT 'trigger', trigger_name FROM information_schema.triggers
                 WHERE trigger_schema = $DB_LIT) n
         WHERE UPPER(IF(kind = 'column', SUBSTRING_INDEX(name, '.', -1), name)) IN ($in_list)
         ORDER BY kind, name"
}

# Free space where Docker keeps its data (its root directory, from a container that mounts it, so
# the host needs no tools); where Docker won't let a container mount it (Docker Desktop), where it
# puts a new volume.
disk() {
    local root free_mb database_mb needed_mb short_mb
    root=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)
    free_mb=
    [ -z "$root" ] || free_mb=$(docker run --rm -v "$root:/r:ro" "$ALPINE_IMAGE" df -Pm /r 2>/dev/null | awk 'NR == 2 { print $4 }') || true
    [ -n "$free_mb" ] || free_mb=$(docker run --rm -v /v "$ALPINE_IMAGE" df -Pm /v | awk 'NR == 2 { print $4 }')
    [ -n "$free_mb" ] || return 1
    database_mb=$(sql "SELECT CEILING(IFNULL(SUM(data_length + index_length), 0) / 1048576) FROM information_schema.tables
                       WHERE table_schema = $DB_LIT") || return 1
    needed_mb=$((database_mb * 3))
    short_mb=$((needed_mb > free_mb ? needed_mb - free_mb : 0))
    printf '%s\tfree_mb=%s needed_mb=%s database_mb=%s\n' "$short_mb" "$free_mb" "$needed_mb" "$database_mb"
}

elapsed() { # <seconds>, as 42s or 7m05s
    if [ "$1" -ge 60 ]; then printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); else printf '%ds' "$1"; fi
}

# The rows invalid_utf8 reads: it scans each utf8 column's table once per column. From the tables'
# row estimates, so approximate.
utf8_rows_to_read() {
    sql "SELECT IFNULL(SUM(t.table_rows), 0) FROM information_schema.columns c
         JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
         WHERE c.table_schema = $DB_LIT AND t.table_type = 'BASE TABLE'
           AND c.data_type IN ($UTF8_TYPES) AND c.character_set_name IN ('utf8', 'utf8mb3')"
}

innodb_rows_read() { sql "SHOW GLOBAL STATUS LIKE 'Innodb_rows_read'" | cut -f2; }

# While invalid_utf8 runs, every CHECK_PROGRESS_SECONDS (default 60): the server's InnoDB rows read
# since it began, against <estimate>. Anything else reading on the server counts too.
utf8_progress() { # <estimate>
    local start reads now began=$SECONDS
    start=$(innodb_rows_read) || return 0
    # sleep holds no output of ours, so killing this loop leaves nothing holding stderr open.
    while sleep "${CHECK_PROGRESS_SECONDS:-60}" >/dev/null 2>&1; do
        now=$(innodb_rows_read) || continue
        reads=$((now - start))
        note "invalid_utf8: about $reads of $1 rows read ($((reads * 100 / $1))%), $(elapsed $((SECONDS - began)))"
    done
}

run_check zero_dates
run_check zero_defaults
run_check non_innodb_tables
run_check definers
run_check broken_views
if $SKIP_UTF8; then
    note "Skipping invalid_utf8 (--skip-utf8)."
else
    UTF8_ROWS=$(utf8_rows_to_read 2>/dev/null) || UTF8_ROWS=0
    PROGRESS_PID=
    if [ "$UTF8_ROWS" -gt 0 ]; then
        utf8_progress "$UTF8_ROWS" &
        PROGRESS_PID=$!
        on_exit "kill $PROGRESS_PID 2>/dev/null"
    fi
    run_check invalid_utf8 \
        "Checking invalid_utf8: it reads every utf8 text column, about $UTF8_ROWS rows (--skip-utf8 leaves it out)..."
    [ -z "$PROGRESS_PID" ] || kill "$PROGRESS_PID" 2>/dev/null || true
fi
run_check reserved_names
run_check disk
