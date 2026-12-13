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
exit "${STUB_STATUS:-0}"
STUB
    # The hand-over after the load (import/hand-routines-to-account.sh) asks mysql for the server's
    # version: a 5.x server has nothing to hand over, so it ends there, whatever mysql client the
    # host has or lacks.
    cat > "$BATS_TEST_TMPDIR/bin/mysql" <<'STUB'
#!/bin/sh
echo 5.7.44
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
    assert_line --regexp '^pihx-restore: Loaded in [0-9]+ min$'
}

@test "a failed load ends the prompt's line, and says so on stderr" {
    STUB_STATUS=1 run_load '2>/dev/null'
    assert_line '[exit 1]'
    refute_line --regexp 'password for.*pihx-restore:'
    STUB_STATUS=1 run_load '2>&1 >/dev/null'
    assert_line "pihx-restore: error: util.loadDump failed; MySQL Shell's messages are in this container's log"
    assert_line '[exit 1]'
}
