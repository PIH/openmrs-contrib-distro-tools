#!/usr/bin/env bats
# mysql-upgrade-preflight input handling.

load ../helpers

teardown() { common_teardown; }

@test "requires --container or --host" {
    run "$UTILS/mysql-upgrade-preflight.sh"
    assert_failure
    assert_output --partial Usage:
}

@test "rejects --container and --host together" {
    run "$UTILS/mysql-upgrade-preflight.sh" --container=c --host=h
    assert_failure
    assert_output --partial 'not both'
}

@test "rejects an unknown argument" {
    run "$UTILS/mysql-upgrade-preflight.sh" --container=c --bogus
    assert_failure
    assert_output --partial 'unknown argument: --bogus'
}

@test "needs MYSQL_PASSWORD" {
    run env -u MYSQL_PASSWORD -u MYSQL_ROOT_PASSWORD "$UTILS/mysql-upgrade-preflight.sh" --container="$(res nope)"
    assert_failure
    assert_output --partial 'MYSQL_PASSWORD must be set'
}

@test "fails when it can't reach the server" {
    MYSQL_PASSWORD=x run "$UTILS/mysql-upgrade-preflight.sh" --container="$(res nope)"
    assert_failure
    assert_output --partial "can't reach container"
}

@test "is listed by openmrs-utils" {
    run "$BIN/openmrs-utils"
    assert_output --partial mysql-upgrade-preflight
}
