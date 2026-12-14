#!/usr/bin/env bats
# What initialize checks of an openmrs-db.mysqlsh.tar.gpg before any volume exists: openmrs-db's
# restore/prepare (a missing ARCHIVE_PASSWORD) and utils/lib/mysql/mysqlsh-restore-check.sh (the dump
# inside it). The check runs in PIHX_IMAGE_BACKUP_TOOLS, which these tests point at MYSQL_CLIENT_IMAGE
# (it has gpg and GNU tar, as backup-tools does, so no test needs the 1 GB image) and which also gives
# the instance's server version, as the instance's image does in a restore.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    export ARCHIVE_PASSWORD='s3cret pass!'
    export PIHX_TOOLS=$REPO_ROOT PIHX_IMAGE_BACKUP_TOOLS=$MYSQL_CLIENT_IMAGE
}
teardown() { common_teardown; }

# Writes /w/<out> (the test's directory), a tar of one directory, openmrs-db.mysqlsh, encrypted with the
# repo's encrypt.sh under $ARCHIVE_PASSWORD. The directory holds a @.json with the given serverVersion
# (or none at all: a directory that isn't a dump).
make_entry() { # <out> <serverVersion, or - for no @.json>
    docker run --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w "$MYSQL_CLIENT_IMAGE" -c '
        mkdir -p stage/openmrs-db.mysqlsh && echo data > stage/openmrs-db.mysqlsh/f.tsv.zst
        [ "$2" = - ] || echo "{\"serverVersion\": \"$2\"}" > stage/openmrs-db.mysqlsh/@.json
        tar -C stage -cf - openmrs-db.mysqlsh | sh /ic/encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output="$1"
        rm -rf stage' sh "$1" "$2"
}

check() { # [extra arguments]
    run --separate-stderr sh "$UTILS/lib/mysql/mysqlsh-restore-check.sh" --image="$MYSQL_CLIENT_IMAGE" \
        --restore-path="$BATS_TEST_TMPDIR/openmrs-db.mysqlsh.tar.gpg" --restore-archive=archive.tar.gpg "$@"
}

@test "a .tar.gpg holding a dump from an older MySQL passes, printing nothing" {
    make_entry openmrs-db.mysqlsh.tar.gpg 5.6.51
    check
    assert_success
    assert_output ''
    assert_equal "$stderr" ''
}

@test "a wrong passphrase fails with decrypt.sh's line naming ARCHIVE_PASSWORD, and the passphrase isn't shown" {
    make_entry openmrs-db.mysqlsh.tar.gpg 5.6.51
    ARCHIVE_PASSWORD='wrong pass' check
    assert_failure 1
    assert_equal "$stderr" "error: couldn't decrypt openmrs-db.mysqlsh.tar.gpg (is ARCHIVE_PASSWORD right?)"
    refute_output --partial 'wrong pass'
}

@test "a .tar.gpg holding no dump is refused as a .tar of none is" {
    make_entry openmrs-db.mysqlsh.tar.gpg -
    check
    assert_failure 1
    assert_equal "$stderr" "error: openmrs-db.mysqlsh.tar.gpg isn't a MySQL Shell dump (no @.json)"
}

@test "a .tar.gpg holding a dump from a newer MySQL is refused" {
    make_entry openmrs-db.mysqlsh.tar.gpg 9.9.0
    check
    assert_failure 1
    echo "$stderr" | grep -q "^error: the dump is from MySQL 9.9, newer than the instance's "
}

@test "prepare refuses a .tar.gpg without ARCHIVE_PASSWORD, before it runs anything" {
    unset ARCHIVE_PASSWORD
    OPENMRS_DB_RESTORE_NAME=openmrs-db.mysqlsh.tar.gpg run --separate-stderr \
        sh "$REPO_ROOT/services/openmrs-db/restore/prepare"
    assert_failure 1
    assert_equal "$stderr" "error: ARCHIVE_PASSWORD must be set to restore openmrs-db.mysqlsh.tar.gpg"
    assert_output ''
}
