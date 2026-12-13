#!/usr/bin/env bats
# pihx initialize --replace, black-box through bin/pihx on real Docker: an instance filled by a
# first initialize has the volumes of the services in a new source replaced, the old ones archived
# (or not, with --no-archive), behind two typed answers. OpenMRS is the stub image (it sleeps);
# openmrs-db is real, on 5.6 or, with its 8.4 settings, 8.4.

load ../helpers

setup_file() {
    build_stub_openmrs_image
}

setup() {
    cd "$BATS_TEST_TMPDIR"
    NAME="$(instance)"
    DIR="$PIHX_HOME/$NAME"
    export OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest OPENMRS_HTTP_PORT=0 \
        BACKUP_ARCHIVE_PASSWORD=Backup-pw-1 \
        BIOMETRICS_IMAGE_NAME=alpine BIOMETRICS_IMAGE_TAG=3.21 BIOMETRICS_LICENSE_BASE64=eA==
}
teardown() {
    [ -z "${SEED:-}" ] || docker rmi -f "$SEED" >/dev/null 2>&1 || true
    [ ! -d "$PIHX_HOME" ] || chmod u+w "$PIHX_HOME"
    remove_test_instance "$NAME"
    local archive
    for archive in "$PIHX_HOME/$NAME".replaced-*; do
        [ -e "$archive" ] || continue
        reclaim "$archive"
        rm -rf "$archive"
    done
    common_teardown
}

# A dump whose marker table holds <id>.
write_dump() { # <path> <id>
    printf 'CREATE TABLE marker (id INT);\nINSERT INTO marker VALUES (%s);\n' "$2" > "$1"
}

# Makes the instance with <services> on MySQL 5.6 and fills it from a dump (marker 1) and, with
# openmrs, a data directory holding marker.txt.
create_filled() { # <service,...>
    "$BIN/pihx" "$NAME" create --services="$1" >/dev/null
    mkdir -p first
    write_dump first/openmrs-db.sql 1
    case ,$1, in
        *,openmrs,*) mkdir first/openmrs && echo kept > first/openmrs/marker.txt ;;
    esac
    # The output is shown only when a step fails.
    timeout 300 "$BIN/pihx" "$NAME" initialize --from first > setup.log 2>&1 || { cat setup.log; return 1; }
}

# Starts the instance. The stub OpenMRS gets an init, as OpenMRS itself stops on a TERM: the stub's
# sleep, its PID 1, ignores it, so --replace's graceful stop would wait out its 300 s.
start_instance() {
    printf 'services:\n  openmrs:\n    init: true\n' > "$DIR/openmrs.override.yaml"
    "$BIN/pihx" "$NAME" start > setup.log 2>&1 || { cat setup.log; return 1; }
}

# Keeps a copy of openmrs-db.env (openmrs-db.env.5.6, in the test's directory), then gives it the
# 8.4 tag and options, as an operator does before the move.
switch_to_84() {
    cp -p "$(env_file_of "$NAME" openmrs-db)" "$BATS_TEST_TMPDIR/openmrs-db.env.5.6"
    mysql_84_options >> "$(env_file_of "$NAME" openmrs-db)"
    set_env_value "$NAME" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
}

put_back_56() {
    cp -p "$BATS_TEST_TMPDIR/openmrs-db.env.5.6" "$(env_file_of "$NAME" openmrs-db)"
}

# A source directory <dir> holding only openmrs-db.sql, marker <id>.
dump_source() { # <dir> <id>
    mkdir -p "$1"
    write_dump "$1/openmrs-db.sql" "$2"
}

# The server version (its first two parts) and the marker of the database in db-data, read by a
# throwaway <image> server (a 5.6 server can't open an 8.4 data directory, nor 8.4 a 5.6 one).
version_and_marker() { # <image>
    MYSQL_IMAGE=$1 db_query_in_volume "${NAME}_db-data" \
        'SELECT SUBSTRING_INDEX(@@version, ".", 2), id FROM marker' | tr '\t' ' '
}

volumes() { docker volume ls -q --filter "name=^${NAME}_" | sort; }
running() { docker ps --format '{{.Names}}' --filter "label=com.docker.compose.project=$NAME" | sort; }
archives() { ls -d "$PIHX_HOME/$NAME".replaced-* 2>/dev/null || true; }
volume_tree() { tree_of_volume "${NAME}_$1"; }
ENV_WARNING_TEXT="Put back the ones the current volumes were made with before you start it."

@test "a dump-only replace moves a 5.6 database to 8.4 and leaves openmrs-data and backups alone" {
    create_filled openmrs-db,openmrs,backups
    docker volume create --label "pihx.instance=$NAME" "${NAME}_backups" >/dev/null
    docker run --rm -v "${NAME}_backups:/v" alpine:3.21 sh -c 'mkdir /v/run1 && echo b > /v/run1/f'
    local backups_before
    backups_before=$(volume_tree backups)
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 1'
    switch_to_84
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    assert_success
    assert_output --partial "  replace  ${NAME}_db-data"
    assert_output --partial "  kept     ${NAME}_backups"
    assert_output --partial "  kept     ${NAME}_openmrs-data"
    assert_output --partial "Initialized $NAME, replacing ${NAME}_db-data; the replaced volumes are archived in"
    run version_and_marker mysql:8.4
    assert_output '8.4 2'
    run volume_tree openmrs-data
    assert_line ./marker.txt
    assert_equal "$(volume_tree backups)" "$backups_before"
    # The archive: db-data only of the volumes, with RESTORE.txt and the instance's env files.
    local archive
    archive=$(archives)
    assert [ -n "$archive" ]
    run ls "$archive"
    assert_output "$(printf '%s\n' "${NAME}_db-data.tar.gz" RESTORE.txt backups.env instance.env \
        openmrs-db.env openmrs.env | LC_ALL=C sort)"
    assert [ ! -e "$DIR/.initialize-incomplete" ]
}

@test "a wrong name changes nothing" {
    create_filled openmrs-db,openmrs
    start_instance
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME-b" --from from
    assert_failure
    assert_output --partial "initialize --replace stopped: nothing was changed."
    assert_output --partial "$ENV_WARNING_TEXT"
    refute_output --partial "pihx $NAME start"
    assert_equal "$(running)" "$(printf '%s\n' "$NAME-openmrs" "$NAME-openmrs-db")"
    assert_equal "$(archives)" ""
    assert_equal "$(mysql_exec "$NAME-openmrs-db" openmrs 'SELECT id FROM openmrs.marker')" 1
}

@test "not typing replace keeps the volumes and the archive" {
    create_filled openmrs-db,openmrs
    start_instance
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nno' --from from
    assert_failure
    assert_output --partial "initialize --replace stopped: nothing was deleted. $NAME is stopped, and the archive is kept in"
    assert_output --partial "$ENV_WARNING_TEXT"
    refute_output --partial "pihx $NAME start"
    assert_equal "$(running)" ""
    assert [ -f "$(archives)/${NAME}_db-data.tar.gz" ]
    assert [ -f "$(archives)/RESTORE.txt" ]
    assert [ ! -e "$DIR/.initialize-incomplete" ]
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 1'
}

@test "a volume used by another container is refused before the prompts" {
    create_filled openmrs-db,openmrs
    docker create --name "$(res user)" -v "${NAME}_db-data:/v" alpine:3.21 true >/dev/null
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    assert_failure
    assert_output --partial "containers outside $NAME use its volumes (${NAME}_db-data by $(res user))"
    refute_output --partial "Type the instance's name"
    assert_equal "$(archives)" ""
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 1'
}

@test "a failed restore keeps the archive and the marker, and start refuses" {
    create_filled openmrs-db,openmrs
    # A data archive with the wrong password: the restore fails after the removal.
    dump_source from 2
    make_data_fixture data
    ARCHIVE_PASSWORD=pw "$UTILS/backup-openmrs-data-directory.sh" --volume="$BATS_TEST_TMPDIR/data" \
        --output="$BATS_TEST_TMPDIR/from/openmrs.7z" 2>/dev/null
    ARCHIVE_PASSWORD=wrong run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    assert_failure
    # extract.sh names the likely cause; 7-Zip's output goes to the failed container's log, which
    # the error names.
    assert_output --partial '(is ARCHIVE_PASSWORD right?)'
    assert_output --partial 'its log is in'
    grep -q 'Wrong password' "$(instance_dir "$NAME")"/initialize-*.log
    assert_output --partial "--replace removed ${NAME}_db-data, ${NAME}_openmrs-data, and they aren't restored."
    assert_output --partial "$ENV_WARNING_TEXT"
    local archive
    archive=$(archives)
    assert_output --partial "The replaced volumes are in $archive/"
    assert [ -f "$archive/${NAME}_db-data.tar.gz" ]
    assert [ -f "$archive/${NAME}_openmrs-data.tar.gz" ]
    assert [ -f "$DIR/.initialize-incomplete" ]
    # The volumes the failed restore made are removed again.
    assert_equal "$(volumes)" ""
    run "$BIN/pihx" "$NAME" start
    assert_failure
    assert_output --partial "$NAME's last initialize didn't finish"
    assert_output --partial "$archive/"
    assert_output --partial "/from --replace'"
    assert_equal "$(volumes)" ""
    assert_equal "$(running)" ""
    # A source with only the dump would make openmrs-data empty and clear the marker: refused,
    # with or without --replace, before anything is created.
    dump_source dump-only 3
    run_replace "$BIN/pihx" "$NAME" "" --from dump-only --no-archive
    assert_failure
    assert_output --partial "this source doesn't restore ${NAME}_openmrs-data"
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from dump-only
    assert_failure
    assert_output --partial "this source doesn't restore ${NAME}_openmrs-data"
    assert [ -f "$DIR/.initialize-incomplete" ]
    assert_equal "$(volumes)" ""
}

@test "a dump MySQL rejects fails the replace after the removal: the marker stays, and start refuses" {
    create_filled openmrs-db,openmrs
    mkdir from
    echo 'THIS IS NOT SQL;' > from/openmrs-db.sql
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    assert_failure
    refute_output --partial "Initialized $NAME"
    assert_output --partial "--replace removed ${NAME}_db-data, and they aren't restored."
    assert_output --partial "$ENV_WARNING_TEXT"
    local archive
    archive=$(archives)
    assert [ -f "$archive/${NAME}_db-data.tar.gz" ]
    assert [ -f "$DIR/.initialize-incomplete" ]
    # The db-data the failed import made is removed again; openmrs-data is kept.
    assert_equal "$(volumes)" "${NAME}_openmrs-data"
    run "$BIN/pihx" "$NAME" start
    assert_failure
    assert_output --partial "$NAME's last initialize didn't finish"
    assert_equal "$(volumes)" "${NAME}_openmrs-data"
    assert_equal "$(running)" ""
}

@test "RESTORE.txt brings back the 5.6 data" {
    create_filled openmrs-db,openmrs
    switch_to_84
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    assert_success
    local archive
    archive=$(archives)
    # Its commands as written: steps 1-3 (stop, remove, put back), then step 4 (the env file put
    # back) by hand, then step 6 (start). Step 5's marker isn't there after a success.
    sed -n '/^1\. /,$p' "$archive/RESTORE.txt" | awk '/^  [^ ]/ || cont { print; cont = /\\$/ }' > commands.sh
    assert_equal "$(tail -1 commands.sh)" "  pihx $NAME start"
    head -n -1 commands.sh > put-back.sh
    tail -1 commands.sh > start.sh
    run env PATH="$BIN:$PATH" bash -e put-back.sh
    assert_success
    put_back_56
    run env PATH="$BIN:$PATH" bash -e start.sh
    assert_success
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    assert_equal "$(mysql_exec "$NAME-openmrs-db" openmrs 'SELECT SUBSTRING_INDEX(@@version, ".", 2), id FROM openmrs.marker' | tr '\t' ' ')" '5.6 1'
}

@test "a non-empty --archive-to is refused" {
    create_filled openmrs-db,openmrs
    start_instance
    mkdir out && touch out/x
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from --archive-to=out
    assert_failure
    assert_output --partial "$BATS_TEST_TMPDIR/out isn't empty"
    assert_output --partial "$ENV_WARNING_TEXT"
    assert_equal "$(ls out)" x
    assert_equal "$(running)" "$(printf '%s\n' "$NAME-openmrs" "$NAME-openmrs-db")"
    assert_equal "$(mysql_exec "$NAME-openmrs-db" openmrs 'SELECT id FROM openmrs.marker')" 1
}

@test "a default archive under a read-only PIHX_HOME is refused with the hint" {
    # Its own PIHX_HOME: the run's is shared by the tests running alongside this one. Not
    # writable, as on a Puppet-managed host; the instance's own directory still is.
    export PIHX_HOME="$BATS_TEST_TMPDIR/home"
    DIR="$PIHX_HOME/$NAME"
    mkdir "$PIHX_HOME"
    create_filled openmrs-db,openmrs
    dump_source from 2
    chmod 555 "$PIHX_HOME"
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from
    chmod 755 "$PIHX_HOME"
    assert_failure
    assert_output --partial "can't write the archive to $PIHX_HOME/$NAME.replaced-"
    assert_output --partial "($PIHX_HOME isn't writable, as on a Puppet-managed host: give --archive-to=<dir>, or --no-archive"
    assert_output --partial "$ENV_WARNING_TEXT"
    assert_equal "$(archives)" ""
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 1'
}

@test "--no-archive asks twice and keeps nothing" {
    create_filled openmrs-db,openmrs
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from --no-archive
    assert_success
    assert_output --partial "No archive (--no-archive): nothing of the removed volumes is kept"
    assert_output --partial "Type the instance's name ($NAME) to go on (next: it stops the instance; no archive is made): "
    assert_output --partial "Type replace to remove ${NAME}_db-data"
    assert_output --partial "the replaced volumes weren't archived"
    # In its place, before the restore creates the volume again, even with the output in a pipe.
    removed=$(grep -n "^Removed volume ${NAME}_db-data$" <<< "$output" | cut -d: -f1)
    created=$(grep -n "^Created volume ${NAME}_db-data$" <<< "$output" | cut -d: -f1)
    assert [ -n "$removed" ]
    assert [ -n "$created" ]
    assert [ "$removed" -lt "$created" ]
    assert_equal "$(archives)" ""
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 2'
}

@test "--from-image --replace" {
    # A seed as build-seeded-image.yml makes it: openmrs-db.sql.gz (marker 7) and openmrs.tar.gz.
    SEED="$(res seed)"
    mkdir -p seed data/complex_obs
    echo seed > data/complex_obs/seed-only.txt
    write_dump seed/openmrs-db.sql 7 && gzip seed/openmrs-db.sql
    "$UTILS/backup-openmrs-data-directory.sh" --volume="$BATS_TEST_TMPDIR/data" \
        --output="$BATS_TEST_TMPDIR/seed/openmrs.tar.gz" 2>/dev/null
    docker build -q -t "$SEED" -f "$REPO_ROOT/openmrs/seed/Dockerfile" seed >/dev/null
    create_filled openmrs-db,openmrs
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from-image "$SEED"
    assert_success
    assert_output --partial "The source is the seed image $SEED"
    assert_output --partial "Initialized $NAME, replacing ${NAME}_db-data, ${NAME}_openmrs-data;"
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 7'
    run volume_tree openmrs-data
    refute_line ./marker.txt
    assert_line ./complex_obs/seed-only.txt
    run ls "$(archives)"
    assert_line "${NAME}_db-data.tar.gz"
    assert_line "${NAME}_openmrs-data.tar.gz"
    # The copy of the seed's directory is gone.
    assert_equal "$(find "$PIHX_HOME" "$DIR" -maxdepth 1 -name "*seed-*")" ""
}

@test "another restore service's volumes are untouched" {
    create_filled openmrs-db,openmrs,biometrics
    docker run --rm -v "${NAME}_biometrics-data:/v" alpine:3.21 sh -c 'echo b > /v/biometrics.db'
    docker volume create --label "pihx.instance=$NAME" "${NAME}_biometrics-licensing" >/dev/null
    docker run --rm -v "${NAME}_biometrics-licensing:/v" alpine:3.21 sh -c 'echo l > /v/identity'
    dump_source from 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from --no-archive
    assert_success
    assert_output --partial "  kept     ${NAME}_biometrics-data"
    assert_output --partial "  kept     ${NAME}_biometrics-licensing"
    refute_output --partial "Removed volume ${NAME}_biometrics"
    run volume_tree biometrics-data
    assert_output ./biometrics.db
    run volume_tree biometrics-licensing
    assert_output ./identity
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 2'
}

@test "the no-go path: 8.4 back to 5.6 with --replace --no-archive" {
    create_filled openmrs-db,openmrs
    switch_to_84
    dump_source from84 2
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from from84 --no-archive
    assert_success
    run version_and_marker mysql:8.4
    assert_output '8.4 2'
    # Back: the 5.6 env file, then the pre-move dump.
    put_back_56
    run_replace "$BIN/pihx" "$NAME" "$NAME"$'\nreplace' --from first --no-archive
    assert_success
    run version_and_marker "$MYSQL_IMAGE"
    assert_output '5.6 1'
    assert_equal "$(archives)" ""
}
