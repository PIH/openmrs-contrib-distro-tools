#!/usr/bin/env bats
# services/openmrs-db/scripts/backup.sh, run by the backups service: it runs the MySQL toolkit's dump
# from the directory its with-backups.yaml mounts. A backups container made before that mount existed
# (tools pulled, instance not yet updated) gets a message that says what to do, not a missing file.

load ../helpers

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() { common_teardown; }

@test "without the toolkit mounted, it fails saying the backups container predates the tools" {
    run env -i PATH=/usr/bin:/bin OPENMRS_DB_ROOT_PASSWORD=pw BACKUP_MYSQL_DIR="$BATS_TEST_TMPDIR/none" \
        bash "$REPO_ROOT/services/openmrs-db/scripts/backup.sh"
    assert_failure
    assert_output --partial "error: openmrs-db: the backups container predates these tools"
    assert_output --partial "update"
    refute_output --partial "pw"
}
