#!/usr/bin/env bats
# utils/lib/mysql/mysqlsh-settings.sh: from a container memory limit and a CPU count, picks the
# buffer pool size, load threads and DDL buffer size for a MySQL Shell dump load, and prints them as
# <prefix>BUFFER_POOL_SIZE, <prefix>THREADS and <prefix>DDL_BUFFER_SIZE lines.

load ../helpers

SETTINGS="$REPO_ROOT/utils/lib/mysql/mysqlsh-settings.sh"

teardown() { common_teardown; }

run_settings() { # memory-limit cpus
    run sh "$SETTINGS" --memory-limit="$1" --cpus="$2" --prefix=P_
}

@test "12g with 16 CPUs: 4G pool, 8 threads, 256M DDL buffer" {
    run_settings 12g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=4294967296\nP_THREADS=8\nP_DDL_BUFFER_SIZE=268435456'
}

@test "above the top row there is no further row" {
    run_settings 64g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=4294967296\nP_THREADS=8\nP_DDL_BUFFER_SIZE=268435456'
}

@test "8g with 16 CPUs: 512M pool, 4 threads, 32M DDL buffer" {
    run_settings 8g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=536870912\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
}

@test "2g with 16 CPUs: 256M pool, 4 threads, 32M DDL buffer" {
    run_settings 2g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
}

@test "2048m is the same as 2g, and the suffix is not case-sensitive" {
    run_settings 2048m 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
    run_settings 2G 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
}

@test "a size without a suffix is bytes" {
    run_settings 2147483648 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
}

@test "a limit between rows gets the lower row" {
    run_settings 3g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
}

@test "1g with 16 CPUs: 256M pool, 2 threads, 16M DDL buffer" {
    run_settings 1g 16
    assert_success
    assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=2\nP_DDL_BUFFER_SIZE=16777216'
}

@test "threads are capped at the CPU count" {
    run_settings 12g 2
    assert_success
    assert_line 'P_THREADS=2'
}

@test "with 0 CPUs there is still one thread" {
    run_settings 12g 0
    assert_success
    assert_line 'P_THREADS=1'
}

@test "an unparseable memory limit is an error" {
    run_settings lots 16
    assert_failure 2
    assert_output --partial 'error:'
    for size in .5g 2x 2gx 1.5.2g; do
        run_settings "$size" 16
        assert_failure 2
        assert_output --partial "not a size like 2g, 1.5g, 2048m or 2GiB"
    done
}

@test "a missing argument is an error" {
    run sh "$SETTINGS" --memory-limit=2g --prefix=P_
    assert_failure 2
    assert_output --partial 'error:'
}

@test "Docker's other forms are accepted: b, i and ib after the unit, t, in either case" {
    for size in 2gb 2GB 2gi 2GiB 2048MiB 2097152kb 2147483648b; do
        run_settings "$size" 16
        assert_success
        assert_output $'P_BUFFER_POOL_SIZE=268435456\nP_THREADS=4\nP_DDL_BUFFER_SIZE=33554432'
    done
    run_settings 1t 16
    assert_success
    assert_line 'P_BUFFER_POOL_SIZE=4294967296'
}

@test "a decimal part counts: 1.5g is under 2g, 4.5g over 4g" {
    run_settings 1.5g 16
    assert_success
    assert_line 'P_THREADS=2'
    run_settings 1.99G 16
    assert_success
    assert_line 'P_THREADS=2'
    run_settings 4.5g 16
    assert_success
    assert_line 'P_BUFFER_POOL_SIZE=536870912'
    run_settings 0.5t 16
    assert_success
    assert_line 'P_BUFFER_POOL_SIZE=4294967296'
}

@test "leading zeros are not octal" {
    run_settings 08g 16
    assert_success
    assert_line 'P_BUFFER_POOL_SIZE=536870912'
    run_settings 1.08g 16
    assert_success
    assert_line 'P_THREADS=2'
}
