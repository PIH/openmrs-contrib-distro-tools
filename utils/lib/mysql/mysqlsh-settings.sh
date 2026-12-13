#!/bin/sh
# Picks the settings for loading a MySQL Shell dump from the memory the database container may use,
# so a load on a small host doesn't run the container out of memory, and one on a big host isn't
# slowed by a small buffer pool. Run by a service's restore/prepare, which passes the lines through
# to the restore overlay.
#
# Usage: mysqlsh-settings.sh --memory-limit=<docker size> --cpus=<n> --prefix=<P>
# Prints three lines, and nothing else:
#   <P>BUFFER_POOL_SIZE=<bytes>
#   <P>THREADS=<n>
#   <P>DDL_BUFFER_SIZE=<bytes>
#
# A size is digits with an optional b, k, m or g suffix (either case), 1024-based; no suffix is
# bytes. A limit between two rows gets the lower row, and one above the top row gets the top row.
# Threads never exceed the CPU count (and are at least 1).
set -eu
memory_limit='' cpus='' prefix=''
for arg in "$@"; do
    case "$arg" in
        --memory-limit=*) memory_limit=${arg#*=} ;;
        --cpus=*) cpus=${arg#*=} ;;
        --prefix=*) prefix=${arg#*=} ;;
        *) echo "error: unknown argument: $arg" >&2; exit 2 ;;
    esac
done
[ -n "$memory_limit" ] || { echo "error: --memory-limit is required" >&2; exit 2; }
[ -n "$cpus" ] || { echo "error: --cpus is required" >&2; exit 2; }
[ -n "$prefix" ] || { echo "error: --prefix is required" >&2; exit 2; }
case "$cpus" in
    ''|*[!0-9]*) echo "error: --cpus is not a number: $cpus" >&2; exit 2 ;;
esac

# The limit in bytes.
digits=${memory_limit%%[!0-9]*}
suffix=${memory_limit#"$digits"}
case "$suffix" in
    ''|b|B) multiplier=1 ;;
    k|K) multiplier=1024 ;;
    m|M) multiplier=1048576 ;;
    g|G) multiplier=1073741824 ;;
    *) multiplier='' ;;
esac
if [ -z "$digits" ] || [ -z "$multiplier" ]; then
    echo "error: --memory-limit is not a size like 2g or 2048m: $memory_limit" >&2
    exit 2
fi
bytes=$((digits * multiplier))

mb=1048576
gb=1073741824
if [ "$bytes" -ge $((12 * gb)) ]; then
    pool=$((4 * gb)) threads=8 ddl=$((256 * mb))
elif [ "$bytes" -ge $((4 * gb)) ]; then
    pool=$((512 * mb)) threads=4 ddl=$((32 * mb))
elif [ "$bytes" -ge $((2 * gb)) ]; then
    pool=$((256 * mb)) threads=4 ddl=$((32 * mb))
else
    pool=$((256 * mb)) threads=2 ddl=$((16 * mb))
fi

max_threads=$cpus
[ "$max_threads" -ge 1 ] || max_threads=1
[ "$threads" -le "$max_threads" ] || threads=$max_threads

echo "${prefix}BUFFER_POOL_SIZE=$pool"
echo "${prefix}THREADS=$threads"
echo "${prefix}DDL_BUFFER_SIZE=$ddl"
