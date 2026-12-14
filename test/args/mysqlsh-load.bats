#!/usr/bin/env bats
# utils/lib/mysql/mysqlsh-load.sh, with a stub mysqlsh: its own lines reach stdout as lines of their
# own, which initialize shows (only lines that start with "pihx-restore: ").

load ../helpers

LOAD="$REPO_ROOT/utils/lib/mysql/mysqlsh-load.sh"

setup() {
    mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/dump"
    # As the real mysqlsh does with --passwords-from-stdin: its prompt on stdout with no newline,
    # its messages on stderr. STUB_STATUS is its exit status.
    cat > "$BATS_TEST_TMPDIR/bin/mysqlsh" <<'STUB'
#!/bin/sh
cat > /dev/null
printf "Please provide the password for 'root@db:3306': "
echo "Loading DDL and Data from '/staging/dump' using 2 threads." >&2
[ -z "${STUB_CHECKSUM:-}" ] || printf '\npihx-checksum: %s\n' "$STUB_CHECKSUM"
[ -z "${STUB_WARNINGS:-}" ] || echo "$STUB_WARNINGS warnings were reported during the load." >&2
[ -z "${STUB_MISMATCH:-}" ] || echo "Util.loadDump: Checksum verification failed (MYSQLSH 53031)" >&2
exit "${STUB_STATUS:-0}"
STUB
    # The hand-over after the load (import/hand-routines-to-account.sh) asks mysql for the server's
    # version: on MariaDB it has nothing to do, so it ends there, whatever mysql client the host has
    # or lacks.
    cat > "$BATS_TEST_TMPDIR/bin/mysql" <<'STUB'
#!/bin/sh
echo 10.11.6-MariaDB
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/mysqlsh" "$BATS_TEST_TMPDIR/bin/mysql"
}
teardown() { common_teardown; }

# Runs the loader with the stubs, with the redirections given (e.g. 2>/dev/null keeps only its
# stdout, as Docker's log keeps the streams apart), then prints "[exit <status>]" on stdout: on a
# line of its own only if the loader's stdout ended its last line.
run_load() { # <redirections>
    run bash -c 'PATH="$1/bin:$PATH" MYSQL_HOST=db MYSQL_ROOT_PASSWORD=pw MYSQL_DATABASE=openmrs \
        MYSQL_USER=openmrs bash "$2" --dump-dir="$1/dump" --threads=2 \
        --progress-file="$1/progress.json" '"$1"'; echo "[exit $?]"' _ "$BATS_TEST_TMPDIR" "$LOAD"
}

@test "the line after mysqlsh's password prompt starts a line of its own" {
    run_load '2>/dev/null'
    assert_line '[exit 0]'
    assert_line --regexp '^pihx-restore: Loaded in [0-9]+ s$'
}

@test "a failed load ends the prompt's line, and says so on stderr" {
    STUB_STATUS=1 run_load '2>/dev/null'
    assert_line '[exit 1]'
    refute_line --regexp 'password for.*pihx-restore:'
    STUB_STATUS=1 run_load '2>&1 >/dev/null'
    assert_line "pihx-restore: error: util.loadDump failed; MySQL Shell's messages are in this container's log"
    assert_line '[exit 1]'
}

@test "loadDump's warning count is one line of its own, and no line without one" {
    STUB_WARNINGS=3 run_load '2>/dev/null'
    assert_line '[exit 0]'
    assert_line "pihx-restore: util.loadDump reported 3 warning(s); MySQL Shell's messages are in this container's log"
    run_load '2>/dev/null'
    assert_line '[exit 0]'
    refute_line --partial 'warning'
}

@test "MySQL Shell's output stays in the log" {
    STUB_WARNINGS=0 run_load '2>/dev/null'
    assert_line --partial "Loading DDL and Data from '/staging/dump' using 2 threads."
    assert_line --partial "0 warnings were reported during the load."
}

# zstd prints only the last 20 characters of a name; the loader names a damaged file in full, and
# checks every file rather than stopping at the first. The stub zstd fails on names with "bad".
@test "each damaged data file is named in full, and the load doesn't start" {
    cat > "$BATS_TEST_TMPDIR/bin/zstd" <<'STUB'
#!/bin/sh
for f; do :; done
case "$f" in *bad*) echo "${f#"${f%????????????????????}"} : Read error (39) : premature end" >&2; exit 1 ;; esac
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/zstd"
    touch "$BATS_TEST_TMPDIR/dump/openmrs@good@@0.tsv.zst" \
        "$BATS_TEST_TMPDIR/dump/openmrs@bad_one@@0.tsv.zst" "$BATS_TEST_TMPDIR/dump/openmrs@bad_two@1.tsv.zst"
    run_load '2>/dev/null'
    assert_line '[exit 1]'
    assert_line 'pihx-restore: error: openmrs@bad_one@@0.tsv.zst is cut short or damaged'
    assert_line 'pihx-restore: error: openmrs@bad_two@1.tsv.zst is cut short or damaged'
    refute_output --partial 'good'
    refute_output --partial 'Loading the MySQL Shell dump'
}

# The JS turns loadDump's checksum option on only for a dump with checksums, loaded under its own
# schema name, and says which on a line the loader turns into its own.
@test "the loader says whether the loaded rows were checked against the dump's checksums" {
    STUB_CHECKSUM=on run_load '2>/dev/null'
    assert_line '[exit 0]'
    assert_line "pihx-restore: The loaded rows match the dump's checksums"
    STUB_CHECKSUM=none run_load '2>/dev/null'
    assert_line "pihx-restore: The dump has no checksums, so the loaded rows weren't checked against it"
    STUB_CHECKSUM=renamed run_load '2>/dev/null'
    assert_line --partial "pihx-restore: The loaded rows weren't checked against the dump's checksums"
    run_load '2>/dev/null'
    refute_output --partial 'checksums'
}

@test "a checksum mismatch fails the load with its own message" {
    STUB_CHECKSUM=on STUB_MISMATCH=1 STUB_STATUS=1 run_load '2>&1 >/dev/null'
    assert_line --partial "pihx-restore: error: the loaded rows don't match the dump's checksums"
    refute_line --partial 'util.loadDump failed'
    assert_line '[exit 1]'
}
