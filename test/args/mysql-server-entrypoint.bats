#!/usr/bin/env bats
# utils/lib/mysql/server-entrypoint.sh, which a MySQL service's container starts with: the server's
# options come from server-options.sh (the toolkit's and the service's options files, then every
# variable named <MYSQL_OPT_PREFIX><option>), and a mysql image's first setup refuses a password with
# a backslash, naming the service's own variable. Run with host bash, a stub docker-entrypoint.sh that
# prints the arguments it gets, one per line, and a stub mysqld that says it is MySQL 8.4.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir -p bin datadir service-options
    printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > bin/docker-entrypoint.sh
    printf '#!/bin/sh\necho "mysqld  Ver 8.4.3 for Linux on x86_64 (MySQL Community Server - GPL)"\n' > bin/mysqld
    chmod +x bin/docker-entrypoint.sh bin/mysqld
    # a copy of the toolkit, so server-options.sh and its options/ sit next to the entrypoint
    cp -r "$REPO_ROOT/utils/lib/mysql" toolkit
    ENTRYPOINT="$BATS_TEST_TMPDIR/toolkit/server-entrypoint.sh"
}
teardown() { common_teardown; }

# Runs the entrypoint with the stubs first on PATH (and no mariadbd, so the server is mysqld), an
# empty data directory, and only the environment given.
run_entrypoint() { # [VAR=value...]
    run env -i PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" MYSQL_DATADIR="$BATS_TEST_TMPDIR/datadir" \
        MYSQL_PASSWORD=pw MYSQL_ROOT_PASSWORD=rootpw \
        MYSQL_PASSWORD_VAR=SVC_PASSWORD MYSQL_ROOT_PASSWORD_VAR=SVC_ROOT_PASSWORD "$@" \
        bash "$ENTRYPOINT"
}

@test "no files and no variables: just the server" {
    rm -rf toolkit/options
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ OTHER_OPT_max_connections=5
    assert_success
    assert_output --partial "server options for mysql 8.4: no options files; 0 X_OPT_ variables"
    # the stub prints its arguments: just the server name, no flags
    run bash -c "cd '$BATS_TEST_TMPDIR' && env -i PATH='$BATS_TEST_TMPDIR/bin:/usr/bin:/bin' MYSQL_DATADIR=datadir MYSQL_OPT_PREFIX=X_OPT_ bash '$ENTRYPOINT' 2>/dev/null"
    assert_output mysqld
}

@test "an 8.4 server gets the toolkit's 8.4 options" {
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_
    assert_success
    assert_line mysqld
    assert_line --partial "toolkit mysql-8.4.options"
    run bash -c "cd '$BATS_TEST_TMPDIR' && env -i PATH='$BATS_TEST_TMPDIR/bin:/usr/bin:/bin' MYSQL_DATADIR=datadir MYSQL_OPT_PREFIX=X_OPT_ bash '$ENTRYPOINT' 2>/dev/null"
    assert_line --index 0 mysqld
    assert_line --regexp '^--optimizer-search-depth=0$'
    assert_line --regexp '^--binlog-expire-logs-seconds=604800$'
}

@test "MYSQL_SERVICE_OPTIONS_DIR's files apply over the toolkit's" {
    printf 'max_allowed_packet=1G\noptimizer_search_depth=5\n' > service-options/base.options
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ MYSQL_SERVICE_OPTIONS_DIR="$BATS_TEST_TMPDIR/service-options"
    assert_success
    assert_output --partial "service base.options"
    run bash -c "cd '$BATS_TEST_TMPDIR' && env -i PATH='$BATS_TEST_TMPDIR/bin:/usr/bin:/bin' MYSQL_DATADIR=datadir MYSQL_OPT_PREFIX=X_OPT_ MYSQL_SERVICE_OPTIONS_DIR='$BATS_TEST_TMPDIR/service-options' bash '$ENTRYPOINT' 2>/dev/null"
    assert_line '--max-allowed-packet=1G'
    # the service's base is under the toolkit's 8.4 file, which wins
    assert_line '--optimizer-search-depth=0'
    refute_line '--optimizer-search-depth=5'
}

@test "a prefixed variable wins over every file; an empty one is a bare flag" {
    printf 'max_allowed_packet=1G\n' > service-options/base.options
    run bash -c "cd '$BATS_TEST_TMPDIR' && env -i PATH='$BATS_TEST_TMPDIR/bin:/usr/bin:/bin' MYSQL_DATADIR=datadir MYSQL_OPT_PREFIX=X_OPT_ MYSQL_SERVICE_OPTIONS_DIR='$BATS_TEST_TMPDIR/service-options' X_OPT_max_allowed_packet=256M X_OPT_optimizer_search_depth=3 X_OPT_skip_name_resolve= bash '$ENTRYPOINT' 2>/dev/null"
    assert_success
    assert_line '--max-allowed-packet=256M'
    assert_line '--optimizer-search-depth=3'
    assert_line '--skip-name-resolve'
    refute_line '--max-allowed-packet=1G'
    refute_line '--optimizer-search-depth=0'
}

@test "options that can't be read fail the start before the server runs" {
    printf 'not an option\n' > service-options/base.options
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ MYSQL_SERVICE_OPTIONS_DIR="$BATS_TEST_TMPDIR/service-options"
    assert_failure
    assert_output --partial "not an option line"
    refute_line mysqld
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

@test "without server-options.sh beside it (a container made before it existed), X_OPT_ variables become flags, with a warning" {
    mkdir alone
    cp toolkit/server-entrypoint.sh alone/
    ENTRYPOINT="$BATS_TEST_TMPDIR/alone/server-entrypoint.sh"
    run_entrypoint MYSQL_OPT_PREFIX=X_OPT_ X_OPT_max_connections=5 X_OPT_skip_name_resolve= OTHER_OPT_x=1
    assert_success
    assert_output --partial "warning: server-options.sh is not mounted"
    run bash -c "cd '$BATS_TEST_TMPDIR' && env -i PATH='$BATS_TEST_TMPDIR/bin:/usr/bin:/bin' MYSQL_DATADIR=datadir MYSQL_OPT_PREFIX=X_OPT_ X_OPT_max_connections=5 X_OPT_skip_name_resolve= bash '$ENTRYPOINT' 2>/dev/null"
    assert_success
    assert_line --index 0 mysqld
    assert_line '--max-connections=5'
    assert_line '--skip-name-resolve'
    refute_output --partial OTHER
}
