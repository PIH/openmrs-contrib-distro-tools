# openmrs-db

The OpenMRS database: MySQL (default `mysql:5.6`) or MariaDB, with its data in the `db-data` volume,
and the one-shot `openmrs-db-accounts` that keeps the declared MySQL accounts in place. Settings are
in the instance's `openmrs-db.env`; defaults are in [`env.defaults`](env.defaults). With the `backups`
service, each backup run dumps the `openmrs` database (and any in `OPENMRS_DB_BACKUP_EXTRA_DATABASES`) into `openmrs-db.sql.7z`, or `openmrs-db.mysqlsh.tar.gpg` with `OPENMRS_DB_BACKUP_FORMAT=mysqlsh` ([Backups](../../docs/backups.md)).

The scripts behind it are the MySQL toolkit's, in [`utils/lib/mysql/`](../../utils/lib/mysql/), shared with any
other MySQL service; this directory holds openmrs-db's compose file, restore overlays and the thin
files that pass them its settings ([A MySQL service](../../docs/services.md#a-mysql-service-the-toolkit-in-utilslibmysql)).

| Variable | Default | |
|---|---|---|
| `OPENMRS_DB_IMAGE_NAME`, `OPENMRS_DB_IMAGE_TAG` | `mysql`, `5.6` | any MySQL or MariaDB image. After a physical restore, the tag should still match the version the backup came from |
| `OPENMRS_DB_USER`, `OPENMRS_DB_PASSWORD`, `OPENMRS_DB_ROOT_PASSWORD` | `openmrs` for each | the OpenMRS account and root. `openmrs` reads the account from here, so it is defined once. With a MySQL image, neither password can contain a backslash ([below](#changing-the-passwords)) |
| `OPENMRS_DB_PORT` | `3306` | the port published on the host; set it differently to run more than one instance at once |
| `OPENMRS_DB_MEMORY_LIMIT` | `2g` | the container's memory limit |
| `OPENMRS_DB_OPT_<option>` | see below | MySQL/MariaDB server options |
| `OPENMRS_DB_ACCOUNT_<ID>_*` | none | accounts to keep in place ([below](#mysql-accounts)) |
| `OPENMRS_DB_BACKUP_EXTRA_DATABASES` | empty | databases the [backups](../../docs/backups.md) dump besides `openmrs`, space-separated (e.g. `bahmni_reports`), into the same dump, which `initialize --from` restores them from too |
| `OPENMRS_DB_BACKUP_FORMAT` | `sql` | what the nightly backup writes: `sql` is `openmrs-db.sql.7z` (a `mysqldump`); `mysqlsh` is `openmrs-db.mysqlsh.tar.gpg` (a MySQL Shell dump, tarred and encrypted with gpg), which restores several times faster ([comparison](../../docs/backups.md#backup-formats)). Anything else fails the backup. MySQL Shell briefly takes `FLUSH TABLES WITH READ LOCK` (on 5.6 and 5.7 until all its threads have started), which waits for every running statement to end and blocks writes meanwhile: schedule the backup when nothing long runs. A change reaches the backups container only on `pihx <name> update`. A `mysqlsh` backup of a 5.6 server restores only into 5.7 or newer (an upgrade path, not a same-version restore) |

`TZ` comes from `instance.env`. The database reads the time zone rules from the host's
`/usr/share/zoneinfo`, since older images' are out of date (`mysql:5.6` still has daylight saving
time for Mexico City).

## Server options (`OPENMRS_DB_OPT_*`)

Server options are layered, least to most specific, a later one winning
([`server-options.sh`](../../utils/lib/mysql/server-options.sh); [Server options](../../docs/services.md#server-options)):
the toolkit's [options files](../../utils/lib/mysql/options), then openmrs-db's own
([`options/`](options)), by level (any engine, engine, engine and major.minor), then every
`OPENMRS_DB_OPT_<option>` variable. Each option becomes a `--<option>=<value>` flag on the
`mysqld`/`mariadbd` command line, with `_` in the name turned into `-` (MySQL and MariaDB treat the
two the same in option names). An empty value gives a bare flag: `OPENMRS_DB_OPT_skip_name_resolve=`
becomes `--skip-name-resolve`. An option not set is left at the server's own default, so the same
settings carry over to another MySQL or MariaDB version as long as each option exists there.

[`options/base.options`](options/base.options) sets these for every version; an instance changes one,
or adds any other, with a variable in its `openmrs-db.env` (at `create`, `OPENMRS_DB_OPT_*` set in
your shell go into `openmrs-db.env`, as the manifest's `capture-env` says), which wins over every file:

| Option | Default |
|---|---|
| `character_set_server` | `utf8` |
| `collation_server` | `utf8_general_ci` |
| `max_allowed_packet` | `1G` |
| `innodb_buffer_pool_size` | `1G` |
| `net_read_timeout`, `net_write_timeout` | `3600` |
| `log_bin_trust_function_creators` | `1` (only matters when binary logging is on, e.g. by default on MySQL 8+: lets PETL create functions) |

The defaults live in the tools directory, so one can't be dropped by deleting a line from an instance's file;
set it to the value you want instead. Binary logging, e.g. for a CDC tool such as Debezium, is left
at the server's default: off on MySQL 5.6 and MariaDB, on on MySQL 8+ (8.4's option set keeps 7 days; below). Either way,
a dump that `initialize` imports isn't logged: the restore runs the server with `--skip-log-bin`,
and the next start logs again ([From MySQL 5.6 to 8.4](../../docs/restore.md#from-mysql-56-to-84)).
To turn it on for 5.6, in `openmrs-db.env`:

```bash
OPENMRS_DB_OPT_log_bin='mysql-bin'
OPENMRS_DB_OPT_server_id='1'
OPENMRS_DB_OPT_binlog_format='ROW'
OPENMRS_DB_OPT_expire_logs_days='10'            # MySQL 8+ / MariaDB 10.6+: binlog_expire_logs_seconds
```

To turn it off again, run [`purge-binlogs`](../../docs/utilities.md) first, then remove those lines
(or, on MySQL 8+, add `OPENMRS_DB_OPT_skip_log_bin=''`) and run `pihx <name> start`: once binary
logging is off, the server can't delete the binlogs it already has.

## MySQL 8.4

To run on MySQL 8.4, set `OPENMRS_DB_IMAGE_TAG=8.4` in the instance's `openmrs-db.env` (the default
stays `5.6`). The 8.4 option set then applies by itself: the server's own version picks the files
[`utils/lib/mysql/options/mysql-8.4.options`](../../utils/lib/mysql/options/mysql-8.4.options) (for any
MySQL 8.4 service) and [`options/mysql-8.4.options`](options/mysql-8.4.options) (openmrs-db's), over
`base.options`. An `OPENMRS_DB_OPT_<option>` of the instance still wins. To see the effective set:
`SELECT @@sql_mode` and the like, or `SHOW VARIABLES`, or the line the entrypoint logs at each start
(`pihx <name> logs openmrs-db`), which names the files applied and how many variables, never their values.
Why each option:

- `character_set_server`, `collation_server`: `utf8mb3` and `utf8mb3_general_ci`, which is what 5.6's
  `utf8` and `utf8_general_ci` are. 8.4's own default is `utf8mb4`, which would mix with OpenMRS's `utf8mb3` data in joins and temporary tables.
- `sql_mode`: 8.4's default adds `ONLY_FULL_GROUP_BY`, which 5.6 does not have, so queries that ran there could fail. The set is 8.4's default (`STRICT_TRANS_TABLES`, `NO_ZERO_IN_DATE`, `NO_ZERO_DATE`,
  `ERROR_FOR_DIVISION_BY_ZERO`, `NO_ENGINE_SUBSTITUTION`) without `ONLY_FULL_GROUP_BY`. It is stricter than
  the `mysql:5.6` image's default (`NO_ENGINE_SUBSTITUTION` only): strict mode stays on deliberately, and
  legacy data that breaks it is for [`openmrs-utils check-mysql-upgrade`](../../docs/utilities.md#the-utilities) to find and fix.
- `optimizer_search_depth`: `0`, so the optimizer chooses how far to search for a join order. With the
  default (62) it tries nearly every order, and 8.4 turns subqueries into joins that 5.6 ran separately,
  so a report joining 30-odd tables spent minutes or more choosing a plan before reading a row. On a copy of
  Mirebalais, one report took 410 s with the default and under a second with `0`. endTB's 8.4 upgrade
  found the same.
- `binlog_expire_logs_seconds`: `604800`, 7 days instead of 8.4's 30. Binary logging stays on, as 8.4
  has it (decided for UHM-3175): nightly backups make a week ample, and a busy server's logs fill the
  disk at 30 days. 8.4 has no `expire_logs_days`; set this per instance to change one server's expiry.

Not set: `mysql_native_password` (not loaded in 8.4; accounts use `caching_sha2_password`, which the
8.4 client and current connectors support), and `restrict_fk_on_non_standard_key` (not needed by any test so far, so it isn't added unless one shows it is).

[`accounts.sh`](../../utils/lib/mysql/accounts.sh) needs no change on 8.4:
it creates accounts with `CREATE USER ... IDENTIFIED BY`, which uses the server's default plugin.

## MySQL accounts

`openmrs-db-accounts` runs on every `start` and `update`, and first for any service that depends on
it. It makes sure each account declared for it exists:

```
OPENMRS_DB_ACCOUNT_<ID>_USER='<user>'
OPENMRS_DB_ACCOUNT_<ID>_PASSWORD='<password>'
OPENMRS_DB_ACCOUNT_<ID>_GRANTS='<privileges> ON <db>.<table>[;<privileges> ON <db>.<table>...]'
OPENMRS_DB_ACCOUNT_<ID>_DATABASES='<db> ...'   # optional: created if missing
```

It creates `<user>@'%'` if missing, sets its password to the declared one (so a rotated password, or
a restored database's old one, is replaced), creates the databases and applies the grants. A
declaration missing a value changes nothing; anything else wrong fails with MySQL's own error. Either
way its log (`pihx <name> logs openmrs-db-accounts`) says why. Accounts that aren't declared, and the
same user's accounts for other hosts, are left alone: removing one is up to you. `root` and the
OpenMRS account (`OPENMRS_DB_USER`) can't be declared: their passwords are the instance's own
(`OPENMRS_DB_*`): PETL, for one, has an account of its own (`PETL_MYSQL_USER='petl'`). If it fails,
so do `start` and `update`, naming it, and a lock-holding `run-service` (petl) doesn't run. The work
is done by the MySQL toolkit's [`ensure-accounts.sh`](../../utils/lib/mysql/ensure-accounts.sh), told
openmrs-db's prefix (`OPENMRS_DB_ACCOUNT_`).

A service's account belongs in that service's own `with-openmrs-db.yaml`, from values in its own env
file, as [petl's](../petl/with-openmrs-db.yaml) is: only `openmrs-db-accounts` sees it, and changing
it leaves the database running. An account declared directly in `openmrs-db.env` also reaches the
database container (which reads that file), so changing one recreates `openmrs-db` on the next
`start`/`update`.

## Changing the passwords

With a MySQL image, neither password can contain a backslash: the MySQL images' first setup stores
it wrongly, so `openmrs-db` refuses one before setting up an empty data directory. MariaDB's images
and OpenMRS (core 2.8.11+) handle it.

Changing either password in `openmrs-db.env` doesn't change the MySQL accounts: MySQL takes the
passwords only when it sets up an empty data directory. OpenMRS (core 2.8.11+) takes the new
connection settings on its next start. After editing the file, run:

```bash
pihx <name> openmrs-db reset-accounts
```

It stops the instance, sets the MySQL accounts to the passwords in the instance's files (with
`reset-mysql-accounts`), and starts it again. Until it runs, the database reports unhealthy: its healthcheck already uses the new password.

## Running SQL on the stopped database

`pihx <name> start` starts the whole instance, OpenMRS included. To change the database before
OpenMRS starts (e.g. a restored copy of another instance, whose scheduled tasks and integrations
must be turned off first: [Copying an instance](../../docs/copying-an-instance.md)), use `sql` on the
stopped instance:

```bash
pihx <name> openmrs-db sql                                    # a mysql> prompt
pihx <name> openmrs-db sql -e 'SELECT COUNT(*) FROM users'    # a statement, or several
pihx <name> openmrs-db sql < script.sql                       # a script
```

It starts `openmrs-db` alone (its own image, server options and volume), runs `mysql` as root on the
`openmrs` database, and stops it again, also after an error or Ctrl-C: the instance is left stopped.
It holds the instance lock throughout. A script, or the statements given with `-e` (also
`--execute=`), stops at the first error, with a non-zero status; the statements before it have been
applied. Ctrl-C stops a script or statement part way: the statements that had finished stay applied,
and the one running may finish too. SIGTERM and SIGHUP do the same, but at a terminal only once the
SQL has finished: to stop pihx's container (below), give it a long `--time`. The client uses the server's own character set (`SELECT @@character_set_server`),
so text arrives as written.

If the SSH connection under a `mysql>` prompt drops, the prompt doesn't end: the database keeps
running, published on its port, and the instance stays locked. Use `tmux` or `screen` for a prompt
on a server. To recover, stop pihx's own container, giving it time to stop the database: find it in
`docker ps --no-trunc --format '{{.ID}} {{.Image}} {{.Command}}' | grep pihx-runtime`, then
`docker stop --time 600 <id>`.

**Statements given with `-e` are on pihx's command line**, so the host's `ps` and your shell history
show them. Put anything sensitive (a password, a person's details) in a file and pass it on standard
input (`< script.sql`).

It refuses while any container of the instance is running or restarting, `openmrs-db` included:
OpenMRS wouldn't see changes made under it. To work on a running instance's database, use
`pihx <name> compose exec openmrs-db ...`. If `openmrs-db` doesn't start, what `docker compose`
said and the database's own log are kept in the instance directory as `openmrs-db-sql.log`, readable
by its owner only (a database's errors can quote rows).

## Restoring and summarizing

`initialize` restores the database from the entries `openmrs-db.sql[.gz|.7z|.zip]`,
`openmrs-db.percona*`, `openmrs-db.datadir/`, `openmrs-db.mysqlsh/` or `openmrs-db.mysqlsh.tar`
([Initializing an instance](../../docs/restore.md)). After a physical restore the source's accounts
are reset to the instance's. A MySQL Shell dump (`.mysqlsh`) loads only into MySQL 5.7 or later,
with the load's buffer pool and threads sized from `OPENMRS_DB_MEMORY_LIMIT`, and its routines,
triggers and views of an account the instance lacks (and on MySQL 8 its routines and triggers of
`root@localhost`) handed to `OPENMRS_DB_USER` ([MySQL Shell dumps](../../docs/restore.md#mysql-shell-dumps)).
`pihx <name> openmrs-db restore-progress`, in a second terminal while `initialize` runs, prints every
30 seconds how far it has got: how much of a `.sql.7z` or `.sql.zip` has been extracted, how much
of a dump MySQL has read (like `pv`; of the compressed file
for a `.sql.gz`) and about how long is left, or how much of a Percona backup has been extracted and
then copied into `db-data`, or how much of a MySQL Shell dump has been extracted and then how big
`db-data` has grown during its load, beside the size of the dump's rows; once that is done, whether
openmrs-db is running (`initialize` finishes with the server itself). It reads only offsets and
sizes (and a MySQL Shell dump's `@.done.json`), never the rows.
`pihx <name> summary` prints the database's sections, from the running container or, with the
instance stopped, from its volume.
