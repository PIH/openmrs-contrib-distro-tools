# Copying an instance to another environment

This runbook restores one instance's backup into another instance somewhere else: production into a
test server, a test server onto a developer's machine, one host to another. It covers what to decide,
what `initialize` does for you, and what it leaves to you: settings, outbound communication and,
when wanted, de-identification. It doesn't prescribe one way: each step lists the options and what
each leads to.

There is no `refresh` command. This page is meant to be complete enough to build one from;
[Turning this into a command](#turning-this-into-a-command) lists what one would have to do.

The building blocks are documented elsewhere: [Initializing an instance](restore.md) (`initialize
--from`, what it restores, accounts and runtime properties, checking a restore),
[Backups](backups.md) (runs, `copy-backup`, [Restoring](backups.md#restoring)) and [Running an
instance](instances.md).

**A copy of production holds patient data, and so does a copy of a test server that was itself
copied from production.** Wherever the copy goes, it needs the same care as its source: who can log
in, who can reach the host, where its own backups go. Don't paste row contents, logs, `backup.log`,
passwords or keys into tickets, chat or AI tools. What you can share is what `summary` and
`list-backups` print (counts, ids, dates, sizes).

## Before you start

Decide, and write down for whoever comes next:

| Decision | Options |
|---|---|
| The source | a run in the source's backups volume, a run in its upload destination, a legacy `percona.7z`, or a dump or data-directory archive ([1](#1-get-the-backup)) |
| The target | a new instance, or an existing one whose data is replaced ([3](#3-prepare-the-target)) |
| What to restore | per service: restore it, start it empty, or keep the target's ([What to restore](#what-to-restore)) |
| Target data to keep | e.g. tables the target uses that production doesn't ([Keeping some of the target's data](#keeping-some-of-the-targets-data)) |
| Outbound communication | what the copy may send, and to whom ([5](#5-outbound-communication)) |
| De-identification | none, or what it must cover ([6](#6-de-identification)) |
| Who can use it | who has logins, and whether it is reachable before the checks are done ([7](#7-first-start)) |

Steps 4 to 6 happen **before the copy's first start**. OpenMRS runs its scheduled tasks, sends
queued messages and rebuilds caches as soon as it starts, so anything that must not happen, or must
not be seen, has to be dealt with while the database is stopped.

## 1. Get the backup

`initialize --from <dir>` takes a directory with one entry per service, named after the service
([The directory](restore.md#the-directory)). Where it comes from:

- **A run in the source's backups volume**, on the source host: `pihx <source> copy-backup
  <run>|latest --to=<dir>`. A run made just now: `pihx <source> backup` first.
- **A run in the upload destination**, from anywhere with read access: for Azure, `azcopy copy`
  with a SAS that can read and list ([Restoring](backups.md#restoring)), or `az storage blob
  download-batch`. Compare each file's size with the destination's listing before using it.
- **A legacy nightly Percona backup** (`<AZ_URL>/<site>/percona/percona.7z`, with `percona.7z.md5`
  beside it): check its MD5 against the `.md5` file, and link it into the directory as
  `openmrs-db.percona.7z` ([Percona backups](restore.md#percona-backups)). It holds the database
  only.
- **A dump or a data-directory archive** from a legacy server, made with the
  [utilities](utilities.md) (`backup-mysqldump`, `backup-openmrs-data-directory
  --exclude-distribution-artifacts`).

Runs are encrypted with the source's archive password; `initialize` takes it as `ARCHIVE_PASSWORD`.
Keep the files encrypted wherever they travel, and on the target host make each entry readable by
the user that runs the instance (`chmod o+r` on the file; the directory can stay private). On a
Puppet host that's the instance's own user.

## 2. Match the target to the source

What has to agree before restoring:

- **The OpenMRS image: the same version as the source, or newer.** On its first start OpenMRS runs
  the image's Liquibase changes on the restored database, so a newer image upgrades the copy (a
  rehearsal of that upgrade, too). An older one can't run on it.
- **The database image**, for a physical backup (`percona`, `datadir`): the source's MySQL version
  (`OPENMRS_DB_IMAGE_TAG`). A dump restores into any version that can import it. The source's
  `OPENMRS_DB_OPT_*` settings (`grep -E '^OPENMRS_DB_(IMAGE_|OPT_)' openmrs-db.env` on the source:
  no secrets) avoid differences such as character sets and `innodb_buffer_pool_size`.
- **Other databases in the dump.** A run's `openmrs-db.sql.7z` includes the source's
  `OPENMRS_DB_BACKUP_EXTRA_DATABASES`, and restores them. The target needs the same setting to keep
  backing them up.
- **Other services**: `DHIS2_VERSION` the database last ran
  ([dhis2](dhis2.md#refreshing-a-test-copy-from-production)); OpenHIM's admin password; the SQL
  Server databases in `SQLSERVER_BACKUP_DATABASES` ([Restoring](backups.md#restoring) lists what
  each needs).
- **The encryption key and vector.** OpenMRS encrypts some values (e.g. the authentication module's
  two-factor secrets) with `encryption.key` / `encryption.vector`. A copy that will use them needs
  the source's values, carried over as described in
  [Carrying over runtime properties](restore.md#carrying-over-runtime-properties).

## 3. Prepare the target

**A new instance**: `create` it with the settings from step 2 and ports free on that host
([Creating an instance](instances.md#creating-an-instance)), then go to step 4. Don't start it.

**An existing instance**, whose data the copy replaces:

1. **Hold it**, where something else applies it. On a Puppet host:
   `sudo touch /etc/puppet/build-disabled-<instance>` (mirebalais-puppet's README, "Pausing"),
   so no deploy starts it part way through. Remove the hold at step 7.
2. **Keep what you want from the target** ([below](#keeping-some-of-the-targets-data)), while
   it's still running.
3. **Stop it**: `pihx <name> stop`. `docker ps -aq --filter label=com.docker.compose.project=<name>`
   must list nothing, or removing the volumes fails.
4. **Remove the volumes being replaced**, and only those. `docker volume ls -q | grep "^<name>_"`
   lists them all. `initialize` refuses a volume it would write that still exists, and leaves every
   other volume alone. Keep `<name>_backups`: it's the target's own history.

   ```bash
   docker volume rm <name>_db-data <name>_openmrs-data
   ```

   On a development machine, `pihx <name> destroy` and `create` do the same and archive the target
   first ([Archive and destroy](instances.md#archive-and-destroy)). `destroy` refuses on a Puppet
   host.

### What to restore

For each restored service, one of:

| Choice | How | What follows |
|---|---|---|
| Restore it | its entry in the directory | the target matches the source |
| Start it empty | no entry, and its volume removed | the service builds it as on a fresh install |
| Keep the target's | no entry, and its volume kept | it no longer matches the restored data |

For OpenMRS's two volumes:

- **`db-data`** is always restored; it's the copy.
- **`openmrs-data`**: restoring it brings complex obs, attachments, the search index, Initializer's
  checksums and anything modules keep there. Starting it empty means OpenMRS builds it on the first
  start: the search index is rebuilt, Initializer loads all configuration, and complex obs and
  attachments are missing (the rows that point to them stay, and viewing one fails). Keeping the
  target's gives a data directory belonging to another database, with nothing gained: its
  configuration comes from the image, and its runtime properties are written from `openmrs.env`.
  If you keep it anyway, delete its `lucene` directory and its `configuration_checksums` before the first start
  (see [De-identification](#6-de-identification) for the search index).

Other services' volumes follow the same choice; [Restoring](backups.md#restoring) lists what each
restore brings and what it needs.

### Keeping some of the target's data

The legacy refresh could keep chosen tables of the target (`--preserveTables`, e.g. a report
server's own `reporting_report_request`). With pihx, dump them from the running target before step 3,
and load them after `initialize`, before the first start ([Working on the stopped
database](#working-on-the-stopped-database)):

```bash
read -rsp 'Root password: ' MYSQL_PWD; echo; export MYSQL_PWD
docker exec -e MYSQL_PWD <name>-openmrs-db mysqldump -uroot --no-create-info \
    --skip-triggers openmrs <table> [<table>...] > keep.sql
```

Loading it means deleting the copy's rows in those tables first (`DELETE FROM <table>`), then
`source keep.sql`. The tables must have the same columns in both. `keep.sql` holds whatever those
tables hold: treat it like the backup.

## 4. Restore and summarize

```bash
read -rsp 'Archive password: ' ARCHIVE_PASSWORD; echo
export ARCHIVE_PASSWORD
PIHX_INITIALIZE_TIMEOUT=7200 pihx <name> initialize --from <dir>
unset ARCHIVE_PASSWORD
pihx <name> summary --output=after.txt
```

What `initialize` does, and doesn't, for a copy ([Initializing an instance](restore.md)):

- After a physical restore, `root` and `OPENMRS_DB_USER` get the target's passwords; the source's
  other MySQL accounts stay, and are listed: remove the ones the target doesn't need.
- A restored `openmrs-runtime.properties` is set aside as `openmrs-runtime.properties.restored`, so
  the target's own settings apply. Nothing else in it carries over unless you set it. It holds the
  source's secrets: delete it once you've taken what you need.
- `openmrs-data`'s files are given to the image's user.
- Nothing inside the database changes: users, global properties, scheduled tasks, queues and
  integration settings are the source's. Steps 5 and 6 are about those.

`summary`, taken before the first start, compares with the source's ([Checking a
restore](restore.md#checking-a-restore)).

### Working on the stopped database

**Why.** Steps 5 and 6 change the restored database: turning off scheduled tasks, clearing
endpoints, de-identifying. That has to happen before OpenMRS first starts, because once it's running
it sends and serves whatever the database holds. But `pihx <name> start` starts everything,
OpenMRS included, and pihx has no way to start only the database.

**How.** After `initialize`, the restored database is just files in the `<name>_db-data` volume.
You can run a temporary MySQL server of your own on that volume, with no OpenMRS, make the
changes, and shut it down again. The changes stay in the volume, and the instance's own database
picks them up when the instance starts. (`summary` reads a stopped instance the same way.)

1. **Make sure the instance is stopped** (`pihx <name> stop`). Two MySQL servers using the same
   files at once corrupt them.
2. **Start the temporary server.** Use the same image as the instance (`OPENMRS_DB_IMAGE_NAME` and
   `OPENMRS_DB_IMAGE_TAG` in `openmrs-db.env`), and the same character set if it sets a different
   one. `--skip-networking` means nothing can connect to it over the network; you reach it only
   through `docker exec`:

   ```bash
   docker run -d --name <name>-prep -v <name>_db-data:/var/lib/mysql \
       <OPENMRS_DB_IMAGE_NAME>:<OPENMRS_DB_IMAGE_TAG> --skip-networking \
       --character-set-server=utf8 --collation-server=utf8_general_ci
   ```

3. **Wait until it's ready.** Follow its log until it says `ready for connections`, then Ctrl-C (that
   stops following the log, not the server). A large database can take a few minutes:

   ```bash
   docker logs -f <name>-prep
   ```

4. **Connect.** The root password is the target instance's own (`OPENMRS_DB_ROOT_PASSWORD` in its
   `openmrs-db.env`): `initialize` set it. Reading it with `read -s` keeps it off the screen and out
   of the shell history:

   ```bash
   read -rsp 'Root password: ' MYSQL_PWD; echo
   export MYSQL_PWD
   docker exec -it -e MYSQL_PWD <name>-prep mysql -uroot --default-character-set=utf8 openmrs
   ```

   That opens a `mysql>` prompt on the restored `openmrs` database, where you run the queries in
   steps 5 and 6. To run a whole script file instead:

   ```bash
   docker exec -i -e MYSQL_PWD <name>-prep mysql -uroot --default-character-set=utf8 openmrs < script.sql
   ```

5. **Stop and remove the temporary server** when you're done. Give it time to shut down cleanly
   (`-t 300`: up to five minutes), so everything is written to the volume:

   ```bash
   docker stop -t 300 <name>-prep
   docker rm <name>-prep
   unset MYSQL_PWD
   ```

Only then start the instance (step 7).

## 5. Outbound communication

**A copy of an instance holds everything the source needs to reach the outside world: addresses,
credentials, schedules, and messages still waiting to be sent.** Once started, it can email or text
patients and staff, push data to national systems, other servers or labs, and post alerts, all as
if it were the source. Nothing in OpenMRS marks a database as a copy. This applies whatever the
source is: a test server's copy can still reach the test systems it talked to.

There's no single switch that turns all of this off. What there is:

### Blocking it at the network

The one broad measure is to stop the copy's containers from opening connections to anything outside
the instance, at the host's firewall. Docker's `DOCKER-USER` chain sees the containers' traffic (host
firewalls such as ufw don't). For the instance's network:

```bash
docker network inspect <name>_default -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'
sudo iptables -I DOCKER-USER -s <subnet> ! -d <subnet> \
    -m conntrack --ctstate NEW -j REJECT
```

This rejects every new connection from the instance's containers to anything outside its own
network, and still lets replies to requests coming in (the published ports, the proxy) out. It's
**untested here**, and has limits:

- It's lost on a reboot or a firewall reload, and the subnet can change when the network is
  recreated. Making it permanent belongs to the host's configuration (Puppet, for a Puppet host).
- It blocks what the copy legitimately needs from outside too: an OCL import, a licence check
  (biometrics), anything the image downloads at startup. Allow those by adding `ACCEPT` rules for
  their addresses before it.
- Services with `network_mode: host` (`advapacs-gateway`) aren't on the instance's network, and
  aren't covered.
- Anything that reaches the outside through another system the copy can reach (a mail relay on the
  host, a database link) isn't covered either.

Use it where the copy shouldn't talk to anything, and as a safety net while the checks below are
done. It doesn't replace them: a copy whose integrations are turned off in the application can be
let out later, but one held back only by a firewall rule starts sending as soon as the rule is gone.

### What to look for in the database

Before the first start ([Working on the stopped database](#working-on-the-stopped-database)). Which
of these exist depends on the distribution, its version and its modules, so treat this as where to
look, not a complete list:

- **Scheduled tasks.** What runs on its own once OpenMRS starts:

  ```sql
  SELECT name, schedulable_class, start_on_startup, started
    FROM scheduler_task_config
   WHERE start_on_startup = 1 OR started = 1;
  ```

  Stop those that send anything (`UPDATE scheduler_task_config SET start_on_startup = 0, started =
  0 WHERE ...`): exports and pushes, message senders, reminders, sync.
- **Global properties that point outward**: addresses, hosts, credentials, recipients, and the
  switches that turn sending on:

  ```sql
  SELECT property FROM global_property
   WHERE property REGEXP 'url|uri|host|endpoint|server|email|mail|smtp|sms|phone|password|user|token|key|secret|enabled|recipient'
   ORDER BY property;
  ```

  The list shows names only; check each one's value yourself. Clear or point elsewhere the ones that
  reach a real system (mail settings, SMS gateways, lab and HL7 or FHIR endpoints, DHIS2 or other
  sync targets, national registries), and turn off features that message people.
- **Other tables with endpoints or credentials**: e.g. `idgen_remote_source` (identifier sources on
  another server), and modules' own configuration tables. To find candidates:

  ```sql
  SELECT table_name, column_name FROM information_schema.columns
   WHERE table_schema = 'openmrs'
     AND column_name REGEXP 'url|uri|host|endpoint|email|phone|password|token'
   ORDER BY table_name, column_name;
  ```

- **Messages waiting to be sent**: queues of outgoing messages, notifications, HL7 or FHIR messages,
  SMS and emails that the source hadn't sent yet when it was backed up. The copy would send them
  again. Look for tables named like `%queue%`, `%outbound%`, `%message%`, `%notification%`,
  `%alert%`, `%sms%`, `%email%`, and empty the ones holding outgoing work.
- **Users' own contact details**: notification preferences and addresses stay those of the real
  people.

### What to look for elsewhere

- **The runtime properties and `openmrs.env`.** Mail and integration settings can be runtime
  properties: the source's are set aside, so they apply only if you carry them over
  ([Carrying over runtime properties](restore.md#carrying-over-runtime-properties)). Carry over only
  what the copy should use.
- **Other services in the instance**: DHIS2 has `DHIS2_TEST_COPY=true`, which turns off its email,
  SMS, sync and sending jobs at every start ([dhis2](../services/dhis2/README.md#a-copy-of-production));
  OpenHIM's channels and mediators route to the systems they're configured for; PETL writes to the
  warehouse its settings name; a biometrics license activates as a new machine.
- **The target's backups.** The `backups` service uploads to the target's own destination: decide
  whether a copy's backups are kept at all (a copy refreshed from its source may need none:
  `BACKUP_KEEP_LOCAL=1` and no `BACKUP_UPLOAD`), and never point them at the source's destination.

A distribution can do this for itself: a script it ships that turns off its own integrations on a
copy, as DHIS2's `DHIS2_TEST_COPY` does. Only the distribution knows its tables and modules.

## 6. De-identification

Optional. Whether a copy needs it depends on who will use it and where it lives; a copy that isn't
de-identified needs the source's protections. When it's needed, it covers more than the database,
and has to be complete before anyone can use the copy: do it before the first start ([Working on the
stopped database](#working-on-the-stopped-database)), and check it ([below](#checking-it)) before
letting anyone in.

### The database

**No one script de-identifies every distribution.** Which tables exist, and which hold identifying
data, depends on the distribution, the core version, the modules and how each site uses them (a
person attribute type that holds a phone number at one site may not exist at another). PIH's legacy
refresh used mirebalais-puppet's `mirebalais-modules/percona/files/deidentify-db.sql`, written for
PIH EMR. It's an example to start from, not a script to run as it is: review it against the copy's
schema. What it changes, and what it doesn't:

| It changes | It doesn't change |
|---|---|
| free-text obs (`value_text`), except values pointing at metadata | birthdates, gender, death dates |
| patient identifiers (new ones, with a valid check digit) | usernames, system ids, providers' own names and identifiers |
| every person's names, staff included (given and family; middle and second family names removed) | other person attributes than the two it names |
| every person's addresses (address1, address2, county/district, coordinates) | other address fields (city, cell, ...) |
| two person attributes, by name (mother's name, phone number) | free text outside `obs`: orders' instructions, notes, allergy comments, visit and encounter attributes |
| contact obs (name, phone, address), by concept UUID | `obs.comments`, complex obs files (`value_complex` names files in the data directory) |
| `idgen_remote_source` (addresses and credentials) | audit and history tables, HL7 and other message queues (they hold whole messages), saved reports and cohorts, modules' own tables, other databases in the dump |

To see what the copy holds, list every text column in tables with rows:

```sql
SELECT c.table_name, c.column_name, c.data_type
  FROM information_schema.columns c
  JOIN information_schema.tables t
    ON t.table_schema = c.table_schema AND t.table_name = c.table_name
 WHERE c.table_schema = 'openmrs' AND t.table_rows > 0
   AND c.data_type IN ('char', 'varchar', 'text', 'mediumtext', 'longtext', 'blob', 'mediumblob', 'longblob')
 ORDER BY c.table_name, c.column_name;
```

Decide for each whether it can hold something identifying. Then also:

- **Identifiers** must still be valid for the distribution (format, check digit) if people will
  search or register patients on the copy. Identifiers of other types (national ids) need their
  own format.
- **Users' passwords and logins** are the source's. Decide who should log in to the copy, and retire
  or reset the rest.
- **Search index**: OpenMRS's Lucene index holds names and identifiers. After changing them in SQL,
  delete the global property `search.indexVersion` (`DELETE FROM global_property WHERE property =
  'search.indexVersion'`): OpenMRS rebuilds the whole index on the next start when it's missing.
  And delete the index itself (`lucene/` in `openmrs-data`), so the old one is never served.
- **Other databases in the dump** (`OPENMRS_DB_BACKUP_EXTRA_DATABASES`) need the same review.

### The data directory

What `openmrs-data` holds besides the distribution's files (`summary`'s `[data-dir]` section lists
files per directory, without their contents):

- `complex_obs/` (or the directory the global property `obs.complex_obs_dir` names): images,
  scanned documents and attachments. De-identifying them means deleting or replacing them; deleting
  them leaves obs that point to missing files.
- `lucene/`: the search index, above.
- Files that modules write: report outputs, exports, queued messages (e.g. `activemq-data/`), logs.
- `openmrs-runtime.properties.restored`: the source's secrets rather than patient data; delete it
  once you've taken what you need.

Starting `openmrs-data` empty instead ([What to restore](#what-to-restore)) avoids all of it, at the
cost of the files being missing.

### Other services

Each restored service brings its own data: `biometrics` (fingerprint templates), `openhim` (its
transaction log, which holds whole messages), `sqlserver` (warehouse databases), `dhis2-db` and
`dhis2` (aggregate data, tracker data and stored files). Restore only the services the copy needs;
anything restored needs the same review.

### Checking it

Before letting anyone in, check with queries that answer with counts, not rows: e.g. the number
of distinct family names (`SELECT COUNT(DISTINCT family_name) FROM person_name`), the number of
`value_text` values other than the placeholder, files left in `complex_obs/`. Don't look at
identifying values to check them, and don't paste them anywhere.

## 7. First start

1. **Keep it unreachable** until the checks are done, if it should be: publish its HTTP port on the
   host's loopback only: `OPENMRS_HTTP_PORT=127.0.0.1:<port>` in `openmrs.env`. On a Puppet host,
   edit the file while the instance is held; the first apply after the hold writes the declared
   `http_port` back. Reach it with an SSH tunnel (`ssh -L <port>:127.0.0.1:<port> <host>`).
2. `pihx <name> start` and `pihx <name> wait`. OpenMRS runs the image's Liquibase changes,
   Initializer and the search index rebuild: a large copy takes a while.
3. Check the logs for connection attempts to systems it shouldn't reach (with the firewall rule,
   refused connections).
4. Check the application: logins, a patient search, a few pages; the distribution's smoke tests.
5. Open it to its users (the normal `OPENMRS_HTTP_PORT`, `pihx <name> start`), and remove the hold
   (`sudo rm /etc/puppet/build-disabled-<instance>`) on a Puppet host.
6. Delete the run directory, `keep.sql` and the `.restored` runtime properties: each holds the
   source's data or secrets.

## Turning this into a command

What a `refresh` (or `copy`) command would have to do, in the order above:

- Hold the instance lock throughout ([One command at a time](instances.md#one-command-at-a-time)),
  and work only on an instance with no running containers.
- Fetch and verify the run (sizes, or a checksum the run carries), or take a directory as
  `initialize` does.
- Keep the chosen target tables, remove only the volumes being restored, `initialize`.
- Run the distribution's own scripts on the stopped database, in a throwaway server as above: one
  that turns off outbound communication (always, for a copy), and one that de-identifies (when
  asked). The scripts come from the distribution, as DHIS2's test-copy script comes from its
  service, since only the distribution knows its tables. Clear `search.indexVersion` after
  de-identifying, and handle `openmrs-data` as chosen.
- **Fail safe**: if any of those fails, the copy must not start. Leave it stopped, or remove what
  was restored, as `initialize` does on failure.
- Record what the copy holds (which run, when, de-identified or not) where it can be seen, e.g. as
  global properties, as the legacy refresh did (`percona_backup_date`, `percona_restore_date`).
- Run on a schedule only once all of that is in place.
