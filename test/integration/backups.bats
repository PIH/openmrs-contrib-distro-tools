#!/usr/bin/env bats
# The backups service on an instance, black-box through bin/pihx: backup, list-backups, copy-backup,
# a run restoring into a new instance with initialize --from, and destroy keeping the backups volume.
# OpenMRS is the stub image (it sleeps); openmrs-db is real.

load ../helpers

setup_file() {
    build_stub_openmrs_image
}

setup() {
    cd "$BATS_TEST_TMPDIR"
    NAME="$(instance)"
    RESTORED="$(instance restored)"
    export OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest OPENMRS_HTTP_PORT=0 \
        BACKUP_ARCHIVE_PASSWORD=Backup-pw-1
}
teardown() {
    remove_test_instance "$NAME"
    remove_test_instance "$RESTORED"
    common_teardown
}

# The instance <name> with openmrs-db, openmrs and backups, filled from a tiny dump and the data
# fixture (with an extra directory to leave out), and started.
start_backed_up_instance() { # <name>
    mkdir -p run
    write_tiny_dump run/openmrs-db.sql
    make_data_fixture run/openmrs
    mkdir -p run/openmrs/skip && echo s > run/openmrs/skip/s.txt
    "$BIN/pihx" "$1" create --services=openmrs-db,openmrs,backups >/dev/null
    set_env_value "$1" openmrs OPENMRS_DATA_BACKUP_EXCLUDES 'skip missing'
    # The output is shown only when a step fails.
    timeout 300 "$BIN/pihx" "$1" initialize --from run > setup.log 2>&1 || { cat setup.log; return 1; }
    "$BIN/pihx" "$1" start > setup.log 2>&1 || { cat setup.log; return 1; }
}

@test "a backup run copied out restores into a new instance" {
    start_backed_up_instance "$NAME"
    # The schedule runs in the container (supercronic), in the instance's TZ.
    run docker logs "$NAME-backups"
    assert_output --partial "backup schedule '30 1 * * *', upload schedule '15 * * * *' (TZ UTC)"

    run "$BIN/pihx" "$NAME" backup
    assert_success
    assert_output --partial 'openmrs-db: done'
    assert_output --partial 'openmrs: done'
    assert_output --regexp "backup ${NAME}_[0-9]{8}T[0-9]{6}Z success"
    refute_output --partial "$BACKUP_ARCHIVE_PASSWORD"

    run "$BIN/pihx" "$NAME" list-backups
    assert_success
    assert_line --regexp "^${NAME}_[0-9]{8}T[0-9]{6}Z +complete +[0-9.]+[KMG] +no$"
    assert_output --partial 'Backup: last success at'
    assert_output --partial 'Upload: never run'
    refute_output --partial 'Not backed up'

    run "$BIN/pihx" "$NAME" upload-backups
    assert_success
    assert_output --partial "Uploads aren't configured for $NAME"

    run "$BIN/pihx" "$NAME" copy-backup latest --to=out
    assert_success
    assert_output --partial "initialize --from $BATS_TEST_TMPDIR/out"
    run ls out
    assert_output $'backup.log\nopenmrs-db.sql.7z\nopenmrs.7z'
    # The caller's, like everything pihx writes on the host.
    run find out -not -user "$(id -u)"
    assert_output ''

    # The run directory restores as it is (its backup.log is ignored).
    "$BIN/pihx" "$RESTORED" create --services=openmrs-db,openmrs >/dev/null
    ARCHIVE_PASSWORD="$BACKUP_ARCHIVE_PASSWORD" run timeout 300 "$BIN/pihx" "$RESTORED" initialize --from out
    assert_success
    run db_marker_in_volume "${RESTORED}_db-data"
    assert_output 1
    run tree_of_volume "${RESTORED}_openmrs-data"
    assert_line ./complex_obs/1.jpg
    assert_line ./.hidden/h
    # The distribution artifacts' contents and the excluded directory are left out.
    refute_line ./modules/a.omod
    refute_line ./skip/s.txt
    assert_line ./modules
}

@test "extra databases go into the openmrs-db dump and restore with it; names that aren't databases to add fail the run" {
    mkdir -p run
    write_tiny_dump run/openmrs-db.sql
    "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs,backups >/dev/null
    # openmrs-db-accounts creates extra_db on start.
    set_env_value "$NAME" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_USER extra
    set_env_value "$NAME" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_PASSWORD Extra-pw-1
    set_env_value "$NAME" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_GRANTS 'ALL ON extra_db.*'
    set_env_value "$NAME" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_DATABASES extra_db
    set_env_value "$NAME" openmrs-db OPENMRS_DB_BACKUP_EXTRA_DATABASES extra_db
    timeout 300 "$BIN/pihx" "$NAME" initialize --from run > setup.log 2>&1 || { cat setup.log; return 1; }
    "$BIN/pihx" "$NAME" start > setup.log 2>&1 || { cat setup.log; return 1; }
    docker exec "$NAME-openmrs-db" mysql -h127.0.0.1 -uroot -popenmrs -e \
        'CREATE TABLE extra_db.marker2 (id INT); INSERT INTO extra_db.marker2 VALUES (2);' 2>/dev/null

    run "$BIN/pihx" "$NAME" backup
    assert_success
    assert_output --partial 'openmrs-db: done'
    run "$BIN/pihx" "$NAME" copy-backup latest --to=out
    assert_success
    "$BIN/pihx" "$RESTORED" create --services=openmrs-db,openmrs >/dev/null
    ARCHIVE_PASSWORD="$BACKUP_ARCHIVE_PASSWORD" run timeout 300 "$BIN/pihx" "$RESTORED" initialize --from out
    assert_success
    run db_marker_in_volume "${RESTORED}_db-data"
    assert_output 1
    run db_root_query_in_volume "${RESTORED}_db-data" 'SELECT id FROM extra_db.marker2'
    assert_output 2

    # A database that doesn't exist fails the run, naming it. The backups container reads its env at
    # creation: start recreates it with the new value (update would pull, and the stub image is local).
    set_env_value "$NAME" openmrs-db OPENMRS_DB_BACKUP_EXTRA_DATABASES 'extra_db missing_db'
    "$BIN/pihx" "$NAME" start > setup.log 2>&1 || { cat setup.log; return 1; }
    run "$BIN/pihx" "$NAME" backup
    assert_failure
    assert_output --partial missing_db
    for bad in openmrs mysql 'a;b'; do
        set_env_value "$NAME" openmrs-db OPENMRS_DB_BACKUP_EXTRA_DATABASES "$bad"
        "$BIN/pihx" "$NAME" start > setup.log 2>&1 || { cat setup.log; return 1; }
        run "$BIN/pihx" "$NAME" backup
        assert_failure
        assert_output --partial "isn't a database to add"
    done
}

# Prints, one per line, the files and directories of the backups volume of instance <name>, relative
# to its root (every run, and anything left beside them).
backups_volume_tree() { # <name>
    docker run --rm -v "${1}_backups:/b:ro" alpine:3.21 sh -c 'cd /b && find . -mindepth 1 | sort'
}

# The instance <name> with openmrs-db (the image tag <tag>, with extra_db as an extra database),
# openmrs and backups, filled from a tiny dump, started, and set to back up as a MySQL Shell dump.
start_mysqlsh_backup_instance() { # <name> <openmrs-db tag>
    mkdir -p run
    write_tiny_dump run/openmrs-db.sql
    "$BIN/pihx" "$1" create --services=openmrs-db,openmrs,backups >/dev/null
    set_env_value "$1" openmrs-db OPENMRS_DB_IMAGE_TAG "$2"
    set_env_value "$1" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_USER extra
    set_env_value "$1" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_PASSWORD Extra-pw-1
    set_env_value "$1" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_GRANTS 'ALL ON extra_db.*'
    set_env_value "$1" openmrs-db OPENMRS_DB_ACCOUNT_EXTRA_DATABASES extra_db
    set_env_value "$1" openmrs-db OPENMRS_DB_BACKUP_EXTRA_DATABASES extra_db
    set_env_value "$1" openmrs-db OPENMRS_DB_BACKUP_FORMAT mysqlsh
    timeout 300 "$BIN/pihx" "$1" initialize --from run > setup.log 2>&1 || { cat setup.log; return 1; }
    "$BIN/pihx" "$1" start > setup.log 2>&1 || { cat setup.log; return 1; }
}

# Checks the newest run of instance <name>: complete, openmrs-db.mysqlsh.tar.gpg and the three timing
# lines in its backup.log, and no staging directory anywhere in the volume.
assert_mysqlsh_run() { # <name>
    run backups_volume_tree "$1"
    assert_success
    assert_line --regexp "^\./${1}_[0-9]{8}T[0-9]{6}Z/openmrs-db\.mysqlsh\.tar\.gpg$"
    refute_output --partial staging
    refute_output --partial '.partial'
    refute_output --partial '.failed'
    run docker run --rm -v "${1}_backups:/b:ro" alpine:3.21 sh -c 'cat /b/'"${1}"'_*/backup.log'
    assert_success
    assert_line --regexp '^openmrs-db: dumped openmrs extra_db in [0-9]+ s \('
    assert_line --regexp '^openmrs-db: encrypted in [0-9]+ s'
    assert_line --regexp '^openmrs-db: checked in [0-9]+ s'
}

@test "OPENMRS_DB_BACKUP_FORMAT=mysqlsh on an 8.4 instance backs up to openmrs-db.mysqlsh.tar.gpg, its password on no command line" {
    export BACKUP_ARCHIVE_PASSWORD=s3cret-mysqlsh-pw
    start_mysqlsh_backup_instance "$NAME" 8.4
    # The passphrase must not show in any process's command line while the backup runs (the dump, tar,
    # gpg and the check all run in the backups container, which the host's ps lists).
    assert_not_in_ps_while "$BACKUP_ARCHIVE_PASSWORD" "$BIN/pihx" "$NAME" backup
    assert_mysqlsh_run "$NAME"
}

# The rows of the openmrs and extra_db databases in fingerprint <file>.
rows_of() { # <file>
    fingerprint_section "$1" rows | grep -E '^(openmrs|extra_db)\.'
}

# The whole path once: the backups service writes the run (a dump with checksum: true, encrypted), and
# initialize --from that run restores it. The run holds openmrs.7z too (the instance has openmrs), so the
# new instance has openmrs as well: a mixed run restores. The restore's own cases are in
# mysqlsh-restore.bats.
@test "a MySQL Shell backup run copied out restores into a new 8.4 instance with the same rows, extra database included" {
    export BACKUP_ARCHIVE_PASSWORD=s3cret-mysqlsh-e2e-pw
    start_mysqlsh_backup_instance "$NAME" 8.4
    docker exec "$NAME-openmrs-db" mysql -h127.0.0.1 -uroot -popenmrs -e \
        'CREATE TABLE extra_db.marker2 (id INT PRIMARY KEY); INSERT INTO extra_db.marker2 VALUES (2), (3);' 2>/dev/null
    docker run --rm -v "${NAME}_openmrs-data:/d" alpine:3.21 \
        sh -c 'mkdir -p /d/complex_obs && echo img > /d/complex_obs/1.jpg'
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$NAME-openmrs-db" --output=before.txt
    run "$BIN/pihx" "$NAME" backup
    assert_success
    run "$BIN/pihx" "$NAME" copy-backup latest --to=out
    assert_success
    run ls out
    assert_output $'backup.log\nopenmrs-db.mysqlsh.tar.gpg\nopenmrs.7z'

    "$BIN/pihx" "$RESTORED" create --services=openmrs-db,openmrs >/dev/null
    set_env_value "$RESTORED" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    mysql_84_options >> "$(env_file_of "$RESTORED" openmrs-db)"
    ARCHIVE_PASSWORD="$BACKUP_ARCHIVE_PASSWORD" run timeout 300 "$BIN/pihx" "$RESTORED" initialize --from out
    assert_success
    assert_output --partial "load-mysqlsh-dump: The loaded rows match the dump's checksums"
    "$BIN/pihx" "$RESTORED" start > setup.log 2>&1 || { cat setup.log; return 1; }
    wait_for_mysql "$RESTORED-openmrs-db" root openmrs
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$RESTORED-openmrs-db" --output=after.txt
    assert_equal "$(rows_of after.txt)" "$(rows_of before.txt)"
    rows_of after.txt | grep -qx 'extra_db.marker2 2'
    run tree_of_volume "${RESTORED}_openmrs-data"
    assert_line ./complex_obs/1.jpg
}

@test "OPENMRS_DB_BACKUP_FORMAT=mysqlsh on a 5.6 instance backs up too (MySQL Shell takes FLUSH TABLES WITH READ LOCK there)" {
    start_mysqlsh_backup_instance "$NAME" 5.6
    run "$BIN/pihx" "$NAME" backup
    assert_success
    assert_output --partial 'openmrs-db: done'
    refute_output --partial "$BACKUP_ARCHIVE_PASSWORD"
    assert_mysqlsh_run "$NAME"
}

@test "copy-backup refuses a run that isn't complete, and backup needs the service running" {
    start_backed_up_instance "$NAME"
    "$BIN/pihx" "$NAME" stop >/dev/null 2>&1
    run "$BIN/pihx" "$NAME" backup
    assert_failure
    assert_output --partial "backups container isn't running: start $NAME first"
    run "$BIN/pihx" "$NAME" copy-backup latest --to=out
    assert_failure
    assert_output --partial "has no complete backup run yet"
    # The directory the launcher made for it goes again.
    [ ! -e out ]
}

@test "destroy keeps the backups volume, and --include-backups archives and removes it" {
    start_backed_up_instance "$NAME"
    "$BIN/pihx" "$NAME" backup >/dev/null 2>&1
    run_destroy "$BIN/pihx" "$NAME"
    assert_success
    assert_output --partial "It keeps ${NAME}_backups"
    run docker volume ls -q --filter "name=^${NAME}_"
    assert_output "${NAME}_backups"
    local archive
    archive=$(ls -d "$PIHX_HOME/$NAME".destroyed-*)
    [ ! -e "$archive/${NAME}_backups.tar.gz" ]
    reclaim "$archive" && rm -rf "$archive"

    # Created again, the instance's backups volume (and its runs) are there.
    "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs,backups >/dev/null
    run "$BIN/pihx" "$NAME" list-backups
    assert_success
    assert_line --regexp "^${NAME}_[0-9]{8}T[0-9]{6}Z +complete"

    run bash -c 'printf "%s\ndelete\n" "$2" | "$1" "$2" destroy --include-backups' _ "$BIN/pihx" "$NAME"
    assert_success
    run docker volume ls -q --filter "name=^${NAME}_"
    assert_output ''
    archive=$(ls -d "$PIHX_HOME/$NAME".destroyed-*)
    [ -s "$archive/${NAME}_backups.tar.gz" ]
    reclaim "$archive" && rm -rf "$archive"
}
