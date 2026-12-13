#!/usr/bin/env bats
# initialize --from a directory with an openmrs-db.mysqlsh entry (a MySQL Shell dump directory, or a
# .tar of one): what restore/prepare refuses before any volume exists (an instance MySQL Shell can't
# load into, an entry that isn't one dump), and what a load into 8.4 restores and leaves behind.

load ../helpers

setup_file() {
    export SRC_DB="$(file_res src)"
    start_source_db "$SRC_DB"
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() {
    [ -n "${NAME:-}" ] && remove_test_instance "$NAME"
    common_teardown
}

# Dumps <schemas> (default openmrs) of the server in <source container> with MySQL Shell's
# util.dumpSchemas into <out dir>, under the current directory: MYSQL_CLIENT_IMAGE's mysqlsh, on the
# source's network, as the caller, the root password on stdin. Its output is shown only if it fails.
mysqlsh_dump() { # <source container> <out dir> [schemas...]
    local src=$1 out=$2 schemas log; shift 2
    [ $# -gt 0 ] || set -- openmrs
    schemas=$(printf "'%s'," "$@")
    if ! log=$(printf '%s\n' openmrs | docker run --rm -i --network "container:$src" --user "$(id -u):$(id -g)" \
            -e MYSQLSH_USER_CONFIG_HOME=/tmp -v "$PWD:/out" --entrypoint mysqlsh "$MYSQL_CLIENT_IMAGE" \
            --js --passwords-from-stdin --uri root@127.0.0.1:3306 \
            -e "util.dumpSchemas([${schemas%,}], '/out/$out', {threads: 2})" 2>&1); then
        printf 'mysqlsh_dump of %s failed:\n%s\n' "$src" "$log" >&2
        return 1
    fi
}

# The [rows] of fingerprint file <file> for the openmrs database only (a dump of openmrs brings no
# other database).
openmrs_rows() { # <file>
    fingerprint_section "$1" rows | grep '^openmrs\.'
}

# Fingerprints source container <src> into <file> (root's password is openmrs).
fingerprint_source() { # <src> <file>
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$1" --output="$2"
}

# Writes the instance's summary to <file>, once initialize has stopped it.
fingerprint_instance() { # <file>
    "$BIN/openmrs-docker" "$NAME" summary --output="$1" >/dev/null 2>&1
}

# Starts the instance after its restore, and waits for its database.
start_restored() {
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
}

# Initializes a new instance <create command> (create_instance, create_instance_84) from <path> as
# its openmrs-db.mysqlsh entry (a directory) or openmrs-db.mysqlsh.tar.
restore_mysqlsh() { # <path> <create command>
    local entry=openmrs-db.mysqlsh
    case $1 in *.tar) entry=$entry.tar ;; esac
    NAME="$(instance)"
    "$2" "$NAME" --services=openmrs-db
    run_initialize "$NAME" --from "$(from_folder "$entry" "$1")"
}

instance_volumes() { docker volume ls -q --filter "name=^${NAME}_"; }

@test "a 5.6 instance refuses a MySQL Shell dump before creating anything" {
    mysqlsh_dump "$SRC_DB" dump
    [ -f dump/@.json ]
    restore_mysqlsh dump create_instance
    assert_failure
    assert_output --partial 'load only into MySQL 5.7 or later'
    run instance_volumes
    assert_output ''
}

@test "a directory without @.json is refused" {
    mkdir notadump && echo x > notadump/f
    restore_mysqlsh notadump create_instance_84
    assert_failure
    assert_output --partial "isn't a MySQL Shell dump"
    run instance_volumes
    assert_output ''
}

@test "a .tar holding two dumps is refused before creating anything" {
    mysqlsh_dump "$SRC_DB" one
    mysqlsh_dump "$SRC_DB" two
    [ -f one/@.json ] && [ -f two/@.json ]
    tar cf two-dumps.tar one two
    restore_mysqlsh two-dumps.tar create_instance_84
    assert_failure
    assert_output --partial 'holds more than one MySQL Shell dump'
    run instance_volumes
    assert_output ''
}

# --- loads into 8.4 --------------------------------------------------------------------------------

# The 5.6 fixture of dump.bats' 5.6 to 8.4 test: a zero date, and a function, view and trigger whose
# definer no target has. MySQL Shell keeps the definers (no --strip-definers here), so the load hands
# them to the instance's account: otherwise each would fail when run (the definer doesn't exist).
@test "a 5.6 database dumped with MySQL Shell restores into 8.4 with the same rows and objects" {
    local src
    src="$(res src56)"
    start_source_db "$src"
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
    # The view's own collation_connection (the 5.6 client's), which the hand-over keeps.
    local view_collation
    view_collation=$(mysql_exec "$src" openmrs "SELECT collation_connection FROM information_schema.views WHERE table_schema = 'openmrs' AND table_name = 'visit_ids'")
    [ -n "$view_collation" ]
    fingerprint_source "$src" before.txt
    mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    assert_output --partial "load-mysqlsh-dump: Handing 3 routines, triggers and views of openmrs to openmrs (their definers: root@localhost, or one of 1 account(s) this server doesn't have)"
    fingerprint_instance after.txt
    run fingerprint_section before.txt rows
    assert_output "$(fingerprint_section after.txt rows)"
    assert_output --partial 'openmrs.visit 2'
    run fingerprint_section before.txt objects
    assert_output "$(fingerprint_section after.txt objects)"
    assert_output --partial 'openmrs function answer'
    assert_output --partial 'openmrs trigger visit_ins'
    assert_output --partial 'openmrs view visit_ids'

    start_restored
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT @@version LIKE "8.4%", openmrs.answer()'
    assert_output $'1\t42'
    run mysql_exec "$NAME-openmrs-db" openmrs 'INSERT INTO openmrs.visit VALUES (3, "2026-09-02 10:00:00", NULL); SELECT id FROM openmrs.visit_log; SELECT COUNT(*) FROM openmrs.visit_ids'
    assert_output $'3\n3'
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT definer, collation_connection FROM information_schema.views WHERE table_schema = 'openmrs' AND table_name = 'visit_ids'"
    assert_output "openmrs@%"$'\t'"$view_collation"
}

@test "an 8.4 database dumped with MySQL Shell restores into 8.4" {
    local src
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, note VARCHAR(10));
        INSERT INTO openmrs.visit VALUES (1, 'a'), (2, 'b'), (3, NULL);"
    fingerprint_source "$src" before.txt
    mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    fingerprint_instance after.txt
    run openmrs_rows before.txt
    assert_output "$(openmrs_rows after.txt)"
    assert_output --partial 'openmrs.visit 3'
}

@test "a .tar of the dump directory restores" {
    fingerprint_source "$SRC_DB" before.txt
    mysqlsh_dump "$SRC_DB" dump
    # One top-level directory, the dump's.
    tar -C "$PWD" -cf dump.tar dump

    restore_mysqlsh dump.tar create_instance_84
    assert_success
    fingerprint_instance after.txt
    run openmrs_rows before.txt
    assert_output "$(openmrs_rows after.txt)"
    assert_output --partial 'openmrs.marker 1'
}

# initialize prints the loader's own lines; MySQL Shell's output stays in the log it keeps.
@test "the load shows only its own lines and keeps its log" {
    mysqlsh_dump "$SRC_DB" dump
    restore_mysqlsh dump create_instance_84
    assert_success
    assert_output --partial 'load-mysqlsh-dump: Loading the MySQL Shell dump with'
    assert_output --partial 'load-mysqlsh-dump: Loaded in'
    refute_output --partial 'Loading DDL and Data'
    local log="$PIHX_HOME/$NAME/initialize-load-mysqlsh-dump.log"
    run stat -c %a "$log"
    assert_output 600
    run grep -c 'Loading DDL and Data' "$log"
    assert [ "$output" -ge 1 ]
}

# The load runs with local_infile on, no binary log and no doublewrite buffer; none of it lasts.
@test "the next start has none of the load-only settings" {
    mysqlsh_dump "$SRC_DB" dump
    restore_mysqlsh dump create_instance_84
    assert_success
    start_restored
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT @@local_infile, @@log_bin, @@innodb_doublewrite'
    assert_output $'0\t1\tON'
}

# The dump keeps root@localhost as their definer, which has SYSTEM_USER: from MySQL 8.0.16 the
# instance's account couldn't replace them (as OpenMRS's Liquibase does at every start), so the load
# hands them to it (hand-routines-to-account.sh). An object whose definer the instance has (root@'%')
# keeps it.
@test "a routine and trigger defined by root@localhost can be replaced by the instance's account" {
    local src
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE TABLE openmrs.visit (id INT);
        CREATE TABLE openmrs.visit_log (id INT);
        CREATE DEFINER='root'@'localhost' FUNCTION openmrs.answer() RETURNS INT DETERMINISTIC RETURN 42;
        CREATE DEFINER='root'@'localhost' TRIGGER openmrs.visit_ins AFTER INSERT ON openmrs.visit
            FOR EACH ROW INSERT INTO openmrs.visit_log VALUES (NEW.id);
        CREATE DEFINER='root'@'%' FUNCTION openmrs.kept() RETURNS INT DETERMINISTIC RETURN 1;"
    mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    assert_output --partial 'load-mysqlsh-dump: Handing 2 routines, triggers and views of openmrs to openmrs'
    start_restored
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT definer FROM information_schema.routines WHERE routine_schema = 'openmrs' AND routine_name = 'kept'"
    assert_output 'root@%'
    run mysql_exec "$NAME-openmrs-db" openmrs 'INSERT INTO openmrs.visit VALUES (7); SELECT id FROM openmrs.visit_log'
    assert_output 7
    run docker exec "$NAME-openmrs-db" mysql -h127.0.0.1 -uopenmrs -popenmrs openmrs -N -e "
        DROP FUNCTION answer; CREATE FUNCTION answer() RETURNS INT DETERMINISTIC RETURN 43;
        DROP TRIGGER visit_ins; SELECT answer()"
    assert_success
    assert_output --partial 43
}

@test "the staging volume is gone afterwards" {
    mysqlsh_dump "$SRC_DB" dump
    restore_mysqlsh dump create_instance_84
    assert_success
    run docker volume ls -q --filter "name=^${NAME}_mysqlsh-staging\$"
    assert_output ''
}
