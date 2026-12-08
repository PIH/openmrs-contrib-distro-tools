#!/usr/bin/env bats
# openmrs-db-accounts makes sure the accounts declared as OPENMRS_DB_ACCOUNT_<ID>_* exist, on every
# start and before services that depend on it.

load ../helpers

# Needs quoting in SQL and the shell; a single quote can't be in an env file at all.
PW='pa$s "w;d`x'

teardown() { remove_test_instance "$NAME"; common_teardown; }

new_instance() { # [image name] [image tag]
    NAME="$(instance)"
    OPENMRS_DB_IMAGE_NAME="${1:-mysql}" OPENMRS_DB_IMAGE_TAG="${2:-5.6}" create_instance "$NAME" --services=openmrs-db
    ENV="$(env_file_of "$NAME" openmrs-db)"
}

declare_account() { # <id> <user> <password> <grants> [databases]
    printf "OPENMRS_DB_ACCOUNT_%s_USER='%s'\nOPENMRS_DB_ACCOUNT_%s_PASSWORD='%s'\nOPENMRS_DB_ACCOUNT_%s_GRANTS='%s'\nOPENMRS_DB_ACCOUNT_%s_DATABASES='%s'\n" \
        "$1" "$2" "$1" "$3" "$1" "$4" "$1" "${5:-}" >> "$ENV"
}

# Starts the instance and waits for openmrs-db-accounts to exit; prints its exit code.
start_and_wait_for_accounts() {
    "$BIN/openmrs-docker" "$NAME" start >/dev/null 2>&1 || true
    docker wait "$NAME-openmrs-db-accounts"
}

db_as() { # <user> <password> <sql>: over TCP, as a service in the instance would
    docker exec -e MYSQL_PWD="$2" "$NAME-openmrs-db" sh -c \
        '"$(command -v mysql || command -v mariadb)" -h127.0.0.1 -u"$0" -N -e "$1"' "$1" "$3"
}

assert_account_created() {
    declare_account PETL petl "$PW" 'ALL ON *.*' 'openmrs_warehouse'
    record_docker_argv
    run start_and_wait_for_accounts
    assert_output 0
    assert_not_in_docker_argv "$PW"
    run docker logs "$NAME-openmrs-db-accounts"
    assert_output --partial 'Created petl@%'
    assert_output --partial 'Database openmrs_warehouse ready'
    run db_as petl "$PW" 'SHOW DATABASES LIKE "openmrs_warehouse"'
    assert_output openmrs_warehouse
    # No anonymous volumes (TASKS-659).
    assert_no_anonymous_volumes "$NAME"
}

@test "start creates a declared account, its databases and grants, with a password needing quoting (MySQL 5.6)" {
    new_instance
    assert_account_created
}

@test "the same on MySQL 8.0" {
    new_instance mysql 8.0
    assert_account_created
}

@test "the same on MySQL 8.4, and the account logs in with the utilities' 8.4 client" {
    new_instance mysql 8.4
    assert_account_created
    run docker run --rm --network "${NAME}_default" -e MYSQL_PWD="$PW" "$MYSQL_CLIENT_IMAGE" mysql -h openmrs-db -upetl -N -e 'SELECT 1'
    assert_output 1
    run db_as root openmrs "SELECT plugin FROM mysql.user WHERE user='petl'"
    assert_output caching_sha2_password
}

@test "the same on MariaDB 11" {
    new_instance mariadb 11.4
    assert_account_created
}

@test "a rerun sets the password to the one now in env, and leaves host-specific and undeclared accounts alone" {
    new_instance
    declare_account PETL petl "$PW" 'ALL ON *.*'
    run start_and_wait_for_accounts
    assert_output 0
    mysql_exec "$NAME-openmrs-db" openmrs "CREATE USER 'petl'@'127.0.0.1' IDENTIFIED BY 'legacy'; CREATE USER 'reports'@'%' IDENTIFIED BY 'keep';"
    sed -i "s/^OPENMRS_DB_ACCOUNT_PETL_PASSWORD=.*/OPENMRS_DB_ACCOUNT_PETL_PASSWORD='n3w-pw'/" "$ENV"
    run start_and_wait_for_accounts
    assert_output 0
    run docker logs "$NAME-openmrs-db-accounts"
    assert_output --partial 'Set the password of petl@%'
    # from another container, so it's petl@'%' (127.0.0.1 inside openmrs-db would match the legacy account)
    run docker run --rm --network "${NAME}_default" -e MYSQL_PWD=n3w-pw mysql:5.6 mysql -h openmrs-db -upetl -N -e 'SELECT 1'
    assert_output 1
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT CONCAT(user,'@',host) FROM mysql.user WHERE user IN ('petl','reports') ORDER BY 1"
    assert_output $'petl@%\npetl@127.0.0.1\nreports@%'
}

@test "a declaration missing a value fails the run, naming it, and changes nothing" {
    new_instance
    declare_account PETL petl "$PW" 'ALL ON *.*' 'ok_db'
    declare_account BAD reports '' ''
    run start_and_wait_for_accounts
    assert_output 1
    run docker logs "$NAME-openmrs-db-accounts"
    assert_output --partial "OPENMRS_DB_ACCOUNT_BAD_PASSWORD must be set"
    assert_output --partial "OPENMRS_DB_ACCOUNT_BAD_GRANTS must be set"
    assert_output --partial "nothing was changed"
    run mysql_exec "$NAME-openmrs-db" openmrs "SELECT COUNT(*) FROM mysql.user WHERE user='petl'"
    assert_output 0
    run mysql_exec "$NAME-openmrs-db" openmrs "SHOW DATABASES LIKE 'ok_db'"
    assert_output ''
}

@test "no declarations: it does nothing and succeeds" {
    new_instance
    run start_and_wait_for_accounts
    assert_output 0
    run docker logs "$NAME-openmrs-db-accounts"
    assert_output --partial 'No OPENMRS_DB_ACCOUNT_* accounts declared'
}

@test "start fails, naming openmrs-db-accounts, when the account setup fails" {
    new_instance
    declare_account BAD reports '' 'ALL ON *.*'
    run "$BIN/openmrs-docker" "$NAME" start
    assert_failure
    assert_output --partial "openmrs-db-accounts failed"
    assert_output --partial "OPENMRS_DB_ACCOUNT_BAD_PASSWORD"
}

@test "an error from MySQL itself (e.g. a bad grant) fails start, with MySQL's message" {
    new_instance
    declare_account RPT reports "$PW" 'NOSUCHPRIVILEGE ON *.*'
    run "$BIN/openmrs-docker" "$NAME" start
    assert_failure
    assert_output --partial "openmrs-db-accounts failed"
    assert_output --partial "ERROR"
}

@test "changing an account's password doesn't recreate openmrs-db" {
    # A service's account comes from its own env file through its with-openmrs-db.yaml (petl's), so
    # only openmrs-db-accounts sees it; one declared in openmrs-db.env reaches the database
    # container too (docs/services.md).
    NAME="$(instance)"
    PETL_IMAGE_NAME=alpine PETL_IMAGE_TAG=3.21 PETL_MYSQL_PASSWORD="$PW" \
        create_instance "$NAME" --services=openmrs-db,petl 2>/dev/null
    run start_and_wait_for_accounts
    assert_output 0
    local before
    before=$(docker inspect -f '{{.Id}}' "$NAME-openmrs-db")
    set_env_value "$NAME" petl PETL_MYSQL_PASSWORD n3w-pw
    run "$BIN/openmrs-docker" "$NAME" update
    assert_success
    assert_equal "$(docker wait "$NAME-openmrs-db-accounts")" 0
    assert_equal "$(docker inspect -f '{{.Id}}' "$NAME-openmrs-db")" "$before"
    run db_as petl n3w-pw 'SELECT 1'
    assert_output 1
}

@test "a declared account can't be root or the OpenMRS user, and nothing changes" {
    new_instance
    declare_account PETL openmrs "$PW" 'ALL ON *.*'
    declare_account ADMIN root "$PW" 'ALL ON *.*'
    run start_and_wait_for_accounts
    assert_output 1
    run docker logs "$NAME-openmrs-db-accounts"
    assert_output --partial "OPENMRS_DB_ACCOUNT_PETL_USER can't be openmrs"
    assert_output --partial "OPENMRS_DB_ACCOUNT_ADMIN_USER can't be root"
    assert_output --partial "nothing was changed"
    # OpenMRS's own account still has its password
    run docker exec -e MYSQL_PWD=openmrs "$NAME-openmrs-db" mysql -h127.0.0.1 -uopenmrs -N -e 'SELECT 1'
    assert_output 1
}
