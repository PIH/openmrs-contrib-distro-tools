#!/bin/bash
# Prints the server options of a MySQL or MariaDB server, one flag per line (--<option>=<value>, or
# --<option> for an empty value), from layered options files and the service's environment variables.
#
#   server-options.sh [--service-options=<dir>] [--prefix=<PREFIX>] [--log]
#                     (--detect | --engine=<mysql|mariadb> --version=<major.minor>)
#
# Files hold <option>=<value> lines (option lines start with a lowercase letter; # comments and blank
# lines are ignored; an empty value is a bare flag). Applied least to most specific, later winning:
#   toolkit base.options, service base.options,
#   toolkit <engine>.options, service <engine>.options,
#   toolkit <engine>-<major.minor>.options, service <engine>-<major.minor>.options,
#   then every variable named <PREFIX><option> from the environment.
# The toolkit's files are in options/ next to this script; the service's are in --service-options.
# `_` and `-` in an option name are the same option: the output has one flag per option, in the order
# first seen, with the last layer's value. --detect takes the engine and version from the server
# binary (mariadbd if there is one, else mysqld): "MariaDB" in its --version means mariadb. When that
# can't be read, only the base files and the environment variables apply. --log writes one line to
# stderr naming the files applied and how many variables, never their values. Exit 2 for bad
# arguments or a malformed line in a file.
# No set -u: mysql:5.6 has bash 4.3, where an empty "${array[@]}" counts as unset.

toolkit_options="$(dirname "$0")/options"
service_options=
prefix=
log=
detect=
engine=
version=

while [ $# -gt 0 ]; do
    case "$1" in
        --service-options=*) service_options=${1#*=} ;;
        --prefix=*) prefix=${1#*=} ;;
        --log) log=1 ;;
        --detect) detect=1 ;;
        --engine=*) engine=${1#*=} ;;
        --version=*) version=${1#*=} ;;
        *) echo "error: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done

if [ -n "$detect" ]; then
    if [ -n "$engine$version" ]; then
        echo "error: --detect can't be combined with --engine or --version" >&2
        exit 2
    fi
    server=mariadbd
    command -v mariadbd >/dev/null || server=mysqld
    out=$("$server" --version 2>/dev/null || true)
    if [[ "$out" == *MariaDB* ]]; then engine=mariadb; else engine=mysql; fi
    if [[ "$out" =~ Ver\ ([0-9]+\.[0-9]+) ]]; then version=${BASH_REMATCH[1]}; else version=; fi
elif [ -z "$engine" ] || [ -z "$version" ]; then
    echo "error: give --detect, or both --engine and --version" >&2
    exit 2
elif [[ ! "$version" =~ ^[0-9]+\.[0-9]+$ ]]; then
    echo "error: --version must be <major>.<minor>, e.g. 8.4" >&2
    exit 2
fi
# Uppercase, so `compgen -v` below can't pick up the script's own lowercase variables.
if [ -n "$prefix" ] && [[ ! "$prefix" =~ ^[A-Z0-9_]*_$ ]]; then
    echo "error: --prefix must be uppercase letters, digits and _, ending in _" >&2
    exit 2
fi
case "$engine" in
    mysql | mariadb | "") ;;
    *) echo "error: --engine must be mysql or mariadb" >&2; exit 2 ;;
esac

declare -A values=()
order=()
applied=()
engine_layers=1
if [ -z "$engine" ] || [ -z "$version" ]; then engine_layers=; fi

# set_option <name> <value>: `_` and `-` are one option, the last value wins, the first position stays.
set_option() {
    local name=${1//_/-}
    if [ -z "${values[$name]+x}" ]; then order+=("$name"); fi
    values[$name]=$2
}

# apply_file <label> <path>: applies the file if there is one; exits 2 on a malformed line.
apply_file() {
    local label=$1 path=$2 line n=0
    [ -f "$path" ] || return 0
    applied+=("$label")
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line=${line%$'\r'}
        line=${line#"${line%%[![:space:]]*}"}
        case "$line" in
            "" | "#"*) continue ;;
        esac
        if [[ "$line" =~ ^([a-z][A-Za-z0-9_-]*)=(.*)$ ]]; then
            set_option "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        else
            echo "error: $path:$n: not an option line (<option>=<value>, the option starting with a lowercase letter)" >&2
            exit 2
        fi
    done < "$path"
}

apply_file "toolkit base.options" "$toolkit_options/base.options"
[ -z "$service_options" ] || apply_file "service base.options" "$service_options/base.options"
if [ -n "$engine_layers" ]; then
    apply_file "toolkit $engine.options" "$toolkit_options/$engine.options"
    [ -z "$service_options" ] || apply_file "service $engine.options" "$service_options/$engine.options"
    apply_file "toolkit $engine-$version.options" "$toolkit_options/$engine-$version.options"
    [ -z "$service_options" ] || apply_file "service $engine-$version.options" "$service_options/$engine-$version.options"
fi

env_count=0
if [ -n "$prefix" ]; then
    for var in $(compgen -v "$prefix" || true); do
        # Output is one flag per line.
        if [[ "${!var}" == *$'\n'* ]]; then
            echo "error: $var contains a newline, which a server option can't" >&2
            exit 2
        fi
        set_option "${var#"$prefix"}" "${!var}"
        env_count=$((env_count + 1))
    done
fi

if [ -n "$log" ]; then
    files="no options files"
    if [ ${#applied[@]} -gt 0 ]; then
        files=$(printf '%s, ' "${applied[@]}")
        files=${files%, }
    fi
    if [ -n "$engine_layers" ]; then
        msg="server options for $engine $version: $files"
    else
        msg="server options: engine and version not detected, engine and version layers skipped: $files"
    fi
    if [ -n "$prefix" ]; then
        word=variables
        if [ "$env_count" -eq 1 ]; then word=variable; fi
        msg="$msg; $env_count $prefix $word"
    fi
    echo "$msg" >&2
fi

for name in "${order[@]}"; do
    if [ -n "${values[$name]}" ]; then echo "--$name=${values[$name]}"; else echo "--$name"; fi
done
