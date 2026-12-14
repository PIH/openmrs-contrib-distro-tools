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
# A size is in any of Docker's forms (below), 1024-based; no suffix is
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

# The limit in bytes. Docker's forms: digits, an optional decimal part, and an optional k, m, g or t
# with an optional i and b after it (2g, 1.5g, 2048m, 2GiB, 1t, 512mb), in either case. The decimal
# part counts to its first three digits.
size=$(printf '%s' "$memory_limit" | tr '[:upper:]' '[:lower:]')
digits=${size%%[!0-9]*}
rest=${size#"$digits"}
fraction=''
case "$rest" in
    .[0-9]*)
        fraction=${rest#.}
        fraction=${fraction%%[!0-9]*}
        rest=${rest#."$fraction"}
        ;;
esac
case "$rest" in
    ''|b) multiplier=1 ;;
    k|ki|kb|kib) multiplier=1024 ;;
    m|mi|mb|mib) multiplier=1048576 ;;
    g|gi|gb|gib) multiplier=1073741824 ;;
    t|ti|tb|tib) multiplier=1099511627776 ;;
    *) multiplier='' ;;
esac
if [ -z "$digits" ] || [ -z "$multiplier" ]; then
    echo "error: --memory-limit is not a size like 2g, 1.5g, 2048m or 2GiB (digits, an optional" \
        "decimal part, and an optional k, m, g or t, which may be followed by i and b): $memory_limit" >&2
    exit 2
fi
# Without leading zeros, which $(( )) would read as octal.
whole=${digits#"${digits%%[!0]*}"}
thousandths=$(printf '%-3.3s' "$fraction" | tr ' ' 0)
thousandths=${thousandths#"${thousandths%%[!0]*}"}
bytes=$(( ${whole:-0} * multiplier + ${thousandths:-0} * multiplier / 1000 ))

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
