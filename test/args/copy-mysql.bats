#!/usr/bin/env bats
# copy-mysql input handling and refusals, with a stub `docker` standing in for the source container.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir stub
    # STUB_RUNNING: the source's State.Running. STUB_EXISTING: the one container --name may find, with
    # STUB_LABEL as its org.pih.copy-of label. STUB_VERSION: what the source's select version() says.
    cat > stub/docker <<'STUB'
#!/bin/bash
case "$1 $2" in
    "container inspect")
        name=${*: -1}
        case "$name" in
            src) echo "${STUB_RUNNING:-true}" ;;
            "${STUB_EXISTING:-none}") echo "${STUB_LABEL:-}" ;;
            *) exit 1 ;;
        esac ;;
    exec\ *)
        if [[ " $* " == *" sh -c "* ]]; then printf 'mysql\nmysqldump\n'; else echo "${STUB_VERSION:-5.6.51}"; fi ;;
    *) echo "unexpected docker $*" >&2; exit 99 ;;
esac
STUB
    chmod +x stub/docker
    export PATH="$BATS_TEST_TMPDIR/stub:$PATH"
    export MYSQL_PASSWORD=x
}
teardown() { PATH=${PATH#"$BATS_TEST_TMPDIR/stub:"}; common_teardown; }

copy() { "$UTILS/copy-mysql.sh" --from=src --name=new --port=3307 --password-file=pw "$@"; }

@test "requires --from, --name, --port and --password-file" {
    run "$UTILS/copy-mysql.sh" --name=n --port=3307 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--from is required'
    run "$UTILS/copy-mysql.sh" --from=src --port=3307 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--name is required'
    run "$UTILS/copy-mysql.sh" --from=src --name=n --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--port is required'
    run "$UTILS/copy-mysql.sh" --from=src --name=n --port=3307
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--password-file is required'
}

@test "rejects an unknown argument" {
    run copy --bogus
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'unknown argument: --bogus'
}

@test "rejects a non-numeric or out-of-range port" {
    run "$UTILS/copy-mysql.sh" --from=src --name=n --port=abc --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--port must be'
    run "$UTILS/copy-mysql.sh" --from=src --name=n --port=70000 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial '--port must be'
}

@test "needs MYSQL_PASSWORD" {
    run env -u MYSQL_PASSWORD -u MYSQL_ROOT_PASSWORD "$UTILS/copy-mysql.sh" --from=src --name=n --port=3307 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'MYSQL_PASSWORD must be set'
}

@test "refuses an image whose version is neither 8.4 nor the source's, without --options-file" {
    run copy --image=mysql:9.1
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'no tested options for'
}

@test "refuses an image with no tag" {
    run copy --image=mysql
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'needs a tag'
}

@test "accepts 8.4 and the source's own version" {
    run copy --image=mysql:8.4.3
    assert_success
    run copy --image=mysql:5.6.51
    assert_success
}

@test "accepts another version with --options-file" {
    : > opts.cnf
    run copy --image=mysql:9.1 --options-file=opts.cnf
    assert_success
}

@test "refuses latest, a digest, a bare name and a non-version tag" {
    for image in mysql:latest mysql:8 mysql@sha256:abc mysql:8.4@sha256:abc mysql; do
        run copy --image=$image
        assert_failure
        assert_equal "$status" 2
    done
    run copy --image=mysql:latest
    assert_output --partial 'must be a version'
}

@test "refuses a stopped source" {
    STUB_RUNNING=false run copy
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'is not running: start it first'
}

@test "refuses an existing --name without --replace" {
    STUB_EXISTING=new run copy
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'already exists'
}

@test "with --replace, refuses an existing container that is not a copy of the source" {
    STUB_EXISTING=new STUB_LABEL= run copy --replace
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'not a copy of'
    STUB_EXISTING=new STUB_LABEL=other run copy --replace
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'not a copy of'
}

@test "with --replace, accepts an existing copy of the source" {
    STUB_EXISTING=new STUB_LABEL=src run copy --replace
    assert_success
}

@test "is listed by openmrs-utils" {
    run "$BIN/openmrs-utils"
    assert_output --partial copy-mysql
}
