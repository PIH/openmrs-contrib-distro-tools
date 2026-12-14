#!/usr/bin/env bats
# initialize --from a directory with an openmrs-db.mysqlsh entry (a MySQL Shell dump directory, a .tar
# of one, or the nightly backup's encrypted .tar.gpg): what restore/prepare refuses before any volume
# exists (an instance MySQL Shell can't load into, an entry that isn't one dump, a wrong or missing
# ARCHIVE_PASSWORD), and what a load into 8.4 restores and leaves behind.

load ../helpers

IMAGE="partnersinhealth/backup-tools:$("$REPO_ROOT/utils/hash-directory.sh" "$REPO_ROOT/images/backup-tools")"

# The backup-tools image at this checkout's tag, published or built here (as pihx would): utils/encrypt.sh
# and the encrypted entries' restore run in it.
setup_file() {
    docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null 2>&1 \
        || docker build -q -t "$IMAGE" "$REPO_ROOT/images/backup-tools" >/dev/null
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
# DUMP_CHECKSUM=1 adds checksum: true, as the nightly backup does.
mysqlsh_dump() { # <source container> <out dir> [schemas...]
    local src=$1 out=$2 schemas log options="threads: 2${DUMP_CHECKSUM:+, checksum: true}"; shift 2
    [ $# -gt 0 ] || set -- openmrs
    schemas=$(printf "'%s'," "$@")
    if ! log=$(printf '%s\n' openmrs | docker run --rm -i --network "container:$src" --user "$(id -u):$(id -g)" \
            -e MYSQLSH_USER_CONFIG_HOME=/tmp -v "$PWD:/out" --entrypoint mysqlsh "$MYSQL_CLIENT_IMAGE" \
            --js --passwords-from-stdin --uri root@127.0.0.1:3306 \
            -e "util.dumpSchemas([${schemas%,}], '/out/$out', {$options})" 2>&1); then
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
# its openmrs-db.mysqlsh entry (a directory), openmrs-db.mysqlsh.tar or openmrs-db.mysqlsh.tar.gpg
# (ARCHIVE_PASSWORD, if the caller sets it, is the restore's).
restore_mysqlsh() { # <path> <create command>
    local entry=openmrs-db.mysqlsh
    case $1 in *.tar.gpg) entry=$entry.tar.gpg ;; *.tar) entry=$entry.tar ;; esac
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
    # With checksums, as the nightly backup makes: the zero date loads unchanged, so they match.
    DUMP_CHECKSUM=1 mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    assert_output --partial "load-mysqlsh-dump: The loaded rows match the dump's checksums"
    assert_output --partial "load-mysqlsh-dump: Handing 3 routines, triggers and views of openmrs to openmrs (root@localhost's routines and triggers, and those and views whose definer is one of 1 account(s) this server doesn't have)"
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
        INSERT INTO openmrs.visit VALUES (1, 'a'), (2, 'b'), (3, NULL);
        CREATE USER 'reporting'@'localhost';
        CREATE DEFINER='reporting'@'localhost' VIEW openmrs.visit_notes (visit, remark)
            AS SELECT id, note FROM openmrs.visit;
        DROP USER 'reporting'@'localhost';"
    fingerprint_source "$src" before.txt
    mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    fingerprint_instance after.txt
    run openmrs_rows before.txt
    assert_output "$(openmrs_rows after.txt)"
    assert_output --partial 'openmrs.visit 3'
    # On 8.x a view's own column list isn't in information_schema's view_definition: the handed-over
    # view keeps its columns' names.
    start_restored
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT definer FROM information_schema.views WHERE table_schema = 'openmrs' AND table_name = 'visit_notes'; SELECT remark FROM openmrs.visit_notes WHERE visit = 2"
    assert_output $'openmrs@%\nb'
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
    assert_output --partial "load-mysqlsh-dump: The dump has no checksums, so the loaded rows weren't checked against it"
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
# keeps it, and so does a view root@localhost defined (the account can replace it, and it keeps
# root's access).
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
        CREATE DEFINER='root'@'%' FUNCTION openmrs.kept() RETURNS INT DETERMINISTIC RETURN 1;
        CREATE DEFINER='root'@'localhost' SQL SECURITY DEFINER VIEW openmrs.root_view AS SELECT id FROM openmrs.visit;"
    mysqlsh_dump "$src" dump

    restore_mysqlsh dump create_instance_84
    assert_success
    assert_output --partial 'load-mysqlsh-dump: Handing 2 routines, triggers and views of openmrs to openmrs'
    start_restored
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT definer FROM information_schema.routines WHERE routine_schema = 'openmrs' AND routine_name = 'kept'"
    assert_output 'root@%'
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT definer FROM information_schema.views WHERE table_schema = 'openmrs' AND table_name = 'root_view'"
    assert_output 'root@localhost'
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

# --- failure, extra databases, progress ------------------------------------------------------------

# util.loadDump loads a data file cut short (a copy stopped part way) as far as it goes and reports
# success, so the loader reads every data file through before the load and refuses the dump,
# naming the file. initialize then fails and removes what it made.
@test "a data file cut short is refused before the load, and initialize removes what it made" {
    local chunk
    mysqlsh_dump "$SRC_DB" dump
    cp -r dump bad
    # The largest data file: a table's last one can be an empty zstd frame.
    chunk=$(ls -S bad/*.zst | head -1)
    truncate -s $(( $(stat -c %s "$chunk") / 2 )) "$chunk"

    restore_mysqlsh bad create_instance_84
    assert_failure
    assert_output --partial 'load-mysqlsh-dump: error: a data file of the dump is cut short or damaged'
    assert_output --partial 'initialize-load-mysqlsh-dump.log'
    assert_output --partial "load-mysqlsh-dump: error: $(basename "$chunk") is cut short or damaged"
    assert_no_leftovers "$NAME"
}

# A load that util.loadDump itself fails. A duplicated row wouldn't do: it loads each file with LOAD
# DATA ... REPLACE, so a duplicate replaces the row without an error. A row that isn't valid utf8mb4
# fails the load with error 1300, which quotes the value; that stays in the log initialize keeps.
@test "a load that util.loadDump fails fails initialize, removes what it made, and prints no row data" {
    local src chunk
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, note VARCHAR(10));
        INSERT INTO openmrs.visit VALUES (1, 'a'), (2, 'b');"
    mysqlsh_dump "$src" dump
    chunk=$(ls -S dump/openmrs@visit@*.zst | head -1)
    # The chunk with a row whose note is two bytes that are never valid UTF-8, compressed again:
    # zstd -t passes it.
    docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/dump:/dump" --entrypoint sh "$MYSQL_CLIENT_IMAGE" \
        -c 'zstd -dcq "$1" > /tmp/rows && printf "9\t\377\376\n" >> /tmp/rows && zstd -qf /tmp/rows -o "$1"' \
        _ "/dump/$(basename "$chunk")"

    restore_mysqlsh dump create_instance_84
    assert_failure
    assert_output --partial 'load-mysqlsh-dump: error: util.loadDump failed'
    assert_output --partial 'initialize-load-mysqlsh-dump.log'
    refute_output --partial 'Duplicate entry'
    refute_output --partial 'Invalid utf8mb4'
    refute_output --partial 'LOAD DATA'
    grep -q 'Invalid utf8mb4 character string' "$PIHX_HOME/$NAME/initialize-load-mysqlsh-dump.log"
    # The source is named under the same prefix as the instance: gone first, so it isn't counted.
    docker rm -f "$src" >/dev/null
    docker volume rm "$src-data" >/dev/null
    assert_no_leftovers "$NAME"
}

# A dump made with checksums (as the nightly backup is) is checked after the load. A row changed in a
# data file loads without an error, and zstd -t passes the file: only the checksum catches it.
@test "a row changed in a dump with checksums fails initialize, which removes what it made" {
    local src chunk
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, note VARCHAR(10));
        INSERT INTO openmrs.visit VALUES (1, 'a'), (2, 'b'), (3, 'c');"
    DUMP_CHECKSUM=1 mysqlsh_dump "$src" dump
    cp -r dump changed
    chunk=$(ls -S changed/openmrs@visit@*.zst | head -1)
    docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/changed:/dump" --entrypoint sh "$MYSQL_CLIENT_IMAGE" \
        -c 'zstd -dcq "$1" | sed "s/\tb\$/\tx/" > /tmp/rows && zstd -qf /tmp/rows -o "$1"' \
        _ "/dump/$(basename "$chunk")"

    restore_mysqlsh changed create_instance_84
    assert_failure
    assert_output --partial "load-mysqlsh-dump: error: the loaded rows don't match the dump's checksums"
    grep -q 'Checksum verification failed' "$PIHX_HOME/$NAME/initialize-load-mysqlsh-dump.log"
    # The source is named under the same prefix as the instance: gone first, so it isn't counted.
    docker rm -f "$src" >/dev/null
    docker volume rm "$src-data" >/dev/null
    assert_no_leftovers "$NAME"
}

# The [rows] of fingerprint file <file> for database <db>.
database_rows() { # <file> <db>
    fingerprint_section "$1" rows | grep "^$2\."
}

# Every schema in the dump is loaded, as the .sql entry restores openmrs and
# OPENMRS_DB_BACKUP_EXTRA_DATABASES.
@test "extra databases in the dump are restored too" {
    local src
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE DATABASE bahmni_reports;
        CREATE TABLE bahmni_reports.report (id INT PRIMARY KEY, name VARCHAR(20));
        INSERT INTO bahmni_reports.report VALUES (1, 'a'), (2, 'b'), (3, 'c');"
    fingerprint_source "$src" before.txt
    mysqlsh_dump "$src" dump openmrs bahmni_reports

    restore_mysqlsh dump create_instance_84
    assert_success
    fingerprint_instance after.txt
    run database_rows before.txt bahmni_reports
    assert_output "$(database_rows after.txt bahmni_reports)"
    assert_output --partial 'bahmni_reports.report 3'
    run database_rows before.txt openmrs
    assert_output "$(database_rows after.txt openmrs)"
}

# Containers under the overlay's names stand in for the restore's (a real load would have to last
# long enough to be watched, which a test can't count on): the extract's, then the server's, with
# some data in its /var/lib/mysql, and the loader's, with the dump's @.done.json in its staging.
@test "restore-progress names the MySQL Shell load while it runs" {
    NAME="$(instance)"
    create_instance "$NAME" --services=openmrs-db
    mkdir -p staging/dump
    printf '{\n    "end": "2026-12-13 10:00:00",\n    "dataBytes": 1610612736,\n    "tableDataBytes": {}\n}\n' \
        > staging/dump/@.done.json

    docker run -d --name "$NAME-extract-mysqlsh-dump" -v "$PWD/staging:/staging:ro" "$ALPINE_IMAGE" \
        sleep 600 >/dev/null
    run timeout 10 "$BIN/openmrs-docker" "$NAME" openmrs-db restore-progress 2
    assert_line --regexp 'extracting the MySQL Shell dump: [0-9]+M so far$'
    docker rm -f "$NAME-extract-mysqlsh-dump" >/dev/null

    docker run -d --name "$NAME-openmrs-db" "$ALPINE_IMAGE" \
        sh -c 'mkdir -p /var/lib/mysql && head -c 52428800 /dev/zero > /var/lib/mysql/ibdata1 && exec sleep 600' >/dev/null
    docker run -d --name "$NAME-load-mysqlsh-dump" -v "$PWD/staging:/staging:ro" "$ALPINE_IMAGE" \
        sleep 600 >/dev/null
    run timeout 10 "$BIN/openmrs-docker" "$NAME" openmrs-db restore-progress 2
    assert_line --regexp 'MySQL Shell load: db-data [0-9]+M of about 1\.5G of data$'
}

# --- an encrypted dump (openmrs-db.mysqlsh.tar.gpg, what the nightly backup writes) ----------------

# Encrypts <path> (a file, or a directory, tarred) to <out file> with utils/encrypt.sh; its output is shown
# only if that fails.
encrypt_to() { # <out file> <password> <path>
    local log
    if ! log=$(ARCHIVE_PASSWORD=$2 "$UTILS/encrypt.sh" "$3" --to="$1" 2>&1) || [ ! -s "$1" ]; then
        printf 'encrypting %s failed:\n%s\n' "$3" "$log" >&2
        return 1
    fi
}

# Dumps <schemas> (default openmrs) of <source container> as mysqlsh_dump does, into a directory named
# openmrs-db.mysqlsh, and writes it to <out file> as the nightly backup does: a tar of that one
# directory, encrypted with gpg (utils/encrypt.sh, which uses the same encrypt.sh as the backup).
encrypted_mysqlsh_dump() { # <source container> <out file> <password> [schemas...]
    local src=$1 out=$2 password=$3; shift 3
    mysqlsh_dump "$src" openmrs-db.mysqlsh "$@"
    encrypt_to "$out" "$password" openmrs-db.mysqlsh
}

@test "an encrypted dump of an 8.4 server, extra database included, restores into 8.4, its password on no command line" {
    local src pw=s3cret-mysqlsh-restore-pw
    src="$(res src84)"
    start_source_db "$src" mysql:8.4
    mysql_exec "$src" openmrs "
        CREATE DATABASE bahmni_reports;
        CREATE TABLE bahmni_reports.report (id INT PRIMARY KEY, name VARCHAR(20));
        INSERT INTO bahmni_reports.report VALUES (1, 'a'), (2, 'b'), (3, 'c');"
    fingerprint_source "$src" before.txt
    encrypted_mysqlsh_dump "$src" openmrs-db.mysqlsh.tar.gpg "$pw" openmrs bahmni_reports

    NAME="$(instance)"
    create_instance_84 "$NAME" --services=openmrs-db
    record_docker_argv
    ARCHIVE_PASSWORD=$pw assert_not_in_ps_while "$pw" "$BIN/openmrs-docker" "$NAME" initialize \
        --from "$(from_folder openmrs-db.mysqlsh.tar.gpg openmrs-db.mysqlsh.tar.gpg)"
    assert_not_in_docker_argv "$pw"
    fingerprint_instance after.txt
    run database_rows before.txt openmrs
    assert_output "$(database_rows after.txt openmrs)"
    assert_output --partial 'openmrs.marker 1'
    run database_rows before.txt bahmni_reports
    assert_output "$(database_rows after.txt bahmni_reports)"
    assert_output --partial 'bahmni_reports.report 3'
    run instance_volumes
    refute_output --partial mysqlsh-staging
}

# The cross-version case: a 5.6 source's dump, encrypted, into 8.4 (the fixture of the unencrypted
# 5.6 test above, smaller), made with checksums as the nightly backup is: they match after the load.
@test "an encrypted dump of a 5.6 server restores into 8.4 with the same rows and objects" {
    local src
    src="$(res src56)"
    start_source_db "$src"
    docker exec "$src" mysql -h127.0.0.1 -uroot -popenmrs openmrs -e "
        DROP DATABASE malawi;
        CREATE TABLE openmrs.visit (id INT PRIMARY KEY, note VARCHAR(10)) ENGINE=InnoDB;
        INSERT INTO openmrs.visit VALUES (1, 'a'), (2, NULL);
        CREATE DEFINER='legacy'@'%' FUNCTION openmrs.answer() RETURNS INT DETERMINISTIC RETURN 42;
        CREATE DEFINER='legacy'@'%' SQL SECURITY DEFINER VIEW openmrs.visit_ids AS SELECT id FROM openmrs.visit;" 2>/dev/null
    fingerprint_source "$src" before.txt
    DUMP_CHECKSUM=1 encrypted_mysqlsh_dump "$src" openmrs-db.mysqlsh.tar.gpg s3cret-56-pw

    ARCHIVE_PASSWORD=s3cret-56-pw restore_mysqlsh openmrs-db.mysqlsh.tar.gpg create_instance_84
    assert_success
    assert_output --partial "load-mysqlsh-dump: The loaded rows match the dump's checksums"
    fingerprint_instance after.txt
    run fingerprint_section before.txt rows
    assert_output "$(fingerprint_section after.txt rows)"
    assert_output --partial 'openmrs.visit 2'
    run fingerprint_section before.txt objects
    assert_output "$(fingerprint_section after.txt objects)"
    assert_output --partial 'openmrs function answer'
    assert_output --partial 'openmrs view visit_ids'
}

@test "a wrong ARCHIVE_PASSWORD is refused before any volume is created, naming ARCHIVE_PASSWORD" {
    encrypted_mysqlsh_dump "$SRC_DB" openmrs-db.mysqlsh.tar.gpg right-pw
    ARCHIVE_PASSWORD=wrong-pw restore_mysqlsh openmrs-db.mysqlsh.tar.gpg create_instance_84
    assert_failure
    assert_output --partial "error: couldn't decrypt openmrs-db.mysqlsh.tar.gpg (is ARCHIVE_PASSWORD right?)"
    refute_output --partial wrong-pw
    run instance_volumes
    assert_output ''
    assert_no_leftovers "$NAME"
}

@test "an encrypted dump without ARCHIVE_PASSWORD is refused before any container or volume" {
    encrypted_mysqlsh_dump "$SRC_DB" openmrs-db.mysqlsh.tar.gpg some-pw
    unset ARCHIVE_PASSWORD
    restore_mysqlsh openmrs-db.mysqlsh.tar.gpg create_instance_84
    assert_failure
    assert_output --partial 'error: ARCHIVE_PASSWORD must be set to restore openmrs-db.mysqlsh.tar.gpg'
    run instance_volumes
    assert_output ''
    assert_no_leftovers "$NAME"
}

@test "an encrypted tar that holds no MySQL Shell dump is refused before creating anything" {
    mkdir notadump && echo x > notadump/f
    encrypt_to notadump.tar.gpg some-pw notadump
    ARCHIVE_PASSWORD=some-pw restore_mysqlsh notadump.tar.gpg create_instance_84
    assert_failure
    assert_output --partial "isn't a MySQL Shell dump"
    run instance_volumes
    assert_output ''
    assert_no_leftovers "$NAME"
}
