# Utilities (openmrs-utils)

Standalone scripts in `utils/` for backing up, restoring and checking MySQL databases and OpenMRS data
directories. They don't need a `pihx` instance: they work as well against a legacy server
installed directly on a host. Each runs its tools in containers, so the host needs only Docker.

Run one as `openmrs-utils <name> [options]` (a passthrough to `utils/<name>.sh`), or by its full path.
`openmrs-utils <name>` with no options prints its usage, and `openmrs-utils` alone lists them all.

## Conventions

- Values are `--name=value` options. Secrets are environment variables, and reach the tools in
  containers by name, as `MYSQL_PWD` or on stdin, so they're on no command line (the host's `ps`
  shows commands inside containers too). The one exception: `backup-mysqldump --output=<name>.7z`
  streams the dump into 7z on stdin, so `ARCHIVE_PASSWORD` is on 7z's command line inside its
  container while the dump runs.
- The utilities that connect to a MySQL/MariaDB server take it as `--container=<name>` (run inside
  that container) or `--host=<host> [--port=3306]` (over TCP, e.g. `--host=127.0.0.1` for a MySQL
  installed on the host), and log in as `--user` (root by default) with the password in
  `MYSQL_PASSWORD`, refusing to run without it. (`fingerprint` and `backup-percona` used to take
  `MYSQL_ROOT_PASSWORD`, which still works for now, with a warning.) They work with MariaDB 11+,
  whose images have only the `mariadb` tools.
- `.7z` outputs are encrypted with `ARCHIVE_PASSWORD` (required for one), PIH's backup convention.
- `encrypt` and `decrypt` (gpg) take the passphrase from `ARCHIVE_PASSWORD` too, else ask for it on the
  terminal (twice, to encrypt), and never put it on a command line: inside the container it reaches
  gpg on a file descriptor. A passphrase of more than one line is refused (`ARCHIVE_PASSWORD must be
  one line`). They run in the backup-tools image: on a branch that changed `images/backup-tools/`,
  that tag isn't published yet, so build it (or set `BACKUP_TOOLS_IMAGE`) before using them.
- Progress and errors go to stderr, so stdout carries only a result a caller may capture (e.g.
  `extract-archive`'s path).
- A backup refuses an output that already exists, and removes what it started writing if it fails,
  saying so. A failing utility always ends with an `error:` line, even when the tool that failed
  (e.g. 7z) only printed a warning.
  Those that write a lot check the free disk space first, as `initialize` does
  ([Disk space](restore.md#disk-space)); `SKIP_DISK_SPACE_CHECK=true` goes ahead anyway.
- Images: the tools run in the images named in `utils/lib/images.sh` ([below](#images)).
- Writing a new one: the helpers they share, and these conventions, are in `utils/lib/common.sh`.

## The utilities

| Utility | What it does |
|---|---|
| `backup-mysqldump` | Dumps a database, with its routines and triggers, to `.sql`, `.gz` or `.7z` (streamed in, so never on disk unencrypted), usable as an `openmrs-db.sql*` entry of `initialize --from` ([Initializing an instance](restore.md)). `--strip-definers` removes `DEFINER=` clauses as it dumps |
| `backup-percona` | Takes a prepared physical (XtraBackup) backup of a running server's data directory: a directory, or a `.7z` in the legacy nightly `percona.7z` layout, for an `openmrs-db.percona*` entry of `initialize --from` and the DW refresh. The XtraBackup is the one for the server's version (`SELECT VERSION()`): 2.4 for MySQL 5.6, 8.4 for 8.4; other versions are refused. Both write the same layout. `--databases` limits it, on 5.6 only (the `mysql` system database is always included): 8.4's data dictionary lists every database, so a restore of part of them has broken tables |
| `backup-openmrs-data-directory` | Archives an OpenMRS data directory to `.tar.gz` or `.7z`, holding one directory named after the archive, usable as an `openmrs.*` entry of `initialize --from`. `--exclude-distribution-artifacts` leaves out what the image supplies on every start (the contents of `modules/`, `owa/`, `configuration/` and `frontend/`, and `.openmrs-lib-cache`). `--exclude=<path>` (repeatable) leaves out a path relative to the directory: a file, directory or link, e.g. a link the image recreates on every start. Refuses while a container uses the directory, unless `--allow-running`. Refuses a directory holding symbolic links that point outside it (absolute, or climbing above it with `..`), outside what `--exclude-distribution-artifacts` and `--exclude` leave out, listing each with its target: delete the ones not needed, leave them out with `--exclude`, or replace them with what they point to. Links within the directory are backed up and restored as links |
| `extract-archive` | Extracts a `.7z`, `.zip`, `.tar.gz`, `.tgz` or `.tar`, and prints the path of its single top-level entry (or of the directory, for an archive with several) |
| `encrypt` | Encrypts a file, or a directory (tarred first, holding one top-level directory, its name), with a passphrase using gpg's symmetric encryption (AES256, not compressed: compress first if you want that), to a new `--to` file such as `data.tar.gpg`. The output decrypts on any machine with `gpg --decrypt`. It is separate from any archive format, so it applies to anything. The in-container scripts (`utils/lib/in-container/encrypt.sh`, `decrypt.sh`) are the only places gpg is run |
| `decrypt` | Decrypts what `encrypt` wrote to a new `--to` file. It doesn't untar: `extract-archive` does that for a `.tar`. A wrong passphrase, or a damaged or cut-short file, fails with `couldn't decrypt <file> (is ARCHIVE_PASSWORD right?)` and leaves no output. Any other failure (a full disk, say) says `couldn't decrypt <file>: ` and what gpg reported |
| `convert-percona-backup` | Turns a prepared XtraBackup directory into a MySQL data directory (`--copy-back`), usable as an `openmrs-db.datadir` entry of `initialize --from`, with the XtraBackup for the backup's MySQL version (its `xtrabackup_info`'s `server_version`; 5.6 if it has none) |
| `strip-mysqldump-definers` | Copies a dump without its `DEFINER=` clauses, so its routines, triggers and views work on a server without the source's accounts |
| `fingerprint` | Writes a sorted summary of a server's databases (and optionally a data directory) to `diff` before and after a restore: server settings, row counts, routines/triggers/views, the latest ids and dates, accounts, files per directory. No row contents or secrets. `--db-volume` reads a stopped server's data directory ([Checking a restore](restore.md#checking-a-restore)) |
| `check-mysql-upgrade` | Run on a copy of a MySQL 5.6 database before moving it to 8.4: reports, as `<check><TAB><count><TAB><detail>` lines, what 8.4 (with the strict `sql_mode` the `openmrs-db` service sets) rejects or treats differently. `zero_dates` (columns holding `0000-00-00` or a zero month or day, which fail to be written back with error 1292, the most important check), `zero_defaults` (columns whose `DEFAULT` is a zero date or has a zero month or day, which a dump keeps and which makes any later `ALTER TABLE` of the table fail on 8.4 with error 1067; the detail is `table.column`, never the default), `non_innodb_tables`, `definers` (accounts the views, routines, triggers and events were created by), `broken_views`, `invalid_utf8` (not UTF-8; reads every character column, so `--skip-utf8` leaves it out), `reserved_names` (tables, columns and routines named with a word that 5.7 or 8.x reserves and 5.6 doesn't, such as `rank`, `groups` or `virtual`) and `disk` (MB short of three times the database size, free at Docker's root on the machine running the utility, so with `--host` it says nothing about the server's own disk). A check that finds nothing prints `<check><TAB>0<TAB>-`. Detail is a schema object name: never a row value. A check that fails to run prints `<check><TAB>ERROR<TAB>-` (no server message, which can quote data) and the run goes on; a clean 0 and an ERROR differ, so look at any ERROR. Exit 0 whenever it completes (an ERROR line included), so it reports without judging; `--database` (default `openmrs`) picks the database. Works on 8.4, reporting 0s |
| `copy-mysql` | Makes a new MySQL container, `--name`, on another image (`--image`, default `mysql:8.4`; a version tag such as `8.4` or `5.6.51`, never `latest` or a digest) holding a copy of one database (`--database`, default `openmrs`) of a running MySQL container, `--from`, which it only reads: never writes to or stops. For trying a database on 8.4, or tuning a copy on its own version; a copy to 8.4 also rehearses a migration's dump and load: dumped with MySQL Shell (`util.dumpSchemas`, without definers, as the nightly MySQL Shell backup) and loaded as `initialize` loads one, then its zero-date column defaults dropped (`utils/lib/mysql/drop-zero-date-defaults.sql`). The dump (`consistent: true`) briefly takes `FLUSH TABLES WITH READ LOCK` on the source: it writes nothing, but can stall the source's writes behind a long-running query. A copy below 5.7 is made with `mysqldump` instead. The copy listens on `127.0.0.1:<--port>` only, has the source's `TZ` and buffer pool (or `--buffer-pool`; the source and the copy each hold a full buffer pool, so check `free` for both, and for two copies give both the same smaller `--buffer-pool`), keeps its data in `--data-dir` (default `<name>-data` in the current directory), and is labelled `org.pih.copy-of=<source>`. Its generated root password goes in a new `--password-file` (mode 0600). The copy's server options are the toolkit's and openmrs-db's options files for the image's version (`utils/lib/mysql/options/`, `services/openmrs-db/options/`); `--options-file` replaces the toolkit's and openmrs-db's options (none are passed with it, so the file should set `max_allowed_packet` if the data needs it: copy-mysql no longer adds it), and the buffer pool still comes from `--buffer-pool` or the source; a 5.6 or 8.4 copy gets openmrs-db's base options (utf8, net timeouts, `log_bin_trust_function_creators`) like a real instance; an 8.4 copy also runs with no binary log and `innodb_flush_method=fsync`; another version than 8.4 or the source's needs `--options-file`. A failed load's MySQL Shell messages are kept in `<name>-load.log` in `--data-dir`'s parent directory (mode 0600). `--from` may itself be a copy. `--replace` replaces an earlier copy of the same source. Prints `copied <source> (<version>) to <name> (<image>) on 127.0.0.1:<port> in <s>s`; exit 1 after removing what it made if it fails, 2 for a refusal, with nothing changed. `MYSQL_PASSWORD` is the source's root password |
| `reset-mysql-accounts` | Sets a stopped data directory's root and application passwords (`MYSQL_ROOT_PASSWORD`, `MYSQL_PASSWORD`) without knowing the current ones; `initialize` runs it after a physical restore |
| `purge-binlogs` | Has a server delete its binary logs except the current one; run it before turning binary logging off |
| `runtime-properties` | Sets aside, or sets keys in, a data directory's `openmrs-runtime.properties` (values on stdin) |
| `clear-configuration-checksums` | Removes openmrs-module-initializer's `configuration_checksums`, so the next start reprocesses all configuration |
| `wait-for-healthy` | Waits until a container's healthcheck reports healthy, failing at once if it stops or restarts. `--timeout` (default 600 s); `--fail-on-unhealthy=true` fails at the first `unhealthy`; `--fail-on-log=<pattern>` fails as soon as the container logs a line matching the `grep -E` pattern since its current start (a failure that leaves it running but never healthy, such as a web app Tomcat failed to deploy), naming the pattern, never the line |
| `hash-directory` | Prints a short content hash of a directory (12 hex digits), the same on every checkout: only file contents and paths count. Images built here are tagged with the hash of their directory |

## Images

The utilities run their tools in containers, from the images named in `utils/lib/images.sh`:

| Image | Used for |
|---|---|
| `alpine:3.21` | file operations on volumes and directories |
| `partnersinhealth/p7zip@sha256:...` | `.7z`/`.zip` archives (7-Zip 24.08, which reads a password from stdin). Pinned by digest, because the image has only moving tags |
| `partnersinhealth/percona-0.1-4` (`PERCONA_IMAGE`) | Percona XtraBackup 2.4's `innobackupex`, for MySQL 5.6 data directories (`backup-percona`, `convert-percona-backup`, `initialize`'s Percona restore) |
| `percona/percona-xtrabackup:8.4` (`PERCONA_IMAGE_84`) | Percona XtraBackup 8.4's `xtrabackup`, for MySQL 8.4 data directories (the same three). Run as root, as 2.4 is: the image's own user can't read a server's data directory. XtraBackup 8.4 doesn't read `MYSQL_PWD`, so `backup-percona` writes the password into an option file inside the container |
| `partnersinhealth/backup-tools:<tag>` | `encrypt` and `decrypt` (gpg), at the tag of this checkout's `images/backup-tools`; `BACKUP_TOOLS_IMAGE` overrides it (the tests use `mysql:8.4`, which also has gpg) |
| the database's own image | `mysqldump`, `mysql` and the like, from the server's image (`--container`) |
| `mysql:8.4` (`MYSQL_CLIENT_IMAGE`) | the same tools for a server reached with `--host`, or `--client-image=` to use another. The 8.4 client reads MySQL 5.6 through 8.4 servers, but not MariaDB (Oracle's `mysqldump` 8.x fails on it without `--column-statistics=0`): for a MariaDB server give `--client-image` a MariaDB or 5.6 client; a server's own mysqldump would be 5.6's, which can't read 8.x |

The `p7zip` and `percona-0.1-4` images above are still built and published from `docker-openmrs`, not
from this repo, and stay so until they move here (TASKS-651): `build-images.yml` publishes only what
is in `images/` and `services/<svc>/image/`; an image's tag is the hash of its directory
(`utils/hash-directory.sh`; [Developing this tool](development.md#image-tags)). The ones this repo
does build, `pihx-runtime` and `backup-tools` (the [backups service](backups.md)'s tools), are
referenced by that tag and never `latest`; `latest` follows the newest build of each, for people who
`docker run` them and for tools that pull without a tag.
