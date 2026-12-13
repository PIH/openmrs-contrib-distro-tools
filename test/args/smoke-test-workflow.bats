#!/usr/bin/env bats
# execute-pihemr-smoke-tests.yml's db_image_tag input: it defaults to 5.6, reaches the Create instance step as
# OPENMRS_DB_IMAGE_TAG, and for an 8.4, 8.4.x or 8.4-<variant> tag the db-options step adds the option lines of utils/lib/mysql/8.4.options, prefixed OPENMRS_DB_OPT_, to
# $GITHUB_ENV (so the create step captures them), without the workflow holding the values itself.

load ../helpers

WORKFLOW=execute-pihemr-smoke-tests.yml

# Prints a field of the workflow, given a python expression over w (the parsed file).
workflow_value() { # <expression>
    runtime_python -c 'import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$REPO_ROOT/.github/workflows/$WORKFLOW" "$1"
}

# Runs the db-options step for a tag, the way the runner would: from a checkout directory holding
# .openmrs-contrib-distro-tools, with GITHUB_ENV set.
db_options() { # <tag>
    workflow_step_script "$WORKFLOW" smoke-test db-options > "$BATS_TEST_TMPDIR/step.sh"
    mkdir -p "$BATS_TEST_TMPDIR/ws"
    ln -sfn "$REPO_ROOT" "$BATS_TEST_TMPDIR/ws/.openmrs-contrib-distro-tools"
    : > "$BATS_TEST_TMPDIR/github-env"
    cd "$BATS_TEST_TMPDIR/ws"
    DB_IMAGE_TAG="$1" GITHUB_ENV="$BATS_TEST_TMPDIR/github-env" run bash "$BATS_TEST_TMPDIR/step.sh"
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

@test "an 8.4 tag adds every option of 8.4.options to GITHUB_ENV, prefixed OPENMRS_DB_OPT_" {
    db_options 8.4
    assert_success
    run cat "$BATS_TEST_TMPDIR/github-env"
    assert_output "$(sed -n 's/^[a-z]/OPENMRS_DB_OPT_&/p' "$REPO_ROOT/utils/lib/mysql/8.4.options")"
    assert_line "OPENMRS_DB_OPT_character_set_server=utf8mb3"
}

@test "5.6 adds nothing" {
    db_options 5.6
    assert_success
    run cat "$BATS_TEST_TMPDIR/github-env"
    assert_output ""
}

@test "the workflow doesn't hold the 8.4 option values itself" {
    run grep -E 'utf8mb3|NO_ZERO_DATE' "$REPO_ROOT/.github/workflows/$WORKFLOW"
    assert_failure
}

@test "an 8.4.x tag adds the same lines" {
    db_options 8.4.3
    assert_success
    run cat "$BATS_TEST_TMPDIR/github-env"
    assert_output "$(sed -n 's/^[a-z]/OPENMRS_DB_OPT_&/p' "$REPO_ROOT/utils/lib/mysql/8.4.options")"
}

@test "an 8.4 variant tag (8.4-oracle) adds the same lines" {
    db_options 8.4-oracle
    assert_success
    run cat "$BATS_TEST_TMPDIR/github-env"
    assert_output "$(sed -n 's/^[a-z]/OPENMRS_DB_OPT_&/p' "$REPO_ROOT/utils/lib/mysql/8.4.options")"
}

@test "another 8.x tag adds nothing: only 8.4 has a tested option set" {
    for tag in 8.0 8.40 8.41.0; do
        db_options "$tag"
        assert_success
        run cat "$BATS_TEST_TMPDIR/github-env"
        assert_output ""
    done
}
