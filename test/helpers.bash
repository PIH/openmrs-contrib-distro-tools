# Shared helpers for the bats test suite. Load from a test file with `load ../helpers`.
# Variables defined here are used by the test files that load it.
# shellcheck disable=SC2034

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
BIN="$REPO_ROOT/bin"
UTILS="$REPO_ROOT/utils"
MYSQL_IMAGE=mysql:5.6
# The images the tool itself runs (P7ZIP_IMAGE etc.), so tests use, and pull, the same ones.
# shellcheck source=../utils/lib/images.sh
. "$REPO_ROOT/utils/lib/images.sh"

bats_require_minimum_version 1.5.0

load "$TEST_DIR/.deps/bats-support/load"
load "$TEST_DIR/.deps/bats-assert/load"

# Every Docker container/volume a test creates is named under RUN_PREFIX, so teardown can find and
# remove exactly this run's resources (and assert_no_leftovers can check for them) without touching
# anything else on the machine. test/run sets it (and removes the resources if the run is killed). Lowercase + digits only: valid as a Compose project name.
export RUN_PREFIX="${RUN_PREFIX:-pihxtest${BATS_ROOT_PID}}"

# pihx's and openmrs-docker's instances live in a throwaway home (never the caller's ~/pihx), use a
# placeholder OpenMRS image (initialize only ever starts openmrs-db) and random host ports, so tests
# never collide with a real instance.
export PIHX_HOME="$BATS_RUN_TMPDIR/pihx-home"
export OPENMRS_IMAGE_NAME=placeholder/openmrs
export OPENMRS_DB_PORT=0
export OPENMRS_HTTP_PORT=0
export OPENMRS_DB_OPT_innodb_buffer_pool_size=256M
# openhim has no default admin password.
export OPENHIM_PASSWORD=Placeholder-1
# initialize would otherwise run the (placeholder) OpenMRS image to find the owner for a restored
# openmrs-data. The test runner's own ids keep restored fixtures readable by the tests.
OPENMRS_DATA_OWNER="$(id -u):$(id -g)"
export OPENMRS_DATA_OWNER

# pihx-runtime at this checkout's content tag, as bin/pihx runs it (test/run makes sure it's here and
# exports it).
PIHX_RUNTIME_IMAGE="${PIHX_RUNTIME_IMAGE:-partnersinhealth/pihx-runtime:$("$REPO_ROOT/utils/hash-directory.sh" "$REPO_ROOT/images/pihx-runtime")}"

# Runs `python3 <args...>` in pihx-runtime from the checkout's root (mounted read-only at its own path),
# so no test needs Python on the host. stdin is passed through, for `runtime_python - <<'PYTHON'`.
runtime_python() {
    docker run --rm -i -u "$(id -u):$(id -g)" -v "$REPO_ROOT:$REPO_ROOT:ro" -w "$REPO_ROOT" \
        -e PYTHONDONTWRITEBYTECODE=1 "$PIHX_RUNTIME_IMAGE" python3 "$@"
}

# Prints the run: script of step <id> in job <job> of .github/workflows/<file>.
workflow_step_script() { # <file> <job> <id>
    runtime_python -c 'import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
print(next(s["run"] for s in w["jobs"][sys.argv[2]]["steps"] if s.get("id") == sys.argv[3]))' \
        "$REPO_ROOT/.github/workflows/$1" "$2" "$3"
}

# A name for a Docker resource owned by the current test, e.g. `res db` -> pihxtest1234-t7-db.
res() { echo "$RUN_PREFIX-t${BATS_SUITE_TEST_NUMBER}-$1"; }

# A name for an instance owned by the current test.
instance() { echo "$RUN_PREFIX-t${BATS_SUITE_TEST_NUMBER}${1:+-$1}"; }

# A name for a Docker resource or instance shared by the current file's tests (made in setup_file).
# shellcheck disable=SC2120 # the test files call it with an argument
file_res() { echo "$RUN_PREFIX-f-$(basename "$BATS_TEST_FILENAME" .bats)${1:+-$1}"; }

# Resources are named <prefix>-<x> or, for Compose volumes and networks, <prefix>_<x>. Matching the
# separator keeps test 1's prefix from also matching test 10's, when tests run in parallel.
remove_resources() { # <name prefix>
    local ids
    ids=$(docker ps -aq --filter "name=^$1[-_]")
    [ -n "$ids" ] && docker rm -f $ids >/dev/null
    ids=$(docker volume ls -q --filter "name=^$1[-_]")
    [ -n "$ids" ] && docker volume rm -f $ids >/dev/null
    ids=$(docker network ls -q --filter "name=^$1[-_]")
    [ -n "$ids" ] && docker network rm $ids >/dev/null
    return 0
}

# Fails if any container, volume or network under <prefix> still exists.
assert_no_leftovers() { # [prefix, default: the current test's]
    local prefix="${1:-$RUN_PREFIX-t${BATS_SUITE_TEST_NUMBER}}" left
    left=$( { docker ps -a --format '{{.Names}}' --filter "name=^${prefix}[-_]";
              docker volume ls -q --filter "name=^${prefix}[-_]";
              docker network ls --format '{{.Name}}' --filter "name=^${prefix}[-_]"; } )
    [ -z "$left" ] || fail "leftover Docker resources: $left"
}

# Some scripts leave root-owned files behind (written from inside containers); hand them back so
# bats can delete its temp dirs.
reclaim() { # <dir>
    [ -d "$1" ] && docker run --rm -v "$1:/t" alpine:3.21 chown -R "$(id -u):$(id -g)" /t >/dev/null 2>&1
    return 0
}

common_teardown() {
    remove_resources "$RUN_PREFIX-t${BATS_SUITE_TEST_NUMBER}"
    reclaim "$BATS_TEST_TMPDIR"
}

common_teardown_file() {
    remove_resources "$(file_res)"
    reclaim "$BATS_FILE_TMPDIR"
}

# --- MySQL -----------------------------------------------------------------------------------------

# Waits until <container> accepts a TCP login (not just the socket, which also answers during the
# image's temporary first-boot server).
wait_for_mysql() { # <container> <user> <password> [timeout seconds]
    local deadline=$(( $(date +%s) + ${4:-120} ))
    until docker exec "$1" mysql -h127.0.0.1 "-u$2" "-p$3" -e 'SELECT 1' >/dev/null 2>&1; do
        [ "$(date +%s)" -lt "$deadline" ] || { docker logs --tail 30 "$1" >&2; return 1; }
        sleep 2
    done
}

mysql_exec() { # <container> <root password> <sql>
    docker exec "$1" mysql -h127.0.0.1 -uroot "-p$2" -N -e "$3" 2>/dev/null
}

# Starts a MySQL container with a named data volume (<name>-data) holding an `openmrs` database
# (marker row 1) and a `malawi` database (marker row 2). Credentials match openmrs-db's
# defaults, so a physical restore of it is usable by an instance created with those defaults.
# <image> is MYSQL_IMAGE (5.6) unless given (e.g. mysql:8.4).
start_source_db() { # <name> [image]
    docker run -d --name "$1" -v "$1-data:/var/lib/mysql" -v /usr/share/zoneinfo:/usr/share/zoneinfo:ro \
        -e MYSQL_ROOT_PASSWORD=openmrs -e MYSQL_DATABASE=openmrs \
        -e MYSQL_USER=openmrs -e MYSQL_PASSWORD=openmrs \
        "${2:-$MYSQL_IMAGE}" --log-bin=mysql-bin --server-id=1 >/dev/null
    wait_for_mysql "$1" root openmrs
    mysql_exec "$1" openmrs "
        CREATE TABLE openmrs.marker (id INT) ENGINE=InnoDB; INSERT INTO openmrs.marker VALUES (1);
        CREATE DATABASE malawi;
        CREATE TABLE malawi.marker (id INT) ENGINE=InnoDB; INSERT INTO malawi.marker VALUES (2);"
}

# Runs <sql> against the `openmrs` database of a restored MySQL data volume and prints the result, by
# starting a throwaway MySQL on it and logging in with the instance's default credentials. Prints
# nothing if it can't log in.
db_query_in_volume() { # <volume> <sql>
    local c
    c="$(res verify-db)"
    docker run -d --name "$c" -v "$1:/var/lib/mysql" "$MYSQL_IMAGE" >/dev/null
    if wait_for_mysql "$c" openmrs openmrs 90; then
        docker exec "$c" mysql -h127.0.0.1 -uopenmrs -popenmrs -N openmrs -e "$2" 2>&1 | grep -v 'Using a password' || true
    fi
    docker rm -f "$c" >/dev/null
}

# As db_query_in_volume, as root (the instance's default root password), with no default database:
# for databases other than openmrs, which the openmrs account can't read.
db_root_query_in_volume() { # <volume> <sql>
    local c
    c="$(res verify-db)"
    docker run -d --name "$c" -v "$1:/var/lib/mysql" "$MYSQL_IMAGE" >/dev/null
    if wait_for_mysql "$c" root openmrs 90; then
        docker exec "$c" mysql -h127.0.0.1 -uroot -popenmrs -N -e "$2" 2>&1 | grep -v 'Using a password' || true
    fi
    docker rm -f "$c" >/dev/null
}

db_marker_in_volume() { # <volume>
    db_query_in_volume "$1" 'SELECT id FROM marker'
}

# One section of a fingerprint (e.g. rows), without its header.
fingerprint_section() { # <file> <section>
    awk -v want="[$2]" '/^\[/ { on = ($0 == want); next } on' "$1"
}

# The volumes named <prefix>_... that Docker created since <since> (seconds since the epoch), even
# those removed since: shows a refusal came before any volume was made.
volumes_created_since() { # <since> <prefix>
    docker events --since "$1" --until "$(( $(date +%s) + 1 ))" --filter type=volume --filter event=create \
        --format '{{.Actor.ID}}' | grep "^$2_" || true
}

# --- openmrs-docker --------------------------------------------------------------------------------

# An instance's directory, and one of its env files (instance.env, or <service>.env).
instance_dir() { echo "$PIHX_HOME/$1"; }
env_file_of() { echo "$PIHX_HOME/$1/$2.env"; }

# Sets <VAR> to <value> in an instance's env file, replacing any line that sets it.
set_env_value() { # <instance> <file: instance or a service> <VAR> <value>
    local file
    file="$(env_file_of "$1" "$2")"
    sed -i "/^$3=/d" "$file"
    printf "%s='%s'\n" "$3" "$4" >> "$file"
}

# The instance's merged values (pihx config), secrets included.
instance_config() { # <instance>
    "$BIN/pihx" "$1" config --show-secrets
}

# docker compose on the instance <dir> with the services given, as `pihx` runs it: env files in
# override order, the environment pihx sets and nothing else (project name COMPOSE_PROJECT, default
# config). Extra arguments for Compose follow the services' own after `--`; files after `+`
# (relative to the checkout) are added as overlays.
# PIHX_IMAGE_<NAME>=partnersinhealth/<name>:<content tag> for each image this repo builds, as pihx
# sets them (pihx/images.py).
image_variables() {
    local dir name
    for dir in "$REPO_ROOT"/images/*/ "$REPO_ROOT"/services/*/image/; do
        [ -d "$dir" ] || continue
        dir=${dir%/}
        case $dir in */image) name=$(basename "$(dirname "$dir")") ;; *) name=$(basename "$dir") ;; esac
        printf 'PIHX_IMAGE_%s=partnersinhealth/%s:%s\n' "$(echo "$name" | tr 'a-z-' 'A-Z_')" "$name" \
            "$("$REPO_ROOT/utils/hash-directory.sh" "$dir")"
    done
}

# What pihx sets as PIHX_BACKUP_PLAN for <services> (space-separated): <svc>=script|none|unset from
# each manifest's `backup` (pihx/services.py backup_plan; the order doesn't matter here).
backup_plan() { # <services>
    local svc backup words=()
    for svc in $1; do
        backup=$(sed -n 's/^backup: *//p' "$REPO_ROOT/services/$svc/service.yaml")
        case $backup in "") words+=("$svc=unset") ;; none) words+=("$svc=none") ;; *) words+=("$svc=script") ;; esac
    done
    echo "${words[*]}"
}

instance_compose() { # <dir> <service,...> [+overlay...] -- <compose args...>
    local dir=$1 services=${2//,/ } svc other with args=() overlays=() env=()
    shift 2
    while [ "$1" != -- ]; do overlays+=("$REPO_ROOT/${1#+}"); shift; done
    shift
    args=(-p "${COMPOSE_PROJECT:-config}" --project-directory "$dir"
          --env-file "$REPO_ROOT/instance.env.defaults")
    for svc in $services; do args+=(--env-file "$REPO_ROOT/services/$svc/env.defaults"); done
    for svc in $services; do [ -f "$dir/$svc.env" ] && args+=(--env-file "$dir/$svc.env"); done
    [ -f "$dir/instance.env" ] && args+=(--env-file "$dir/instance.env")
    # as pihx: every compose.yaml, then the with-files whose other service is present, then overrides
    for svc in $services; do args+=(-f "$REPO_ROOT/services/$svc/compose.yaml"); done
    for svc in $services; do
        for with in "$REPO_ROOT/services/$svc"/with-*.yaml; do
            [ -f "$with" ] || continue
            other=$(basename "$with" .yaml); other=${other#with-}
            [[ " $services " == *" $other "* ]] && args+=(-f "$with")
        done
    done
    for svc in $services; do [ -f "$dir/$svc.override.yaml" ] && args+=(-f "$dir/$svc.override.yaml"); done
    for svc in "${overlays[@]}"; do args+=(-f "$svc"); done
    env=(PATH="$PATH" HOME="$HOME" PIHX_TOOLS="$REPO_ROOT" PIHX_INSTANCE_DIR="$dir"
         SERVICE_NAME="${COMPOSE_PROJECT:-config}" PIHX_INSTANCE="${COMPOSE_PROJECT:-config}"
         PIHX_BACKUP_PLAN="$(backup_plan "$services")"
         "${EXTRA_ENV[@]}")
    mapfile -t -O "${#env[@]}" env < <(image_variables)
    [ -z "${DOCKER_HOST:-}" ] || env+=(DOCKER_HOST="$DOCKER_HOST")
    [ -z "${DOCKER_CONFIG:-}" ] || env+=(DOCKER_CONFIG="$DOCKER_CONFIG")
    env -i "${env[@]}" docker compose "${args[@]}" "$@"
}

# docker compose on an instance made by create_instance, as pihx runs it.
instance_compose_of() { # <instance> <compose args...>
    local name=$1 services
    shift
    services=$(cd "$PIHX_HOME/$name" && ls ./*.env | sed 's|^\./||; s|\.env$||' | grep -vx instance | paste -sd, -)
    COMPOSE_PROJECT=$name instance_compose "$PIHX_HOME/$name" "$services" -- "$@"
}

create_instance() { # <name> [create options...]
    local name=$1; shift
    "$BIN/openmrs-docker" "$name" create "$@" >/dev/null
}

# The MySQL 8.4 option set (utils/lib/mysql/8.4.options) as openmrs-db.env lines, prefixed OPENMRS_DB_OPT_,
# as services/openmrs-db/README.md says to add them.
mysql_84_options() {
    sed -n "s/^[a-z]/OPENMRS_DB_OPT_&/p" "$REPO_ROOT/utils/lib/mysql/8.4.options"
}

# As create_instance, with openmrs-db on MySQL 8.4 and its 8.4 options (mysql_84_options).
create_instance_84() { # <name> [create options...]
    create_instance "$@"
    mysql_84_options >> "$(env_file_of "$1" openmrs-db)"
    set_env_value "$1" openmrs-db OPENMRS_DB_IMAGE_TAG 8.4
}

# Runs `openmrs-docker <name> initialize <args>` via bats `run`, capped so a hung restore fails the
# test instead of waiting out initialize's own hour-long wait.
run_initialize() { # <name> <initialize args...>
    local name=$1; shift
    run timeout 300 "$BIN/openmrs-docker" "$name" initialize "$@"
}

# Makes a new directory for initialize --from, each entry a link to its source (relative to the
# current directory), and prints its path.
from_folder() { # <entry> <source> [<entry> <source>...]
    local folder source
    folder=$(mktemp -d "$BATS_TEST_TMPDIR/from.XXXXXX")
    while [ $# -gt 0 ]; do
        source=${2%/}
        case $source in /*) ;; *) source=$PWD/$source ;; esac
        ln -s "$source" "$folder/$1"
        shift 2
    done
    echo "$folder"
}

# Test-only cleanup of a test's instance <name> (pihx destroy asks, and archives first): its
# containers and networks (Compose's project label), its volumes (pihx's label, Compose's project
# label, or named <name>_...) and its directory. Only a name under this run's RUN_PREFIX, so it can't
# touch anything that isn't a test's.
# Fails, naming them, if any container of instance <name> has an anonymous volume (an image VOLUME
# the compose file doesn't mount).
assert_no_anonymous_volumes() { # <name>
    local ids found
    ids=$(docker ps -aq --filter "label=com.docker.compose.project=$1")
    [ -n "$ids" ] || { echo "assert_no_anonymous_volumes: $1 has no containers" >&2; return 1; }
    # <container> <volume>:<path>...; an anonymous volume's name is 64 hex digits.
    # shellcheck disable=SC2086 # one id per word
    found=$(docker inspect -f '{{.Name}}{{range .Mounts}}{{if eq .Type "volume"}} {{.Name}}:{{.Destination}}{{end}}{{end}}' $ids \
        | awk '{ for (i = 2; i <= NF; i++) if ($i ~ /^[0-9a-f]+:/ && index($i, ":") == 65) print substr($1, 2), substr($i, 66) }')
    if [ -n "$found" ]; then
        printf 'anonymous volumes (container, path):\n%s\n' "$found" >&2
        return 1
    fi
}

remove_test_instance() { # <name>
    local name=${1:-} ids
    [ -n "$name" ] || return 0
    case $name in
        "$RUN_PREFIX"-*) ;;
        *) echo "remove_test_instance: '$name' isn't a test instance (under $RUN_PREFIX)" >&2; return 1 ;;
    esac
    ids=$(docker ps -aq --filter "label=com.docker.compose.project=$name")
    [ -z "$ids" ] || docker rm -f $ids >/dev/null
    ids=$( { docker volume ls -q --filter "label=pihx.instance=$name"
             docker volume ls -q --filter "label=com.docker.compose.project=$name"
             docker volume ls -q | awk -v p="${name}_" 'index($0, p) == 1'
           } | sort -u)
    [ -z "$ids" ] || docker volume rm -f $ids >/dev/null
    ids=$(docker network ls -q --filter "label=com.docker.compose.project=$name")
    [ -z "$ids" ] || docker network rm $ids >/dev/null
    if [ -d "$PIHX_HOME/$name" ]; then
        reclaim "$PIHX_HOME/$name"
        rm -rf "${PIHX_HOME:?}/$name"
    fi
    return 0
}

# Runs `<command> <name> destroy` via bats `run`, typing the instance's name and then `delete`.
run_destroy() { # <bin/pihx or bin/openmrs-docker> <name>
    run bash -c 'printf "%s\ndelete\n" "$2" | "$1" "$2" destroy' _ "$1" "$2"
}

# Runs `<command> <name> initialize <args> --replace` via bats `run`, typing <answers> (one line per
# prompt, e.g. "$NAME"$'\nreplace'), capped as run_initialize is.
run_replace() { # <bin/pihx or bin/openmrs-docker> <name> <answers> <initialize args...>
    run bash -c 'printf "%s\n" "$3" | timeout 300 "$1" "$2" initialize "${@:4}" --replace' _ "$@"
}

# A tiny, valid logical dump (plain SQL), for tests that need initialize to have a db source but
# aren't testing the database itself.
write_tiny_dump() { # <path>
    printf 'CREATE TABLE marker (id INT);\nINSERT INTO marker VALUES (1);\n' > "$1"
}

# A stand-in for an OpenMRS image, so start/wait/stop can run without one: it sleeps, and a curl
# shim answers openmrs.yaml's healthcheck (curl .../health/started) once it has started. With
# OMRS_EXTRA_stub_exit set (an instance's OMRS_EXTRA_* reach the container), it exits at once; with
# OMRS_EXTRA_stub_installing set, it never becomes ready (an install still running).
STUB_OPENMRS_IMAGE=distro-tools-test/stub-openmrs
build_stub_openmrs_image() {
    docker build -q -t "$STUB_OPENMRS_IMAGE" - >/dev/null <<'DOCKERFILE'
FROM alpine:3.21
RUN printf '#!/bin/sh\nexec test -e /tmp/started\n' > /usr/local/bin/curl && chmod +x /usr/local/bin/curl
CMD ["sh", "-c", "[ -z \"$OMRS_EXTRA_stub_exit\" ] || exit 1; [ -n \"$OMRS_EXTRA_stub_installing\" ] || touch /tmp/started; exec sleep 3600"]
DOCKERFILE
}

# --- openmrs-data fixtures -------------------------------------------------------------------------

# Builds a data directory covering every case the backup/restore scripts treat specially: a dotfile,
# nested dirs, real state (runtime properties, complex_obs), and the four distribution-artifact dirs
# that --exclude-distribution-artifacts empties.
make_data_fixture() { # <dir>
    mkdir -p "$1"/{modules,owa,configuration/addresshierarchy,frontend,complex_obs,.hidden,.openmrs-lib-cache}
    echo 'connection.url=jdbc:mysql://x/openmrs' > "$1/openmrs-runtime.properties"
    echo omod > "$1/modules/a.omod"
    echo owa > "$1/owa/app.zip"
    echo csv > "$1/configuration/addresshierarchy/h.csv"
    echo js > "$1/frontend/f.js"
    echo img > "$1/complex_obs/1.jpg"
    echo h > "$1/.hidden/h"
    echo cls > "$1/.openmrs-lib-cache/c.class"
}

# The full fixture tree, written out by hand (not computed from make_data_fixture).
FIXTURE_TREE="./.hidden
./.hidden/h
./.openmrs-lib-cache
./.openmrs-lib-cache/c.class
./complex_obs
./complex_obs/1.jpg
./configuration
./configuration/addresshierarchy
./configuration/addresshierarchy/h.csv
./frontend
./frontend/f.js
./modules
./modules/a.omod
./openmrs-runtime.properties
./owa
./owa/app.zip"

# The fixture tree after --exclude-distribution-artifacts: those four dirs kept, but empty, and
# .openmrs-lib-cache left out.
FIXTURE_TREE_EXCLUDED="./.hidden
./.hidden/h
./complex_obs
./complex_obs/1.jpg
./configuration
./frontend
./modules
./openmrs-runtime.properties
./owa"

tree_of() { # <dir>
    (cd "$1" && find . -mindepth 1 | LC_ALL=C sort)
}

tree_of_volume() { # <volume>
    docker run --rm -v "$1:/d:ro" alpine:3.21 sh -c 'cd /d && find . -mindepth 1 | LC_ALL=C sort'
}

# --- docker argv capture ---------------------------------------------------------------------------

# Puts a `docker` wrapper first on PATH that records every docker command line to $DOCKER_ARGV_LOG,
# then runs the real docker unchanged -- so a test can assert that no secret ever appears in a
# command line (and so in `ps`).
record_docker_argv() {
    local real shim_dir="$BATS_TEST_TMPDIR/docker-shim"
    real="$(command -v docker)"
    mkdir -p "$shim_dir"
    export DOCKER_ARGV_LOG="$BATS_TEST_TMPDIR/docker-argv.log"
    : > "$DOCKER_ARGV_LOG"
    cat > "$shim_dir/docker" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$DOCKER_ARGV_LOG"
exec "$real" "\$@"
EOF
    chmod +x "$shim_dir/docker"
    export PATH="$shim_dir:$PATH"
}

assert_not_in_docker_argv() { # <secret>
    [ -s "$DOCKER_ARGV_LOG" ] || fail "no docker commands were recorded"
    if grep -qF -- "$1" "$DOCKER_ARGV_LOG"; then
        fail "secret appeared in a docker command line: $(grep -F -- "$1" "$DOCKER_ARGV_LOG")"
    fi
}

# Runs <command...> and fails if <secret> appears in any process's command line while it runs. The
# host's ps also lists processes inside containers, which record_docker_argv doesn't see. The secret
# is read from a file, so the grep doing the checking can't match itself.
assert_not_in_ps_while() { # <secret> <command...>
    local secret_file="$BATS_TEST_TMPDIR/ps-secret" seen="$BATS_TEST_TMPDIR/ps-seen" pid
    printf '%s\n' "$1" > "$secret_file"; shift
    : > "$seen"
    "$@" 3>&- &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        ps -eo args | grep -F -f "$secret_file" >> "$seen" || true
        sleep 0.05
    done
    wait "$pid" || fail "command failed: $*"
    [ ! -s "$seen" ] || fail "secret appeared in a command line: $(sort -u "$seen")"
}

# --- Images ----------------------------------------------------------------------------------------

# A throwaway registry on 127.0.0.1, which Docker allows without TLS: an image pushed there has a
# registry digest, like a pulled one. Sets REGISTRY to its host:port.
start_registry() { # <container name>
    docker run -d --name "$1" -p 127.0.0.1::5000 registry:2 >/dev/null
    REGISTRY="127.0.0.1:$(docker port "$1" 5000/tcp | head -1 | sed 's/.*://')"
    export REGISTRY
    # Until it answers, so a push straight after doesn't fail.
    local i
    for i in $(seq 50); do
        curl -fs "http://$REGISTRY/v2/" >/dev/null && return 0
        sleep 0.1
    done
    fail "registry $1 didn't start"
}

# Builds a small image <ref> that sleeps, different for each <marker>.
build_test_image() { # <ref> <marker>
    docker build -q -t "$1" - >/dev/null <<DOCKERFILE
FROM alpine:3.21
RUN echo "$2" > /marker
CMD ["sleep", "3600"]
DOCKERFILE
}

image_id() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null; }

# Untags the images whose repository starts with <prefix> (a test's), deleting each once it has no
# other tag. By name, not ID: another test's identical image shares the ID.
remove_images() { # <prefix>
    local refs
    refs=$(docker images --format '{{.Repository}}:{{.Tag}}' | awk -v p="$1" 'index($0, p) == 1')
    [ -z "$refs" ] || docker rmi $refs >/dev/null 2>&1 || true
}
