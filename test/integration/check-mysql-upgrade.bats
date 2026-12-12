#!/usr/bin/env bats
# check-mysql-upgrade reports what in a MySQL 5.6 database MySQL 8.4 rejects, without row values.

load ../helpers

setup_file() {
    export CLEAN_DB="$(file_res clean)"
    export LEGACY_DB="$(file_res legacy)"
    start_source_db "$CLEAN_DB"
    start_source_db "$LEGACY_DB"
    # Each legacy problem once, and a value that must never be written out. mysql:5.6's default
    # sql_mode lets the zero dates in. (Invalid UTF-8 can't be seeded: 5.6 truncates it on insert.)
    mysql_exec "$LEGACY_DB" openmrs "
        CREATE TABLE openmrs.patient_note (id INT PRIMARY KEY, note VARCHAR(64) CHARACTER SET utf8,
            date_created DATETIME, birthdate DATE) ENGINE=InnoDB;
        CREATE TABLE openmrs.old_defaults (id INT PRIMARY KEY, created DATETIME NOT NULL DEFAULT '0000-00-00 00:00:00',
            due DATE NOT NULL DEFAULT '2020-00-15', ok DATETIME DEFAULT '2020-01-15 00:00:00',
            year_zero DATE DEFAULT '0000-01-15') ENGINE=InnoDB;
        INSERT INTO openmrs.patient_note VALUES
            (1, 'secret-note-value', '0000-00-00 00:00:00', '2020-00-15'),
            (2, 'fine', '2026-01-01 00:00:00', '2020-01-15');
        CREATE TABLE openmrs.old_style (id INT) ENGINE=MyISAM;
        CREATE TABLE openmrs.ranking (id INT, \`rank\` INT) ENGINE=InnoDB;
        CREATE TABLE openmrs.\`groups\` (id INT) ENGINE=InnoDB;
        CREATE FUNCTION openmrs.answer() RETURNS INT DETERMINISTIC RETURN 42;
        CREATE VIEW openmrs.note_ids AS SELECT id FROM openmrs.patient_note;
        CREATE DEFINER=\`gone\`@\`nowhere\` SQL SECURITY DEFINER VIEW openmrs.orphan_view AS SELECT id FROM openmrs.patient_note;
        CREATE TABLE openmrs.dropped (id INT) ENGINE=InnoDB;
        CREATE VIEW openmrs.broken_view AS SELECT id FROM openmrs.dropped;
        DROP TABLE openmrs.dropped;"
}
teardown_file() { common_teardown_file; }

setup() { cd "$BATS_TEST_TMPDIR"; }
teardown() { common_teardown; }

check() { MYSQL_PASSWORD=openmrs "$UTILS/check-mysql-upgrade.sh" "$@"; }

@test "reports each legacy problem by schema object name, and no row values" {
    run check --container="$LEGACY_DB"
    assert_success
    # Row 1 holds a zero datetime and a zero-month date.
    assert_line $'zero_dates\t1\tpatient_note.date_created'
    assert_line $'zero_dates\t1\tpatient_note.birthdate'
    # A column default that 8.4 rejects on any ALTER TABLE; the default itself is never printed.
    assert_line $'zero_defaults\t1\told_defaults.created'
    assert_line $'zero_defaults\t1\told_defaults.due'
    refute_line --partial old_defaults.ok
    # A zero year alone: neither NO_ZERO_DATE nor NO_ZERO_IN_DATE rejects it.
    refute_line --partial old_defaults.year_zero
    assert_line $'non_innodb_tables\t1\told_style MyISAM'
    assert_line $'definers\t3\troot@%'
    assert_line $'definers\t1\tgone@nowhere'
    assert_line $'broken_views\t1\tbroken_view'
    assert_line $'broken_views\t1\torphan_view'
    assert_line $'invalid_utf8\t0\t-'
    assert_line $'reserved_names\t1\tcolumn ranking.rank'
    assert_line $'reserved_names\t1\ttable groups'
    assert_line --regexp $'^disk\t0\tfree_mb=[0-9]+ needed_mb=[0-9]+ database_mb=[0-9]+$'
    refute_output --partial secret-note-value
    refute_output --partial '2020-'
    refute_output --partial '0000-00-00'
}

@test "says on stderr which check it is running and how long each took; stdout holds only findings" {
    bats_require_minimum_version 1.5.0
    run --separate-stderr check --container="$CLEAN_DB"
    assert_success
    refute_output --partial Checking
    refute_output --partial took
    assert_line $'zero_dates\t0\t-'
    # Now stderr; assert_line reads lines, not output.
    output="$stderr"
    lines=("${stderr_lines[@]}")
    assert_line 'Checking zero_dates...'
    assert_line --regexp '^zero_dates took ([0-9]+m)?[0-9]+s\.$'
    assert_line --regexp '^Checking invalid_utf8: it reads every utf8 text column, about [0-9]+ rows \(--skip-utf8 leaves it out\)\.\.\.$'
    assert_line --regexp '^disk took ([0-9]+m)?[0-9]+s\.$'
}

@test "--skip-utf8 leaves out invalid_utf8" {
    run check --container="$LEGACY_DB" --skip-utf8
    assert_success
    refute_line --regexp '^invalid_utf8'
    assert_line --partial zero_dates
}

@test "a clean database reports 0 for every check" {
    run check --container="$CLEAN_DB"
    assert_success
    for check in zero_dates zero_defaults non_innodb_tables broken_views invalid_utf8 reserved_names; do
        assert_line $"$check"$'\t0\t-'
    done
    assert_line $'definers\t0\t-'
    assert_line --regexp $'^disk\t0\t'
}

@test "works against MySQL 8.4, reporting 0s" {
    local db
    db="$(res db84)"
    start_source_db "$db" mysql:8.4
    run check --container="$db"
    assert_success
    for check in zero_dates zero_defaults non_innodb_tables definers broken_views invalid_utf8 reserved_names; do
        assert_line $"$check"$'\t0\t-'
    done
}

@test "reaches a server over --host" {
    local db port
    db="$(res hostdb)"
    docker run -d --name "$db" -p 127.0.0.1::3306 -e MYSQL_ROOT_PASSWORD=openmrs -e MYSQL_DATABASE=openmrs "$MYSQL_IMAGE" >/dev/null
    wait_for_mysql "$db" root openmrs
    port=$(docker port "$db" 3306/tcp | head -1 | sed 's/.*://')
    run check --host=127.0.0.1 --port="$port"
    assert_success
    assert_line $'zero_dates\t0\t-'
}

@test "a database that isn't there is an error" {
    run check --container="$CLEAN_DB" --database=nope
    assert_failure
    assert_output --partial 'no database nope'
}

@test "a check whose query fails prints ERROR, with no server message, and the others still run" {
    local db
    db="$(res broken)"
    start_source_db "$db"
    # A MyISAM table whose data file is gone: counting its dates fails, and the server's message
    # would name the file.
    mysql_exec "$db" openmrs "CREATE TABLE openmrs.lost_visits (id INT, visit_date DATE) ENGINE=MyISAM;
        FLUSH TABLES;"
    docker exec "$db" rm /var/lib/mysql/openmrs/lost_visits.MYD
    run check --container="$db"
    assert_success
    assert_line $'zero_dates\tERROR\t-'
    assert_line $'non_innodb_tables\t1\tlost_visits MyISAM'
    assert_line --regexp $'^disk\t0\t'
    refute_output --partial lost_visits.MYD
    refute_output --partial 'ERROR 1'
    refute_output --partial "Can't find"
}
