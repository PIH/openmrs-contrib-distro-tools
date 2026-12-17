#!/usr/bin/env bats
# copy-mysql input handling, refusals, the commands it runs and its cleanup, with a stub `docker`
# standing in for the source container, the copy and the containers that dump and load.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir stub
    # Every call's arguments go to STUB_LOG.
    # STUB_RUNNING: the source's State.Running. STUB_EXISTING: the one container --name may find, with
    # STUB_LABEL as its org.pih.copy-of label and STUB_MOUNT as the source of its /var/lib/mysql.
    # STUB_VERSION: what the source's select version() says. STUB_TZ: the source's TZ (empty: none).
    # STUB_FAIL_LOAD: the MySQL Shell load (or, for a 5.6 copy, the import) fails.
    # STUB_HANG_LOAD: the MySQL Shell load waits a minute, after touching $STUB_LOG.hang.
    cat > stub/docker <<'STUB'
#!/bin/bash
echo "$*" >> "$STUB_LOG"
name=${*: -1}
case "$1" in
    container)
        case "$4" in
            *State.Running*) [ "$name" = src ] || exit 1; echo "${STUB_RUNNING:-true}" ;;
            *Config.Env*) [ "$name" = src ] || exit 1; printf 'PATH=/usr/bin\nMYSQL_ROOT_PASSWORD=env-secret\n'
                          [ -z "${STUB_TZ-Africa/Freetown}" ] || echo "TZ=${STUB_TZ-Africa/Freetown}" ;;
            *Mounts*) [ "$name" = "${STUB_EXISTING:-none}" ] || exit 1; echo "${STUB_MOUNT:-}" ;;
            *copy-of*) [ "$name" = "${STUB_EXISTING:-none}" ] || exit 1; echo "${STUB_LABEL:-}" ;;
            *) exit 1 ;;
        esac ;;
    exec)
        if [[ " $* " == *" sh -c "* ]]; then printf 'mysql\nmysqldump\n'; exit 0; fi
        in=''
        [[ " $* " != *" -i "* ]] || in=$(cat)
        case "$in" in
            *VERSION*) echo "${STUB_VERSION:-5.6.51}" ;;
            *innodb_buffer_pool_size*) echo 134217728 ;;
        esac
        case " $* " in *" mysqldump "*) echo '-- a dump' ;; esac
        if [ -n "${STUB_FAIL_LOAD:-}" ] && [[ " $* " == *" new mysql "* ]] && [[ " $* " != *" -N "* ]]; then exit 1; fi ;;
    run)
        [[ " $* " != *" -i "* ]] || cat > /dev/null
        case " $* " in
            *" --name new "*) echo 0123456789ab ;;
            *mysqlsh-load.sh*) if [ -n "${STUB_HANG_LOAD:-}" ]; then touch "$STUB_LOG.hang"; sleep 60; fi
                               echo "stub MySQL Shell message"
                               [ -z "${STUB_FAIL_LOAD:-}" ] || exit 1 ;;
        esac ;;
    inspect)
        case "$*" in
            *Healthcheck*) echo CMD-SHELL ;;
            *State.Status*) echo running ;;
            *Health.Status*) echo healthy ;;
            *StartedAt*) echo 2026-01-01T00:00:00Z ;;
        esac ;;
    rm|stop|start) ;;
    *) echo "unexpected docker $*" >&2; exit 99 ;;
esac
STUB
    chmod +x stub/docker
    export PATH="$BATS_TEST_TMPDIR/stub:$PATH"
    export STUB_LOG="$BATS_TEST_TMPDIR/docker.log"
    export MYSQL_PASSWORD=x
}
teardown() { PATH=${PATH#"$BATS_TEST_TMPDIR/stub:"}; common_teardown; }

copy() { "$UTILS/copy-mysql.sh" --from=src --name=new --port=3307 --password-file=pw "$@"; }
# What a successful copy leaves, so the next one in the same test isn't refused.
forget_copy() { rm -rf new-data pw "$STUB_LOG"; }
# The `docker run` line that starts the copy.
run_line() { grep -E -- '^run .*--name new ' "$STUB_LOG"; }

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
    forget_copy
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

@test "refuses --name equal to --from" {
    run copy --name=src
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'is the source'
    [ ! -s "$STUB_LOG" ] || refute grep -E '^(run|rm|stop) ' "$STUB_LOG"
}

@test "refuses an existing --password-file without --replace, and overwrites it with" {
    echo old > pw
    run copy
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'pw already exists'
    assert_equal "$(cat pw)" old
    run copy --replace
    assert_success
    refute [ "$(cat pw)" = old ]
}

@test "refuses an existing data directory that isn't the replaced copy's" {
    mkdir new-data
    run copy
    assert_failure
    assert_equal "$status" 2
    assert_output --partial 'new-data already exists'
    STUB_EXISTING=new STUB_LABEL=src STUB_MOUNT=/elsewhere run copy --replace
    assert_failure
    assert_equal "$status" 2
    STUB_EXISTING=new STUB_LABEL=src STUB_MOUNT="$BATS_TEST_TMPDIR/new-data" run copy --replace
    assert_success
}

@test "starts the copy on 127.0.0.1 only, labelled, with the source's TZ, and prints one result line" {
    run --separate-stderr copy
    assert_success
    assert_output --regexp '^copied src \(5\.6\.51\) to new \(mysql:8\.4\) on 127\.0\.0\.1:3307 in [0-9]+s$'
    run run_line
    assert_success
    assert_output --partial ' -p 127.0.0.1:3307:3306 '
    assert_output --partial ' --label org.pih.copy-of=src '
    assert_output --partial ' -e TZ=Africa/Freetown '
    assert_output --partial ' -e MYSQL_ROOT_PASSWORD '
    assert_output --partial "$BATS_TEST_TMPDIR/new-data:/var/lib/mysql"
}

@test "sets no TZ when the source has none" {
    STUB_TZ= run copy
    assert_success
    run run_line
    refute_output --partial 'TZ='
}

@test "an 8.4 copy gets the toolkit's and openmrs-db's 8.4 options, no binary log and fsync; the buffer pool is the source's unless given" {
    run copy
    assert_success
    run run_line
    assert_output --partial ' --max-allowed-packet=1G '
    assert_output --partial ' --sql-mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION '
    assert_output --partial ' --optimizer-search-depth=0 '
    assert_output --partial ' --character-set-server=utf8mb3 '
    # The buffer pool: once, last of the options, and the source's.
    assert_equal "$(grep -o -- '--innodb-buffer-pool-size' <<< "$output" | wc -l)" 1
    assert_output --partial ' --innodb-buffer-pool-size=134217728 --disable-log-bin'
    assert_output --partial ' --disable-log-bin'
    assert_output --partial ' --innodb-flush-method=fsync'
    # Dumped and loaded with MySQL Shell.
    run grep -c 'mysqlsh' "$STUB_LOG"
    assert_success
    run grep -- 'mysqlsh-load.sh' "$STUB_LOG"
    assert_success
    forget_copy
    run copy --buffer-pool=4G
    assert_success
    run run_line
    assert_output --partial ' --innodb-buffer-pool-size=4G'
}

@test "a 5.6 copy gets openmrs-db's base options and no 8.4 ones" {
    run copy --image=mysql:5.6
    assert_success
    run run_line
    assert_output --partial ' --character-set-server=utf8 '
    assert_output --partial ' --max-allowed-packet=1G '
    refute_output --partial 'disable-log-bin'
    refute_output --partial 'utf8mb3'
    refute_output --partial 'optimizer-search-depth'
    refute_output --partial 'sql-mode'
    run grep -- ' mysqldump -u' "$STUB_LOG"
    assert_success
    run grep -- 'mysqlsh' "$STUB_LOG"
    assert_failure
}

@test "puts no password on any docker command line, and writes the copy's in a 0600 file" {
    MYSQL_PASSWORD=Source-Secret-9 run copy
    assert_success
    assert_equal "$(stat -c %a pw)" 600
    [ -n "$(cat pw)" ]
    run grep -F -- "$(cat pw)" "$STUB_LOG"
    assert_failure
    run grep -F -- Source-Secret-9 "$STUB_LOG"
    assert_failure
    run grep -F -- env-secret "$STUB_LOG"
    assert_failure
}

@test "a failed load removes the copy it made, and never stops or removes the source" {
    STUB_FAIL_LOAD=1 run copy
    assert_failure
    assert_equal "$status" 1
    assert_output --partial 'error:'
    assert_output --partial 'new-load.log'
    grep -q 'stub MySQL Shell message' new-load.log
    assert_equal "$(stat -c %a new-load.log)" 600
    run grep -x -- 'rm -f new' "$STUB_LOG"
    assert_success
    run grep -E -- '^(rm|stop|kill|restart|start)( .*)? src$' "$STUB_LOG"
    assert_failure
    [ ! -e new-data ]
    [ ! -e pw ]
    rm -f new-load.log
    STUB_FAIL_LOAD=1 run copy --image=mysql:5.6
    assert_failure
    run grep -E -- '^(rm|stop|kill|restart|start)( .*)? src$' "$STUB_LOG"
    assert_failure
    [ ! -e new-data ]
}

@test "Ctrl-C removes the copy it made, and never stops or removes the source" {
    # Job control gives the run its own process group, which gets SIGINT as a terminal's Ctrl-C
    # sends it. A background job starts with SIGINT ignored, which a script can't trap: env puts
    # it back to its default.
    set -m
    STUB_HANG_LOAD=1 env --default-signal=INT "$UTILS/copy-mysql.sh" --from=src --name=new --port=3307 \
        --password-file=pw > out.txt 2>&1 &
    pid=$!
    set +m
    for _ in $(seq 100); do [ -e "$STUB_LOG.hang" ] && break; sleep 0.1; done
    [ -e "$STUB_LOG.hang" ]
    kill -INT -- "-$pid"
    status=0
    wait "$pid" || status=$?
    assert_equal "$status" 130
    run grep -x -- 'rm -f new' "$STUB_LOG"
    assert_success
    run grep -E -- '^(rm|stop|kill|restart|start)( .*)? src$' "$STUB_LOG"
    assert_failure
    [ ! -e new-data ]
    [ ! -e pw ]
}

@test "with --options-file no layered option is passed; the buffer pool still is, once" {
    echo 'sql_mode=ANSI' > opts.cnf
    run copy --options-file=opts.cnf
    assert_success
    run run_line
    refute_output --partial 'sql-mode'
    refute_output --partial 'character-set-server'
    refute_output --partial 'max-allowed-packet'
    assert_equal "$(grep -o -- '--innodb-buffer-pool-size' <<< "$output" | wc -l)" 1
    assert_output --partial ' --innodb-buffer-pool-size=134217728 --disable-log-bin --innodb-flush-method=fsync'
}

@test "refuses, with nothing made, when the layered options can't be read" {
    mkdir -p tree
    cp -r "$UTILS" tree/utils
    cp -r "$UTILS/../services" tree/services
    printf '#!/bin/bash\necho "stub: bad options" >&2\nexit 2\n' > tree/utils/lib/mysql/server-options.sh
    run tree/utils/copy-mysql.sh --from=src --name=new --port=3307 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial "can't read the server options"
    [ ! -e new-data ]
    [ ! -e pw ]
    run grep -E '^(run|rm|stop|start) ' "$STUB_LOG"
    assert_failure
}

@test "refuses, with nothing made, when services/openmrs-db/options is missing" {
    mkdir -p tree
    cp -r "$UTILS" tree/utils
    run tree/utils/copy-mysql.sh --from=src --name=new --port=3307 --password-file=pw
    assert_failure
    assert_equal "$status" 2
    assert_output --partial "services/openmrs-db/options is missing"
    [ ! -e new-data ]
    [ ! -e pw ]
    run grep -E '^(run|rm|stop|start) ' "$STUB_LOG"
    assert_failure
}
