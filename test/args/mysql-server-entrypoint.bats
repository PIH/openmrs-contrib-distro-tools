#!/usr/bin/env bats
# utils/lib/mysql/server-entrypoint.sh, which a MySQL service's container starts with: every variable
# named <MYSQL_OPT_PREFIX><option> becomes a --<option>=<value> server flag, and a mysql image's first
# setup refuses a password with a backslash, naming the service's own variable. Run with host bash and
# a stub docker-entrypoint.sh that prints the arguments it gets, one per line.

load ../helpers

ENTRYPOINT="$REPO_ROOT/utils/lib/mysql/server-entrypoint.sh"

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir -p bin datadir
    printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > bin/docker-entrypoint.sh
    chmod +x bin/docker-entrypoint.sh
}
teardown() { common_teardown; }

# Runs the entrypoint with the stub first on PATH (and no mariadbd, so the server is mysqld), an
# empty data directory, and only the environment given.
run_entrypoint() { # [VAR=value...]
    run env -i PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" MYSQL_DATADIR="$BATS_TEST_TMPDIR/datadir" \
        MYSQL_PASSWORD=pw MYSQL_ROOT_PASSWORD=rootpw \
        MYSQL_PASSWORD_VAR=SVC_PASSWORD MYSQL_ROOT_PASSWORD_VAR=SVC_ROOT_PASSWORD "$@" \
        bash "$ENTRYPOINT"
}

@test "no options with the prefix: the server's defaults, said once" {
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ OTHER_OPT_max_connections=5
    assert_success
    assert_line "No X_OPT_* variables set: starting with the server's own defaults"
    assert_line mysqld
    refute_line --regexp '^--'
}

@test "each prefixed variable becomes a flag; an empty one a bare flag" {
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ X_OPT_max_allowed_packet=1G X_OPT_skip_name_resolve=
    assert_success
    assert_output $'mysqld\n--max-allowed-packet=1G\n--skip-name-resolve'
}

@test "a backslash in a password on a first setup is refused, naming the service's variable" {
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ MYSQL_PASSWORD='a\b' MYSQL_PASSWORD_VAR=OPENMRS_DB_PASSWORD
    assert_failure
    assert_output --partial "error: OPENMRS_DB_PASSWORD contains a backslash"
    refute_line mysqld
}

@test "the same for the root password" {
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ MYSQL_ROOT_PASSWORD='a\b' MYSQL_ROOT_PASSWORD_VAR=OPENMRS_DB_ROOT_PASSWORD
    assert_failure
    assert_output --partial "error: OPENMRS_DB_ROOT_PASSWORD contains a backslash"
}

@test "an existing data directory isn't checked" {
    touch datadir/ibdata1
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ MYSQL_PASSWORD='a\b'
    assert_success
    assert_line mysqld
}

@test "the prefix is required" {
    run_entrypoint
    assert_failure
    assert_output --partial MYSQL_OPT_PREFIX
}
