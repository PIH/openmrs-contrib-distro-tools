#!/usr/bin/env bats
# execute-pihemr-smoke-tests.yml's db_image_tag input: it defaults to 5.6 and reaches the Create instance step as
# OPENMRS_DB_IMAGE_TAG. An 8.4 server gets its options from distro-tools by itself, so no step writes
# OPENMRS_DB_OPT_ variables to $GITHUB_ENV.
# Also its server-logs step: it saves the openmrs and openmrs-db logs for the artifact and warns about SQL error lines.

load ../helpers

WORKFLOW=execute-pihemr-smoke-tests.yml

# Prints a field of the workflow, given a python expression over w (the parsed file).
workflow_value() { # <expression>
    runtime_python -c 'import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$REPO_ROOT/.github/workflows/$WORKFLOW" "$1"
}

@test "declares db_image_tag as a string defaulting to 5.6" {
    run workflow_value "w[True]['workflow_call']['inputs']['db_image_tag']['type'], w[True]['workflow_call']['inputs']['db_image_tag']['default']"
    assert_output "('string', '5.6')"
}

@test "passes db_image_tag to the Create instance step as OPENMRS_DB_IMAGE_TAG" {
    run workflow_value "[s for s in w['jobs']['smoke-test']['steps'] if s.get('name') == 'Create instance'][0]['env']['OPENMRS_DB_IMAGE_TAG']"
    assert_output '${{ inputs.db_image_tag }}'
}

@test "keeps the 1G buffer pool setting" {
    run workflow_value "[s for s in w['jobs']['smoke-test']['steps'] if s.get('name') == 'Create instance'][0]['env']['OPENMRS_DB_OPT_innodb_buffer_pool_size']"
    assert_output '1G'
}

@test "no step writes OPENMRS_DB_OPT_ variables" {
    run workflow_value "[s.get('name') for s in w['jobs']['smoke-test']['steps'] if 'OPENMRS_DB_OPT_' in s.get('run', '')]"
    assert_output "[]"
}

# Runs the server-logs step against a stub openmrs-docker whose `compose logs <svc>` prints
# $BATS_TEST_TMPDIR/<svc>.out, from a checkout directory holding .openmrs-contrib-distro-tools.
server_logs() {
    workflow_step_script "$WORKFLOW" smoke-test server-logs > "$BATS_TEST_TMPDIR/step.sh"
    mkdir -p "$BATS_TEST_TMPDIR/ws/.openmrs-contrib-distro-tools/bin"
    cat > "$BATS_TEST_TMPDIR/ws/.openmrs-contrib-distro-tools/bin/openmrs-docker" <<'STUB'
#!/bin/sh
# <instance> compose logs --no-color <svc>
cat "$STUB_DIR/$5.out" 2>/dev/null
STUB
    chmod +x "$BATS_TEST_TMPDIR/ws/.openmrs-contrib-distro-tools/bin/openmrs-docker"
    : > "$BATS_TEST_TMPDIR/summary"
    cd "$BATS_TEST_TMPDIR/ws"
    STUB_DIR="$BATS_TEST_TMPDIR" INSTANCE_NAME=zl-ci LOG_DIR="$BATS_TEST_TMPDIR/ws/logs" \
        GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary" run bash "$BATS_TEST_TMPDIR/step.sh"
}

@test "the server-logs step runs even when the tests fail, and its logs are uploaded" {
    run workflow_value "[s for s in w['jobs']['smoke-test']['steps'] if s.get('id') == 'server-logs'][0]['if']"
    assert_output 'always()'
    run workflow_value "[s for s in w['jobs']['smoke-test']['steps'] if s.get('name') == 'Upload smoke test results'][0]['with']['path']"
    assert_output --partial '/smoke-test-logs'
}

@test "server-logs keeps both services' logs and warns about SQL errors, without failing" {
    printf 'INFO - started\nERROR - JDBCExceptionReporter: Data too long for column '"'"'value_text'"'"' at row 1\n' > "$BATS_TEST_TMPDIR/openmrs.out"
    printf "[Warning] Incorrect datetime value: '0000-00-00' for column 'date_changed'\n" > "$BATS_TEST_TMPDIR/openmrs-db.out"
    server_logs
    assert_success
    assert_output --partial '::warning title=SQL errors in the server log::2 line(s)'
    run cat "$BATS_TEST_TMPDIR/ws/logs/openmrs.log"
    assert_line 'INFO - started'
    run cat "$BATS_TEST_TMPDIR/ws/logs/sql-errors.txt"
    assert_line --partial 'Data too long'
    assert_line --partial 'Incorrect datetime value'
    run cat "$BATS_TEST_TMPDIR/summary"
    assert_line '### SQL errors in the server log (2 lines)'
}

@test "server-logs with clean logs warns about nothing and leaves no sql-errors.txt" {
    printf 'INFO - started\n' > "$BATS_TEST_TMPDIR/openmrs.out"
    printf 'ready for connections\n' > "$BATS_TEST_TMPDIR/openmrs-db.out"
    server_logs
    assert_success
    refute_output --partial '::warning'
    [ ! -e "$BATS_TEST_TMPDIR/ws/logs/sql-errors.txt" ]
    [ -s "$BATS_TEST_TMPDIR/ws/logs/openmrs-db.log" ]
}
