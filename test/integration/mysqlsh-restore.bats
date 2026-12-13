#!/usr/bin/env bats
# initialize --from a directory with an openmrs-db.mysqlsh entry (a MySQL Shell dump directory, or a
# .tar of one): what restore/prepare refuses before any volume exists (an instance MySQL Shell can't
# load into, an entry that isn't one dump).

load ../helpers

setup_file() {
    export SRC_DB="$(file_res src)"
    start_source_db "$SRC_DB"
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() {
    [ -n "${NAME:-}" ] && remove_test_instance "$NAME"
    common_teardown
}

# Dumps <schemas> (default openmrs) of the server in <source container> with MySQL Shell's
# util.dumpSchemas into <out dir>, under the current directory: MYSQL_CLIENT_IMAGE's mysqlsh, on the
# source's network, as the caller, the root password on stdin.
mysqlsh_dump() { # <source container> <out dir> [schemas...]
    local src=$1 out=$2 schemas; shift 2
    [ $# -gt 0 ] || set -- openmrs
    schemas=$(printf "'%s'," "$@")
    printf '%s\n' openmrs | docker run --rm -i --network "container:$src" --user "$(id -u):$(id -g)" \
        -e MYSQLSH_USER_CONFIG_HOME=/tmp -v "$PWD:/out" --entrypoint mysqlsh "$MYSQL_CLIENT_IMAGE" \
        --js --passwords-from-stdin --uri root@127.0.0.1:3306 \
        -e "util.dumpSchemas([${schemas%,}], '/out/$out', {threads: 2})"
}

# Initializes a new instance <create command> (create_instance, create_instance_84) from <path> as
# its openmrs-db.mysqlsh entry (a directory) or openmrs-db.mysqlsh.tar.
restore_mysqlsh() { # <path> <create command>
    local entry=openmrs-db.mysqlsh
    case $1 in *.tar) entry=$entry.tar ;; esac
    NAME="$(instance)"
    "$2" "$NAME" --services=openmrs-db
    run_initialize "$NAME" --from "$(from_folder "$entry" "$1")"
}

instance_volumes() { docker volume ls -q --filter "name=^${NAME}_"; }

@test "a 5.6 instance refuses a MySQL Shell dump before creating anything" {
    mysqlsh_dump "$SRC_DB" dump >/dev/null 2>&1
    [ -f dump/@.json ]
    restore_mysqlsh dump create_instance
    assert_failure
    assert_output --partial 'load only into MySQL 5.7 or later'
    run instance_volumes
    assert_output ''
}

@test "a directory without @.json is refused" {
    mkdir notadump && echo x > notadump/f
    restore_mysqlsh notadump create_instance_84
    assert_failure
    assert_output --partial "isn't a MySQL Shell dump"
    run instance_volumes
    assert_output ''
}

@test "a .tar holding two dumps is refused before creating anything" {
    mysqlsh_dump "$SRC_DB" one >/dev/null 2>&1
    mysqlsh_dump "$SRC_DB" two >/dev/null 2>&1
    [ -f one/@.json ] && [ -f two/@.json ]
    tar cf two-dumps.tar one two
    restore_mysqlsh two-dumps.tar create_instance_84
    assert_failure
    assert_output --partial 'holds more than one MySQL Shell dump'
    run instance_volumes
    assert_output ''
}
