#!/usr/bin/env bats
# initialize --from a directory with an openmrs-db.percona entry restores a Percona/xtrabackup backup in containers: from a
# .7z like the legacy nightly percona.7z (which backup-percona --output=<.7z> also writes), a
# directory-wrapped .tar.gz, or an unprepared directory. backup-percona --host backs up a MySQL that
# isn't in a container. MySQL 8.4 goes through XtraBackup 8.4, 5.6 through 2.4, and a backup from
# one is refused for an instance of the other before any volume is made.

load ../helpers

setup_file() {
    export SRC_DB="$(file_res src)" SRC_DB_84="$(file_res src84)"
    start_source_db "$SRC_DB"
    start_source_db "$SRC_DB_84" mysql:8.4
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() {
    [ -n "${NAME:-}" ] && remove_test_instance "$NAME"
    common_teardown
}

percona_backup() { # <output> [args...]
    percona_backup_of "$SRC_DB" "$@"
}

percona_backup_of() { # <source container> <output> [args...]
    local src=$1 out=$2; shift 2
    MYSQL_PASSWORD=openmrs "$UTILS/backup-percona.sh" --container="$src" --volume="$src-data" --output="$out" "$@"
}

# Initializes a new instance from the backup <path>, a directory or an archive; create_instance_84
# for an 8.4 instance.
restore_percona() { # <path> [create command]
    local entry=openmrs-db.percona
    case $1 in
        *.tar.gz) entry=$entry.tar.gz ;;
        *.*) entry=$entry.${1##*.} ;;
    esac
    NAME="$(instance)"
    "${2:-create_instance}" "$NAME" --services=openmrs-db
    run_initialize "$NAME" --from "$(from_folder "$entry" "$1")"
}
in_7z() { # <archive> <password> <7z args...>
    local archive=$1 pw=$2; shift 2
    docker run --rm -v "$(cd "$(dirname "$archive")" && pwd):/w" "$P7ZIP_IMAGE" 7z "$@" -p"$pw" "/w/$(basename "$archive")"
}

@test "backup-percona --output=<.7z> writes the legacy layout, and initialize restores it" {
    record_docker_argv
    ARCHIVE_PASSWORD=pw run percona_backup backup.7z
    assert_success
    # its temporary volume is gone (named from the recorded command line: other test files make their own)
    local tmp_volume
    tmp_volume=$(sed -n 's/^volume create \(backup-percona-[^ ]*\)$/\1/p' "$DOCKER_ARGV_LOG")
    [ -n "$tmp_volume" ]
    run docker volume inspect "$tmp_volume"
    assert_failure
    # prepared, with the backup's files at the top level
    run in_7z backup.7z pw l -ba -slt
    assert_line 'Path = xtrabackup_checkpoints'
    refute_line --regexp '^Path = .*/xtrabackup_checkpoints$'
    run in_7z backup.7z wrong t
    assert_failure
    ARCHIVE_PASSWORD=pw restore_percona backup.7z
    assert_success
    assert_output --partial "Set the password of openmrs@%"
    refute_output --partial "Preparing the backup"
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
    run docker volume inspect "${NAME}_percona-staging"
    assert_failure
}

@test "an unprepared backup directory is prepared first" {
    mkdir raw
    docker run --rm --network "container:$SRC_DB" -e MYSQL_PWD=openmrs -v "$SRC_DB-data:/var/lib/mysql:ro" \
        -v "$BATS_TEST_TMPDIR/raw:/backup" "$PERCONA_IMAGE" \
        sh -c 'innobackupex --user=root --password="$MYSQL_PWD" --host=127.0.0.1 --no-timestamp /backup/b' >/dev/null 2>&1
    run docker run --rm -v "$BATS_TEST_TMPDIR/raw:/r:ro" alpine:3.21 grep -c 'backup_type = full-backuped' /r/b/xtrabackup_checkpoints
    assert_output 1
    restore_percona raw/b
    assert_success
    assert_output --partial "Preparing the backup"
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "a .tar.gz holding one <name>-percona directory restores" {
    percona_backup site-percona >/dev/null 2>&1
    tar czf site-percona.tar.gz site-percona
    restore_percona site-percona.tar.gz
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 1
}

@test "an archive that isn't a Percona backup is refused, and nothing is left behind" {
    mkdir -p notpercona && echo x > notpercona/f
    tar czf notpercona.tar.gz notpercona
    restore_percona notpercona.tar.gz
    assert_failure
    assert_output --partial "isn't a Percona/xtrabackup backup"
    remove_test_instance "$NAME"; NAME=
    assert_no_leftovers
}

@test "backup-percona --host backs up a MySQL that isn't in a container" {
    local db port
    db=$(res hostdb)
    mkdir datadir
    docker run -d --name "$db" -p 127.0.0.1::3306 -v "$BATS_TEST_TMPDIR/datadir:/var/lib/mysql" \
        -e MYSQL_ROOT_PASSWORD=openmrs -e MYSQL_DATABASE=openmrs "$MYSQL_IMAGE" >/dev/null
    wait_for_mysql "$db" root openmrs
    mysql_exec "$db" openmrs 'CREATE TABLE openmrs.marker (id INT) ENGINE=InnoDB; INSERT INTO openmrs.marker VALUES (7);'
    port=$(docker port "$db" 3306 | head -1 | cut -d: -f2)
    MYSQL_PASSWORD=openmrs ARCHIVE_PASSWORD=pw run "$UTILS/backup-percona.sh" \
        --host=127.0.0.1 --port="$port" --volume="$BATS_TEST_TMPDIR/datadir" --output=host.7z
    assert_success
    ARCHIVE_PASSWORD=pw restore_percona host.7z
    assert_success
    run db_marker_in_volume "${NAME}_db-data"
    assert_output 7
}

# --- MySQL 8.4 -------------------------------------------------------------------------------------

@test "an 8.4 server's backup-percona .7z restores into a new 8.4 instance, fingerprinting the same" {
    local before="$BATS_TEST_TMPDIR/before.txt" after="$BATS_TEST_TMPDIR/after.txt"
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$SRC_DB_84" --output="$before"
    ARCHIVE_PASSWORD=pw run percona_backup_of "$SRC_DB_84" backup.7z
    assert_success
    # the same layout as 5.6's: prepared, flat
    run in_7z backup.7z pw l -ba -slt
    assert_line 'Path = xtrabackup_checkpoints'
    refute_line --regexp '^Path = .*/xtrabackup_checkpoints$'
    ARCHIVE_PASSWORD=pw restore_percona backup.7z create_instance_84
    assert_success
    refute_output --partial "Preparing the backup"
    "$BIN/openmrs-docker" "$NAME" summary --output="$after" >/dev/null 2>&1
    run fingerprint_section "$before" rows
    assert_output "$(fingerprint_section "$after" rows)"
    assert_output --partial 'openmrs.marker 1'
    run fingerprint_section "$before" objects
    assert_output "$(fingerprint_section "$after" objects)"
    run docker volume inspect "${NAME}_percona-staging"
    assert_failure
}

@test "backup-percona refuses --databases for an 8.4 server, before making its output" {
    run percona_backup_of "$SRC_DB_84" part --databases=openmrs
    assert_failure
    assert_output --partial "--databases isn't for MySQL 8.4"
    assert [ ! -e part ]
}

@test "an unprepared 8.4 backup directory is prepared with XtraBackup 8.4" {
    mkdir raw
    docker run --rm -u 0 --network "container:$SRC_DB_84" -v "$SRC_DB_84-data:/var/lib/mysql:ro" \
        -v "$BATS_TEST_TMPDIR/raw:/backup" "$PERCONA_IMAGE_84" \
        xtrabackup --backup --user=root --password=openmrs --host=127.0.0.1 --target-dir=/backup/b >/dev/null 2>&1
    run docker run --rm -v "$BATS_TEST_TMPDIR/raw:/r:ro" alpine:3.21 grep -c 'backup_type = full-backuped' /r/b/xtrabackup_checkpoints
    assert_output 1
    restore_percona raw/b create_instance_84
    assert_success
    assert_output --partial "Preparing the backup"
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT @@version LIKE "8.4%", id FROM openmrs.marker'
    assert_output $'1\t1'
}

@test "a 5.6 backup is refused for an 8.4 instance before any volume is made" {
    ARCHIVE_PASSWORD=pw percona_backup backup.7z >/dev/null 2>&1
    local since
    since=$(date +%s)
    ARCHIVE_PASSWORD=pw restore_percona backup.7z create_instance_84
    assert_failure
    assert_output --partial 'percona backup is from MySQL 5.6, instance runs 8.4'
    run volumes_created_since "$since" "$NAME"
    assert_output ''
}

@test "an 8.4 backup is refused for a 5.6 instance before any volume is made" {
    percona_backup_of "$SRC_DB_84" site-percona >/dev/null 2>&1
    tar czf site-percona.tar.gz site-percona
    local since
    since=$(date +%s)
    restore_percona site-percona.tar.gz
    assert_failure
    assert_output --partial 'percona backup is from MySQL 8.4, instance runs 5.6'
    run volumes_created_since "$since" "$NAME"
    assert_output ''
}
