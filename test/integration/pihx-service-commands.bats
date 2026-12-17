#!/usr/bin/env bats
# pihx wait, summary and a service's own commands, black-box through bin/pihx, against throwaway
# instances. For wait, openmrs-db is alpine (overridden to be healthy at once) and openmrs the stub
# image, whose healthcheck (a curl shim, overridden to a short interval) decides.

load ../helpers

setup_file() {
    build_stub_openmrs_image
}
teardown_file() {
    common_teardown_file
}

setup() {
    cd "$BATS_TEST_TMPDIR"
    NAME="$(instance)"
    DIR="$PIHX_HOME/$NAME"
    mkdir run
}
teardown() {
    remove_test_instance "$NAME"
    common_teardown
}

# An instance with alpine as the database (healthy at once, its accounts setup a no-op) and the
# stub OpenMRS, whose healthcheck now runs every second and counts failures from the start.
create_light() { # <openmrs entrypoint override, as a YAML list, or empty for the stub's own>
    OPENMRS_DB_IMAGE_NAME=alpine OPENMRS_DB_IMAGE_TAG=3.21 \
        OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest \
        "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    cat > "$DIR/openmrs-db.override.yaml" <<'YAML'
services:
  openmrs-db:
    entrypoint: ["sleep", "3600"]
    healthcheck: {test: ["CMD", "true"], interval: 1s, start_period: 0s}
  openmrs-db-accounts:
    entrypoint: ["true"]
YAML
    cat > "$DIR/openmrs.override.yaml" <<YAML
services:
  openmrs:
    ${1:+entrypoint: $1}
    healthcheck: {interval: 1s, timeout: 1s, retries: 1, start_period: 0s}
YAML
}

@test "wait fails fast when openmrs turns unhealthy" {
    # sleeps without touching /tmp/started, so the shim curl keeps failing
    create_light '["sleep", "3600"]'
    run "$BIN/pihx" "$NAME" start
    assert_success
    SECONDS=0
    PIHX_WAIT_TIMEOUT=120 run "$BIN/pihx" "$NAME" wait
    assert_failure
    assert_output --partial "$NAME-openmrs reported unhealthy"
    assert_output --partial "$NAME-openmrs did not become ready"
    assert [ "$SECONDS" -lt 60 ]
}

@test "wait succeeds once every container with a healthcheck is healthy" {
    create_light
    "$BIN/pihx" "$NAME" start >/dev/null
    PIHX_WAIT_TIMEOUT=120 run "$BIN/pihx" "$NAME" wait
    assert_success
    assert_output --partial "$NAME-openmrs is healthy"
    assert_output --partial "$NAME is ready."
}

@test "wait refuses a stopped instance, arguments and a bad timeout" {
    create_light
    run "$BIN/pihx" "$NAME" wait
    assert_failure
    assert_output --partial "$NAME has no running containers"
    run "$BIN/pihx" "$NAME" wait now
    assert_failure
    assert_output --partial "unknown option 'now' for wait"
    PIHX_WAIT_TIMEOUT=soon run "$BIN/pihx" "$NAME" wait
    assert_failure
    assert_output --partial "PIHX_WAIT_TIMEOUT must be a positive number of seconds, not 'soon'"
}

@test "summary matches fingerprint's output, running or stopped, a data directory section after the database's" {
    OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest \
        "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    run "$BIN/pihx" "$NAME" summary
    assert_failure
    assert_output --partial "${NAME}_db-data doesn't exist -- nothing to summarize"
    assert_output --partial "openmrs-db: summary.sh failed"
    write_tiny_dump run/openmrs-db.sql
    make_data_fixture run/openmrs
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    # stopped, right after initialize: read from the volume with the instance's image and options
    run "$BIN/pihx" "$NAME" summary --output=stopped.txt
    assert_success
    assert_output --partial "Wrote stopped.txt."
    # the file is the caller's, even outside the mounted paths, and no temporary file is left
    assert_equal "$(stat -c %U stopped.txt)" "$(id -un)"
    assert_equal "$(ls | grep -c 'stopped.txt.')" 0
    run cat stopped.txt
    # the instance's OPENMRS_DB_OPT_character_set_server, not the image's default (latin1 on 5.6)
    assert_line 'character_set_server utf8'
    assert_line 'openmrs.marker 1'
    assert_line 'complex_obs/ files=1 bytes=4'
    refute_output --partial 'modules/'
    assert_equal "$(grep '^\[' stopped.txt | paste -sd' ' -)" \
        "[server] [databases] [rows] [objects] [recent] [accounts] [data-dir]"
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1
    wait_for_mysql "$NAME-openmrs-db" root openmrs
    run "$BIN/pihx" "$NAME" summary --output running.txt
    assert_success
    MYSQL_PASSWORD=openmrs "$UTILS/fingerprint.sh" --container="$NAME-openmrs-db" \
        --data-dir="${NAME}_openmrs-data" --exclude-distribution-artifacts --output=fingerprint.txt 2>/dev/null
    run diff fingerprint.txt running.txt
    assert_success
    run diff stopped.txt running.txt
    assert_success
    # what the image supplies is included on request; without --output it prints
    run "$BIN/pihx" "$NAME" summary --include-distribution-artifacts
    assert_success
    assert_line 'modules/ files=1 bytes=5'
    run "$BIN/pihx" "$NAME" summary --bogus
    assert_failure
    assert_output --partial "unknown option '--bogus' for summary"
}

@test "summary --output fails with an error line when the file can't be written, and leaves nothing" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    run "$BIN/pihx" "$NAME" summary --output=/nosuchdir/summary.txt
    assert_failure
    assert_output --partial "error: can't write /nosuchdir/summary.txt"
    # a failing summary leaves no file either
    run "$BIN/pihx" "$NAME" summary --output=out.txt
    assert_failure
    assert_output --partial "nothing to summarize"
    assert_equal "$(ls)" run
    mkdir adir
    run "$BIN/pihx" "$NAME" summary --output=adir
    assert_failure
    assert_output --partial "error: adir is a directory"
    assert_equal "$(ls adir)" ""
}

in_volume() { # <volume> <sh command>
    docker run --rm -v "$1:/data" alpine:3.21 sh -c "$2"
}

@test "a service command runs against the instance: openmrs-db reset-accounts sets the passwords now in the env files" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    # openmrs-data as OpenMRS leaves it after its first start: OpenMRS takes the new connection
    # settings from env on its next start (openmrs-core 2.8.11+), so the file is left alone
    docker volume create "${NAME}_openmrs-data" >/dev/null
    in_volume "${NAME}_openmrs-data" '
        printf "connection.username=openmrs\nconnection.password=openmrs\n" > /data/openmrs-runtime.properties'
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1

    printf '%s\n' "OPENMRS_DB_PASSWORD='n3w\\pw'" "OPENMRS_DB_ROOT_PASSWORD='n3w-root'" >> "$DIR/openmrs-db.env"
    run "$BIN/pihx" "$NAME" openmrs-db reset-accounts
    assert_success
    assert_output --partial "Set the password of root@localhost"
    # no secret is echoed
    refute_output --partial 'n3w'

    wait_for_mysql "$NAME-openmrs-db" root n3w-root
    run mysql_exec "$NAME-openmrs-db" openmrs 'SELECT 1'
    assert_failure
    run docker exec "$NAME-openmrs-db" sh -c 'mysql -h127.0.0.1 -uopenmrs "-pn3w\\pw" -N -e "SELECT id FROM openmrs.marker" 2>/dev/null'
    assert_output 1
    run in_volume "${NAME}_openmrs-data" 'cat /data/openmrs-runtime.properties; ls /data'
    assert_output "$(printf 'connection.username=openmrs\nconnection.password=openmrs\nopenmrs-runtime.properties')"
}

@test "reset-accounts works with no openmrs-data volume, and refuses with no database volume" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    run "$BIN/pihx" "$NAME" openmrs-db reset-accounts
    assert_failure
    assert_output --partial "${NAME}_db-data doesn't exist -- nothing to reset"
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    printf '%s\n' "OPENMRS_DB_PASSWORD='rotated-pw'" >> "$DIR/openmrs-db.env"
    run "$BIN/pihx" "$NAME" openmrs-db reset-accounts
    assert_success
    assert_output --partial "Set the password of openmrs@%"
    refute_output --partial "openmrs-runtime.properties"
    wait_for_mysql "$NAME-openmrs-db" openmrs rotated-pw
}

@test "reset-accounts starts the instance with its setup checked, and a failing setup fails it" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    printf '%s\n' "OPENMRS_DB_ACCOUNT_BAD_USER='reports'" "OPENMRS_DB_ACCOUNT_BAD_PASSWORD=''" \
        "OPENMRS_DB_ACCOUNT_BAD_GRANTS='ALL ON *.*'" >> "$DIR/openmrs-db.env"
    run "$BIN/pihx" "$NAME" openmrs-db reset-accounts
    assert_failure
    assert_output --partial "openmrs-db-accounts failed"
}

@test "openmrs-db sql runs a script on the stopped database with nothing else started, and leaves it stopped" {
    OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest \
        "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    printf '%s\n' "OPENMRS_DB_ROOT_PASSWORD='s3cret-root'" >> "$DIR/openmrs-db.env"
    run "$BIN/pihx" "$NAME" openmrs-db sql < /dev/null
    assert_failure
    assert_output --partial "${NAME}_db-data doesn't exist -- no database to work on"
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success

    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'UPDATE marker SET id = 2;'
    assert_success
    assert_output --partial "Starting openmrs-db alone"
    assert_output --partial "Stopping openmrs-db"
    refute_output --partial 's3cret'
    # nothing of the instance is left, and OpenMRS never ran
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'SELECT id FROM marker;'
    assert_success
    assert_line 2

    # a failing script fails, keeps what ran before the error, and still leaves the database stopped
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< $'UPDATE marker SET id = 3;\nSELEC oops;\nUPDATE marker SET id = 4;'
    assert_failure
    assert_output --partial "error: the SQL failed"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'SELECT id FROM marker;'
    assert_line 3

    # a statement given on the command line, either spelling
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'UPDATE marker SET id = 5'
    assert_success
    run "$BIN/pihx" "$NAME" openmrs-db sql --execute='SELECT id FROM marker'
    assert_success
    assert_line 5
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELEC oops'
    assert_failure
    assert_output --partial "error: the SQL failed"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""

    # text arrives as written: the client uses the instance's character set (utf8), not mysql:5.6's
    # latin1 default
    run "$BIN/pihx" "$NAME" openmrs-db sql -e "CREATE TABLE words (w VARCHAR(10)) DEFAULT CHARSET=utf8; INSERT INTO words VALUES ('é')"
    assert_success
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT HEX(w) FROM words'
    assert_line C3A9

    # anything else is refused, before the database starts
    run "$BIN/pihx" "$NAME" openmrs-db sql extra
    assert_failure
    assert_output --partial "usage: pihx $NAME openmrs-db sql"
    refute_output --partial "Starting openmrs-db"
    run "$BIN/pihx" "$NAME" openmrs-db sql -e
    assert_failure
    assert_output --partial "usage: pihx $NAME openmrs-db sql"
    refute_output --partial "Starting openmrs-db"
    run "$BIN/pihx" "$NAME" openmrs-db sql -e ''
    assert_failure
    assert_output --partial "usage: pihx $NAME openmrs-db sql"
    refute_output --partial "Starting openmrs-db"
    run "$BIN/pihx" "$NAME" openmrs-db sql --execute=
    assert_failure
    assert_output --partial "usage: pihx $NAME openmrs-db sql"
    refute_output --partial "Starting openmrs-db"
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT 1' extra
    assert_failure
    assert_output --partial "usage: pihx $NAME openmrs-db sql"
    refute_output --partial "Starting openmrs-db"
}

@test "openmrs-db sql refuses while any container of the instance is running or restarting, openmrs-db alone included" {
    OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest \
        "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success

    # the whole instance
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'SELECT 1;'
    assert_failure
    assert_output --partial "the instance is running ("
    assert_output --regexp "$NAME-openmrs[ )]"
    assert_output --partial "$NAME-openmrs-db"
    assert_output --partial "stop it first (pihx $NAME stop)"
    refute_output --partial "Starting openmrs-db"
    assert_equal "$(docker inspect -f '{{.State.Running}}' "$NAME-openmrs-db")" true

    # openmrs-db alone: still refused, and left running
    docker stop "$NAME-openmrs" >/dev/null
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'SELECT 1;'
    assert_failure
    assert_output --partial "the instance is running ($NAME-openmrs-db)"
    assert_equal "$(docker inspect -f '{{.State.Running}}' "$NAME-openmrs-db")" true

    # an OpenMRS in a crash loop, between its restarts
    "$BIN/pihx" "$NAME" stop >/dev/null 2>&1
    printf 'services:\n  openmrs:\n    entrypoint: ["sh", "-c", "exit 1"]\n' > "$DIR/openmrs.override.yaml"
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1 || true
    docker stop "$NAME-openmrs-db" >/dev/null
    local tries=0
    until [ "$(docker inspect -f '{{.State.Restarting}}' "$NAME-openmrs")" = true ]; do
        tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "openmrs never showed as restarting"
        sleep 0.2
    done
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< 'SELECT 1;'
    assert_failure
    assert_output --partial "the instance is running ($NAME-openmrs)"
}

@test "openmrs-db sql: Ctrl-C part way through stops the SQL and the database, keeps what had finished, and releases the lock" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    "$BIN/pihx" "$NAME" openmrs-db sql -e 'UPDATE marker SET id = 8; SELECT SLEEP(5); UPDATE marker SET id = 9' > out.txt 2>&1 &
    local pid=$! tries=0
    # until the statement is running in the database
    until docker exec "$NAME-openmrs-db" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -e "SHOW PROCESSLIST"' 2>/dev/null |
            grep -q 'SLEEP(5)'; do
        tries=$((tries + 1)); [ "$tries" -lt 300 ] || fail "the statement never started"
        sleep 0.5
    done
    SECONDS=0
    # Ctrl-C without a terminal: SIGINT to the launcher (docker run), which passes it into pihx's container
    kill -INT "$pid"
    # and again while it stops the database, which mustn't cut the stop short
    tries=0
    until grep -q "Stopping openmrs-db" out.txt; do
        tries=$((tries + 1)); [ "$tries" -lt 600 ] || fail "it never started stopping"
        sleep 0.1
    done
    kill -INT "$pid" 2>/dev/null || true
    local status=0
    wait "$pid" || status=$?
    assert_equal "$status" 130
    assert [ "$SECONDS" -lt 120 ]
    run cat out.txt
    assert_output --partial "error: interrupted"
    assert_output --partial "Stopping openmrs-db"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    # the lock is free again, and only the statement before the interrupted one was applied
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT id FROM marker'
    assert_success
    assert_line 8
}

@test "openmrs-db sql: stopping pihx's container part way through stops the SQL and the database" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    "$BIN/pihx" "$NAME" openmrs-db sql -e 'UPDATE marker SET id = 8; SELECT SLEEP(300); UPDATE marker SET id = 9' > out.txt 2>&1 &
    local pid=$! tries=0 pihx_container
    until docker exec "$NAME-openmrs-db" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -e "SHOW PROCESSLIST"' 2>/dev/null |
            grep -q 'SLEEP(300)'; do
        tries=$((tries + 1)); [ "$tries" -lt 300 ] || fail "the statement never started"
        sleep 0.5
    done
    pihx_container=$(docker ps --no-trunc --format '{{.ID}} {{.Image}} {{.Command}}' |
        awk -v name="$NAME" '$2 ~ /pihx-runtime/ && index($0, name " openmrs-db sql") {print $1}')
    assert [ -n "$pihx_container" ]
    SECONDS=0
    # SIGTERM, which pihx passes on as it does Ctrl-C
    docker stop --time 600 "$pihx_container" >/dev/null
    local status=0
    wait "$pid" || status=$?
    assert_equal "$status" 143
    assert [ "$SECONDS" -lt 120 ]
    run cat out.txt
    assert_output --partial "error: interrupted"
    assert_output --partial "Stopping openmrs-db"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT id FROM marker'
    assert_success
    assert_line 8
}

@test "openmrs-db sql: Ctrl-C while the database is starting ends it there, runs no SQL, and leaves nothing running" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    # a database that never turns healthy, so sql waits for it (as for a long crash recovery)
    printf 'services:\n  openmrs-db:\n    healthcheck: {test: ["CMD", "false"], interval: 1s}\n' \
        > "$DIR/openmrs-db.override.yaml"
    "$BIN/pihx" "$NAME" openmrs-db sql -e 'UPDATE marker SET id = 9' > out.txt 2>&1 &
    local pid=$! tries=0
    until [ "$(docker inspect -f '{{.State.Running}}' "$NAME-openmrs-db" 2>/dev/null)" = true ]; do
        tries=$((tries + 1)); [ "$tries" -lt 300 ] || fail "openmrs-db never started"
        sleep 0.5
    done
    sleep 2
    SECONDS=0
    kill -INT "$pid"
    local status=0
    wait "$pid" || status=$?
    assert_equal "$status" 130
    assert [ "$SECONDS" -lt 120 ]
    run cat out.txt
    refute_output --partial "didn't become healthy"
    assert_output --partial "Stopping openmrs-db"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    rm "$DIR/openmrs-db.override.yaml"
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT id FROM marker'
    assert_success
    assert_line 1
}

@test "openmrs-db sql: a mysql prompt left hanging ends when pihx's container is stopped, which stops the database" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    # a prompt at a terminal (script gives it one) that nobody types into: as after an SSH connection drops
    sleep 600 | script -qfec "$BIN/pihx $NAME openmrs-db sql" /dev/null > out.txt 2>&1 &
    local tries=0 pihx_container
    until grep -q 'mysql>' out.txt 2>/dev/null; do
        tries=$((tries + 1)); [ "$tries" -lt 300 ] || fail "no prompt: $(cat out.txt)"
        sleep 0.5
    done
    pihx_container=$(docker ps --no-trunc --format '{{.ID}} {{.Image}} {{.Command}}' |
        awk -v name="$NAME" '$2 ~ /pihx-runtime/ && index($0, name " openmrs-db sql") {print $1}')
    assert [ -n "$pihx_container" ]
    SECONDS=0
    docker stop --time 600 "$pihx_container" >/dev/null
    assert [ "$SECONDS" -lt 120 ]
    run cat out.txt
    assert_output --partial "Stopping openmrs-db"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
    # the lock is free again
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT id FROM marker'
    assert_success
    assert_line 1
}

@test "openmrs-db sql works on a MariaDB image, which has only the mariadb client" {
    OPENMRS_DB_IMAGE_NAME=mariadb OPENMRS_DB_IMAGE_TAG=11.4 \
        "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    run "$BIN/pihx" "$NAME" openmrs-db sql <<< $'UPDATE marker SET id = 2;\nSELEC oops;\nUPDATE marker SET id = 3;'
    assert_failure
    assert_output --partial "error: the SQL failed"
    run "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT id FROM marker'
    assert_success
    assert_line 2
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
}

@test "openmrs-db sql keeps the database's log when it doesn't start, and still leaves nothing running" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    write_tiny_dump run/openmrs-db.sql
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    printf '%s\n' "OPENMRS_DB_OPT_no_such_option='1'" >> "$DIR/openmrs-db.env"
    run timeout 300 "$BIN/pihx" "$NAME" openmrs-db sql -e 'SELECT 1'
    assert_failure
    assert_output --partial "didn't become healthy (its log is in $DIR/openmrs-db-sql.log)"
    assert_output --partial "run pihx $NAME openmrs-db reset-accounts"
    assert_equal "$(stat -c %a "$DIR/openmrs-db-sql.log")" 600
    grep -q 'no.such.option' "$DIR/openmrs-db-sql.log"
    grep -q -- '--- docker compose up ---' "$DIR/openmrs-db-sql.log"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
}

@test "_start is refused from a shell, even with PIHX_LOCK_HELD set" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    run "$BIN/pihx" "$NAME" _start
    assert_failure 2
    PIHX_LOCK_HELD="$NAME" run "$BIN/pihx" "$NAME" _start
    assert_failure 2
    assert_output --partial "error: _start is for service commands that hold the lock"
    assert_equal "$(docker ps -aq --filter "label=com.docker.compose.project=$NAME")" ""
}

@test "a service command holds the instance lock" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    ( exec 9>>"$DIR/.lock"; flock 9; echo "initialize (pid $BASHPID, started now)" > "$DIR/.lock"; exec sleep 30 ) 3>&- &
    local holder=$!
    until grep -q initialize "$DIR/.lock" 2>/dev/null; do sleep 0.1; done
    run "$BIN/pihx" "$NAME" openmrs-db reset-accounts
    kill "$holder" 2>/dev/null || true
    assert_failure
    assert_output --partial "$NAME is busy: initialize (pid"
}

@test "openmrs-db restore-progress says at once what it watches; with no restore, whether openmrs-db runs" {
    create_light ''
    # It runs until Ctrl-C: timeout ends it.
    run timeout 6 "$BIN/pihx" "$NAME" openmrs-db restore-progress 2
    assert_line --index 0 "Watching $NAME's openmrs-db restore every 2s (Ctrl-C to stop)."
    assert_line --partial "nothing of openmrs-db's restore is running"
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1
    run timeout 6 "$BIN/pihx" "$NAME" openmrs-db restore-progress 2
    assert_line --partial 'openmrs-db is running: no restore step is'
}

@test "openmrs-db restore-progress estimates the time left from the recent rate, so a slowdown shows" {
    create_light ''
    "$BIN/pihx" "$NAME" start >/dev/null 2>&1
    docker exec "$NAME-openmrs-db" sh -c 'mkdir -p /docker-entrypoint-initdb.d
        head -c 209715200 /dev/zero > /docker-entrypoint-initdb.d/dump.sql'
    # Watching from the start, every second, the time left from the last 2 s.
    timeout 12 "$BIN/pihx" "$NAME" openmrs-db restore-progress 1 2 > progress.txt 2>&1 &
    sleep 2
    # The 200 MiB "dump" read as MySQL's import would: 20 MiB/s for 4 s, then 1 MiB/s.
    docker exec -d "$NAME-openmrs-db" sh -c '{
            for i in 1 2 3 4; do dd bs=1048576 count=20 of=/dev/null 2>/dev/null; sleep 1; done
            while :; do dd bs=1048576 count=1 of=/dev/null 2>/dev/null; sleep 1; done
        } < /docker-entrypoint-initdb.d/dump.sql'
    wait
    run cat progress.txt
    assert_line --regexp 'dump import: .* of 200M read \([0-9]+%\)'
    # At the end, about 1 MiB/s over the last 2 s: about 2 minutes left. The average since the
    # first reading, mostly at 20 MiB/s, would say 0m.
    run bash -c "grep ' left$' progress.txt | tail -1"
    assert_output --regexp 'about [1-9][0-9]*m left$'
}

@test "a service's commands are listed, and an unknown one is refused" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    run "$BIN/pihx" "$NAME" openmrs-db
    assert_success
    assert_output --partial "Commands of openmrs-db:"
    assert_output --partial "reset-accounts"
    run "$BIN/pihx" "$NAME" openmrs
    assert_success
    assert_output "openmrs has no commands."
    run "$BIN/pihx" "$NAME" openmrs-db reset
    assert_failure
    assert_output --partial "openmrs-db has no command 'reset'"
}

@test "commands of a service the instance doesn't have are refused" {
    "$BIN/pihx" "$NAME" create --services=openmrs-db >/dev/null
    run "$BIN/pihx" "$NAME" openmrs reset-accounts
    assert_failure
    assert_output --partial "$NAME doesn't have the service 'openmrs'"
    assert_output --partial "add-service openmrs"
    run "$BIN/pihx" "$NAME" nosuch thing
    assert_failure
    assert_output --partial "unknown command 'nosuch'"
}

@test "summary on a stopped 8.4 instance shows sql_mode without ONLY_FULL_GROUP_BY" {
    # the options come from the options files (there is no OPENMRS_DB_OPT_sql_mode), read from the
    # volume with the instance's image
    OPENMRS_DB_IMAGE_TAG=8.4 OPENMRS_IMAGE_NAME="$STUB_OPENMRS_IMAGE" OPENMRS_IMAGE_TAG=latest \
        "$BIN/pihx" "$NAME" create --services=openmrs-db,openmrs >/dev/null
    write_tiny_dump run/openmrs-db.sql
    make_data_fixture run/openmrs
    run timeout 300 "$BIN/pihx" "$NAME" initialize --from "$BATS_TEST_TMPDIR/run"
    assert_success
    run "$BIN/pihx" "$NAME" summary
    assert_success
    assert_line --regexp '^sql_mode .*NO_ENGINE_SUBSTITUTION'
    refute_line --regexp '^sql_mode .*ONLY_FULL_GROUP_BY'
}
