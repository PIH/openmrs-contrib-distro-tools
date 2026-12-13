#!/usr/bin/env bats
# utils/lib/mysql/import/hand-routines-to-account.sh, with a stub mysql that records each query and
# finds nothing to hand over: which definers it looks for, by server version and
# HAND_OVER_ORPHANED_DEFINERS.

load ../helpers

HAND_OVER="$REPO_ROOT/utils/lib/mysql/import/hand-routines-to-account.sh"

setup() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    # STUB_VERSION answers SELECT VERSION(); every other query finds nothing.
    cat > "$BATS_TEST_TMPDIR/bin/mysql" <<'STUB'
#!/bin/sh
for arg; do query=$arg; done
printf '%s\n--\n' "$query" >> "$QUERIES"
case "$query" in *'SELECT VERSION()'*) echo "$STUB_VERSION" ;; esac
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/mysql"
}
teardown() { common_teardown; }

run_hand_over() { # <version> [orphans]
    run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" QUERIES="$BATS_TEST_TMPDIR/queries" \
        STUB_VERSION="$1" HAND_OVER_ORPHANED_DEFINERS="${2:-}" MYSQL_ROOT_PASSWORD=pw \
        MYSQL_DATABASE=openmrs MYSQL_USER=openmrs MYSQL_HOST=db bash "$HAND_OVER"
}

# The query that lists the routines' and triggers' definers, and the one that lists views.
routines_query() { awk -v RS='\n--\n' '/information_schema.routines/' "$BATS_TEST_TMPDIR/queries"; }
views_query() { awk -v RS='\n--\n' '/SELECT table_name FROM information_schema.views/' "$BATS_TEST_TMPDIR/queries"; }

@test "8.x: root@localhost's routines and triggers, and no views" {
    run_hand_over 8.4.5
    assert_success
    run routines_query
    assert_output --partial "definer = 'root@localhost'"
    refute_output --partial 'NOT IN'
    run views_query
    assert_output ''
}

@test "8.x with orphans: root@localhost's routines and triggers or orphans', and only orphaned views" {
    run_hand_over 8.4.5 1
    assert_success
    run routines_query
    assert_output --partial "definer = 'root@localhost'"
    assert_output --partial 'NOT IN'
    run views_query
    assert_output --partial 'NOT IN'
    refute_output --partial 'root@localhost'
}

@test "5.7: nothing without orphans (no SYSTEM_USER rule)" {
    run_hand_over 5.7.44
    assert_success
    run grep -c 'information_schema' "$BATS_TEST_TMPDIR/queries"
    assert_output 0
}

@test "5.7 with orphans: orphaned routines, triggers and views, never root@localhost's" {
    run_hand_over 5.7.44-log 1
    assert_success
    run routines_query
    assert_output --partial 'NOT IN'
    refute_output --partial "definer = 'root@localhost'"
    run views_query
    assert_output --partial 'NOT IN'
}

@test "MariaDB: nothing, with orphans or without" {
    run_hand_over 10.11.6-MariaDB 1
    assert_success
    run grep -c 'information_schema' "$BATS_TEST_TMPDIR/queries"
    assert_output 0
}
