#!/usr/bin/env bats
# openmrs-db's server options come from its options files and OPENMRS_DB_OPT_* variables (openmrs-db.env);
# binary logging is one such option, and purge-binlogs lets the server clean up before it's turned
# off.

load ../helpers

teardown() {
    remove_test_instance "$(instance)"
    common_teardown
}

start_db() { # <instance>
    "$BIN/openmrs-docker" "$1" start >/dev/null 2>&1
    wait_for_mysql "$1-openmrs-db" root openmrs
}

binlog_files() { # <instance>
    docker exec "$1-openmrs-db" sh -c 'ls /var/lib/mysql | grep -c "^mysql-bin\." || true'
}

@test "the default options apply, and binary logging is left at the server's default (off on 5.6)" {
    local name
    name="$(instance)"
    create_instance "$name" --services=openmrs-db
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@character_set_server, @@max_allowed_packet, @@net_read_timeout, @@log_bin_trust_function_creators, @@log_bin'
    assert_output $'utf8\t1073741824\t3600\t1\t0'
}

@test "openmrs-db uses the host's time zone data, not the image's" {
    local name when=1782907200   # 2026-07-01 12:00 UTC
    name="$(instance)"
    TZ=America/Mexico_City create_instance "$name" --services=openmrs-db
    start_db "$name"
    # Mexico City dropped daylight saving time in 2022; mysql:5.6's own data (2021) still has it.
    run docker exec "$name-openmrs-db" date -d "@$when" +%z
    assert_output "$(TZ=America/Mexico_City date -d "@$when" +%z)"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@system_time_zone'
    assert_output "$(TZ=America/Mexico_City date +%Z)"
}

@test "an OPENMRS_DB_OPT_* option with no default is passed, and an empty one as a bare flag" {
    local name
    name="$(instance)"
    OPENMRS_DB_OPT_long_query_time=7 OPENMRS_DB_OPT_skip_name_resolve= create_instance "$name" --services=openmrs-db
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@long_query_time, @@skip_name_resolve'
    assert_output $'7.000000\t1'
}

@test "binlog turned on through options; purge-binlogs leaves only the current one, so it can then be turned off" {
    local name env
    name="$(instance)"
    OPENMRS_DB_OPT_log_bin=mysql-bin OPENMRS_DB_OPT_server_id=5 OPENMRS_DB_OPT_expire_logs_days=3 \
        create_instance "$name" --services=openmrs-db
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@log_bin, @@server_id, @@expire_logs_days'
    assert_output $'1\t5\t3'
    mysql_exec "$name-openmrs-db" openmrs 'CREATE TABLE openmrs.marker (id INT); INSERT INTO openmrs.marker VALUES (1); FLUSH LOGS; FLUSH LOGS'

    MYSQL_PASSWORD=openmrs run "$UTILS/purge-binlogs.sh" --container="$name-openmrs-db"
    assert_success
    assert_output --regexp 'after: +1 file\(s\)'
    run binlog_files "$name"
    assert_output 2 # the current binlog and the index

    env="$(env_file_of "$name" openmrs-db)"
    grep -q '^OPENMRS_DB_OPT_log_bin=' "$env"
    sed -i '/^OPENMRS_DB_OPT_log_bin=/d; /^OPENMRS_DB_OPT_expire_logs_days=/d' "$env"
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@log_bin'
    assert_output 0
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT id FROM openmrs.marker'
    assert_output 1
}

@test "purge-binlogs refuses when binary logging is off, since the server can't purge then" {
    local name
    name="$(instance)"
    create_instance "$name" --services=openmrs-db
    start_db "$name"
    MYSQL_PASSWORD=openmrs run "$UTILS/purge-binlogs.sh" --container="$name-openmrs-db"
    assert_failure
    assert_output --partial 'binary logging is off'
}

@test "the healthcheck logs in without the DB password on a command line" {
    local name
    name="$(instance)"
    OPENMRS_DB_PASSWORD=s3cret-health-pw create_instance "$name" --services=openmrs-db
    start_db "$name"
    run docker inspect -f '{{json .Config.Healthcheck}}' "$name-openmrs-db"
    refute_output --partial s3cret-health-pw
    # a few healthcheck runs (every 5s)
    assert_not_in_ps_while s3cret-health-pw sleep 12
    run docker inspect -f '{{.State.Health.Status}}' "$name-openmrs-db"
    assert_output healthy
}

@test "a DB password with a backslash is refused before a MySQL image sets up an empty data directory, naming the variable" {
    # mysql's images put the passwords into SQL unescaped (a root password with one fails the
    # first boot; the openmrs user gets the wrong password).
    local name
    name="$(instance)"
    OPENMRS_DB_PASSWORD='bs\x' create_instance "$name" --services=openmrs-db
    "$BIN/openmrs-docker" "$name" start >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
        [ "$(docker inspect -f '{{.State.Running}}' "$name-openmrs-db" 2>/dev/null)" = true ] || break
        sleep 1
    done
    run docker logs "$name-openmrs-db"
    assert_output --partial "OPENMRS_DB_PASSWORD contains a backslash"
    # nothing was set up in the data directory
    run docker run --rm -v "${name}_db-data:/d:ro" alpine:3.21 sh -c 'ls -A /d | wc -l'
    assert_output 0
}

@test "a MariaDB image takes DB passwords with a backslash" {
    local name
    name="$(instance)"
    OPENMRS_DB_IMAGE_NAME=mariadb OPENMRS_DB_IMAGE_TAG=11.4 OPENMRS_DB_PASSWORD='bs\x' OPENMRS_DB_ROOT_PASSWORD='root\x' \
        create_instance "$name" --services=openmrs-db
    "$BIN/openmrs-docker" "$name" start >/dev/null 2>&1
    # the image has only the mariadb client, which wait_for_mysql doesn't use; start waits for healthy
    run docker exec "$name-openmrs-db" sh -c 'MYSQL_PWD="root\\x" mariadb -h127.0.0.1 -uroot -N -e "SELECT 1"; MYSQL_PWD="bs\\x" mariadb -h127.0.0.1 -uopenmrs -N -e "SELECT 2"'
    assert_output "$(printf '1\n2')"
}

@test "an existing data directory starts regardless (its accounts were set by other means)" {
    local name
    name="$(instance)"
    create_instance "$name" --services=openmrs-db
    start_db "$name"
    set_env_value "$name" openmrs-db OPENMRS_DB_ROOT_PASSWORD 'bs\x'
    "$BIN/openmrs-docker" "$name" start >/dev/null 2>&1
    wait_for_mysql "$name-openmrs-db" root openmrs
}

# The MySQL 8.4 options are the toolkit's and openmrs-db's options files, which apply by themselves on
# an 8.4 server: the image tag is the only setting an instance needs.
@test "an 8.4 instance gets utf8mb3, the 5.6-compatible sql_mode and optimizer_search_depth=0 from its tag alone" {
    local name
    name="$(instance)"
    create_instance "$name" --services=openmrs-db
    set_env_value "$name" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    run grep -E "^OPENMRS_DB_OPT_(character_set_server|collation_server|sql_mode|optimizer_search_depth|binlog_expire_logs_seconds)=" "$(env_file_of "$name" openmrs-db)"
    assert_failure
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@version LIKE "8.4%", @@character_set_server, @@collation_server, @@sql_mode'
    assert_output $'1\tutf8mb3\tutf8mb3_general_ci\tSTRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION'
    # a derived column (utf8mb3 here) compares with a utf8mb3_general_ci column without a collation error
    run mysql_exec "$name-openmrs-db" openmrs 'CREATE TABLE openmrs.c (v VARCHAR(5) COLLATE utf8mb3_general_ci); INSERT INTO openmrs.c VALUES ("x"); CREATE TEMPORARY TABLE openmrs.t AS SELECT "x" AS c; SELECT COUNT(*) FROM openmrs.t JOIN openmrs.c ON openmrs.t.c = openmrs.c.v'
    assert_output 1
    # the optimizer picks its own search depth, instead of trying every join order of a large report query
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@optimizer_search_depth'
    assert_output 0
    # binary logging stays on, kept 7 days
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@log_bin, @@binlog_expire_logs_seconds'
    assert_output $'1\t604800'
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT plugin FROM mysql.user WHERE user="openmrs"'
    assert_output caching_sha2_password
}

@test "an instance's OPENMRS_DB_OPT_sql_mode wins over the 8.4 set" {
    local name
    name="$(instance)"
    create_instance "$name" --services=openmrs-db
    set_env_value "$name" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
    set_env_value "$name" openmrs-db OPENMRS_DB_OPT_sql_mode NO_ENGINE_SUBSTITUTION
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT @@sql_mode, @@character_set_server'
    assert_output $'NO_ENGINE_SUBSTITUTION\tutf8mb3'
}

# The dump records the settings of the server that imports it (as dump.bats does): that is the restore
# server, started with the overlay's OPENMRS_DB_OPT_* over the layered files, not the normal start.
@test "a dump restored into an 8.4 instance loads with the 8.4 sql_mode and utf8mb3, without binary logging" {
    local name
    name="$(instance)"
    create_instance_84 "$name" --services=openmrs-db
    cat > dump.sql <<'SQL'
CREATE DATABASE IF NOT EXISTS openmrs;
CREATE TABLE openmrs.seen AS SELECT @@sql_mode AS m, @@log_bin AS b, @@character_set_server AS cs;
SQL
    run_initialize "$name" --from "$(from_folder openmrs-db.sql dump.sql)"
    assert_success
    start_db "$name"
    run mysql_exec "$name-openmrs-db" openmrs 'SELECT m, b, cs FROM openmrs.seen'
    assert_output $'STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION\t0\tutf8mb3'
}
