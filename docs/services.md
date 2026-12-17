# Services

An instance is a set of services, and a service is a directory under `services/` in this repo.
Everything that exists only because of one service lives in its directory, so removing a service
means removing it.

| Service | What it is | Docs |
|---|---|---|
| `openmrs-db` | The OpenMRS database (MySQL or MariaDB), and the setup that keeps its declared accounts in place | [README](../services/openmrs-db/README.md) |
| `dhis2-db` | The DHIS2 database (PostgreSQL with PostGIS) | [README](../services/dhis2-db/README.md) |
| `dhis2` | DHIS2, in the stock Tomcat for its Java (requires `dhis2-db`) | [README](../services/dhis2/README.md), [Upgrading](dhis2.md) |
| `openmrs` | The OpenMRS application (requires `openmrs-db`) | [README](../services/openmrs/README.md) |
| `openhim` | OpenHIM: core, console and MongoDB | [README](../services/openhim/README.md) |
| `openhim-advapacs-mediator` | The AdvaPACS radiology-order mediator (requires `openhim`) | [README](../services/openhim-advapacs-mediator/README.md) |
| `advapacs-gateway` | AdvaPACS's on-premises gateway for DICOM from local modalities | [README](../services/advapacs-gateway/README.md) |
| `modality-simulator` | A fake CR, US and CT modality, for testing the gateway | [README](../services/modality-simulator/README.md) |
| `biometrics` | The pih-biometrics fingerprint server | [README](../services/biometrics/README.md) |
| `sqlserver` | Microsoft SQL Server, and the setup for its settings, databases and logins | [README](../services/sqlserver/README.md) |
| `petl` | The PETL ETL job, run against `openmrs-db` and writing to SQL Server | [README](../services/petl/README.md) |
| `openmrs-smoke-tests` | The PIH EMR smoke tests, run against the instance's OpenMRS | [CI workflows](ci-workflows.md#running-smoke-tests-locally) |
| `backups` | Scheduled, encrypted backups of the instance's services, uploaded off-site | [Backups](backups.md), [README](../services/backups/README.md) |

## Adding and removing services

An instance's services are the `<service>.env` files in its directory ([An instance's
files](env.md)). Choose them at `create`, or add and remove them later:

```bash
pihx <name> create --services=openmrs-db,openmrs,petl,sqlserver
pihx <name> add-service <svc>
pihx <name> remove-service <svc>
```

(`openmrs-docker <name> create` takes the same option, with `openmrs-db,openmrs` by default.)
`add-service` writes `<svc>.env` from the values in your environment that
the service knows, and refuses a service whose `requires` the instance lacks (e.g. a mediator
without `openhim`), changing nothing. `remove-service` removes that service's containers, keeps its
volumes (naming them) and deletes its env file. Deleting the file by hand and running
`pihx <name> update` does the same, since the files present are the instance's services.

A job (PETL) isn't brought up by `start`: run it with `pihx <name> run-service [--pull] <svc>
[command...]` (`--pull` pulls its image first; a plain `pull` skips it). `run-service` runs only a
job or a service behind a Compose profile (e.g. `openmrs-smoke-tests`), and refuses one that runs
with the instance (`openmrs`, `openmrs-db`, ...): a second copy on the same volumes could damage
them. It never starts or recreates what the service depends on (`--no-deps`), so start the instance
first if the service needs it.

## Writing a service

### The directory

```
services/<svc>/
  service.yaml             the manifest (required)
  compose.yaml             its containers (required)
  env.defaults             its defaults, literal KEY=value lines (required)
  options/                 a MySQL service's server options files (see Server options)
  with-<other>.yaml        what it adds to another service's containers, when the instance has both
  restore/                 overlays `initialize` adds, and the optional prepare and finish hooks
  start/                   its start-env scripts, if any (by convention)
  summary.sh               what `pihx <instance> summary` prints for it
  commands/<name>          `pihx <instance> <svc> <name>`
  scripts/                 scripts its containers mount
  README.md                its docs
```

The name is lowercase letters, digits, `-` and `_`, starting with a letter or digit, and can't be a
`pihx` command (`start`, `config`, ...) or `instance`. Only `service.yaml`, `compose.yaml` and
`env.defaults` are required; the rest is found by its presence. `pihx/tests/test_service_tree.py`
and `test/static/services.bats` check every service in the tree against the conventions below.

### The manifest

`service.yaml` has these fields and no others; an unknown key is an error naming it.

| Field | |
|---|---|
| `description` | Required: one line, what the service is |
| `requires` | Services that must also be in the instance (e.g. `[openmrs-db]`); `create` and `add-service` refuse without them, and they start first |
| `setup` | Containers of its `compose.yaml` that are one-shot setup, e.g. `[openmrs-db-accounts]`. `start` and `update` wait for them and fail, naming the one that didn't succeed; a job's run runs each as a one-off first |
| `start-env` | Scripts that `start` and `update` run, in pihx's container, before Compose's `up`: a list of entries, each `script` (a path in the service directory) and `sets` (the variables it may set). A script prints `KEY=value` lines, values for that `up` only, never written anywhere. A variable it isn't declared to set is ignored with a warning, and `sets` can't name pihx's own (`PIHX_*`, `COMPOSE_*` and `SERVICE_NAME` that pihx sets, and the `PATH`, `HOME`, `DOCKER_CONFIG`, `DOCKER_HOST` it passes through). Every declared variable is passed, empty unless printed; a script that fails or prints anything else gives them all empty, with a warning. So the compose file's default for such a value must be the safe one, and no instance env file may set one (the instance is refused). `openmrs`'s `start/create-tables` decides whether OpenMRS creates its tables |
| `capture-env` | Name prefixes (e.g. `[OMRS_EXTRA_]`). At `create` and `add-service`, a variable in your environment with such a prefix goes into the service's `.env` even though no default or compose file names it |
| `job` | `true` for a job: `start` doesn't bring it up and `run-service` runs it holding the instance lock |
| `backup` | What happens to its data ([Backup](#backup)): `scripts/backup.sh`, its backup script (always that name), which the `backups` service runs; `none`, nothing to back up; or absent, not backed up (yet), which each backup run names |
| `restore` | What `initialize` accepts, as a list of entries: `names` (the entries of the `--from` directory), `overlay` (a compose file under `restore/`) and optionally `after` (another, a later compose file for the same `up`, so it may add a step or override one, e.g. an account reset run after the restore) |

```yaml
description: The OpenMRS database (MySQL or MariaDB), and the setup that makes sure its accounts exist
capture-env: [OPENMRS_DB_OPT_, OPENMRS_DB_ACCOUNT_]
setup: [openmrs-db-accounts]
backup: scripts/backup.sh
restore:
  - names: [openmrs-db.sql, openmrs-db.sql.gz]
    overlay: restore/dump.yaml
```

### Variables: env.defaults and the instance's files

`env.defaults` holds the defaults every instance starts from, as plain `KEY=value` lines, with
comments on lines of their own. **Defaults are literals**: no `${OTHER}`, no `${VAR:-default}`. (A
reference would be resolved before the instance's own files are read, so an instance changing
`OTHER` wouldn't carry through. Derive a value in `compose.yaml` instead, as `${A:-${B}}`. A
single-quoted value may hold a `${...}` that is for the application, as petl's `PETL_MYSQL_OPTIONS`
does.) A value the instance must set has no default: `compose.yaml` requires it, as
`${NAME:?message saying what it is}`, so a missing one fails with that message.

Variables keep their service's prefix (`OPENMRS_DB_*`, `PETL_*`), because every file of an instance is
interpolated at once and a name two services define would collide; the tests check that none does. A
service defines the values it owns once: `openmrs` reads the database password `openmrs-db` owns,
from `openmrs-db.env`.

**The container convention.** A container gets its service's `env.defaults`, then its `<svc>.env`
(absent is fine), and whatever its `compose.yaml` passes under `environment:`. Nothing from another
service's file reaches it, nor `instance.env`, unless passed explicitly (`TZ: ${TZ}`). Every container
of a service declares exactly:

```yaml
    env_file:
      - path: ${PIHX_TOOLS}/services/<svc>/env.defaults
      - path: ${PIHX_INSTANCE_DIR}/<svc>.env
        required: false
```

`PIHX_TOOLS` is the instance's tools directory, `PIHX_INSTANCE_DIR` its directory, and `SERVICE_NAME` its
name, which names containers: `container_name: ${SERVICE_NAME}-<container>`, and volumes. Every
volume a compose file declares is external, named as Compose would have named it, so pihx creates it
and no `docker compose down -v` deletes it ([Volumes](instances.md#volumes)):

```yaml
volumes:
  <volume>:
    external: true
    name: ${SERVICE_NAME}_<volume>
```

Only a restore overlay's staging volumes (e.g. `db-init`) stay Compose's own. A container mounts every
`VOLUME` its image declares, as a `tmpfs:` if nothing needs the data; otherwise Docker gives it an
anonymous volume that removing the container leaves behind (`assert_no_anonymous_volumes` in
`test/helpers.bash` checks for them). A compose file has no
relative host paths (Compose would resolve them against the instance directory), so what it mounts
from the tools directory is `${PIHX_TOOLS}/services/<svc>/scripts/<file>`.

### Contributing to another service: `with-<other>.yaml`

Where a service adds something to another's containers, it does so in
`services/<svc>/with-<other>.yaml`: a compose file applied only when the instance has both, after
every service's `compose.yaml` and before the instance's override files. It adds only to the other
service's containers, and the other service never names it. [petl's](../services/petl/with-openmrs-db.yaml)
adds PETL's MySQL account to `openmrs-db-accounts`' `environment:`, built from PETL's own values, so
changing PETL's account doesn't recreate the database container.

### Restore

`pihx <instance> initialize --from <dir>` gives each service the entry of the directory its manifest's
`restore` names. For each, the service's overlay (a compose file in `restore/`, added to the
instance's files for that one run) does the work in containers, given these variables, `<SVC>` being
the service's name in capitals with `-` as `_`:

| Variable | |
|---|---|
| `<SVC>_RESTORE_PATH` | the entry's path on the host |
| `<SVC>_RESTORE_NAME` | the entry's name, e.g. `openmrs-db.sql.gz` |
| `<SVC>_RESTORE_ARCHIVE` | for an archive, the `archive.<ext>` name to mount it as |

Entry names start with the service's name. Overlays mount the entry read-only (with long-syntax bind
mounts, so a missing source fails rather than becoming an empty directory) and may declare staging
volumes of their own, which are removed afterwards. Two optional hooks, executable files, are found by
their presence:

- `restore/prepare` runs first, before any volume exists, when the service has an entry. It prints
  `KEY=value` lines: values for that restore only (`openmrs`'s finds the owner of the restored
  files).
- `restore/finish` runs once the restore has worked (no service has one today). If anything fails, `initialize` removes the containers and
  every volume it made, and undoes what a `finish` wrote to the instance's env files. A hook sets a
  value with `python3 -m pihx.envfile set <file> <NAME> <value>`.

What the entries look like to a user is in [Initializing an instance](restore.md).

`initialize` refuses volumes that already exist, unless given `--replace`. `--replace` is the one
command that removes data volumes on a production (for example Puppet-managed) instance. It replaces
only the volumes of the services in its source, never the backups volume. It lists them, asks for the
instance's name, archives them (unless `--no-archive`), and asks for `replace` before removing them.
Until the restore succeeds, a marker keeps the instance from starting. On failure it removes only
what it made.

`pihx <instance> initialize --from <dir> --replace [--archive-to=<dir> | --no-archive]` (or
`--from-image <image>`) works like this:

- **What it replaces.** Only the services with an entry in the source. Of each, the volumes the
  restore writes: those its overlays (and their `after`) declare, and those a container they run
  mounts read-write. A volume of such a service that nothing in the restore writes (e.g.
  `biometrics-licensing`) is kept, and so are all the volumes of services with no entry. The backups
  volume is never replaced: an override that makes it a candidate is a refusal, as is any candidate
  that isn't named `<instance>_<volume>`, isn't labelled for the instance, or isn't declared by a
  `compose.yaml` or overlay (not only by an `<svc>.override.yaml`). The staging volumes an earlier
  failed run left (`db-init`, `percona-staging`) are removed with them, and not archived. If there
  is nothing to replace, it is a plain `initialize`, which refuses while the instance is running
  (it would stop it).
- **Checks before anything is stopped or deleted.** Plain `initialize`'s checks, and that no
  container outside the instance uses a volume it replaces; that every image the restore needs is on
  the host (it pulls a missing one, and refuses if it can't); and the free space, counting what the
  old volumes free (a service needs at least their size, the best guide to the size of the new
  ones) less the archive. The prepare hooks run too. It then lists what it replaces, keeps and
  removes as staging, and asks for the instance's name. Any other answer changes nothing. Its env
  and override files are compared with how they were at the start just before the removal, so a
  change while it waited refuses.
- **The archive.** After the name, it stops the instance gracefully (`compose stop -t 300`, then
  down: the database isn't killed) and archives the replaced volumes, as [`archive`](instances.md#archive-and-destroy)
  does but only those, with the env and override files and a `RESTORE.txt` for putting them back. The
  default is `$PIHX_HOME/<instance>.replaced-<UTC time>/`; `--archive-to` gives a new or empty
  directory, outside the source. Where `PIHX_HOME` isn't writable (a Puppet host) the default fails,
  and the message names `--archive-to` and `--no-archive`. Then it asks for `replace`; any other
  answer deletes nothing and leaves the instance stopped.
- **`--no-archive`** skips the archive and nothing else: the list, both questions, the stop and
  every check stay, and the messages say that nothing of the replaced volumes is kept. Use it when
  you have a backup of your own. Both options are errors without `--replace`, and together; there
  is no `--force`.
- **The marker.** Just before the removal it writes `.initialize-incomplete` in the instance
  directory, naming the archive, the time, the volumes it removes (not the staging ones) and the
  source (`--from <dir>` or `--from-image <image>`; a value with a newline is refused). It is
  written whole to a temporary file and renamed, so a failed write leaves the earlier marker. A
  re-run that writes it again keeps the volumes the earlier one names and its archive, the one
  holding what the first run removed; an archive the re-run makes is named after it, and the
  failure and refusal messages name them all. While it exists,
  `initialize` (with `--replace` or without) refuses, before anything is created, a source whose
  restore doesn't write every volume it names: the run would create the others empty and clear
  the marker. A marker without the list (from an older pihx) is refused the same way, since no
  source can be shown to restore what it removed. Otherwise `initialize` removes it when the
  restore succeeds. Run again with `--replace` and the same source, it finishes the job: if none
  of the volumes it would remove is there, there is nothing to ask about; if some are (a partial
  removal, or staging volumes a killed run left), it lists them and asks again (plain
  `initialize` refuses while any other restore volume, such as a kept `openmrs-data`, exists).
  While it exists, `start`, `restart`, `update` and `run-service` refuse, with a message that
  names the command that finishes it, and the archive and its `RESTORE.txt`, or says to use your
  own backup: without it they would create the missing volumes empty, and an EMR would come up
  blank and look healthy. To finish, run that command (after a partial removal, add
  `--no-archive`: the archive already holds them all). To start anyway, remove the file: that is
  the override.
- **When it stops.** Before the removal nothing is deleted. A failure or an interrupt (Ctrl-C,
  SIGHUP, SIGTERM: run it in `tmux` or `screen`) after it removes what the run made, and leaves the
  marker and the instance stopped; the message says so, and names the archive. Its env files are
  as you left them, which may already hold settings for the new source (e.g. a new image tag):
  put back the ones the current volumes were made with before you start it. A removal that
  stops partway names what is left; the archive holds all the replaced volumes, so a re-run
  archives only what is left: pass `--no-archive` then.

### Backup

Every service says what happens to its data in its manifest's `backup`, so a new service can't go
without backups unnoticed ([Backups](backups.md)):

- **A script** (`backup: scripts/backup.sh`, always that name): the `backups` service runs it, in its
  own container (the `backup-tools` image), on every backup run. The service's `with-backups.yaml`
  mounts its `scripts` directory at `/opt/backup-services/<svc>` (and `utils/lib/in-container` at
  `/opt/backup-lib`, if the script uses it) and gives the backups container what the script needs:
  its data volumes read-only under `/sources/` (read-write only where the tool needs it, saying why:
  `biometrics`' SQLite, `sqlserver`'s `.bak` staging), the values it needs under `environment:`
  (e.g. a root password), a `depends_on` its database. `test_service_tree.py` checks that it does.
  The backups container mounts directories of the tools checkout, never single files: it runs for
  months, git replaces a file it updates, and a single-file mount keeps the old file until the
  container restarts, so a deploy's script changes wouldn't reach the jobs. A directory mount sees them,
  as long as the checkout is updated in place (git, as Puppet's deploy does): a checkout replaced by
  a new directory needs `pihx <instance> restart backups`. A backup run going while the checkout is
  updated can read some scripts from before and some from after, so deploy outside the backup schedule.
- **`none`**: nothing of its own to back up (e.g. `petl`, whose output PETL rebuilds); each run's log
  says so.
- **Absent**: not backed up yet. Each run's log and `status.json` name the service, and the run still
  counts as complete. So does a script that writes nothing named after its service on a run (e.g.
  `sqlserver` with no databases chosen for the instance).

The script's contract:

- It gets `BACKUP_RUN_DIR` (the run's directory) and `ARCHIVE_PASSWORD`, and writes only into that
  directory, files named after the service (`<svc>.<ext>`), encrypted: 7-Zip, or for a MySQL Shell
  dump a tar of its directory through gpg (`openmrs-db.mysqlsh.tar.gpg`, by `utils/lib/in-container/encrypt.sh`,
  never a gpg command of the script's own). Each should be what the
  service's `restore` accepts, so a run directory restores with `initialize --from` as it is.
- It works with the instance running, and changes nothing it backs up.
- Progress and errors go to stderr; it never prints a secret or row contents.
- It exits non-zero on any failure. One failing script fails the run, but the others still run.
- Its `7z a` runs with `-mmt2`. 7z otherwise starts a thread per CPU of the host, not of the container,
  and on a large host needs more memory than `BACKUP_MEMORY_LIMIT` (1 GB by default) allows: the
  kernel kills it. Two threads at `-mx5` peak at about 400 MB.
- Its `util.dumpSchemas` runs with `threads: 2`, for the same reason: MySQL Shell otherwise sizes its
  threads to the machine, and each holds buffers. Its peak memory at two threads on a large database
  isn't measured yet: the first nightly runs' `backup.log` and `docker stats` will show whether
  `BACKUP_MEMORY_LIMIT` holds.
- The image holds the client tools (`mysqldump`, `mysqlsh`, `gpg`, `pg_dump`, `sqlite3`, `mongodump`, `sqlcmd`, `7z`, `jq`, ...);
  a restore overlay can run it too (`${PIHX_IMAGE_BACKUP_TOOLS}`). A new kind of database adds its
  client to [`images/backup-tools`](../images/backup-tools), which is a new image tag.

[`openmrs-db`](../services/openmrs-db/scripts/backup.sh) (a dump),
[`openmrs`](../services/openmrs/scripts/backup.sh) (files),
[`openhim`](../services/openhim/scripts/backup.sh) (a dump over the network) and
[`sqlserver`](../services/sqlserver/scripts/backup.sh) (opt-in per instance) are the examples, with
their `with-backups.yaml` and `restore/` overlays.

### Summary and commands

`summary.sh` is run by `pihx <instance> summary`: it prints `[section]` lines, then one sorted fact per
line, so a before-and-after pair can be diffed. **No secrets and no row contents.**

`commands/<name>` are executable files, run with `pihx <instance> <svc> <name> [args...]` on instances
that have the service. `pihx <instance> <svc>` lists them with the first comment line after the
shebang of each, so write one. A command holds the instance lock while it runs, so no other command
changes the instance meanwhile, unless one of its first ten lines is `# pihx: no-lock`, which a
command that only reads should carry. Its exit status is `pihx`'s. Ctrl-C reaches the command and
whatever it's running, and `pihx` waits for it to exit, still holding the lock, so a command that
starts something can stop it again in an `EXIT` trap. At a terminal (`pihx` run with stdin and
stdout both on one) the terminal sends Ctrl-C to them all, and SIGTERM or SIGHUP sent to `pihx`
reaches the command alone: a bash command that doesn't trap them runs its `EXIT` trap at once,
leaving what it was running to go on, and one that traps them (`trap 'exit 143' TERM`) acts on
them once that has finished. Without one (stdin or stdout redirected, `ssh` without `-t`, cron) the
command runs in a process group of its own, and `pihx` sends Ctrl-C, SIGTERM and SIGHUP to that
whole group.

### A MySQL service: the toolkit in `utils/lib/mysql/`

What pihx knows about running MySQL (or MariaDB) is in [`utils/lib/mysql/`](../utils/lib/mysql/), for
any service whose container is a MySQL server, so a second one doesn't copy `openmrs-db`'s. Nothing
there names a product or a service (`test/static/services.bats` checks it). The scripts read the
MySQL image's own variables (`MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_ROOT_PASSWORD`)
and, for what is the service's, a few inputs its compose file or wrappers give:

| File | What it is | The service gives |
|---|---|---|
| `server-options.sh`, `options/` | the server's options, layered from options files and the service's variables ([Server options](#server-options)); `options/` holds the toolkit's own files | `--service-options` (its own `options/` directory), `--prefix` |
| `server-entrypoint.sh` | the server container's entrypoint: runs `server-options.sh` for the flags (the container fails to start if it does), and refuses a backslash password on a mysql image's first setup | `MYSQL_OPT_PREFIX`, `MYSQL_SERVICE_OPTIONS_DIR` (its `options/` mounted in the container; the toolkit is mounted as a whole, so the script finds its own `options/`), `MYSQL_PASSWORD_VAR`, `MYSQL_ROOT_PASSWORD_VAR` (the variable names its messages cite) |
| `ensure-accounts.sh`, `accounts.sh` | the accounts container: declared accounts made and kept in place | `MYSQL_ACCOUNT_PREFIX`, `DB_HOST`, `MYSQL_USER` (its own account, which can't be declared: without it only `root` is reserved), the two `_VAR` names |
| `import/*.sh` | mounted into `/docker-entrypoint-initdb.d` around a dump: change buffer on, routines handed to `MYSQL_USER`, tables analyzed, change buffer merged ([Restore](restore.md#from-mysql-56-to-84)) | the mount targets' sort prefixes (`0-`, `zz-`, `zz-zz-`, `zz-zz-zz-`) |
| `backup-dump.sh` | the nightly dump into `<name>.sql.7z` | its `scripts/backup.sh`, which sets `DB_HOST`, `BACKUP_NAME` and the rest and runs it from `/opt/backup-mysql` (its `with-backups.yaml` mounts the toolkit there) |
| `backup-mysqlsh.sh`, `backup-databases.sh` | the nightly backup as a MySQL Shell dump, `<name>.mysqlsh.tar.gpg` (`backup-databases.sh` is the extra-database check it shares with `backup-dump.sh`) | the same `scripts/backup.sh`, which picks one of the two by its format setting |
| `percona-restore-check.sh` | refuses a Percona backup of another MySQL version, prints the XtraBackup image | its `restore/prepare` |
| `mysqlsh-restore-check.sh` | refuses an instance MySQL Shell can't load into (before 5.7, MariaDB), an entry that isn't one MySQL Shell dump, and a dump from a newer MySQL ([Restore](restore.md#mysql-shell-dumps)) | its `restore/prepare` |
| `mysqlsh-settings.sh` | the load's buffer pool, threads and `innodb_ddl_buffer_size` from a memory limit and CPU count, as `<prefix>KEY=value` lines | its `restore/prepare`, which passes the limit (or the host's memory), `nproc` and its prefix |
| `mysqlsh-load.sh` | checks a MySQL Shell dump's data files (`zstd -t`, `gzip -t`) and loads it with `util.loadDump` from `MYSQL_CLIENT_IMAGE`, checking the loaded rows against the dump's checksums when it has them, then hands the routines, triggers and views defined by an account the server doesn't have, and on 8.x the routines and triggers root@localhost defined, to `MYSQL_USER` (`import/hand-routines-to-account.sh` with `HAND_OVER_ORPHANED_DEFINERS=1`, over TCP with `MYSQL_HOST` set) | its restore overlay, which sets `MYSQL_HOST`, the dump directory, threads and progress file |
| `summary.sh`, `sql.sh`, `reset-accounts.sh`, `restore-progress.sh` | the bodies of `summary` and the commands | its `summary.sh` and `commands/<name>`, which `exec` them with `--service=`, `--volume=`, `--database=` and the like |

The files `pihx` finds by name (`summary.sh`, `restore/prepare`, `commands/<name>`, `scripts/backup.sh`
and the restore overlays) stay in the service's directory: each is a few lines that map the service's
variables onto these inputs. [`openmrs-db`](../services/openmrs-db/) is the example.

#### Server options

`server-options.sh` prints the server's options, one `--<option>=<value>` flag per line (a bare
`--<option>` for an empty value). Options files hold `<option>=<value>` lines (comments and blank lines
ignored; an option line starts with a lowercase letter; `_` and `-` in a name are the same option), all
optional:

| Level | File | Example |
|---|---|---|
| any engine and version | `base.options` | `max_allowed_packet` |
| engine | `mysql.options`, `mariadb.options` | an option one engine lacks or defaults differently |
| engine and major.minor | `mysql-8.4.options`, `mariadb-11.4.options` | `optimizer_search_depth=0` |

There are two owners: the toolkit (`utils/lib/mysql/options/`) and the service (`services/<svc>/options/`).
Applied from least to most specific, a later one winning:

1. toolkit `base`, service `base`
2. toolkit `<engine>`, service `<engine>`
3. toolkit `<engine>-<major.minor>`, service `<engine>-<major.minor>`
4. the instance's `<PREFIX><option>` variables (`OPENMRS_DB_OPT_*` in `openmrs-db.env`)

A more specific level beats a more general one whoever owns it; at one level the service beats the
toolkit. The output has one flag per option. The engine and version come from the server binary's
`--version` (`--detect`: `mariadbd` if there is one, else `mysqld`; "MariaDB" in the string means
mariadb), not from the image tag; if they can't be read, only the base files and the variables apply.
`--log` writes one line to stderr naming the files applied and how many variables, never their values.

### What a script's environment holds

Every script (restore hooks, `summary.sh`, commands) runs inside `pihx`'s container with the instance's
merged values as environment variables (the defaults, the `<svc>.env` files and `instance.env`, as
`pihx <instance> config` prints them), plus:

| Variable | |
|---|---|
| `PIHX_INSTANCE`, `PIHX_INSTANCE_DIR` | the instance's name and directory |
| `PIHX_TOOLS`, `PIHX_HOME` | the instance's tools directory, and the directory of instances |
| `PIHX_SERVICE` | the script's own service |
| `SERVICE_NAME` | the instance's name, as compose files interpolate it |
| `COMPOSE_PROJECT_NAME`, `COMPOSE_FILE`, `COMPOSE_ENV_FILES` | so a plain `docker compose ...` targets the instance |
| `PYTHONPATH`, `PYTHONDONTWRITEBYTECODE` | the tools directory, so `python3 -m pihx...` (e.g. `pihx.envfile`) runs from anywhere |

Compose has no variable for the project directory, so pass `--project-directory "$PIHX_INSTANCE_DIR"`
to resolve the compose files' paths as `pihx` does.

**The environment holds the instance's secrets** (database passwords among them). A script must never
print it: no `env`, `set`, `printenv` or `set -x`, and no message that quotes a value.

### Checking a new service

`test/run unit` loads every manifest and checks the conventions above; `test/run static` validates each
service's compose files against its defaults. Give `test/static/services.bats` placeholder values
for what the service requires and has no default for. The static docs test checks the links in the
service's `README.md`.
