#!/usr/bin/env bats
# copy-mysql makes a MySQL server on another image from a running one, against real containers: a
# mysql:5.6 source copied to 8.4 (MySQL Shell) and to 5.6 (mysqldump).

load ../helpers

setup_file() {
    export SOURCE_DB="$(file_res src)"
    # A buffer pool other than both images' default (128M), and a TZ, for the copy to take.
    docker run -d --name "$SOURCE_DB" -v "$SOURCE_DB-data:/var/lib/mysql" -v /usr/share/zoneinfo:/usr/share/zoneinfo:ro \
        -e TZ=Africa/Freetown -e MYSQL_ROOT_PASSWORD=openmrs -e MYSQL_DATABASE=openmrs \
        -e MYSQL_USER=openmrs -e MYSQL_PASSWORD=openmrs \
        "$MYSQL_IMAGE" --log-bin=mysql-bin --server-id=1 --innodb-buffer-pool-size=256M >/dev/null
    wait_for_mysql "$SOURCE_DB" root openmrs
    # Two tables, one with a zero DATETIME default (mysql:5.6's default sql_mode allows it), and a
    # view whose definer the copy has no account for.
    mysql_exec "$SOURCE_DB" openmrs "
        CREATE TABLE openmrs.encounter (id INT PRIMARY KEY, name VARCHAR(64),
            created DATETIME NOT NULL DEFAULT '0000-00-00 00:00:00') ENGINE=InnoDB;
        CREATE TABLE openmrs.obs (id INT PRIMARY KEY, encounter_id INT, value DECIMAL(10,2),
            KEY (encounter_id)) ENGINE=InnoDB;
        INSERT INTO openmrs.encounter VALUES (1, 'first', '2020-01-15 10:00:00'), (2, 'second', '2021-06-30 08:30:00'),
            (3, 'third', '2022-12-31 23:59:59');
        INSERT INTO openmrs.obs VALUES (1, 1, 1.50), (2, 1, 2.25), (3, 2, 3.00), (4, 3, 4.75), (5, 3, NULL);
        CREATE DEFINER=\`openmrs\`@\`%\` SQL SECURITY DEFINER VIEW openmrs.encounter_names AS
            SELECT id, name FROM openmrs.encounter;"
    # A table with 40 zero-default columns with long names: the one ALTER that drops their defaults
    # is far over GROUP_CONCAT's default 1024 characters.
    local columns='' i
    for i in $(seq 1 40); do
        columns+=", date_column_with_a_long_descriptive_name_$i DATETIME NOT NULL DEFAULT '0000-00-00 00:00:00'"
    done
    mysql_exec "$SOURCE_DB" openmrs "CREATE TABLE openmrs.many_zero_defaults (id INT PRIMARY KEY$columns) ENGINE=InnoDB;"
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; COPY="$(res copy)"; PORT="$(free_port)"; }
teardown() { common_teardown; }

# A host port nothing listens on.
free_port() {
    local p
    for p in $(shuf -i 20000-60000 -n 50); do
        (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || { echo "$p"; return; }
    done
    return 1
}

copy() { MYSQL_PASSWORD=openmrs "$UTILS/copy-mysql.sh" --from="$SOURCE_DB" --name="$COPY" --port="$PORT" \
             --password-file=pw --threads=2 "$@"; }

# Each table's rows and checksum, and the view's rows, one line each.
contents() { # <container> <root password>
    mysql_exec "$1" "$2" "SELECT 'encounter', COUNT(*) FROM openmrs.encounter;
                          SELECT 'obs', COUNT(*) FROM openmrs.obs;
                          SELECT 'encounter_names', COUNT(*) FROM openmrs.encounter_names;
                          CHECKSUM TABLE openmrs.encounter, openmrs.obs;"
}

@test "copies 5.6 to 8.4" {
    run --separate-stderr copy
    assert_success
    assert_output --regexp "^copied $SOURCE_DB \(5\.6\.[0-9]+\) to $COPY \(mysql:8\.4\) on 127\.0\.0\.1:$PORT in [0-9]+s$"
    pw=$(cat pw)
    assert_equal "$(stat -c %a pw)" 600
    source_contents=$(contents "$SOURCE_DB" openmrs)
    [ -n "$source_contents" ]
    assert_equal "$(contents "$COPY" "$pw")" "$source_contents"
    run docker container inspect -f '{{index .Config.Labels "org.pih.copy-of"}}' "$COPY"
    assert_output "$SOURCE_DB"
    run docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$COPY"
    assert_line TZ=Africa/Freetown
    run docker port "$COPY" 3306/tcp
    assert_output "127.0.0.1:$PORT"
    # The zero default is dropped; the column is still there.
    run mysql_exec "$COPY" "$pw" "SELECT column_name, IFNULL(column_default, 'none') FROM information_schema.columns
                                  WHERE table_schema = 'openmrs' AND table_name = 'encounter' AND column_name = 'created'"
    assert_output $'created\tnone'
    # All 40 of a table whose ALTER is longer than GROUP_CONCAT's default limit, too.
    run mysql_exec "$COPY" "$pw" "SELECT COUNT(*), SUM(column_default IS NOT NULL) FROM information_schema.columns
                                  WHERE table_schema = 'openmrs' AND table_name = 'many_zero_defaults'
                                    AND column_name LIKE 'date_column%'"
    assert_output $'40\t0'
    run mysql_exec "$COPY" "$pw" 'SELECT @@innodb_flush_method, @@log_bin, VERSION()'
    assert_output --regexp $'^fsync\t0\t8\\.4\\.'
}

@test "copies 5.6 to 5.6" {
    run --separate-stderr copy --image="$MYSQL_IMAGE"
    assert_success
    assert_output --regexp "^copied $SOURCE_DB \(5\.6\.[0-9]+\) to $COPY \($MYSQL_IMAGE\) on 127\.0\.0\.1:$PORT in [0-9]+s$"
    pw=$(cat pw)
    run mysql_exec "$COPY" "$pw" 'SELECT VERSION()'
    assert_output --regexp '^5\.6\.'
    assert_equal "$(contents "$COPY" "$pw")" "$(contents "$SOURCE_DB" openmrs)"
    run docker container inspect -f '{{index .Config.Labels "org.pih.copy-of"}}' "$COPY"
    assert_output "$SOURCE_DB"
}

@test "buffer pool defaults to the source's" {
    run copy
    assert_success
    source_pool=$(mysql_exec "$SOURCE_DB" openmrs 'SELECT @@innodb_buffer_pool_size')
    assert_equal "$source_pool" 268435456
    assert_equal "$(mysql_exec "$COPY" "$(cat pw)" 'SELECT @@innodb_buffer_pool_size')" "$source_pool"
}

@test "--replace replaces its own copy" {
    run copy --replace
    assert_success
    first=$(cat pw)
    run copy --replace
    assert_success
    refute [ "$(cat pw)" = "$first" ]
    assert_equal "$(contents "$COPY" "$(cat pw)")" "$(contents "$SOURCE_DB" openmrs)"
}

@test "leaves nothing on failure" {
    before=$(contents "$SOURCE_DB" openmrs)
    printf '[mysqld]\nnot_a_mysql_option=1\n' > bad.cnf
    run copy --options-file=bad.cnf
    assert_failure
    assert_equal "$status" 1
    assert_output --partial 'error:'
    run docker container inspect "$COPY"
    assert_failure
    [ ! -e "$COPY-data" ]
    [ ! -e pw ]
    run compgen -G ".$COPY-dump.*"
    assert_failure
    assert_equal "$(docker container inspect -f '{{.State.Running}}' "$SOURCE_DB")" true
    assert_equal "$(contents "$SOURCE_DB" openmrs)" "$before"
}

@test "never writes to the source" {
    before=$(contents "$SOURCE_DB" openmrs)
    run copy
    assert_success
    assert_equal "$(contents "$SOURCE_DB" openmrs)" "$before"
    assert_equal "$(docker container inspect -f '{{.State.Running}}' "$SOURCE_DB")" true
}
