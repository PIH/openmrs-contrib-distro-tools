#!/usr/bin/env bats
# backup-mysqldump round trips: every output format restores through initialize to the original
# data, and secrets stay out of command lines.

load ../helpers

setup_file() {
    export SRC_DB="$(file_res src)"
    start_source_db "$SRC_DB"
    # A trigger whose DEFINER account won't exist on any restore target: it restores, but fails the
    # moment it fires -- exactly what strip-mysqldump-definers exists to fix.
    mysql_exec "$SRC_DB" openmrs "
        CREATE TABLE openmrs.audit (id INT) ENGINE=InnoDB;
        CREATE TABLE openmrs.audited (id INT) ENGINE=InnoDB;
        CREATE DEFINER='legacy'@'%' TRIGGER openmrs.audited_ins AFTER INSERT ON openmrs.audited
            FOR EACH ROW INSERT INTO openmrs.audit VALUES (NEW.id);
        CREATE USER 'dumper'@'%' IDENTIFIED BY 's3cret-mysql-pw';
        GRANT ALL PRIVILEGES ON *.* TO 'dumper'@'%';"
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() {
    [ -n "${NAME:-}" ] && remove_test_instance "$NAME"
    common_teardown
}

dump() { # <output> [args...]
    MYSQL_PASSWORD=openmrs "$UTILS/backup-mysqldump.sh" --container="$SRC_DB" --output="$@"
}

# Lists the file names inside a .7z.
names_in_7z() { # <archive> <password>
    docker run --rm -v "$BATS_TEST_TMPDIR:/w:ro" "$P7ZIP_IMAGE" \
        sh -c "7z l -slt -p'$2' '/w/$1' | sed -n 's/^Path = //p' | tail -n +2"
}

# Initializes a new instance from <dump>, as its openmrs-db entry.
initialize_from() { # <dump>
    local entry
    case $1 in
        *.7z) entry=openmrs-db.sql.7z ;;
        *.zip) entry=openmrs-db.sql.zip ;;
        *.gz) entry=openmrs-db.sql.gz ;;
        *) entry=openmrs-db.sql ;;
    esac
    NAME="$(instance)"
    create_instance "$NAME"
    run_initialize "$NAME" --from "$(from_folder "$entry" "$1")"
}

# --- output formats --------------------------------------------------------------------------------

@test ".sql output is plain, uncompressed SQL" {
    dump out.sql 2>/dev/null
    run grep -c 'INSERT INTO `marker` VALUES (1)' out.sql
    assert_output 1
}

@test ".sql.gz output is gzip-compressed SQL" {
    dump out.sql.gz 2>/dev/null
    run gzip -t out.sql.gz
    assert_success
    run sh -c "zcat out.sql.gz | grep -c 'INSERT INTO \`marker\` VALUES (1)'"
    assert_output 1
}

@test ".sql.7z holds a single SQL file named after the archive" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    run names_in_7z backup.sql.7z pw
    assert_output backup.sql
}

@test ".7z without .sql still names the SQL file inside <name>.sql" {
    ARCHIVE_PASSWORD=pw dump nightly.7z >/dev/null 2>&1
    run names_in_7z nightly.7z pw
    assert_output nightly.sql
}

@test ".7z output is owned by the user who ran the backup" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    assert_equal "$(stat -c %u backup.sql.7z)" "$(id -u)"
}

@test "names each table as it dumps it, n of N, and nothing else of mysqldump's verbose output" {
    run dump out.sql.gz
    assert_success
    assert_line --regexp '^Dumping table 1 of [0-9]+: audit$'
    assert_line --regexp '^Dumping table [0-9]+ of [0-9]+: marker$'
    refute_output --partial -- '-- '
}

@test "mysqldump's own errors still show" {
    run dump out.sql --database=no_such_db
    assert_failure
    assert_output --partial "Unknown database 'no_such_db'"
    assert [ ! -e out.sql ]
}

@test "MYSQL_PASSWORD and ARCHIVE_PASSWORD never appear in a docker command line" {
    record_docker_argv
    run env MYSQL_PASSWORD=s3cret-mysql-pw ARCHIVE_PASSWORD=s3cret-dump-pw \
        "$UTILS/backup-mysqldump.sh" --container="$SRC_DB" --user=dumper --output=backup.sql.7z
    assert_success
    assert_not_in_docker_argv s3cret-mysql-pw
    assert_not_in_docker_argv s3cret-dump-pw
}

# --- restores --------------------------------------------------------------------------------------

@test "initialize restores a .sql dump" {
    dump out.sql 2>/dev/null
    initialize_from out.sql
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "initialize restores a .sql.gz dump" {
    dump out.sql.gz 2>/dev/null
    initialize_from out.sql.gz
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "initialize restores a .sql.7z dump after extract-archive" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    local sql
    sql=$(ARCHIVE_PASSWORD=pw "$UTILS/extract-archive.sh" --path=backup.sql.7z --output-dir="$BATS_TEST_TMPDIR/x" 2>/dev/null)
    initialize_from "$sql"
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "initialize restores a .sql.7z dump directly" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    ARCHIVE_PASSWORD=pw initialize_from backup.sql.7z
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "a .7z dump restore removes its temporary db-init volume afterwards" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    ARCHIVE_PASSWORD=pw initialize_from backup.sql.7z
    assert_success
    run docker volume inspect "${NAME}_db-init"
    assert_failure
}

@test "initialize never puts a .7z dump's ARCHIVE_PASSWORD in a docker command line" {
    ARCHIVE_PASSWORD=s3cret-dumparchive-pw dump backup.sql.7z >/dev/null 2>&1
    record_docker_argv
    ARCHIVE_PASSWORD=s3cret-dumparchive-pw initialize_from backup.sql.7z
    assert_success
    assert_not_in_docker_argv s3cret-dumparchive-pw
}

@test "initialize restores a .sql.gz dump wrapped in a .7z directly" {
    dump inner.sql.gz 2>/dev/null
    docker run --rm -v "$BATS_TEST_TMPDIR:/w" "$P7ZIP_IMAGE" \
        7z a -ppw -t7z /w/legacy.sql.gz.7z /w/inner.sql.gz >/dev/null
    ARCHIVE_PASSWORD=pw initialize_from legacy.sql.gz.7z
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "initialize with a wrong password for a .7z dump fails and shows why" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z >/dev/null 2>&1
    ARCHIVE_PASSWORD=wrong initialize_from backup.sql.7z
    assert_failure
    # extract.sh names the likely cause; 7-Zip's output goes to the failed container's log, which
    # the error names.
    assert_output --partial '(is ARCHIVE_PASSWORD right?)'
    assert_output --partial 'its log is in'
    grep -q 'Wrong password' "$(instance_dir "$NAME")"/initialize-*.log
    assert_equal "$(docker ps -aq --filter "name=^$NAME")" ""
}

@test "a dump of a differently named database restores into the instance's openmrs database" {
    dump malawi.sql --database=malawi 2>/dev/null
    initialize_from malawi.sql
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 2
}

@test "a dump stripped of DEFINERs restores triggers that still fire" {
    dump out.sql.gz 2>/dev/null
    "$UTILS/strip-mysqldump-definers.sh" --path=out.sql.gz --output=stripped.sql.gz 2>/dev/null
    initialize_from stripped.sql.gz
    assert_success
    run db_query_in_volume "${NAME}_db-data" 'INSERT INTO audited VALUES (7); SELECT id FROM audit;'
    assert_output 7
}

@test "--strip-definers writes a dump with no DEFINER clauses whose triggers still fire" {
    dump out.sql --strip-definers 2>/dev/null
    run grep -c 'DEFINER=' out.sql
    assert_output 0
    initialize_from out.sql
    assert_success
    run db_query_in_volume "${NAME}_db-data" 'INSERT INTO audited VALUES (8); SELECT id FROM audit;'
    assert_output 8
}

@test "--strip-definers also applies to a .7z dump" {
    ARCHIVE_PASSWORD=pw dump backup.sql.7z --strip-definers >/dev/null 2>&1
    ARCHIVE_PASSWORD=pw initialize_from backup.sql.7z
    assert_success
    run db_query_in_volume "${NAME}_db-data" 'INSERT INTO audited VALUES (9); SELECT id FROM audit;'
    assert_output 9
}

@test "--host dumps over TCP, for a MySQL that isn't in a container" {
    local ip
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$SRC_DB")
    MYSQL_PASSWORD=openmrs "$UTILS/backup-mysqldump.sh" --host="$ip" --port=3306 --output=out.sql 2>/dev/null
    initialize_from out.sql
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

# --- MySQL 5.6 to 8.4 ------------------------------------------------------------------------------

@test "a MySQL 5.6 dump restores into an 8.4 instance: zero date, function, view and trigger" {
    local src
    src="$(res src56)"
    start_source_db "$src"
    # only openmrs (a logical restore brings no other database); session sql_mode='' lets 5.6 store a zero date; each object has a definer no target has
    docker exec "$src" mysql -h127.0.0.1 -uroot -popenmrs openmrs -e "
        DROP DATABASE malawi;
        SET SESSION sql_mode='';
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, started DATETIME NOT NULL, note VARCHAR(10)) ENGINE=InnoDB;
        INSERT INTO openmrs.visit VALUES (1, '0000-00-00 00:00:00', NULL), (2, '2026-09-01 10:00:00', NULL);
        CREATE TABLE openmrs.visit_log (id INT) ENGINE=InnoDB;
        CREATE DEFINER='legacy'@'%' FUNCTION openmrs.answer() RETURNS INT DETERMINISTIC RETURN 42;
        CREATE DEFINER='legacy'@'%' SQL SECURITY DEFINER VIEW openmrs.visit_ids AS SELECT id FROM openmrs.visit;
        CREATE DEFINER='legacy'@'%' TRIGGER openmrs.visit_ins AFTER INSERT ON openmrs.visit
            FOR EACH ROW INSERT INTO openmrs.visit_log VALUES (NEW.id);" 2>/dev/null
    local before="$BATS_TEST_TMPDIR/before.txt" after="$BATS_TEST_TMPDIR/after.txt"
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$src" --output="$before"
    MYSQL_PASSWORD=openmrs "$UTILS/backup-mysqldump.sh" --container="$src" --output=out.sql --strip-definers 2>/dev/null
    # why the zero date loads under the 8.4 server's strict mode: the dump sets its own session mode
    run grep -cF "SQL_MODE='NO_AUTO_VALUE_ON_ZERO'" out.sql
    assert_output 1
    run grep -c DEFINER= out.sql
    assert_output 0

    NAME="$(instance)"
    create_instance "$NAME" --services=openmrs-db
    mysql_84_options >> "$(env_file_of "$NAME" openmrs-db)"
    set_env_value "$NAME" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    "$BIN/openmrs-docker" "$NAME" summary --output="$after" >/dev/null 2>&1

    run fingerprint_section "$before" rows
    assert_output "$(fingerprint_section "$after" rows)"
    assert_output --partial 'openmrs.visit 2'
    run fingerprint_section "$before" objects
    assert_output "$(fingerprint_section "$after" objects)"
    assert_output --partial 'openmrs function answer'
    assert_output --partial 'openmrs trigger visit_ins'
    assert_output --partial 'openmrs view visit_ids'

    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT @@version LIKE "8.4%", openmrs.answer()'
    assert_output $'1\t42'
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT CAST(started AS CHAR) FROM openmrs.visit WHERE id = 1'
    assert_output '0000-00-00 00:00:00'
    run mysql_exec "$NAME-openmrs-db" openmrs 'INSERT INTO openmrs.visit VALUES (3, "2026-09-02 10:00:00", NULL); SELECT id FROM openmrs.visit_log WHERE id = 3; SELECT id FROM openmrs.visit_ids WHERE id = 3'
    assert_output $'3\n3'
}

# The import runs as root, so it makes root the definer of a stripped dump's routines and triggers.
# From MySQL 8.0.16 an account without SYSTEM_USER can't drop or replace an object whose definer has
# it, and OpenMRS's Liquibase re-creates its routines at every start (zldmu's first 8.4 start failed
# on DROP PROCEDURE). So the restore hands them to the instance's account.
@test "on 8.4, a restored dump's routines and triggers belong to the instance's account, which can replace them" {
    NAME="$(instance)"
    create_instance_84 "$NAME" --services=openmrs-db
    cat > out.sql <<'EOF'
CREATE TABLE visit (id INT);
CREATE TABLE visit_log (id INT);
DELIMITER ;;
CREATE FUNCTION answer() RETURNS INT DETERMINISTIC RETURN 42 ;;
CREATE PROCEDURE ping() SELECT 1 ;;
CREATE TRIGGER visit_ins AFTER INSERT ON visit FOR EACH ROW INSERT INTO visit_log VALUES (NEW.id) ;;
DELIMITER ;
EOF
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    # What the restore's own scripts say is printed; the rest of the log is kept, not printed.
    assert_output --partial "openmrs-db: Handing 3 routines and triggers of openmrs from root to openmrs"
    refute_output --partial "[Entrypoint]"
    assert [ -f "$PIHX_HOME/$NAME/initialize-openmrs-db.log" ]
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs

    run mysql_exec "$NAME-openmrs-db" openmrs "
        SELECT routine_name, definer FROM information_schema.routines WHERE routine_schema = 'openmrs'
        UNION ALL SELECT trigger_name, definer FROM information_schema.triggers WHERE trigger_schema = 'openmrs'
        ORDER BY 1"
    assert_output $'answer\topenmrs@%\nping\topenmrs@%\nvisit_ins\topenmrs@%'
    run mysql_exec "$NAME-openmrs-db" openmrs 'INSERT INTO openmrs.visit VALUES (7); SELECT id FROM openmrs.visit_log'
    assert_output 7
    run docker exec "$NAME-openmrs-db" mysql -h127.0.0.1 -uopenmrs -popenmrs openmrs -N -e "
        DROP FUNCTION answer; DROP PROCEDURE ping; DROP TRIGGER visit_ins; SELECT 'replaced'"
    assert_output --partial replaced
}

# InnoDB counts a loaded table's rows in the background, and the entrypoint stops its import server
# right after the load, so a table loaded last could keep the count it had when empty (a restored
# Hinche had 0 for visit, and queries joining it took minutes). So the restore analyzes every table.
@test "on 8.4, a restored dump's tables are analyzed, so the optimizer sees their real row counts" {
    NAME="$(instance)"
    create_instance_84 "$NAME" --services=openmrs-db
    {
        echo "CREATE TABLE encounter (id INT PRIMARY KEY);"
        echo "CREATE TABLE visit (id INT PRIMARY KEY);"
        for t in encounter visit; do
            printf 'INSERT INTO %s VALUES ' "$t"; seq -s, -f '(%g)' 1 500; echo ';'
        done
    } > out.sql
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    assert_output --partial "openmrs-db: Counting the rows of 2 tables"
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs

    run mysql_exec "$NAME-openmrs-db" openmrs "
        SELECT table_name, n_rows FROM mysql.innodb_table_stats
        WHERE database_name = 'openmrs' ORDER BY table_name"
    assert_output $'encounter\t500\nvisit\t500'
}

# 8.4 has binary logging on by default: the import itself isn't logged, the next start logs again.
# The instance's own --log-bin (as for PETL's binlog reader) doesn't turn it on for the import.
@test "on 8.4, initialize imports a dump without binlogs; the next start has binary logging on" {
    NAME="$(instance)"
    create_instance "$NAME" --services=openmrs-db
    mysql_84_options >> "$(env_file_of "$NAME" openmrs-db)"
    set_env_value "$NAME" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    set_env_value "$NAME" openmrs-db OPENMRS_DB_OPT_log_bin mysql-bin
    write_tiny_dump out.sql
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    run tree_of_volume "${NAME}_db-data"
    refute_output --regexp 'bin\.[0-9]'

    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT @@log_bin'
    assert_output 1
    run tree_of_volume "${NAME}_db-data"
    assert_output --partial './mysql-bin.000001'
}

# A bulk import doesn't need crash safety (a failed one is removed and run again), so initialize
# relaxes what makes InnoDB write each page many times over, and turns on the change buffer 8.4 has
# off, merged as the import server stops; the next start has the defaults.
@test "on 8.4, initialize imports with a 2G redo log, no doublewrite, no flush per commit and the change buffer on; the next start has the defaults" {
    NAME="$(instance)"
    create_instance "$NAME" --services=openmrs-db
    mysql_84_options >> "$(env_file_of "$NAME" openmrs-db)"
    set_env_value "$NAME" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    set_env_value "$NAME" openmrs-db OPENMRS_DB_OPT_innodb_flush_log_at_trx_commit 1
    # The dump records the importing server's settings.
    write_tiny_dump out.sql
    echo 'CREATE TABLE seen AS SELECT @@innodb_redo_log_capacity AS redo_capacity, @@innodb_doublewrite AS doublewrite,
              @@innodb_flush_log_at_trx_commit AS flush_at_commit,
              @@innodb_change_buffering AS change_buffering;' >> out.sql
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    assert_output --partial "openmrs-db: Importing with InnoDB's change buffer on"
    assert_output --partial "openmrs-db: Merging InnoDB's change buffer into the indexes"

    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT redo_capacity, doublewrite, flush_at_commit, change_buffering FROM openmrs.seen'
    assert_output $'2147483648\tOFF\t2\tall'
    run mysql_exec "$NAME-openmrs-db" openmrs \
        'SELECT @@innodb_redo_log_capacity, @@innodb_doublewrite, @@innodb_flush_log_at_trx_commit, @@innodb_change_buffering, @@innodb_fast_shutdown'
    assert_output $'104857600\tON\t1\tnone\t1'
}

# What the 8.4 server's strict mode does to the zero-date row once it is loaded.
@test "on 8.4, a restored zero date can't be written back or newly inserted, but other columns update" {
    local src
    src="$(res src56)"
    start_source_db "$src"
    docker exec "$src" mysql -h127.0.0.1 -uroot -popenmrs openmrs -e "
        SET SESSION sql_mode='';
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, started DATETIME NOT NULL, note VARCHAR(10)) ENGINE=InnoDB;
        INSERT INTO openmrs.visit VALUES (1, '0000-00-00 00:00:00', NULL);" 2>/dev/null
    MYSQL_PASSWORD=openmrs "$UTILS/backup-mysqldump.sh" --container="$src" --output=out.sql 2>/dev/null
    NAME="$(instance)"
    create_instance "$NAME" --services=openmrs-db
    mysql_84_options >> "$(env_file_of "$NAME" openmrs-db)"
    set_env_value "$NAME" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    run_initialize "$NAME" --from "$(from_folder openmrs-db.sql out.sql)"
    assert_success
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    local c="$NAME-openmrs-db"
    sql8() { docker exec "$c" mysql -h127.0.0.1 -uroot -popenmrs openmrs -e "$1" 2>&1 | grep -v 'Using a password'; }

    # an update that leaves the zero date alone works, and so does one that sets the column to the value it has
    run sql8 "UPDATE visit SET note = 'x' WHERE id = 1; SELECT note FROM visit WHERE id = 1"
    assert_output $'note\nx'
    run sql8 "UPDATE visit SET started = started WHERE id = 1"
    assert_output ''
    # but writing the zero date as part of a changed row, or inserting one, is refused (error 1292)
    run sql8 "UPDATE visit SET note = 'y', started = '0000-00-00 00:00:00' WHERE id = 1"
    assert_output --partial 'ERROR 1292'
    run sql8 "INSERT INTO visit VALUES (5, '0000-00-00 00:00:00', NULL)"
    assert_output --partial 'ERROR 1292'
    run sql8 "SELECT note FROM visit WHERE id = 1"
    assert_output $'note\nx'
}
