#!/usr/bin/env bats
# Every service directory under services/ is valid Compose against its own defaults (and those of
# the services it requires), and the services render as they should together. Compose is run as pihx
# runs it: the instance's env files in override order, an environment of only what pihx sets, and
# the instance directory as the project directory.
#
# The tree's structure (the three files, the manifest, the env file convention, no relative paths)
# is checked by pihx/tests/test_service_tree.py, which needs PyYAML and so runs in pihx-runtime
# (test/run unit).

load ../helpers

setup_file() {
    export ALL_SERVICES
    ALL_SERVICES=$(cd "$REPO_ROOT/services" && ls -d */ | tr -d / | paste -sd' ' -)
}

# The placeholder values for what no service gives a default.
make_instance() { # <dir>
    local dir=$1
    mkdir -p "$dir"
    cat > "$dir/openmrs.env" <<'ENV'
OPENMRS_IMAGE_NAME=placeholder/openmrs
ENV
    echo "PETL_MYSQL_PASSWORD=Placeholder-1" > "$dir/petl.env"
    echo "SQLSERVER_SA_PASSWORD=Placeholder-1" > "$dir/sqlserver.env"
    echo "BIOMETRICS_LICENSE_BASE64=cGxhY2Vob2xkZXI=" > "$dir/biometrics.env"
    echo "OPENHIM_PASSWORD=Placeholder-1" > "$dir/openhim.env"
    printf '%s\n' ADVAPACS_MEDIATOR_INBOUND_SECRET=placeholder-secret \
        ADVAPACS_MEDIATOR_OPENHIM_INBOUND_CLIENT_PASSWORD=Placeholder-1 \
        ADVAPACS_MEDIATOR_OPENMRS_USERNAME=placeholder-user ADVAPACS_MEDIATOR_OPENMRS_PASSWORD=Placeholder-1 \
        ADVAPACS_MEDIATOR_ADVAPACS_CLIENT_ID=placeholder-id ADVAPACS_MEDIATOR_ADVAPACS_CLIENT_SECRET=placeholder-secret \
        ADVAPACS_MEDIATOR_ADVAPACS_WEBHOOK_SECRET=placeholder-webhook \
        ADVAPACS_MEDIATOR_PATIENT_IDENTIFIER_SYSTEM=urn:placeholder \
        ADVAPACS_MEDIATOR_ACCESSION_NUMBER_SYSTEM=urn:placeholder-accession \
        ADVAPACS_MEDIATOR_PLACER_ORDER_NUMBER_SYSTEM=urn:placeholder-placer > "$dir/openhim-advapacs-mediator.env"
    printf '%s\n' ADVAPACS_GATEWAY_REGION=placeholder-region ADVAPACS_GATEWAY_ACCESS_KEY_ID=placeholder-id \
        ADVAPACS_GATEWAY_ACCESS_KEY_SECRET=placeholder-secret > "$dir/advapacs-gateway.env"
    echo "BACKUP_ARCHIVE_PASSWORD=Placeholder-1" > "$dir/backups.env"
    echo "DHIS2_DB_PASSWORD=Placeholder-1" > "$dir/dhis2-db.env"
    echo "DHIS2_VERSION=2.43.2.1" > "$dir/dhis2.env"
}

# <service> and, recursively, the services its manifest requires.
closure() {
    local svc=$1 required
    echo "$svc"
    for required in $(sed -n 's/^requires: *\[\(.*\)\]/\1/p' "$REPO_ROOT/services/$svc/service.yaml" | tr ',' ' '); do
        closure "$required"
    done
}

# All the services together; the arguments follow `config`.
make_and_run() {
    local dir="$BATS_TEST_TMPDIR/instance"
    make_instance "$dir"
    instance_compose "$dir" "${ALL_SERVICES// /,}" -- config "$@"
}

# A failure mentioning an unset variable always means an inline script's `$VAR` that should have
# been escaped as `$$VAR`.
assert_valid() {
    assert_success
    refute_output --partial 'variable is not set'
}

@test "every service has a manifest, a compose file and env defaults, and no other service is missing from the tree" {
    local svc
    [ -n "$ALL_SERVICES" ]
    for svc in $ALL_SERVICES; do
        [ -f "$REPO_ROOT/services/$svc/service.yaml" ] || fail "$svc: no service.yaml"
        [ -f "$REPO_ROOT/services/$svc/compose.yaml" ] || fail "$svc: no compose.yaml"
        [ -f "$REPO_ROOT/services/$svc/env.defaults" ] || fail "$svc: no env.defaults"
    done
}

@test "every service is valid Compose with its own defaults and those of the services it requires" {
    local svc dir="$BATS_TEST_TMPDIR/instance" failures=""
    EXTRA_ENV=()
    make_instance "$dir"
    for svc in $ALL_SERVICES; do
        run instance_compose "$dir" "$(closure "$svc" | sort -u | paste -sd, -)" -- config -q
        if [ "$status" -ne 0 ] || [[ "$output" == *'variable is not set'* ]]; then
            failures+="$svc: $output"$'\n'
        fi
    done
    [ -z "$failures" ] || fail "$failures"
}

@test "every service together is valid" {
    EXTRA_ENV=()
    run make_and_run -q
    assert_valid
}

@test "a required value with no default is refused with its message when the instance doesn't set it" {
    local dir="$BATS_TEST_TMPDIR/instance" svc var
    EXTRA_ENV=()
    make_instance "$dir"
    for pair in openmrs:OPENMRS_IMAGE_NAME petl:PETL_MYSQL_PASSWORD sqlserver:SQLSERVER_SA_PASSWORD \
            biometrics:BIOMETRICS_LICENSE_BASE64 dhis2-db:DHIS2_DB_PASSWORD dhis2:DHIS2_VERSION \
            advapacs-gateway:ADVAPACS_GATEWAY_REGION openhim:OPENHIM_PASSWORD \
            openhim-advapacs-mediator:ADVAPACS_MEDIATOR_INBOUND_SECRET \
            openhim-advapacs-mediator:ADVAPACS_MEDIATOR_OPENHIM_INBOUND_CLIENT_PASSWORD \
            openhim-advapacs-mediator:ADVAPACS_MEDIATOR_OPENMRS_PASSWORD; do
        svc=${pair%%:*} var=${pair#*:}
        cp "$dir/$svc.env" "$dir/$svc.env.saved"
        grep -v "^$var=" "$dir/$svc.env.saved" > "$dir/$svc.env" || true
        run instance_compose "$dir" "$(closure "$svc" | sort -u | paste -sd, -)" -- config -q
        assert_failure
        assert_output --partial "$var"
        mv "$dir/$svc.env.saved" "$dir/$svc.env"
    done
}

@test "env values with special characters survive Compose's reading, from defaults and from the instance's file" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    # a default with `&`, `%` and a `${...}` that isn't Compose's to expand (petl's)
    run instance_compose "$dir" openmrs-db,petl -- --profile petl config --format json
    assert_success
    run jq -r '.services.petl.environment.PETL_MYSQL_OPTIONS' <<< "$output"
    assert_output --partial 'default_storage_engine%3DInnoDB&useUnicode=true'
    assert_output --partial 'serverTimezone=$${user.timezone}'   # `config` shows a literal $ as $$
    assert_output --partial '&allowPublicKeyRetrieval=true'
    # single-quoted values in the instance's file stay literal
    cat > "$dir/openmrs-db.env" <<'ENV'
OPENMRS_DB_PASSWORD='p$w #rd "q" `x` \y'
ENV
    run instance_compose "$dir" openmrs-db -- config --format json
    assert_success
    run jq -r '.services["openmrs-db"].environment.MYSQL_PASSWORD' <<< "$output"
    assert_output 'p$$w #rd "q" `x` \y'   # `config` writes a literal $ as $$
}

@test "an instance's <svc>.override.yaml applies after the service's compose file" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    printf 'services:\n  openmrs-db:\n    ports: !override\n      - "13306:3306"\n' > "$dir/openmrs-db.override.yaml"
    run instance_compose "$dir" openmrs-db -- config --format json
    assert_success
    run jq -r '.services["openmrs-db"].ports[] | "\(.published):\(.target)"' <<< "$output"
    assert_output '13306:3306'
}

# The openmrs-docker extension's dev and build overlays (openmrs/modes/), and the services' restore
# overlays (services/<svc>/restore/), checked with the values the extension and initialize set.
overlay_config() { # <overlay...>, under openmrs/modes/ or services/
    EXTRA_ENV=(OPENMRS_DB_RESTORE_PATH=/tmp/openmrs-db.sql OPENMRS_DB_RESTORE_NAME=openmrs-db.sql
        OPENMRS_DB_RESTORE_ARCHIVE=archive.7z DHIS2_DB_RESTORE_PATH=/tmp/dhis2-db.sql
        DHIS2_DB_RESTORE_NAME=dhis2-db.sql DHIS2_DB_RESTORE_ARCHIVE=archive.7z OPENMRS_RESTORE_PATH=/tmp/openmrs.7z
        OPENMRS_RESTORE_NAME=openmrs.7z OPENMRS_RESTORE_ARCHIVE=archive.7z OPENMRS_DATA_OWNER=1:1
        OPENMRS_DISTRO_DIR=/tmp/distro ALPINE_IMAGE=placeholder/alpine P7ZIP_IMAGE=placeholder/p7zip
        OPENMRS_DB_PERCONA_IMAGE=placeholder/percona MYSQL_CLIENT_IMAGE=placeholder/mysql
        OPENMRS_DB_LOAD_BUFFER_POOL_SIZE=268435456 OPENMRS_DB_LOAD_THREADS=2 OPENMRS_DB_LOAD_DDL_BUFFER_SIZE=16777216)
    local dir="$BATS_TEST_TMPDIR/instance"
    make_instance "$dir"
    # OVERLAY_CONFIG_ARGS: what config prints (default: nothing, only the check)
    instance_compose "$dir" "${ALL_SERVICES// /,}" "${@/#/+}" -- config ${OVERLAY_CONFIG_ARGS:--q}
}

@test "dev, build and every restore overlay is valid with the services" {
    local o failures=""
    for o in openmrs/modes/dev.yaml openmrs/modes/build.yaml services/openmrs-db/restore/dump.yaml \
            services/openmrs-db/restore/dump-archive.yaml services/dhis2-db/restore/dump.yaml \
            services/dhis2-db/restore/dump-archive.yaml services/openmrs/restore/archive.yaml \
            services/openmrs/restore/directory.yaml services/openmrs-db/restore/mysqlsh.yaml; do
        run overlay_config "$o"
        if [ "$status" -ne 0 ] || [[ "$output" == *'variable is not set'* ]]; then failures+="$o: $output"$'\n'; fi
    done
    run overlay_config services/openmrs-db/restore/datadir.yaml services/openmrs-db/restore/reset-accounts.yaml
    [ "$status" -eq 0 ] || failures+="datadir: $output"$'\n'
    run overlay_config services/openmrs-db/restore/percona.yaml services/openmrs-db/restore/reset-accounts.yaml
    [ "$status" -eq 0 ] || failures+="percona: $output"$'\n'
    run overlay_config services/openmrs-db/restore/dump-archive.yaml services/openmrs/restore/archive.yaml
    [ "$status" -eq 0 ] || failures+="both: $output"$'\n'
    [ -z "$failures" ] || fail "$failures"
}

@test "an OMRS_EXTRA_* variable in openmrs.env reaches the openmrs container's environment" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    echo "OMRS_EXTRA_pihmalawi_warehouse_connection_url='jdbc:mysql://openmrs-db:3306/openmrs_warehouse'" >> "$dir/openmrs.env"
    run instance_compose "$dir" openmrs-db,openmrs -- config
    assert_success
    assert_output --partial 'OMRS_EXTRA_pihmalawi_warehouse_connection_url: jdbc:mysql://openmrs-db:3306/openmrs_warehouse'
}

@test "openmrs sets pih_config under the image's own OMRS_EXTRA_ name, so it overrides the image default" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    echo "OPENMRS_PIH_CONFIG='haiti,haiti-test'" >> "$dir/openmrs.env"
    run instance_compose "$dir" openmrs-db,openmrs -- config
    assert_success
    assert_output --partial 'OMRS_EXTRA_pih_config: haiti,haiti-test'
    refute_output --partial 'OMRS_EXTRA_PIH_CONFIG'
}

@test "openmrs lets Connector/J fetch caching_sha2_password's public key, and an instance can change the extra args" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    run instance_compose "$dir" openmrs-db,openmrs -- config --format json
    assert_success
    run jq -r '.services.openmrs.environment.OMRS_CONFIG_CONNECTION_EXTRA_ARGS' <<< "$output"
    assert_output '&allowPublicKeyRetrieval=true'
    echo "OPENMRS_DB_CONNECTION_EXTRA_ARGS='&useSSL=false'" >> "$dir/openmrs.env"
    run instance_compose "$dir" openmrs-db,openmrs -- config --format json
    run jq -r '.services.openmrs.environment.OMRS_CONFIG_CONNECTION_EXTRA_ARGS' <<< "$output"
    assert_output '&useSSL=false'
}

@test "openmrs fails 'wait' as soon as it is unhealthy" {
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    run jq -r '.services.openmrs.labels["pihx.wait"]' <<< "$output"
    assert_output fail-on-unhealthy
}

@test "openhim-core runs an init process, so zombie ssl_client processes from its healthcheck are reaped" {
    # BusyBox wget spawns an ssl_client helper per HTTPS request. When wget exits, the helper is
    # reparented to the container's PID 1 -- in openhim-core that's Node, which never reaps it.
    # Each zombie pins a seccomp filter's BPF JIT memory until the host can't load new filters.
    EXTRA_ENV=()
    run make_and_run openhim-core
    assert_success
    assert_output --partial 'init: true'
}

@test "openmrs-db's server gets the toolkit and its own options dirs, and its env defaults set no OPENMRS_DB_OPT_" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    echo "OPENMRS_DB_OPT_max_allowed_packet=256M" > "$dir/openmrs-db.env"
    run instance_compose "$dir" openmrs-db -- config openmrs-db
    assert_success
    assert_output --partial 'server-entrypoint.sh'
    assert_output --partial 'MYSQL_SERVICE_OPTIONS_DIR: /pihx-mysql-service'
    assert_output --partial 'target: /pihx-mysql'
    assert_output --partial 'target: /pihx-mysql-service'
    assert_output --partial 'utils/lib/mysql'
    assert_output --partial 'services/openmrs-db/options'
    # an instance's own option still reaches the container, to win over the files
    assert_output --partial 'OPENMRS_DB_OPT_max_allowed_packet: 256M'
    run grep '^OPENMRS_DB_OPT_' "$REPO_ROOT/services/openmrs-db/env.defaults"
    assert_failure
    # the dump restore overlay keeps the entrypoint and both mounts, and adds its own options
    OVERLAY_CONFIG_ARGS="openmrs-db" run overlay_config services/openmrs-db/restore/dump.yaml
    assert_success
    assert_output --partial 'server-entrypoint.sh'
    assert_output --partial 'target: /pihx-mysql-service'
    assert_output --partial 'OPENMRS_DB_OPT_skip_log_bin'
}

@test "no service's env.defaults sets a variable with the MYSQL_OPT_PREFIX its compose file gives" {
    local compose svc prefix failures=""
    for compose in "$REPO_ROOT"/services/*/compose.yaml; do
        svc=$(basename "$(dirname "$compose")")
        prefix=$(sed -n 's/^ *MYSQL_OPT_PREFIX: *//p' "$compose" | head -1)
        [ -n "$prefix" ] || continue
        if grep -q "^$prefix" "$REPO_ROOT/services/$svc/env.defaults" 2>/dev/null; then
            failures+="$svc: env.defaults sets $prefix*"$'\n'
        fi
    done
    [ -z "$failures" ] || fail "$failures"
}

@test "every .options file under utils/lib/mysql/options and services/*/options parses" {
    local file base engine version dir failures="" opts_dir
    for file in "$REPO_ROOT"/utils/lib/mysql/options/*.options "$REPO_ROOT"/services/*/options/*.options; do
        [ -f "$file" ] || continue
        base=$(basename "$file" .options)
        dir=$(dirname "$file")
        engine=mysql
        version=8.4
        case "$base" in
            base) ;;
            *-*) engine=${base%%-*}; version=${base#*-} ;;
            *) engine=$base ;;
        esac
        case "$dir" in
            */utils/lib/mysql/options) opts_dir= ;;
            *) opts_dir=$dir ;;
        esac
        # the toolkit's options sit next to the script, so a service's file is read through
        # --service-options and the toolkit's own through its own directory
        run bash "$REPO_ROOT/utils/lib/mysql/server-options.sh" ${opts_dir:+--service-options="$opts_dir"} \
            --engine="$engine" --version="$version"
        if [ "$status" -ne 0 ]; then failures+="$file: $output"$'\n'; fi
    done
    [ -z "$failures" ] || fail "$failures"
}

@test "the accounts and logins PETL declares reach openmrs-db's and sqlserver's setup only when the instance has both, and openmrs-db and sqlserver don't mention PETL" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    echo "PETL_MYSQL_REPORTING_DATABASE=reporting" >> "$dir/petl.env"
    run instance_compose "$dir" openmrs-db,sqlserver,petl -- config --format json
    assert_success
    local config=$output
    run jq -r '.services["openmrs-db-accounts"].environment | .OPENMRS_DB_ACCOUNT_PETL_USER, .OPENMRS_DB_ACCOUNT_PETL_PASSWORD,
        .OPENMRS_DB_ACCOUNT_PETL_GRANTS, .OPENMRS_DB_ACCOUNT_PETL_DATABASES' <<< "$config"
    assert_output $'petl\nPlaceholder-1\nALL ON *.*\nreporting'
    run jq -r '.services["sqlserver-setup"].environment | .SQLSERVER_LOGIN_PETL_USER, .SQLSERVER_LOGIN_PETL_DATABASES' <<< "$config"
    assert_output $'petl\nopenmrs_reporting'
    run instance_compose "$dir" openmrs-db,sqlserver -- config --format json
    assert_success
    run jq -r '[.services["openmrs-db-accounts"].environment, .services["sqlserver-setup"].environment]
        | map(to_entries[] | select(.key | test("_PETL_")) | .value) | join("")' <<< "$output"
    assert_output ''
    # (without petl, nothing mentions it)
    rm "$dir/petl.env"
    run instance_compose "$dir" openmrs-db,sqlserver -- config --format json
    assert_success
    refute_output --partial PETL
}

@test "sqlserver listens on 1433 inside the network, whatever host port it publishes" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    echo "SQLSERVER_PUBLISHED_PORT=1434" >> "$dir/sqlserver.env"
    run instance_compose "$dir" sqlserver -- config --format json
    assert_success
    run jq -r '.services.sqlserver.ports[] | "\(.published):\(.target)"' <<< "$output"
    assert_output '1434:1433'
}

@test "openhim has JWT authentication off, and openhim-setup passes no credentials on curl's command line" {
    EXTRA_ENV=()
    run make_and_run openhim-core openhim-setup
    assert_success
    # Unset, not "false": core reads env vars as strings, and the string "false" is truthy.
    refute_output --partial 'authentication_enableJWTAuthentication'
    refute_output --partial 'authentication_jwt_secretOrPublicKey'
    refute_output --regexp 'curl [^\n]*-u'
}

@test "openhim services talk plain HTTP inside the Docker network, and publish only the ports that are used from outside" {
    local config
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    # no HTTPS to openhim-core, and nothing that skips certificate checks
    run jq -r '.services | to_entries[] | select(.key | startswith("openhim") or startswith("mongo")) | .value' <<< "$config"
    refute_output --partial 'https://openhim-core'
    refute_output --partial 'no-check-certificate'
    refute_output --partial 'TRUST_SELF_SIGNED'
    refute_output --regexp 'curl -[a-z]*k'
    run jq -r '.services["openhim-core"].environment.api_protocol' <<< "$config"
    assert_output http
    # so the console's Secure session cookie can be set behind the TLS-terminating proxy
    run jq -r '.services["openhim-core"].environment.api_trustProxy' <<< "$config"
    assert_output true
    # OpenHIM's own images on release tags, not latest
    run jq -r '.services["openhim-core"].image, .services["openhim-console"].image' <<< "$config"
    refute_output --partial ':latest'
    run jq -r '.services["openhim-core"].environment | .mongo_url, .mongo_atnaUrl' <<< "$config"
    assert_output $'mongodb://mongo-db/openhim\nmongodb://mongo-db/openhim'
    # the admin API (for the console, which runs in the admin's browser) and the router's HTTP port
    run jq -c '[.services["openhim-core"].ports[].target] | sort' <<< "$config"
    assert_output '[5001,8080]'
    run jq -c '[.services["openhim-console"].ports[].target]' <<< "$config"
    assert_output '[80]'
    run jq -r '[.services["mongo-db"].ports // [], .services["openhim-advapacs-mediator"].ports // []] | flatten | length' <<< "$config"
    assert_output 0
}

@test "the openhim console's addresses follow its host ports unless set" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    printf 'OPENHIM_CONSOLE_HOST_PORT=9100\nOPENHIM_ADMIN_API_HOST_PORT=8181\n' >> "$dir/openhim.env"
    run instance_compose "$dir" openhim -- config --format json
    assert_success
    run jq -r '.services["openhim-core"].environment.openhimConsoleBaseUrl, .services["openhim-console"].environment.OPENHIM_MEDIATOR_API_PORT' <<< "$output"
    assert_output $'http://localhost:9100\n8181'
}

@test "petl gets the properties in its file, and keeps its job history in a volume" {
    local dir="$BATS_TEST_TMPDIR/instance" json
    EXTRA_ENV=()
    make_instance "$dir"
    echo "DATASOURCES_OPENMRS_CESCI_HOST='openmrs-db'" >> "$dir/petl.env"
    run instance_compose "$dir" openmrs-db,petl -- --profile petl config --format json
    assert_success
    json=$output
    run jq -r '.services.petl.environment.DATASOURCES_OPENMRS_CESCI_HOST' <<< "$json"
    assert_output openmrs-db
    run jq -r '.services.petl.volumes[] | "\(.source):\(.target)"' <<< "$json"
    assert_output "petl-data:/home/petl/data"
}

@test "the openhim, mediator, gateway and simulator containers each have a memory limit, and all but the gateway a healthcheck" {
    local config svc
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    for svc in mongo-db openhim-core openhim-console openhim-advapacs-mediator advapacs-gateway modality-simulator; do
        run jq -r --arg s "$svc" '.services[$s].deploy.resources.limits.memory // empty' <<< "$config"
        [ -n "$output" ] || fail "$svc: no memory limit"
    done
    # the simulator's healthcheck is its image's; the gateway has nothing fixed to check (compose.yaml)
    for svc in mongo-db openhim-core openhim-console openhim-advapacs-mediator; do
        run jq -r --arg s "$svc" '.services[$s].healthcheck.test // empty' <<< "$config"
        [ -n "$output" ] || fail "$svc: no healthcheck"
    done
    # left to itself, MongoDB sizes its cache from the memory it sees, which can be the host's
    run jq -r '.services["mongo-db"].command | join(" ")' <<< "$config"
    assert_output '--wiredTigerCacheSizeGB 0.25'
}

@test "the mediator gets its prefixed ADVAPACS_MEDIATOR_* settings under the names it reads, and no unprefixed OPENMRS_* ones" {
    local config
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    run jq -r '.services["openhim-advapacs-mediator"].environment
        | .OPENMRS_BASE_URL, .OPENMRS_USERNAME, .ADVAPACS_CLIENT_ID, .ADVAPACS_WEBHOOK_SECRET, .ADVAPACS_PATIENT_IDENTIFIER_SYSTEM' <<< "$config"
    assert_output $'http://openmrs:8080/openmrs\nplaceholder-user\nplaceholder-id\nplaceholder-webhook\nurn:placeholder'
    # nothing in its files looks like openmrs's own variables
    run grep -E '^(OPENMRS|ADVAPACS_(CLIENT|WEBHOOK|BASE|PATIENT|PRACTITIONER))_' "$REPO_ROOT/services/openhim-advapacs-mediator/env.defaults"
    assert_failure
}

@test "the mediator gets the AdvaPACS Site settings, which are optional" {
    local dir="$BATS_TEST_TMPDIR/instance"
    EXTRA_ENV=()
    make_instance "$dir"
    run instance_compose "$dir" "$(closure openhim-advapacs-mediator | paste -sd, -)" -- config --format json
    assert_success
    run jq -c '.services["openhim-advapacs-mediator"].environment
        | [.ADVAPACS_SITE_MAP, .ADVAPACS_ORGANIZATION]' <<< "$output"
    assert_output '["",""]'
    printf '%s\n' ADVAPACS_MEDIATOR_SITE_MAP=vl-bots=LS-DM-BOTS ADVAPACS_MEDIATOR_ORGANIZATION=LS-DM \
        >> "$dir/openhim-advapacs-mediator.env"
    run instance_compose "$dir" "$(closure openhim-advapacs-mediator | paste -sd, -)" -- config --format json
    assert_success
    run jq -c '.services["openhim-advapacs-mediator"].environment
        | [.ADVAPACS_SITE_MAP, .ADVAPACS_ORGANIZATION]' <<< "$output"
    assert_output '["vl-bots=LS-DM-BOTS","LS-DM"]'
}

@test "advapacs-gateway uses the host's network, publishes nothing, and keeps its data directory in a volume" {
    local config
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    # its DICOM and HL7 ports are whatever AdvaPACS is configured with
    run jq -r '.services["advapacs-gateway"] | .network_mode, (.ports // [] | length)' <<< "$config"
    assert_output $'host\n0'
    # a release tag, as AdvaPACS recommends, not latest
    run jq -r '.services["advapacs-gateway"].image' <<< "$config"
    assert_output --regexp '^advahealthsolutions/advapacs-gateway:[0-9]'
    # the instance's prefixed ADVAPACS_GATEWAY_* settings, under the names the gateway reads
    run jq -r '.services["advapacs-gateway"].environment
        | .ADVAPACS_REGION, .ADVAPACS_ACCESS_KEY_ID, .ADVAPACS_ACCESS_KEY_SECRET' <<< "$config"
    assert_output $'placeholder-region\nplaceholder-id\nplaceholder-secret'
    # the image's default data directory, which the gateway's Data Directory in AdvaPACS must stay at
    run jq -r '.services["advapacs-gateway"].volumes[] | select(.type == "volume") | .target' <<< "$config"
    assert_output /opt/AdvaHealthSolutions/AdvaPACSGateway
}

@test "modality-simulator reaches the gateway through the host, keeps its log in a volume, and mounts its stations file read-only" {
    local config
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    # the gateway uses the host's network, so it's reached through the host; no hard dependency,
    # since the gateway may be outside the instance and opens its port only once configured
    run jq -c '.services["modality-simulator"].extra_hosts' <<< "$config"
    assert_output --partial 'host.docker.internal'
    assert_output --partial 'host-gateway'
    run jq -r '.services["modality-simulator"].depends_on // {} | has("advapacs-gateway")' <<< "$config"
    assert_output false
    run jq -r '.services["modality-simulator"].ports[] | "\(.published):\(.target)"' <<< "$config"
    assert_output '8095:8080'
    # its settings are in the stations file, not the environment
    run jq -r '.services["modality-simulator"].environment | has("MODALITY_SIMULATOR_GATEWAY_AE")' <<< "$config"
    assert_output false
    run jq -r '.services["modality-simulator"].volumes[] | "\(.type) \(.target) \(.read_only // false)"' <<< "$config"
    assert_output $'volume /data false\nbind /config true'
    # the stations file's directory defaults to one in the instance
    run jq -r '.services["modality-simulator"].volumes[] | select(.target == "/config") | .source' <<< "$config"
    assert_output "$BATS_TEST_TMPDIR/instance/modality-simulator-config"
}

@test "biometrics publishes nothing, keeps a stable hostname and its data and license identity in volumes, and passes its settings under the image's names" {
    local config
    EXTRA_ENV=()
    run make_and_run --format json
    assert_success
    config=$output
    # OpenMRS reaches it on the instance's network as http://biometrics:9000
    run jq -r '.services.biometrics.ports // [] | length' <<< "$config"
    assert_output 0
    # the Neurotechnology license follows the hostname and the identity it keeps in /var/tmp, so both
    # must survive the container being recreated
    run jq -r '.services.biometrics.hostname' <<< "$config"
    assert_output "config-biometrics"
    # the instance's BIOMETRICS_* settings, under the image's PIH_BIOMETRICS_* names, with the app's own defaults
    run jq -r '.services.biometrics.environment
        | .PIH_BIOMETRICS_LICENSE_BASE64, .PIH_BIOMETRICS_MATCHING_THRESHOLD, .PIH_BIOMETRICS_MATCHING_SPEED,
          .PIH_BIOMETRICS_TEMPLATE_SIZE' <<< "$config"
    assert_output $'cGxhY2Vob2xkZXI=\n72\nLOW\nLARGE'
    run jq -r '.services.biometrics.image' <<< "$config"
    assert_output 'ghcr.io/pih/pih-biometrics:latest'
    run jq -r '.services.biometrics.volumes[] | "\(.type) \(.source) \(.target)"' <<< "$config"
    assert_output $'volume biometrics-data /opt/pih-biometrics/data\nvolume biometrics-licensing /var/tmp'
}

@test "backups gets openmrs-db's and openmrs's backup scripts and what they need only when the instance has them, and its image by its content tag" {
    local dir="$BATS_TEST_TMPDIR/instance" tag
    EXTRA_ENV=()
    make_instance "$dir"
    echo "OPENMRS_DATA_BACKUP_EXCLUDES='lucene activemq-data'" >> "$dir/openmrs.env"
    echo "OPENMRS_DB_BACKUP_EXTRA_DATABASES='bahmni_reports'" >> "$dir/openmrs-db.env"
    run instance_compose "$dir" openmrs-db,openmrs,backups -- config --format json
    assert_success
    local config=$output
    tag=$("$REPO_ROOT/utils/hash-directory.sh" "$REPO_ROOT/images/backup-tools")
    run jq -r '.services.backups.image, .services.backups.pull_policy' <<< "$config"
    assert_output "partnersinhealth/backup-tools:$tag"$'\nmissing'
    run jq -r '.services.backups.environment | .OPENMRS_DB_ROOT_PASSWORD, .OPENMRS_DATA_BACKUP_EXCLUDES,
        .BACKUP_PREFIX, .BACKUP_ARCHIVE_PASSWORD, .BACKUP_SCHEDULE' <<< "$config"
    assert_output $'openmrs\nlucene activemq-data\nconfig\nPlaceholder-1\n30 1 * * *'
    run jq -r '.services.backups.environment.OPENMRS_DB_BACKUP_EXTRA_DATABASES' <<< "$config"
    assert_output bahmni_reports
    run jq -r '.services.backups.depends_on["openmrs-db"].condition' <<< "$config"
    assert_output service_healthy
    run jq -r '.services.backups.volumes[] | "\(.source):\(.target):\(.read_only // false)"' <<< "$config"
    assert_line "backups:/backups:false"
    assert_line "openmrs-data:/sources/openmrs-data:true"
    assert_line "openmrs-data:/sources/openmrs:true"
    assert_line "$REPO_ROOT/services/openmrs-db/scripts:/opt/backup-services/openmrs-db:true"
    assert_line "$REPO_ROOT/services/openmrs/scripts:/opt/backup-services/openmrs:true"
    assert_line "$REPO_ROOT/utils/lib/in-container:/opt/backup-lib:true"
    assert_line "$REPO_ROOT/utils/lib/mysql:/opt/backup-mysql:true"
    # Without them, the backups container gets none of their values or scripts.
    run instance_compose "$dir" backups -- config --format json
    assert_success
    refute_output --partial OPENMRS
    # Without a password, nothing renders.
    rm "$dir/backups.env"
    run instance_compose "$dir" backups -- config
    assert_failure
    assert_output --partial "the password the backup archives are encrypted with"
}

@test "every backup script caps 7z's threads, so it fits the backups container's memory limit on a host with many CPUs" {
    run grep -n '7z a ' "$REPO_ROOT"/services/*/scripts/backup.sh "$REPO_ROOT"/utils/lib/mysql/backup-dump.sh
    assert_success
    run bash -c "grep -n '7z a ' '$REPO_ROOT'/services/*/scripts/backup.sh '$REPO_ROOT'/utils/lib/mysql/backup-dump.sh | grep -v -e ' -mmt2 '"
    assert_output ""
}

@test "no restore runs find -exec with \\;, whose exit status ignores a failed command" {
    run grep -rn -e '-exec .*\\;' "$REPO_ROOT"/services/*/restore/
    assert_output ""
}

@test "dhis2 runs its version's WAR at /dhis in the Tomcat tag it's given, and gets the database password from dhis2.env, where create puts it" {
    local dir="$BATS_TEST_TMPDIR/instance" config
    EXTRA_ENV=()
    make_instance "$dir"
    # create writes DHIS2_DB_PASSWORD into dhis2.env, the first service by name that refers to it
    # (captured_values), not dhis2-db.env.
    : > "$dir/dhis2-db.env"
    echo "DHIS2_DB_PASSWORD=Placeholder-1" >> "$dir/dhis2.env"
    run instance_compose "$dir" dhis2-db,dhis2 -- config --format json
    assert_success
    config=$output
    run jq -r '.services["dhis2-setup"].image, .services.dhis2.image' <<< "$config"
    assert_output $'tomcat:10.1-jdk17-temurin-noble\ntomcat:10.1-jdk17-temurin-noble'
    run jq -r '.services.dhis2.environment.CATALINA_OPTS' <<< "$config"
    assert_output '-Xms1g -Xmx3g -Ddhis2.war=/wars/dhis2-2.43.2.1.war -Dlog4j.configuration=log4j.properties -Dlog4j2.configurationFile=log4j2.xml'
    run jq -r '.services["dhis2-setup"].environment | .DHIS2_VERSION, .DHIS2_TOMCAT_TAG, .DHIS2_DB_PASSWORD, .DHIS2_BASE_URL' <<< "$config"
    assert_output $'2.43.2.1\n10.1-jdk17-temurin-noble\nPlaceholder-1\nhttp://localhost:8080/dhis'
    # Tomcat's container has it too, through env_file (dhis2.env); DHIS2 reads it from dhis.conf.
    run jq -r '.services.dhis2.environment.DHIS2_DB_PASSWORD, .services["dhis2-db"].environment.POSTGRES_PASSWORD' <<< "$config"
    assert_output $'Placeholder-1\nPlaceholder-1'
    run jq -r '.services.dhis2 | .init, .stop_grace_period, .ulimits.nofile.soft, .healthcheck.start_period' <<< "$config"
    assert_output $'true\n2m0s\n65536\n2h0m0s'
    run jq -r '.services.dhis2.depends_on | .["dhis2-setup"].condition, .["dhis2-db"].condition' <<< "$config"
    assert_output $'service_completed_successfully\nservice_healthy'
    # An instance sets its own tag (one before 2.41) and base URL.
    printf 'DHIS2_DB_PASSWORD=Placeholder-1\nDHIS2_VERSION=2.40.12\nDHIS2_TOMCAT_TAG=9-jdk11-temurin-noble\nDHIS2_BASE_URL=https://example.org/dhis\n' > "$dir/dhis2.env"
    run instance_compose "$dir" dhis2-db,dhis2 -- config --format json
    assert_success
    run jq -r '.services.dhis2.image, .services["dhis2-setup"].environment.DHIS2_BASE_URL' <<< "$output"
    assert_output $'tomcat:9-jdk11-temurin-noble\nhttps://example.org/dhis'
}

# The MySQL toolkit (utils/lib/mysql/) is for any MySQL service: what is a service's own (its names, its
# variables, its database) comes from the service's compose file or wrapper. A comment may name one
# as an example of why.
@test "utils/lib/mysql names no product or service outside comments" {
    cd "$REPO_ROOT"
    run sh -c "grep -rniE 'openmrs|petl|dhis2' utils/lib/mysql | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'"
    assert_output ''
}

@test "every utils/lib/mysql path a service mounts exists" {
    cd "$REPO_ROOT"
    local path missing=()
    for path in $(grep -ohE '\$\{PIHX_TOOLS\}/utils/lib/mysql/[^:" ]*' services/*/*.yaml services/*/restore/*.yaml | sort -u); do
        [ -e "${path/\$\{PIHX_TOOLS\}/$REPO_ROOT}" ] || missing+=("$path")
    done
    [ ${#missing[@]} -eq 0 ] || fail "missing: ${missing[*]}"
}
