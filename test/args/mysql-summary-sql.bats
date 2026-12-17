#!/usr/bin/env bats
# utils/lib/mysql/summary.sh and sql.sh, which follow the server's layered options: summary reads a
# stopped volume with the flags server-options.sh gives in a throwaway container of the instance's
# image (values passed by name, never on a command line), and sql sets the mysql client's character
# set from the server's own @@character_set_server. Run with host bash and a stub docker that logs
# its command lines to docker.log.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir -p bin tree/utils/lib tree/services/svc/options
    # a copy of the toolkit, so summary.sh finds its fingerprint.sh (a stub that prints its arguments)
    cp -r "$REPO_ROOT/utils/lib/mysql" tree/utils/lib/mysql
    printf '#!/bin/sh\nprintf "fingerprint %%s\\n" "$@"\n' > tree/utils/fingerprint.sh
    printf '#!/bin/sh\nexit 0\n' > tree/utils/wait-for-healthy.sh
    chmod +x tree/utils/fingerprint.sh tree/utils/wait-for-healthy.sh
    cat > bin/docker <<'STUB'
#!/bin/bash
echo "$*" >> "$BATS_TEST_TMPDIR/docker.log"
case "$1" in
    volume) exit 0 ;;
    inspect) echo false ;;
    run) [ -z "${STUB_RUN_FAIL:-}" ] || { echo "server-options: broken" >&2; exit 2; }
         printf '%s\n' '--sql-mode=NO_ENGINE_SUBSTITUTION' '--skip-name-resolve' ;;
    exec) case "$*" in
              *'SELECT @@character_set_server'*)
                  # the password must come from the environment, not the command line
                  [ -n "${MYSQL_PWD+x}" ] || exit 9
                  echo "${STUB_CHARSET-utf8mb4}" ;;
          esac ;;
    ps) ;;
esac
exit 0
STUB
    chmod +x bin/docker
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    export PIHX_TOOLS="$BATS_TEST_TMPDIR/tree" PIHX_INSTANCE_DIR="$BATS_TEST_TMPDIR" PIHX_INSTANCE=inst
    export SERVICE_NAME=inst COMPOSE_PROJECT_NAME=inst
    SUMMARY="$BATS_TEST_TMPDIR/tree/utils/lib/mysql/summary.sh"
    SQL="$BATS_TEST_TMPDIR/tree/utils/lib/mysql/sql.sh"
}
teardown() { common_teardown; }

summary() { # [more arguments]
    run "$SUMMARY" --container=c --volume=v --image=img:1 --database=db --opt-prefix=SVC_OPT_ \
        --service-options="$BATS_TEST_TMPDIR/tree/services/svc/options" "$@"
}

@test "summary of a stopped volume passes the layered flags as --server-opt, values not on any docker command line" {
    SVC_OPT_secret_option=hunter2 summary
    assert_success
    assert_line 'fingerprint --server-opt=--sql-mode=NO_ENGINE_SUBSTITUTION'
    assert_line 'fingerprint --server-opt=--skip-name-resolve'
    # the throwaway container gets both directories and the variable names, not their values
    run grep '^run ' docker.log
    assert_output --partial "-v $BATS_TEST_TMPDIR/tree/utils/lib/mysql:/pihx-mysql:ro"
    assert_output --partial "-v $BATS_TEST_TMPDIR/tree/services/svc/options:/pihx-mysql-service:ro"
    assert_output --partial "-e SVC_OPT_secret_option"
    assert_output --partial "--network none"
    assert_output --partial "img:1 /pihx-mysql/server-options.sh --detect --service-options=/pihx-mysql-service --prefix=SVC_OPT_"
    run grep -c hunter2 docker.log
    assert_output 0
}

@test "summary fails with the options' message, without fingerprinting, when server-options.sh fails" {
    STUB_RUN_FAIL=1 summary
    assert_failure
    assert_output --partial "server-options: broken"
    assert_output --partial "the server's options could not be read"
    refute_output --partial fingerprint
}

@test "summary requires --service-options" {
    run "$SUMMARY" --container=c --volume=v --image=img:1 --database=db --opt-prefix=SVC_OPT_
    assert_failure 2
    assert_output --partial "--service-options is required"
}

@test "sql sets the client's character set from the server's" {
    run env MYSQL_ROOT_PASSWORD=rootpw STUB_CHARSET=latin1 "$SQL" --service=svc \
        --volume=v --database=db --password-var=SVC_PASSWORD -- <<< "select 1"
    assert_success
    run grep -- '--default-character-set=latin1' docker.log
    assert_success
    # asked of the server as root, the password only in the environment
    run grep 'SELECT @@character_set_server' docker.log
    assert_output --partial "-e MYSQL_PWD"
    refute_output --partial rootpw
    run grep -c rootpw docker.log
    assert_output 0
}

@test "sql has no --opt-prefix" {
    run env MYSQL_ROOT_PASSWORD=rootpw "$SQL" --service=svc --volume=v --database=db \
        --opt-prefix=X_ --password-var=SVC_PASSWORD -- <<< "select 1"
    assert_failure
    assert_output --partial "unknown argument: --opt-prefix=X_"
}
