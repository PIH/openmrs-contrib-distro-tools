#!/usr/bin/env bats
# openmrs-db's backup with OPENMRS_DB_BACKUP_FORMAT=mysqlsh (services/openmrs-db/scripts/backup.sh and
# utils/lib/mysql/backup-mysqlsh.sh). Run in MYSQL_CLIENT_IMAGE, which has gpg, tar, df and bash (and a
# real mysqlsh, which the tests keep off PATH): stub mysqlsh, mysql and df go in front. The real
# encrypt.sh and decrypt.sh run.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir -p stub run backups
    export ARCHIVE_PASSWORD='s3cret pass!'
    # mysqlsh writes a small dump directory (where util.dumpSchemas would) and says what it was given.
    # It fails when /w/mysqlsh-fails exists.
    cat > stub/mysqlsh <<'STUB'
#!/bin/sh
cat > /w/mysqlsh-stdin
echo "$PIHX_SCHEMAS" > /w/mysqlsh-schemas
printf '%s\n' "$@" > /w/mysqlsh-argv
[ ! -e /w/mysqlsh-fails ] || { echo "mysqlsh: dump failed" >&2; exit 1; }
mkdir -p "$PIHX_DUMP_DIR"
echo "@.json" > "$PIHX_DUMP_DIR/@.json"
echo "rows" > "$PIHX_DUMP_DIR/openmrs@person.tsv.zst"
echo "Schemas dumped: 1"
STUB
    # mysql answers the size query: 10 GB of data in information_schema.
    cat > stub/mysql <<'STUB'
#!/bin/sh
echo 10737418240
STUB
    chmod +x stub/*
}
teardown() { common_teardown; }

# A df that reports <bytes> available, whatever it is asked about.
make_df() { # <bytes>
    printf '#!/bin/sh\necho "Filesystem 1-blocks Used Available Capacity Mounted on"\necho "x 100 0 %s 0%% /w"\n' "$1" > stub/df
    chmod +x stub/df
}

# Runs openmrs-db's backup.sh in the image, with /w the test's directory and the run in /w/run.
# The arguments are environment settings, NAME=value, for the container.
run_backup() { # [NAME=value...]
    local envs=() a
    for a in "$@"; do envs+=(-e "$a"); done
    docker run -i --rm --entrypoint /bin/bash -u "$(id -u):$(id -g)" \
        -e ARCHIVE_PASSWORD -e OPENMRS_DB_ROOT_PASSWORD=rootpw -e BACKUP_RUN_DIR=/w/run \
        -e PATH="/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        ${envs[@]+"${envs[@]}"} \
        -v "$REPO_ROOT/services/openmrs-db/scripts:/opt/backup-services/openmrs-db:ro" \
        -v "$UTILS/lib/in-container:/opt/backup-lib:ro" -v "$UTILS/lib/mysql:/opt/backup-mysql:ro" \
        -v "$BATS_TEST_TMPDIR/stub:/stub:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w \
        "$MYSQL_CLIENT_IMAGE" /opt/backup-services/openmrs-db/backup.sh
}

@test "an unknown OPENMRS_DB_BACKUP_FORMAT fails naming the variable, before any dump" {
    run --separate-stderr run_backup OPENMRS_DB_BACKUP_FORMAT=bogus
    assert_failure 1
    assert_equal "$stderr" "error: OPENMRS_DB_BACKUP_FORMAT must be sql or mysqlsh, not 'bogus'"
    assert [ ! -e mysqlsh-stdin ]
    assert [ -z "$(ls -A run)" ]
}

@test "format sql, or none, runs backup-dump.sh; mysqlsh runs backup-mysqlsh.sh" {
    # The toolkit directory, with each script replaced by one that says its name.
    mkdir toolkit
    for s in backup-dump.sh backup-mysqlsh.sh; do echo "echo ran $s" > "toolkit/$s"; done
    local fmt
    for fmt in '' OPENMRS_DB_BACKUP_FORMAT=sql OPENMRS_DB_BACKUP_FORMAT=mysqlsh; do
        run docker run --rm --entrypoint /bin/bash -e OPENMRS_DB_ROOT_PASSWORD=pw ${fmt:+-e "$fmt"} \
            -e BACKUP_MYSQL_DIR=/toolkit -v "$BATS_TEST_TMPDIR/toolkit:/toolkit:ro" \
            -v "$REPO_ROOT/services/openmrs-db/scripts:/s:ro" "$MYSQL_CLIENT_IMAGE" /s/backup.sh
        assert_success
        if [ "$fmt" = OPENMRS_DB_BACKUP_FORMAT=mysqlsh ]; then
            assert_output "ran backup-mysqlsh.sh"
        else
            assert_output "ran backup-dump.sh"
        fi
    done
}

@test "an extra database that isn't one to add is refused as backup-dump.sh refuses it, nothing written" {
    local bad
    for bad in mysql 'bad;name' openmrs; do
        run --separate-stderr run_backup "OPENMRS_DB_BACKUP_EXTRA_DATABASES=$bad" OPENMRS_DB_BACKUP_FORMAT=mysqlsh
        assert_failure 1
        assert_equal "$stderr" "error: OPENMRS_DB_BACKUP_EXTRA_DATABASES: '$bad' isn't a database to add to the dump"
        assert [ ! -e mysqlsh-stdin ]
        assert [ -z "$(ls -A run)" ]
    done
}

@test "without mysqlsh or gpg it says to update the backups container, and writes nothing" {
    # PATH holds a bash and one of the two tools (the image has both, so each case links its own).
    mkdir bin-no-gpg bin-no-mysqlsh
    ln -s /bin/bash bin-no-gpg/bash
    ln -s /bin/bash bin-no-mysqlsh/bash
    ln -s /w/stub/mysqlsh bin-no-gpg/mysqlsh
    ln -s /usr/bin/gpg bin-no-mysqlsh/gpg
    local dir
    for dir in bin-no-gpg bin-no-mysqlsh; do
        run --separate-stderr docker run --rm --entrypoint /bin/bash -u "$(id -u):$(id -g)" \
            -e OPENMRS_DB_ROOT_PASSWORD=pw -e BACKUP_RUN_DIR=/w/run -e ARCHIVE_PASSWORD \
            -e OPENMRS_DB_BACKUP_FORMAT=mysqlsh -e "PATH=/w/$dir" \
            -v "$UTILS/lib/mysql:/opt/backup-mysql:ro" -v "$BATS_TEST_TMPDIR:/w" \
            -v "$REPO_ROOT/services/openmrs-db/scripts:/s:ro" "$MYSQL_CLIENT_IMAGE" /s/backup.sh
        assert_failure 1
        assert_equal "$stderr" "error: openmrs-db: the backups container predates MySQL Shell backups (no mysqlsh or gpg): run pihx <instance> update to recreate it"
        assert [ -z "$(ls -A run)" ]
    done
}

@test "the dump is encrypted into one tar of openmrs-db.mysqlsh/, checked, and nothing else is left" {
    run --separate-stderr run_backup OPENMRS_DB_BACKUP_FORMAT=mysqlsh
    assert_success
    assert_equal "$(ls -A run)" "openmrs-db.mysqlsh.tar.gpg"
    # The line-start patterns the integration test and the log's readers rely on.
    echo "$stderr" | grep -Eq '^openmrs-db: dumped openmrs in [0-9]+ s \('
    echo "$stderr" | grep -Eq '^openmrs-db: encrypted in [0-9]+ s'
    echo "$stderr" | grep -Eq '^openmrs-db: checked in [0-9]+ s'
    # It decrypts to a tar with the one top-level directory.
    docker run -i --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" "$MYSQL_CLIENT_IMAGE" \
        -c 'sh /ic/decrypt.sh --passphrase-var=ARCHIVE_PASSWORD /w/run/openmrs-db.mysqlsh.tar.gpg | tar -tf -' > listing
    assert_equal "$(cut -d/ -f1 listing | sort -u)" "openmrs-db.mysqlsh"
    grep -qx 'openmrs-db.mysqlsh/openmrs@person.tsv.zst' listing
}

@test "mysqlsh gets the root password on stdin only, and the passphrase isn't in its arguments" {
    run run_backup OPENMRS_DB_BACKUP_FORMAT=mysqlsh "OPENMRS_DB_BACKUP_EXTRA_DATABASES=extra_db"
    assert_success
    assert_equal "$(cat mysqlsh-stdin)" rootpw
    run grep -E 'rootpw|s3cret' mysqlsh-argv
    assert_failure
    refute_output --partial s3cret
    refute_output --partial rootpw
    grep -q -- '--passwords-from-stdin' mysqlsh-argv
    # Both databases reach util.dumpSchemas, through the environment the JS reads.
    assert_equal "$(cat mysqlsh-schemas)" "openmrs extra_db"
}

@test "a failing dump fails the backup and leaves no staging directory and no encrypted file" {
    touch mysqlsh-fails
    run --separate-stderr run_backup OPENMRS_DB_BACKUP_FORMAT=mysqlsh
    assert_failure 1
    echo "$stderr" | grep -q 'util.dumpSchemas failed'
    assert [ -z "$(ls -A run)" ]
    refute_output --partial rootpw
}

@test "an encrypted file that can't be read back fails the backup, with nothing left" {
    # An encrypt.sh that writes something gpg can't read, so the check after it fails.
    mkdir lib
    cp "$UTILS/lib/in-container/decrypt.sh" lib/
    printf '#!/bin/sh\ncat > /dev/null\necho junk > "${2#--output=}"\n' > lib/encrypt.sh
    run --separate-stderr docker run -i --rm --entrypoint /bin/bash -u "$(id -u):$(id -g)" \
        -e ARCHIVE_PASSWORD -e OPENMRS_DB_ROOT_PASSWORD=rootpw -e BACKUP_RUN_DIR=/w/run \
        -e OPENMRS_DB_BACKUP_FORMAT=mysqlsh -e PATH="/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BACKUP_LIB_DIR=/w/lib \
        -v "$REPO_ROOT/services/openmrs-db/scripts:/opt/backup-services/openmrs-db:ro" \
        -v "$UTILS/lib/mysql:/opt/backup-mysql:ro" -v "$BATS_TEST_TMPDIR/stub:/stub:ro" \
        -v "$BATS_TEST_TMPDIR:/w" -w /w "$MYSQL_CLIENT_IMAGE" /opt/backup-services/openmrs-db/backup.sh
    assert_failure 1
    echo "$stderr" | grep -q "couldn't decrypt openmrs-db.mysqlsh.tar.gpg"
    assert [ -z "$(ls -A run)" ]
}

@test "an encrypt.sh that fails fails the backup with the script's own line, and leaves nothing" {
    mkdir lib
    cp "$UTILS/lib/in-container/decrypt.sh" lib/
    printf '#!/bin/sh\ncat > /dev/null\necho "encrypt.sh: no" >&2\nexit 1\n' > lib/encrypt.sh
    run --separate-stderr docker run -i --rm --entrypoint /bin/bash -u "$(id -u):$(id -g)" \
        -e ARCHIVE_PASSWORD -e OPENMRS_DB_ROOT_PASSWORD=rootpw -e BACKUP_RUN_DIR=/w/run \
        -e OPENMRS_DB_BACKUP_FORMAT=mysqlsh -e PATH="/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BACKUP_LIB_DIR=/w/lib \
        -v "$REPO_ROOT/services/openmrs-db/scripts:/opt/backup-services/openmrs-db:ro" \
        -v "$UTILS/lib/mysql:/opt/backup-mysql:ro" -v "$BATS_TEST_TMPDIR/stub:/stub:ro" \
        -v "$BATS_TEST_TMPDIR:/w" -w /w "$MYSQL_CLIENT_IMAGE" /opt/backup-services/openmrs-db/backup.sh
    assert_failure 1
    echo "$stderr" | grep -qx "error: openmrs-db: encrypting the dump failed"
    assert [ -z "$(ls -A run)" ]
}

@test "too little free space fails before mysqlsh runs, naming the bytes needed and free" {
    make_df 1000
    run --separate-stderr run_backup OPENMRS_DB_BACKUP_FORMAT=mysqlsh BACKUP_MIN_FREE=1G
    assert_failure 1
    # 10 GiB / 10 = 1 GiB each, twice, plus 1 GiB.
    echo "$stderr" | grep -q 'error: openmrs-db: not enough free space'
    echo "$stderr" | grep -q '3221225472 bytes are needed'
    echo "$stderr" | grep -q 'and 1000 bytes are free'
    assert [ ! -e mysqlsh-stdin ]
    assert [ -z "$(ls -A run)" ]
}

@test "the estimate is the size of the newest complete run's file when there is one" {
    # Two runs: the newer one's file is 1000 bytes; a .failed run and a .partial one are ignored.
    mkdir -p run-parent/p_20260101T000000Z run-parent/p_20260102T000000Z run-parent/p_20260103T000000Z.failed \
        run-parent/p_20260104T000000Z.partial run-parent/p_20260105T000000Z/ run-parent/run
    head -c 5000 /dev/zero > run-parent/p_20260101T000000Z/openmrs-db.mysqlsh.tar.gpg
    head -c 1000 /dev/zero > run-parent/p_20260102T000000Z/openmrs-db.mysqlsh.tar.gpg
    head -c 9000 /dev/zero > run-parent/p_20260103T000000Z.failed/openmrs-db.mysqlsh.tar.gpg
    head -c 9000 /dev/zero > run-parent/p_20260104T000000Z.partial/openmrs-db.mysqlsh.tar.gpg
    make_df 1000
    run --separate-stderr docker run -i --rm --entrypoint /bin/bash -u "$(id -u):$(id -g)" \
        -e ARCHIVE_PASSWORD -e OPENMRS_DB_ROOT_PASSWORD=rootpw -e BACKUP_RUN_DIR=/w/run-parent/run \
        -e OPENMRS_DB_BACKUP_FORMAT=mysqlsh -e PATH="/stub:/usr/local/bin:/usr/bin:/bin" \
        -e BACKUP_PREFIX=p -e BACKUP_MIN_FREE=500 \
        -v "$REPO_ROOT/services/openmrs-db/scripts:/opt/backup-services/openmrs-db:ro" \
        -v "$UTILS/lib/in-container:/opt/backup-lib:ro" -v "$UTILS/lib/mysql:/opt/backup-mysql:ro" \
        -v "$BATS_TEST_TMPDIR/stub:/stub:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w \
        "$MYSQL_CLIENT_IMAGE" /opt/backup-services/openmrs-db/backup.sh
    assert_failure 1
    # 2 x 1000 + 500
    echo "$stderr" | grep -q '2500 bytes are needed'
}
