# Initializing an instance

`initialize` fills a new instance's volumes, e.g. `db-data` and `openmrs-data`, before its first
start: much faster than letting OpenMRS build them up from nothing, and the way to move a server's
data onto an instance.

```bash
pihx <name> initialize --from <dir>
pihx <name> initialize --from-image <image> [--pull]
pihx <name> initialize --from <dir> --replace [--archive-to=<dir> | --no-archive]
```

To restore one instance's backup into another environment (production into test, test into
development), follow [Copying an instance to another environment](copying-an-instance.md): it covers
what the copy brings from its source and what to do about it before the first start.

It refuses if any volume a service's restore would write exists, so it can't overwrite data, unless
given `--replace` ([below](#replacing-an-existing-instances-volumes)).

## The directory

The directory holds at most one entry per service, named after the service, in a form that service's
manifest (`services/<svc>/service.yaml`, `restore:`) accepts. A service with no entry starts empty.
An entry that no service of the instance accepts, or two entries for one service, is an error;
so is anything else in the directory, hidden files (e.g. `.DS_Store`) included, except a
`backup.log`: a backup run's directory (from `copy-backup`, or downloaded from its upload
destination) restores as it is ([Restoring](backups.md#restoring)), with `ARCHIVE_PASSWORD` set to its
archive password.

| Service | Entry | Restored |
|---|---|---|
| `openmrs-db` | `openmrs-db.sql`, `openmrs-db.sql.gz` | a dump, imported by MySQL on first start |
| `openmrs-db` | `openmrs-db.sql.7z`, `openmrs-db.sql.zip` | an archive holding one dump (e.g. from `backup-mysqldump`) |
| `openmrs-db` | `openmrs-db.percona.7z`, `openmrs-db.percona/` | a Percona/xtrabackup backup ([below](#percona-backups)), then the [accounts reset](#database-accounts-after-a-physical-restore) |
| `openmrs-db` | `openmrs-db.datadir/` | a ready MySQL data directory, copied in, then the accounts reset |
| `openmrs-db` | `openmrs-db.mysqlsh/`, `openmrs-db.mysqlsh.tar`, `openmrs-db.mysqlsh.tar.gpg` | a MySQL Shell dump (`util.dumpSchemas`), a `.tar` of one, or the nightly backup's gpg-encrypted `.tar` of one, loaded with `util.loadDump` into MySQL 5.7 or later ([below](#mysql-shell-dumps)) |
| `dhis2-db` | `dhis2-db.sql`, `dhis2-db.sql.gz` | a plain-format `pg_dump`, imported by PostgreSQL on first start |
| `dhis2-db` | `dhis2-db.sql.7z`, `dhis2-db.sql.zip` | an archive holding one dump |
| `dhis2` | `dhis2.7z`, `dhis2.tar.gz`, `dhis2.tgz`, `dhis2.tar`, `dhis2.zip` | `dhis2-data`, from an archive: one holding a `dhis2/` directory (from the backups service), or `files/` and `apps/` at the top (a legacy DHIS2 home; rename its `dhis2-db` dump `dhis2-db.sql.gz` and its files archive `dhis2.tar.gz`) |
| `openmrs` | `openmrs.7z`, `openmrs.tar.gz`, `openmrs.tgz`, `openmrs.tar`, `openmrs.zip`, `openmrs/` | `openmrs-data`, from an archive (e.g. from `backup-openmrs-data-directory`) or a directory |

An entry may be a link: its host path is what the restore containers mount, and one that doesn't
resolve on the host is an error before anything runs. The containers read an entry as their own user (`dhis2-db`'s Postgres, for one), not as its owner, so it must be readable by others (`chmod o+r`); the directory holding it can still be private. A relative `--from`
is the caller's directory's. `--from-image` copies the image's `/seed` directory (a distribution's
seed image, built by `.github/workflows/build-seeded-image.yml` from `openmrs/seed/Dockerfile`,
holds `openmrs-db.sql.gz` and `openmrs.tar.gz`) to a temporary directory in the instance directory and restores
from that. It pulls the image if it isn't on the host. One that is, e.g. left by an earlier run,
is used as it is, even if the registry has a newer one under that name: `--pull` pulls it anyway
(if that pull fails, offline or for an image built only on this host, it uses the copy on the host,
with a warning).

| Variable | |
|---|---|
| `ARCHIVE_PASSWORD` | the password for a protected `.7z`/`.zip`, or the passphrase of an `openmrs-db.mysqlsh.tar.gpg`; passed to the restore containers by name, never on a command line or into a file |
| `OPENMRS_DATA_OWNER` | `<uid>:<gid>` for a restored `openmrs-data` ([below](#openmrs-data-after-a-restore)) |
| `PIHX_INITIALIZE_TIMEOUT` | seconds to wait for a restored database to become healthy (default 3600: a large import, or crash recovery of a large data directory, can take long) |
| `SKIP_DISK_SPACE_CHECK=true` | skips the free-space check: initialize refuses, before any volume exists, if Docker's volumes clearly haven't room (directories and contents as they are, archives twice, plus 10%) |

```bash
# the database from a dump, openmrs-data from a backup archive
mkdir run && ln -s /backups/nightly.sql.gz run/openmrs-db.sql.gz && ln -s /backups/data.7z run/openmrs.7z
ARCHIVE_PASSWORD=<password> pihx <name> initialize --from run

# the distribution's nightly seed
pihx <name> initialize --from-image partnersinhealth/pihemr-seed-haiti:<version>
```

Each service's restore steps are compose overlays in `services/<svc>/restore/`, added to the
instance's files for this one run: `initialize` brings up the containers they name, waits for each
with a healthcheck (the database) to turn healthy and for the others to exit, brings everything
down, and removes the staging volumes the overlays declare. A restored service may also have
`restore/prepare`, run first, whose `KEY=value` output is used for that run only (`openmrs-db`'s
checks a Percona backup's MySQL version and picks its XtraBackup; `openmrs`'s finds
the owner for `openmrs-data`), and `restore/finish`, run once the restore has worked. It creates the
instance's volumes that don't exist yet (labelled `pihx.instance=<name>`, as `start` would). If
anything fails, it removes the containers and every volume it made in that run, and only those, and undoes what a `finish` wrote to the instance's env files. A database that doesn't become healthy (e.g. a dump it can't import) fails `initialize` (the dump overlays set `restart: "no"`, so it stops rather than restarting on a half-imported data directory). Every restore container's whole log, the database's and each run-once container's (an extract, a load, an account reset), goes to `<instance dir>/initialize-<service>.log`, readable by its owner only, whether it worked or not (when one fails, the logs of the others that started are kept too before they are removed, e.g. the database's when a load against it fails, and `initialize` names each): not printed, since a database's or a tool's output can quote rows. `initialize` prints only the restore's own messages, the lines its scripts start with `pihx-restore: `, as `<service>: <message>` (e.g. how many routines it handed over, below): a run-once container's as they come, a database's once it is healthy. A failed container's error names its log. Archives are extracted by
`utils/lib/in-container/extract.sh`, into a volume, never onto the host.

`openmrs-docker <name> initialize` is the same command (it also says when an image given to
`--from-image` is probably an old-format seed, holding `dump.sql.gz` and `data.tar.gz`).

`db-data` needs no entry: without one the database starts empty. Nor does `openmrs-data`: without
an `openmrs` entry, OpenMRS builds it up on its first start, as on a fresh install (e.g. for a
database backup with no matching data directory backup).

A seed image is used once, and carries a whole database: `initialize` removes it once the volumes
are filled if it wasn't on the host before, and keeps one that was (e.g. built locally).

Archives are extracted into a volume, never onto the host. A dump archive must hold exactly one dump
(`.sql` or `.sql.gz`). An `openmrs-data` archive with a single top-level directory (as
`backup-openmrs-data-directory` makes) has that directory's contents restored; otherwise its top level
is used as is.

```bash
mkdir run

# only the database; openmrs-data built up on the first start
ln -s /path/to/datadir run/openmrs-db.datadir
pihx <name> initialize --from run

# both volumes from backup-mysqldump / backup-openmrs-data-directory archives
ln -s /path/to/backup.sql.7z run/openmrs-db.sql.7z
ln -s /path/to/openmrs-data.7z run/openmrs.7z
ARCHIVE_PASSWORD=<password> pihx <name> initialize --from run
```

## Percona backups

An `openmrs-db.percona` entry is a Percona/xtrabackup backup as it is. In a temporary
`percona-staging` volume, `initialize` extracts the archive (or copies the directory), unwrapping a
single top-level directory, so both a flat legacy `percona.7z` and an archive holding one
`<name>-percona/` directory work. It then prepares the backup if it isn't prepared yet (legacy
nightly backups are), copies it into `db-data` with `--copy-back`, and removes the staging volume.
Nothing unencrypted is written to the host, and it needs about twice the database's size on Docker's
volumes. Anything without an `xtrabackup_checkpoints` file is refused.

The XtraBackup is the one for the backup's MySQL version, the `server_version` its
`xtrabackup_info` records: 2.4 (`innobackupex`, `PERCONA_IMAGE`) for MySQL 5.6, and 8.4
(`xtrabackup`, `PERCONA_IMAGE_84`) for 8.4. Neither reads the other's data directories, and a server
can't start on a data directory from another major version, so before any volume is created,
`openmrs-db`'s `restore/prepare` compares that version with the one the instance's image runs
(`mysqld --version`) and refuses a mismatch:

```
error: percona backup is from MySQL 5.6, instance runs 8.4
```

To move a 5.6 database to 8.4, restore a dump instead ([From MySQL 5.6 to 8.4](#from-mysql-56-to-84)).
A backup without an `xtrabackup_info` (from an XtraBackup older than 2.2) is taken for 5.6's. Reading
the version means reading the archive once before the restore does, which for a large `.tar.gz` (read
to its end) takes a while.

```bash
mkdir run && ln -s /path/to/percona.7z run/openmrs-db.percona.7z
ARCHIVE_PASSWORD=<password> pihx <name> initialize --from run
```

To turn a Percona backup into a plain data directory by hand instead (e.g. to inspect it first), use
the [utilities](utilities.md). `convert-percona-backup` picks the XtraBackup the same way, but an
`openmrs-db.datadir` entry isn't checked against the instance's version: match it yourself.

```bash
BACKUP_DIR=$(openmrs-utils extract-archive --path=/path/to/backup.7z --output-dir=./backup)
DATADIR=$(openmrs-utils convert-percona-backup --backup-dir="$BACKUP_DIR" --output-dir=./datadir)
mkdir run && ln -s "$DATADIR" run/openmrs-db.datadir
pihx <name> initialize --from run
```

## MySQL Shell dumps

An `openmrs-db.mysqlsh/` entry is a dump directory as MySQL Shell's `util.dumpSchemas` writes it, and
`openmrs-db.mysqlsh.tar` is a plain `.tar` of one (a single top-level directory is unwrapped).
`openmrs-db.mysqlsh.tar.gpg` is what the nightly backup writes with `OPENMRS_DB_BACKUP_FORMAT=mysqlsh`
([Backup formats](backups.md#backup-formats)): such a `.tar`, encrypted with gpg. Give its passphrase in
`ARCHIVE_PASSWORD`, as for a `.7z`; `initialize` decrypts it straight into the staging volume
(`utils/lib/in-container/decrypt.sh` piped into `tar`, in the backup-tools image), so the decrypted
`.tar` is never on disk, and the passphrase reaches the containers by name only. A run directory from
`copy-backup` restores as it is. A wrong passphrase, or a damaged or cut-short file, fails
(`error: couldn't decrypt openmrs-db.mysqlsh.tar.gpg (is ARCHIVE_PASSWORD right?)`) before any volume
is created, and a `.tar.gpg` with no `ARCHIVE_PASSWORD` is refused at once
(`error: ARCHIVE_PASSWORD must be set to restore openmrs-db.mysqlsh.tar.gpg`). The check below reads
it once, decrypting all of it (as it reads a `.tar` through), before the restore reads it again.
`initialize` copies or extracts it into a temporary `mysqlsh-staging` volume, starts the instance's
server empty, and loads the dump into it with `util.loadDump` from `MYSQL_CLIENT_IMAGE`'s `mysqlsh`:
several tables at once, each table's secondary indexes built after its rows. That is much faster
than importing a `.sql` dump of the same database. Every schema in the dump is loaded: `openmrs`,
and any extra databases it was dumped with (e.g. `bahmni_reports`).

There is no `.7z`, `.zip` or `.gz` form. MySQL Shell already compresses each data file (zstd), and it
writes a directory, never a stream, so the dump is plain on disk where it is made and where it is
loaded, whatever it is wrapped in. **A dump you make yourself is unencrypted**: move it with `ssh`/`scp`
(or `rsync` over ssh), keep it in a directory only you can read, and delete it once the instance is
restored and checked. To encrypt one for storage or
copying, `ARCHIVE_PASSWORD=<passphrase> openmrs-utils encrypt run/openmrs-db.mysqlsh --to=openmrs-db.mysqlsh.tar.gpg`
makes the same file the backup does.

Make the dump with `mysqlsh` from the `mysql:8.4` image, which dumps 5.6 and 8.4 servers alike, on
the source server's Docker network, with root's password on standard input (never on the command
line). List `openmrs` and the extra databases the instance backs up
(`OPENMRS_DB_BACKUP_EXTRA_DATABASES`):

```bash
mkdir run && chmod 700 run
read -rsp 'root password: ' MYSQL_ROOT_PASSWORD && echo
printf '%s\n' "$MYSQL_ROOT_PASSWORD" | docker run --rm -i --network <source network> \
    --user "$(id -u):$(id -g)" -e MYSQLSH_USER_CONFIG_HOME=/tmp -v "$PWD/run:/out" \
    --entrypoint mysqlsh mysql:8.4 --js --passwords-from-stdin --uri root@<source db container>:3306 \
    -e "util.dumpSchemas(['openmrs', 'bahmni_reports'], '/out/openmrs-db.mysqlsh', {threads: 4})" \
    > dump.log 2>&1
pihx <name> initialize --from run
```

`<source network>` is the network the source's database container is on (e.g. `<instance>_default`
for a pihx instance; `docker inspect <container>` lists them). Keep `dump.log` outside `run/`: the
directory must hold only the entry. Stop OpenMRS on the source first, as for any dump, so the
database doesn't change while it is read. To copy the dump to another host,
`tar -C run -cf openmrs-db.mysqlsh.tar openmrs-db.mysqlsh`, `scp` it, and give it as the entry there.

Before any volume is created, `openmrs-db`'s `restore/prepare` checks the entry and the instance
(`utils/lib/mysql/mysqlsh-restore-check.sh`), and refuses:

- an instance on MySQL 5.6 or MariaDB, which `util.loadDump` can't load into
  (`error: MySQL Shell dumps load only into MySQL 5.7 or later; ...`): restore a 5.6 instance from a
  `.sql` dump, or move it to 8.4 first ([From MySQL 5.6 to 8.4](#from-mysql-56-to-84));
- an entry without a `@.json` (MySQL Shell's metadata), or a `.tar` holding more than one dump;
- a dump from a newer MySQL than the instance runs. A dump from an older one (5.6 into 8.4) loads.

The load runs the server with settings it alone needs (no binary log, no doublewrite buffer, the log
flushed once a second, as for a [`.sql` import](#from-mysql-56-to-84), and `local_infile` on, which
`util.loadDump` uses); the next start has the instance's own again. The buffer pool, the loader's
threads and the memory that builds the indexes are picked by `restore/prepare` from `openmrs-db`'s
memory limit, `OPENMRS_DB_MEMORY_LIMIT` (`utils/lib/mysql/mysqlsh-settings.sh`), so a small host
isn't run out of memory and a big one isn't slowed by 8.4's 128M buffer pool:

| `OPENMRS_DB_MEMORY_LIMIT` | buffer pool | threads | index-build buffer (`innodb_ddl_buffer_size`) |
|---|---|---|---|
| 12g or more | 4G | 8 | 256M |
| 4g or more | 512M | 4 | 32M |
| 2g or more | 256M | 4 | 32M |
| less than 2g | 256M | 2 | 16M |

The threads are at most the host's CPU count (and at least 1). The limit takes Docker's forms (`2g`,
`1.5g`, `2048m`, `2GiB`, `1t`). With no limit (unset or `0`), the host's memory is used in its place.

Before it loads, the loader reads every compressed data file through (`zstd -t` for zstd, the
default, and `gzip -t` for gzip): `util.loadDump` loads a file cut short, e.g. by a copy that
stopped part way, as far as it goes and reports success, with the rest of that table's rows
missing. A damaged file fails the restore, and the loader names each one
(`load-mysqlsh-dump: error: openmrs@obs@@0.tsv.zst is cut short or damaged`); zstd's or gzip's own
message is in the loader's log. A dump made with `compression: 'none'` isn't checked. The load counts
the rows of every table at its end (`analyzeTables`), as
[`analyze-tables.sh`](#from-mysql-56-to-84) does after a `.sql` import. `initialize` prints the
loader's own lines and keeps MySQL Shell's output, which can quote rows, in
`initialize-load-mysqlsh-dump.log` in the instance directory, readable by its owner only.
`util.loadDump` loads each data file with `LOAD DATA ... REPLACE`: a row whose key is already in the
table replaces it, and a value cut to fit its column is a warning, not an error. `initialize` prints
how many warnings there were (`load-mysqlsh-dump: util.loadDump reported <n> warning(s) ...`); the
warnings themselves are in the log.
A dump made with checksums (`util.dumpSchemas`' `checksum: true`, as the nightly backup is) is
checked after the load: each table's rows against the dump's checksums. A mismatch fails the restore
(`load-mysqlsh-dump: error: the loaded rows don't match the dump's checksums ...`). Each checksum
covers the key range its data file held when it was dumped, so a changed row is caught, but a row
added outside that range is not. `initialize` prints whether the check ran (`The loaded rows match
the dump's checksums`, or `The dump has no checksums ...`).
The load's last line says how long it took, the check and the definers' hand-over included.
`pihx <name> openmrs-db restore-progress` shows how big `db-data` has grown, beside the size of the
dump's rows.

**Definers.** A `.sql` dump for a new instance is made with `--strip-definers`
([From MySQL 5.6 to 8.4](#from-mysql-56-to-84)); a MySQL Shell dump keeps each function's,
procedure's, trigger's and view's definer. Those whose definer is an account the instance doesn't
have (e.g. the source's `openmrs@localhost`) would fail when run, on 5.7 as on 8.x; and on MySQL 8
the functions, procedures and triggers whose definer is `root@localhost` couldn't be replaced by the
instance's account, as OpenMRS's Liquibase does at every start. So after the load they are handed to
`OPENMRS_DB_USER@'%'`, keeping their `SQL SECURITY` and each view's character set
([hand-routines-to-account.sh](../utils/lib/mysql/import/hand-routines-to-account.sh)), and
`initialize` prints how many
(`load-mysqlsh-dump: Handing <n> routines, triggers and views of openmrs to openmrs ...`). Objects
whose definer the instance has keep it, views that `root@localhost` defined included (the account
can replace them, and they keep root's access), and so do those of the other databases in the dump:
there, one whose definer the instance lacks fails when run, so create that account on the instance
or re-create the object with a definer it has.

**Disk space.** The [check](#disk-space) counts the dump as it is (twice, for a `.tar` or `.tar.gpg`), but the
loaded database is several times larger: the data files are compressed, and the indexes are built
from the rows. A 3.5 GB dump of Mirebalais became about 40 GB of `db-data`. Leave room for that.

## Database accounts after a physical restore

A physical backup (an `openmrs-db.datadir` or `openmrs-db.percona` entry) is a copy of the source
server's whole data directory, *including its `mysql` system tables*, so it arrives with the source's
accounts and passwords (the image only creates its own on an empty data directory). `initialize`
sets them to this instance's before the database first starts, with `reset-mysql-accounts`: every
`root` and `OPENMRS_DB_USER` account gets this instance's password, `OPENMRS_DB_USER@'%'` (how the
openmrs container connects) and `root@'%'` are created if missing, and anonymous accounts are
removed. The source's other accounts (e.g. PETL or backup users) are kept, and `initialize` lists
them so you can remove the ones you don't need. `OPENMRS_DB_IMAGE_TAG` should still match the MySQL
version the backup was taken from. A dump doesn't carry accounts, so an `openmrs-db.sql` entry isn't
affected.

## openmrs-data after a restore

Restored files keep the owners they had on the source host, so `initialize` gives everything in
`openmrs-data` to the openmrs image's runtime user (read from the image, e.g. `1001:0` for PIH's
images). Set `OPENMRS_DATA_OWNER=<uid>:<gid>` to choose it instead.

It also moves a restored `openmrs-runtime.properties` aside to `openmrs-runtime.properties.restored`
(`openmrs-utils runtime-properties --set-aside`), or, if the data already has one (the source was itself
restored), to the first free of `.restored.2`, `.restored.3`, ...: an earlier one is never overwritten.
That file holds the source server's settings and secrets, which would otherwise carry on unreviewed:
openmrs-core 2.8.11+ overrides only the connection settings and `OMRS_EXTRA_*` in an existing file.
OpenMRS writes a fresh one from the instance's values (`openmrs.env`) on its first start.

With no runtime properties in `openmrs-data` (set aside, or nothing restored), OpenMRS takes the
database for a new install, and would create every table again if told to. It is told to only when
the database has no tables at all: before every `start` and `update`, the `openmrs` service's
`start/create-tables` starts `openmrs-db`, counts the tables in the OpenMRS schema, and sets
`create_tables` to true only for a count of zero. An existing `openmrs` container keeps false, and
keeps true only while its first install can't have finished (running, never stopped, health still
`starting` with no passed check), so a start never recreates OpenMRS part way through its install;
any other container is decided from the database ([openmrs](../services/openmrs/README.md#creating-the-tables)). Anything else (tables, a failed or timed-out
query, `openmrs-db` not healthy) gives false, with a line saying why, and so does a plain
`docker compose up` that doesn't go through pihx. Nothing is recorded: each start decides from the
database. `OPENMRS_CREATE_TABLES` in `openmrs.env` can only force false: `true` still needs an
empty database.

### Carrying over runtime properties

**Nothing else from the source server's runtime properties file is carried over.** The new file has
only the connection settings, `pih.config`, `activitylog_enabled`, the image's own properties and the
instance's `OMRS_EXTRA_*` variables. Anything else the source had (mail, integration credentials,
`encryption.key` / `encryption.vector`, paths, ...) is gone until you set it for this instance.
Which keys to carry over is your call: go through the whole source file. After the first start,
compare the two:

```bash
docker run --rm -v <name>_openmrs-data:/data alpine:3.21 sh -c '
  for f in openmrs-runtime.properties.restored openmrs-runtime.properties; do
    grep -v "^[[:space:]]*\(#\|!\|$\)" "/data/$f" | sort > "/tmp/$f"
  done
  diff /tmp/openmrs-runtime.properties.restored /tmp/openmrs-runtime.properties'
```

If `openmrs-data` wasn't restored, there's no `.restored` file: take a copy of the source server's
`openmrs-runtime.properties` and add `-v /path/to/that/copy:/data/openmrs-runtime.properties.restored:ro`
to the command.

Lines starting with `-` are only in the source file, or have a different value there. OpenMRS writes
the new file in Java's properties format, so `\:` / `\=` there (e.g. `jdbc\:mysql\://...`) is the
same value as the source's without the backslashes. `connection.*`, `auto_update_database` and
`module.allow_web_admin` are this instance's own. Paths from the source host (e.g.
`custom.images.dir`) need pointing under `/openmrs/data`. **Always carry over `encryption.key` and
`encryption.vector`**: the first start generates new ones, and anything encrypted with the source's
(e.g. authentication module 2FA secrets) can't be read otherwise. If the source file has none, it
used core's defaults (`OpenmrsConstants.ENCRYPTION_KEY_DEFAULT` / `ENCRYPTION_VECTOR_DEFAULT`); set
those.

To set a property on an instance you manage by hand (a local or dev instance), add it to the
instance's `openmrs.env` and start it again:

```bash
# OMRS_EXTRA_<key>, with '_' written as '__' and '.' as '_'. As of openmrs-core 2.8.11, a key with capitals
# keeps its case; older images lowercase it
OMRS_EXTRA_mail_smtp_host='smtp.example.org'
OMRS_EXTRA_terms__and__conditions__enabled='true'
OMRS_EXTRA_mail_smtp_socketFactory_class='javax.net.ssl.SSLSocketFactory'
```

```bash
pihx <name> start    # not restart: restart doesn't pick up env changes
```

`OMRS_EXTRA_*` values are merged into the runtime properties file on every start, overriding it
([openmrs](../services/openmrs/README.md#runtime-properties-omrs_extra_)); removing one later leaves its last value in the
file. On an instance whose env files puppet manages (mirebalais-puppet's `openmrs_docker` module), set
them with the module's `runtime_properties` / `java_system_properties` instead: puppet rewrites `openmrs.env`
on every apply. Once you've finished comparing, delete `openmrs-runtime.properties.restored` (it
holds the source's secrets).

Restoring a large database takes a while, and a dump's import prints nothing.
`pihx <name> openmrs-db restore-progress`, in a second terminal, shows how far it has got ([openmrs-db](../services/openmrs-db/README.md#restoring-and-summarizing)).

## Checking a restore

Fingerprint the source before the backup with `openmrs-utils fingerprint`, and the new instance
after `initialize` and before its first start with `pihx <name> summary`, then `diff`. With the
instance stopped, `summary` reads its volumes with the instance's own database image and the server's options (the options files,
then `OPENMRS_DB_OPT_*`), so `[server]` shows what the running instance will have; once it runs, it reads the running database instead. Summarize before the first start, so
the database is as restored (OpenMRS's first start changes it). Expect `[accounts]` to differ, a
physical restore to bring along other databases the source had, and `[server]` to differ only where
the two servers are configured differently:

```bash
MYSQL_PASSWORD=<root password> openmrs-utils fingerprint --container=<source db container> \
    --data-dir=<source data dir> --exclude-distribution-artifacts --output=before.txt
pihx <name> summary --output=after.txt
diff before.txt after.txt
```

Other services add their own sections (`[biometrics]`, `[dhis2-db]`, `[dhis2]`, `[openhim]`, `[sqlserver]`;
[Backups](backups.md#restoring)), which `openmrs-utils fingerprint` doesn't print: compare those
with the source instance's own `pihx <name> summary`.

`summary` leaves out what the distribution supplies (modules, owa, configuration, frontend) from
the `[data-dir]` section by default; `--include-distribution-artifacts` keeps it.

## Replacing an existing instance's volumes

```bash
pihx <name> initialize --from <dir> --replace [--archive-to=<dir> | --no-archive]
pihx <name> initialize --from-image <image> [--pull] --replace [--archive-to=<dir> | --no-archive]
```

Plain `initialize` refuses volumes that exist. `--replace` is for an instance that has them (e.g. a
production one) and has to be filled again from a source: it replaces the volumes of the services
that have an entry in the directory, and only those, never the backups volume. A source holding
only `openmrs-db.sql.gz` replaces `db-data` and leaves `openmrs-data` as it is.

It lists what it replaces and keeps, asks you to type the instance's name, stops the instance,
archives the replaced volumes (by default to `$PIHX_HOME/<name>.replaced-<UTC time>/`, or a new or
empty `--archive-to` directory outside `--from`; `--no-archive` skips it, for when you have a backup
of your own), and asks you to type `replace` before it removes them and restores. Everything it
checks, how it decides what it replaces, and the `.initialize-incomplete` marker that keeps the
instance from starting until the restore has worked are in [Restore](services.md#restore). Run it in
`tmux` or `screen`: a restore of a large database takes long.

## From MySQL 5.6 to 8.4

A logical dump moves a database from a 5.6 server to an 8.4 one: no conversion step, and the dump's
server version doesn't matter to the restore. `initialize --replace` puts it into an instance that
already exists, replacing its `db-data` and leaving `openmrs-data` and every other volume alone
([Replacing an existing instance's volumes](#replacing-an-existing-instances-volumes)).

On an instance managed by Puppet, also follow step 8 of the
[Puppet runbook](https://github.com/PIH/mirebalais-puppet/blob/master/docs/docker-migration/runbooks/restore-legacy-into-openmrs-docker.md)
for the hold, the tag order and the apply. In order:

1. **Run `check-mysql-upgrade`, and fix what it reports in the source database.** Run it against a copy
   first if you'd rather not load the source.
   `MYSQL_PASSWORD=<root password> openmrs-utils check-mysql-upgrade --container=<db container>`
   ([Utilities](utilities.md#the-utilities)). Zero dates (`zero_dates`) and zero column defaults
   (`zero_defaults`) can instead be fixed on 8.4, at step 7: they load as they were. Fix the rest in the
   source, and repeat until the check you care about reports 0.
2. **Stop OpenMRS** on the source, so nothing changes during the move, and fingerprint the source
   ([Checking a restore](#checking-a-restore)).
3. **Back up the instance** (`pihx <name> backup`, where it has the backups service), **and dump the
   source database** into a directory that holds only the dump,
   with `--strip-definers` (its functions, views and triggers have definers no new instance has).
   Add `--host=<host>` for a server that isn't in a container; the dump then uses the 8.4 client:

   ```bash
   mkdir run
   MYSQL_PASSWORD=<root password> openmrs-utils backup-mysqldump --container=<source db container> \
       --strip-definers --output=run/openmrs-db.sql.gz
   ```

   A directory with only `openmrs-db.sql.gz` leaves `openmrs-data` as it is. Put the fingerprint and
   any other file beside the directory, not in it. To restore the OpenMRS data directory too, back it
   up with `openmrs-utils backup-openmrs-data-directory --volume=<name>_openmrs-data
   --output=run/openmrs.tar.gz`, but then `--replace` replaces `openmrs-data` as well.
   A MySQL Shell dump (`run/openmrs-db.mysqlsh`) loads much faster, needs no `--strip-definers`,
   and is made as [MySQL Shell dumps](#mysql-shell-dumps) says; the steps are otherwise the same.
4. **Keep a copy of the instance's `openmrs-db.env`** (e.g. `openmrs-db.env.5.6`), then set the 8.4
   tag in it; the 8.4 server options come from distro-tools
   ([README](../services/openmrs-db/README.md#mysql-84)). If the move is abandoned, the copy is what
   goes back with the 5.6 data: the archived volume, or with `--no-archive`, step 3's backup or dump.
5. **`pihx <name> initialize --from run --replace`**, in `tmux` or `screen`. It lists the volumes it
   replaces, asks for the instance's name, stops the instance, archives them, and asks for `replace`
   before removing them. Add `--no-archive` when step 3's backup is enough: nothing of the old
   `db-data` is then kept. If `run/` also holds `openmrs.tar.gz`, the source's runtime properties are
   set aside and rewritten from the instance's environment
   ([openmrs-data after a restore](#openmrs-data-after-a-restore)). If it stops before removing
   anything (it says nothing was deleted), there is no marker: `openmrs-db.env` already holds the
   8.4 settings, so put back the step 4 copy before anything starts the instance, or run step 5
   again. If it fails after the removal began, the marker keeps the instance from starting until
   the job is finished or you go back. To finish, run the command the message names,
   `pihx <name> initialize --from run --replace` again: with `db-data` gone it restores without
   asking (`openmrs-data` still exists, so plain `initialize` refuses). To go back, put back the
   env copy from step 4, then either put back the archived volume (its `RESTORE.txt` says how) or
   restore step 3's dump with `pihx <name> initialize --from <dump dir> --replace --no-archive`,
   before any start. The marker names the volumes the run removed, and `initialize` refuses a
   source that doesn't restore them all: if `run/` held `openmrs.tar.gz` too, the dump alone is
   refused, so give a directory with both. Removing the marker only lets `start` create the
   missing volumes empty
   ([Replacing an existing instance's volumes](#replacing-an-existing-instances-volumes)).
6. **Compare**, before the first start: `pihx <name> summary --output=after.txt`, then `diff` it
   with the source's fingerprint. `[server]` and `[accounts]` will differ (version, character set,
   `sql_mode`); `[rows]` and `[objects]` must match.
7. **Fix zero dates left in the source**, before the first start, with `pihx <name> openmrs-db sql <
   <script>`: on 8.4 every `ALTER TABLE` of a table with a zero column default fails, so drop those
   defaults (all of a table's in one `ALTER`), and set zero dates to `NULL` or a chosen date, with
   `SET SESSION sql_mode = '';` first in the script.
   [`utils/lib/mysql/drop-zero-date-defaults.sql`](../utils/lib/mysql/drop-zero-date-defaults.sql)
   drops every zero column default.
8. **`pihx <name> start`.**

The import in step 5 writes no binary logs, though 8.4 has them on by default: the restore runs the
server with `--skip-log-bin` (also when the instance sets `--log-bin`), since no replica or
point-in-time recovery could use a log of the import, and it would about double the disk the import
needs and slow it. Binary logging resumes at step 8's start, so point-in-time recovery runs from the
first backup taken after the move.

Nor does the import keep InnoDB's crash safety, which a failed import doesn't need (`initialize`
removes what it made, and you run it again): the restore runs the server with a 2G redo log
(`innodb_redo_log_capacity`; 8.4's default is 100M, which makes InnoDB flush pages early to make
room), without the doublewrite buffer (which writes every page twice), and with the log flushed once
a second rather than at every commit (`innodb_flush_log_at_trx_commit=2`; the dump commits each
`INSERT`). On 8.4's defaults, zldmu's 37G import wrote 2.65 TB in its first 51 minutes. These
override the instance's own settings of the same options, and step 8's start has the instance's own
again.

The import also turns on InnoDB's change buffer, which 8.4 has off by default (5.6 has it on, and
9.5 turned it back on). Without it, once a big table's indexes don't fit in the buffer pool, each index
entry inserted is a random read: a synthetic import of 6 million `obs` rows took 1638 s on 8.4 with a
256M buffer pool, 426 s with the change buffer on, and 446 s on 5.6
([change-buffer-on.sh](../utils/lib/mysql/import/change-buffer-on.sh)). MariaDB removed the
change buffer as a source of hard-to-reproduce corruption, and the known corruption paths need
buffered changes merged after a crash, a restart or an index rebuild. So the import server's stop is a
slow shutdown, which merges them all into the indexes first
([merge-change-buffer.sh](../utils/lib/mysql/import/merge-change-buffer.sh)): the instance starts
with the change buffer empty and its own setting, and `initialize` prints both steps. On 8.4 the
image's entrypoint gives that stop at most an hour (mysqladmin's `shutdown-timeout`) and fails the
import if it takes longer; 5.6's waits without a limit. The merge also counts against
`PIHX_INITIALIZE_TIMEOUT` (default 3600 s), which covers the whole import: set it higher for a large
site. A failed import is removed and run again, as before. MariaDB 11 has no change buffer; neither
step runs there.

After the import, `initialize` stops the restored server with up to an hour to finish
(`stop_grace_period` in the restore overlays), not Compose's default 10 seconds: the import's settings
last until that server stops, and without the doublewrite buffer a page cut off mid-write by a kill
can't be repaired. A failed restore is cleaned up with the 10 seconds: its volumes are removed anyway,
and a server still importing ignores the stop signal, so the hour would be waited out.

The buffer pool is the instance's own `innodb_buffer_pool_size`; a bigger one still
helps (4G: 5.6 168 s, 8.4 243 s, with or without the change buffer). 8.4 stays about 1.4
times as slow as 5.6 even then: the import is CPU-bound, and 8.4's server used 1.85 times the CPU for
the same rows, which matches published benchmarks of 8.x and which no setting removes.

The import runs as root, and a dump taken with `--strip-definers` names no definers, so root would
become the definer of its functions, procedures and triggers. From MySQL 8.0.16 an account without
`SYSTEM_USER` can't drop or replace an object whose definer has it, and OpenMRS's Liquibase
re-creates its routines at every start as the instance's account: zldmu's first 8.4 start failed on
`DROP PROCEDURE`. So after the import, on MySQL 8, the restore hands the `openmrs` database's
routines and triggers from root to the instance's account
([hand-routines-to-account.sh](../utils/lib/mysql/import/hand-routines-to-account.sh)), and
`initialize` prints how many (`openmrs-db: Handing 192 routines and triggers of openmrs ...`).
Other databases in the dump keep root as their definer. A MySQL Shell dump keeps its definers
instead ([MySQL Shell dumps](#mysql-shell-dumps)).

Then the restore counts the rows of every table it loaded (`ANALYZE TABLE`,
[analyze-tables.sh](../utils/lib/mysql/import/analyze-tables.sh)), and `initialize` says so
(`openmrs-db: Counting the rows of 241 tables ...`). InnoDB counts a loaded table's rows in the
background, some time after the load, and the import server is stopped right after it, which drops the
counts not yet made. A table loaded near the end then keeps the count it had when empty, and the
optimizer plans as if it had no rows: a copy of Hinche loaded this way had 0 for `visit`, and PETL
extractions joining `visit` took minutes instead of seconds on 8.4. `ANALYZE` samples a few pages per
index, so it takes seconds. A dhis2-db restore does the same for Postgres (`ANALYZE`), which has no
statistics for a loaded table until it is analyzed.

`test/integration/dump.bats` restores such a dump and checks that the row counts, functions, views
and triggers match the source and that a trigger fires. It also covers a `DATETIME` holding
`0000-00-00 00:00:00`, which 5.6 allowed and the 8.4 options (`NO_ZERO_DATE`, strict mode) don't:
the row loads, with no error or warning, because `mysqldump` writes `SQL_MODE='NO_AUTO_VALUE_ON_ZERO'`
at the top of the dump and the import runs under that, not the server's mode. The row is there
afterwards as it was.

Strict mode applies to what happens next, and the same test records it. On the loaded row, an update of
another column works, and so does `SET date = date` (nothing changes). An update that writes the zero
date as part of a changed row, and an insert of a new zero date, fail with error 1292 (`Incorrect
datetime value`). So an application that rewrites every column of such a row (Hibernate does) will
fail on it. Fix them, setting a real date or `NULL`: in the source at step 1, before the move, or
on 8.4 at step 7, before the first start.

## Disk space

Before creating any volume, `initialize` estimates what the restore will write and stops if Docker's
volume filesystem has less free than that plus 10%, rather than failing part way with half-filled
volumes. The estimate is each entry's size as it is (a directory, a dump), or uncompressed, and
twice an archive's contents (`.7z`, `.zip`, `.tar.gz`, `.tgz`, `.tar`), which is extracted before
it is imported or copied in. A Percona directory is extracted and copied too, so it needs about twice
what is counted; an `openmrs-data` archive, extracted within its volume, about half. A dump import
usually needs more than the dump itself (MySQL builds the indexes too), so for dumps this catches
"nowhere near enough" rather than a tight fit. A MySQL Shell dump's data files are compressed, so it
loads into several times its size (a 3.5 GB dump of Mirebalais: about 40 GB;
[MySQL Shell dumps](#mysql-shell-dumps)): check the free space yourself. `extract-archive`,
`backup-percona`, `convert-percona-backup` and `backup-openmrs-data-directory` check their output's
filesystem the same way. `SKIP_DISK_SPACE_CHECK=true` goes ahead anyway.

A `.gz` entry's uncompressed size is read from the gzip trailer, which holds it modulo 4 GiB: for a
file that is 4 GiB or more uncompressed, the estimate is too low (by a multiple of 4 GiB), so check
the free space yourself before restoring a dump that large.
