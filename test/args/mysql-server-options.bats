#!/usr/bin/env bats
# utils/lib/mysql/server-options.sh: the layered options files (toolkit and service, base, engine,
# engine-version) and the service's <PREFIX><option> variables, last layer winning. Run with the test runner's bash,
# a copy of the script next to a temporary toolkit options/ directory, and stub servers for --detect.

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    mkdir -p toolkit/options service bin
    cp "$REPO_ROOT/utils/lib/mysql/server-options.sh" toolkit/server-options.sh
    SCRIPT="$BATS_TEST_TMPDIR/toolkit/server-options.sh"
}
teardown() { common_teardown; }

# opts [args...]: runs the script with only the stub binaries and the given environment.
opts() {
    run env -i PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" "${ENV_VARS[@]}" bash "$SCRIPT" "$@"
}
ENV_VARS=()

stub_server() { # <name> <version output>
    printf '#!/bin/sh\necho "%s"\n' "$2" > "bin/$1"
    chmod +x "bin/$1"
}

@test "base only" {
    echo 'a=1' > toolkit/options/base.options
    opts --engine=mysql --version=8.4
    assert_success
    assert_output '--a=1'
}

@test "service base beats toolkit base" {
    echo 'a=1' > toolkit/options/base.options
    echo 'a=2' > service/base.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_output '--a=2'
}

@test "engine layer beats both bases" {
    echo 'a=2' > service/base.options
    echo 'a=3' > toolkit/options/mysql.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_output '--a=3'
}

@test "version layer beats engine layer; service beats toolkit at one level" {
    echo 'a=3' > service/mysql.options
    echo 'a=4' > toolkit/options/mysql-8.4.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_output '--a=4'
    echo 'a=5' > service/mysql-8.4.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_output '--a=5'
}

@test "env beats every file; an empty value is a bare flag" {
    echo 'a=1' > service/mysql-8.4.options
    ENV_VARS=(X_a=6 X_b=)
    opts --service-options=service --prefix=X_ --engine=mysql --version=8.4
    assert_output $'--a=6\n--b'
}

@test "other engine's and version's files are ignored" {
    echo 'a=1' > toolkit/options/mariadb.options
    echo 'b=1' > toolkit/options/mysql-5.6.options
    echo 'c=1' > service/mariadb-8.4.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_success
    assert_output ''
}

@test "detect mysql 8.4" {
    stub_server mysqld '/usr/sbin/mysqld  Ver 8.4.3 for Linux on x86_64 (MySQL Community Server - GPL)'
    echo 'a=1' > toolkit/options/mysql-8.4.options
    opts --detect
    assert_output '--a=1'
}

@test "detect mariadb via mysqld" {
    stub_server mysqld 'mysqld  Ver 10.6.18-MariaDB-ubu2004 for debian-linux-gnu on x86_64 (mariadb.org binary distribution)'
    echo 'a=1' > toolkit/options/mariadb-10.6.options
    echo 'b=1' > toolkit/options/mysql-10.6.options
    opts --detect
    assert_output '--a=1'
}

@test "detect mariadbd" {
    stub_server mariadbd 'mariadbd  Ver 11.4.2-MariaDB-ubu2404 for debian-linux-gnu on x86_64 (mariadb.org binary distribution)'
    stub_server mysqld 'mysqld  Ver 8.4.3 for Linux'
    echo 'a=1' > toolkit/options/mariadb-11.4.options
    echo 'b=1' > toolkit/options/mysql-8.4.options
    opts --detect
    assert_output '--a=1'
}

@test "an unparsable version: base layers and env only, and the log says so" {
    stub_server mysqld garbage
    echo 'a=1' > toolkit/options/base.options
    echo 'b=1' > toolkit/options/mysql.options
    ENV_VARS=(X_c=3)
    opts --detect --log --prefix=X_
    assert_success
    assert_line '--a=1'
    assert_line '--c=3'
    refute_line '--b=1'
    assert_output --partial 'engine and version layers skipped'
}

@test "dash and underscore are one option" {
    echo 'sql-mode=A' > toolkit/options/base.options
    echo 'sql_mode=B' > service/base.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_output '--sql-mode=B'
}

@test "a value with = and commas is passed whole" {
    printf 'init_connect=SET NAMES utf8\nsql_mode=A,B\n' > toolkit/options/base.options
    opts --engine=mysql --version=8.4
    assert_output $'--init-connect=SET NAMES utf8\n--sql-mode=A,B'
}

@test "a malformed line is refused, naming the file and line" {
    echo 'oops' > service/base.options
    opts --service-options=service --engine=mysql --version=8.4
    assert_failure 2
    assert_output --partial 'base.options:1'
}

@test "comments and blank lines are ignored" {
    printf '# why\n\na=1\n   \n# b=2\n' > toolkit/options/base.options
    opts --engine=mysql --version=8.4
    assert_success
    assert_output '--a=1'
}

@test "no service directory and no prefix works" {
    opts --engine=mariadb --version=11.4
    assert_success
    assert_output ''
}

@test "bad arguments exit 2" {
    opts --bogus
    assert_failure 2
    opts --engine=mysql
    assert_failure 2
    opts --engine=oracle --version=8.4
    assert_failure 2
}

@test "the log names files, not values" {
    echo 'a=1' > toolkit/options/base.options
    echo 'a=2' > service/mysql-8.4.options
    ENV_VARS=(X_a=secretvalue)
    opts --service-options=service --prefix=X_ --engine=mysql --version=8.4 --log
    assert_success
    assert_output --partial 'toolkit base.options'
    assert_output --partial 'service mysql-8.4.options'
    assert_output --partial '1 X_ variable'
    # The value is only on stdout, so look at stderr alone.
    run --separate-stderr env -i PATH="/usr/bin:/bin" X_a=secretvalue bash "$SCRIPT" \
        --service-options=service --prefix=X_ --engine=mysql --version=8.4 --log
    [[ "$stderr" != *secretvalue* ]]
}

@test "the shipped files: openmrs-db on mysql 8.4 gives exactly today's 10 options" {
    # Order: base (service), then the 8.4 layers (toolkit before service).
    run env -i PATH=/usr/bin:/bin bash "$REPO_ROOT/utils/lib/mysql/server-options.sh" \
        --service-options="$REPO_ROOT/services/openmrs-db/options" --engine=mysql --version=8.4
    assert_success
    assert_output "$(cat <<'OUT'
--character-set-server=utf8mb3
--collation-server=utf8mb3_general_ci
--max-allowed-packet=1G
--innodb-buffer-pool-size=1G
--net-read-timeout=3600
--net-write-timeout=3600
--log-bin-trust-function-creators=1
--optimizer-search-depth=0
--binlog-expire-logs-seconds=604800
--sql-mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION
OUT
)"
}

@test "the shipped files: openmrs-db on mysql 5.6 gives exactly today's seven" {
    run env -i PATH=/usr/bin:/bin bash "$REPO_ROOT/utils/lib/mysql/server-options.sh" \
        --service-options="$REPO_ROOT/services/openmrs-db/options" --engine=mysql --version=5.6
    assert_success
    assert_output "$(cat <<'OUT'
--character-set-server=utf8
--collation-server=utf8_general_ci
--max-allowed-packet=1G
--innodb-buffer-pool-size=1G
--net-read-timeout=3600
--net-write-timeout=3600
--log-bin-trust-function-creators=1
OUT
)"
}

@test "an explicit version must be <major>.<minor>" {
    opts --engine=mysql --version=8
    assert_failure 2
    opts --engine=mysql --version=8.4.3
    assert_failure 2
    opts --engine=mysql --version=x.y
    assert_failure 2
}

@test "a prefix must be uppercase, digits and _, ending in _" {
    opts --prefix=X --engine=mysql --version=8.4
    assert_failure 2
    opts --prefix=x_ --engine=mysql --version=8.4
    assert_failure 2
    opts --prefix=OPENMRS_DB_OPT_ --engine=mysql --version=8.4
    assert_success
}

@test "a variable value with a newline is refused, naming the variable not the value" {
    ENV_VARS=(X_a=$'one\ntwosecret')
    opts --prefix=X_ --engine=mysql --version=8.4
    assert_failure 2
    assert_output --partial 'X_a'
    refute_output --partial secret
}

@test "indented comments and option lines are read" {
    printf '   # b=2\n\t# c=3\n  a=1\n' > toolkit/options/base.options
    opts --engine=mysql --version=8.4
    assert_success
    assert_output '--a=1'
}

@test "the log gives the engine and version, and joins files with commas" {
    echo 'a=1' > toolkit/options/base.options
    echo 'a=2' > service/base.options
    opts --service-options=service --engine=mariadb --version=11.4 --log
    assert_output --partial 'server options for mariadb 11.4: toolkit base.options, service base.options'
}
