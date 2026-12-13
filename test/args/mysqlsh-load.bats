#!/usr/bin/env bats
# utils/lib/mysql/mysqlsh-load.sh, with a stub mysqlsh: its own lines reach stdout as lines of their
# own, which initialize shows (only lines that start with "pihx-restore: ").

load ../helpers

LOAD="$REPO_ROOT/utils/lib/mysql/mysqlsh-load.sh"

setup() {
    mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/dump"
    # As the real mysqlsh does with --passwords-from-stdin: its prompt on stdout with no newline,
    # its messages on stderr. STUB_STATUS is its exit status.
    cat > "$BATS_TEST_TMPDIR/bin/mysqlsh" <<'EOF'
#!/bin/sh
cat > /dev/null
printf "Please provide the password for 'root@db:3306': "
echo "Loading DDL and Data from '/staging/dump' using 2 threads." >&2
exit "${STUB_STATUS:-0}"
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/mysqlsh"
}
teardown() { common_teardown; }

# Runs the loader with the stub, keeping only its stdout (Docker's log keeps the streams apart).
run_load() {
    run bash -c 'PATH="$1/bin:$PATH" MYSQL_HOST=db MYSQL_ROOT_PASSWORD=pw MYSQL_DATABASE=openmrs \
        MYSQL_USER=openmrs bash "$2" --dump-dir="$1/dump" --threads=2 \
        --progress-file="$1/progress.json" 2>/dev/null' _ "$BATS_TEST_TMPDIR" "$LOAD"
}

@test "the line after mysqlsh's password prompt starts a line of its own" {
    run_load
    assert_success
    assert_line 'pihx-restore: Loading the MySQL Shell dump with 2 threads'
    assert_line --regexp '^pihx-restore: Loaded in [0-9]+ min$'
}

@test "a failed load says so on a line of its own" {
    STUB_STATUS=1 run bash -c 'PATH="$1/bin:$PATH" MYSQL_HOST=db MYSQL_ROOT_PASSWORD=pw \
        MYSQL_DATABASE=openmrs MYSQL_USER=openmrs bash "$2" --dump-dir="$1/dump" --threads=2 \
        --progress-file="$1/progress.json" 2>&1' _ "$BATS_TEST_TMPDIR" "$LOAD"
    assert_failure
    assert_line "pihx-restore: error: util.loadDump failed; MySQL Shell's messages are in this container's log"
}
