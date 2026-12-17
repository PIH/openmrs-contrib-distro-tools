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
Keep the files encrypted wherever they travel. On the target host, the restore containers read each
entry as their own user (`dhis2-db`'s Postgres, for one), not as its owner, so make it readable by
others (`chmod o+r` on the file); the directory holding it can stay private
([The directory](restore.md#the-directory)). On a Puppet host, put the directory where the
instance's user can reach it and give it to that user (`chown -R <instance>:`), since pihx runs as
that user.

## 2. Match the target to the source

What has to agree before restoring:

- **The OpenMRS image: the same version as the source, or newer.** On its first start OpenMRS runs
  the image's Liquibase changes on the restored database, so a newer image upgrades the copy (a
  rehearsal of that upgrade, too). An older one can't run on it.
- **The database image**, for a physical backup (`percona`, `datadir`): the source's MySQL version
  (`OPENMRS_DB_IMAGE_TAG`; `initialize` refuses a Percona backup from another, and doesn't check a
  data directory). A dump restores into any version that can import it. An `openmrs-db.mysqlsh.tar.gpg` run restores only into MySQL 5.7 or
  newer, and the target needs the same `OPENMRS_DB_BACKUP_FORMAT` to keep backing up the same way. The source's
  `OPENMRS_DB_OPT_*` overrides (`grep -E '^OPENMRS_DB_(IMAGE_|OPT_)' openmrs-db.env` on the source: no
  secrets) carry over what that instance set itself, such as character sets or `innodb_buffer_pool_size`.
  The defaults come from distro-tools' options files, the same on both sides when both run the same
  distro-tools.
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
([Creating an instance](instances.md#creating-an-instance)), published as [below](#keeping-it-to-the-host),
then go to step 4. Don't start it.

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
   first ([Archive and destroy](instances.md#archive-and-destroy)); `destroy` keeps
   `<name>_backups` unless given `--include-backups`. `destroy` refuses on a Puppet host.
5. **Keep it to the host** ([below](#keeping-it-to-the-host)), before anything starts it again.

### Keeping it to the host

From the restore until the checks in step 7 are done, the copy holds the source's data, accounts
and passwords, and its integrations aren't yet turned off. Every `openmrs-db sql` run in steps 4 to
6 starts its database, published on `OPENMRS_DB_PORT` like the running instance, and the first start
publishes the rest. Unless the copy may be reached from the network as it is, publish every port on
the host's loopback only, now: each published port takes an address.

```bash
# openmrs-db.env
OPENMRS_DB_PORT='127.0.0.1:<port>'
# openmrs.env
OPENMRS_HTTP_PORT='127.0.0.1:<port>'
```

The same for any other service's published ports (OpenHIM's, SQL Server's, DHIS2's), except
that some of those also build URLs from the port: set the URL itself as well, or it reads
`localhost:127.0.0.1:<port>`. They are `OPENHIM_CONSOLE_URL` and `OPENHIM_CONSOLE_API_PORT`
(from `OPENHIM_CONSOLE_HOST_PORT` and `OPENHIM_ADMIN_API_HOST_PORT`) and `DHIS2_BASE_URL` (from
`DHIS2_HTTP_PORT`). For a new instance, set them at `create`. On a Puppet host, edit the files
while the instance is held; the first apply after the hold writes the declared ports back. Reach
the copy with an SSH tunnel (`ssh -L <port>:127.0.0.1:<port> <host>`). A reverse proxy on the
same host that forwards to one of these ports still reaches it: check the host has none for them.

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
  checksums and anything modules keep there. Starting it empty means OpenMRS builds it on the
  first start: Initializer loads all configuration, and complex obs and attachments are missing
  (the rows that point to them stay, and viewing one fails). The search index is rebuilt only if
  you clear `search.indexVersion` (below). Keeping the target's gives a data directory belonging
  to another database, with nothing gained: its configuration comes from the image, and its
  runtime properties are written from `openmrs.env`. If you keep it anyway, delete its search
  index and Initializer's checksums before the first start, with the instance stopped:

  ```bash
  docker run --rm -v <name>_openmrs-data:/data alpine:3.21 rm -rf /data/lucene
  openmrs-utils clear-configuration-checksums --volume=<name>_openmrs-data
  ```

  **Whenever the copy has no search index of the source's** (`openmrs-data` started empty or kept
  from the target, or a backup that left `lucene` out, as `OPENMRS_DATA_BACKUP_EXCLUDES` can), clear
  `search.indexVersion` too ([Working on the stopped database](#working-on-the-stopped-database)).
  OpenMRS rebuilds the index at startup only when that global property doesn't match its own
  index version, and the restored one does: without it, patient search finds nothing.

  ```bash
  pihx <name> openmrs-db sql -e "DELETE FROM global_property WHERE property = 'search.indexVersion'"
  ```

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
unset MYSQL_PWD
```

(On a MariaDB 11+ image, which has only the `mariadb-*` tools, use `mariadb-dump` in place of
`mysqldump`.)

To load it, delete the copy's rows in those tables, then load the file:

```bash
pihx <name> openmrs-db sql -e 'DELETE FROM <table>'
pihx <name> openmrs-db sql < keep.sql
```

The tables must have the same columns in both, and what their rows refer to (users, people,
locations, ...) must be in the copy too: the dump turns off foreign key checks while it loads, so a
row pointing at something the copy lacks loads without an error, and fails later. Deleting the
copy's rows can fail the other way, when other tables refer to them. `keep.sql` holds whatever
those tables hold: treat it like the backup.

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
  other MySQL accounts stay, with the source's passwords, and are listed. Remove the ones the target
  doesn't need, in the first `openmrs-db sql` run, with the ports already kept to the host ([Keeping
  it to the host](#keeping-it-to-the-host)): e.g. `pihx <name> openmrs-db sql -e "DROP USER 'petl'@'%'"`.
- A restored `openmrs-runtime.properties` is set aside as `openmrs-runtime.properties.restored`, so
  the target's own settings apply. Nothing else in it carries over unless you set it. It holds the
  source's secrets: delete it once you've taken what you need.
- `openmrs-data`'s files are given to the image's user.
- Nothing inside the database changes: users, global properties, scheduled tasks, queues and
  integration settings are the source's. Steps 5 and 6 are about those.

`summary`, taken before the first start, compares with the source's ([Checking a
restore](restore.md#checking-a-restore)).

### Working on the stopped database

Steps 5 and 6 change the restored database: turning off scheduled tasks, clearing endpoints,
de-identifying. That has to happen before OpenMRS first starts, because once it's running it sends
and serves whatever the database holds. `pihx <name> start` starts everything, OpenMRS included, so
use `openmrs-db sql` instead ([openmrs-db](../services/openmrs-db/README.md#running-sql-on-the-stopped-database)):

```bash
pihx <name> openmrs-db sql                                     # a mysql> prompt
pihx <name> openmrs-db sql -e 'SELECT name FROM scheduler_task_config WHERE started = 1'
pihx <name> openmrs-db sql < turn-off-integrations.sql         # a script
```

Each run starts the database alone, runs the SQL as root on the `openmrs` database, and stops the
database again, leaving the instance stopped. A script stops at its first error, with a non-zero
status. The queries in steps 5 and 6 can be run any of these ways, but statements given with `-e`
show in the host's `ps` and your shell history: anything holding a person's details or a secret
goes in a script file. The client's error for a statement that fails can quote it, so even from
a file, a failing statement can show what it holds.

While it runs, the database is published on its usual port (`OPENMRS_DB_PORT`), as when the
instance runs: publish it on the host only first ([Keeping it to the host](#keeping-it-to-the-host)).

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
firewalls such as ufw don't).

The instance's network, `<name>_default`, exists only while something of the instance runs (`pihx
stop` and `openmrs-db sql` remove it), and Docker gives it a new subnet each time it's created.
So fix its subnet first, in an override file. Choose one that nothing else on the host uses
(`docker network inspect $(docker network ls -q) -f '{{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'`
lists those in use), that isn't part of the host's own networks, and that is outside the
ranges Docker hands out to new networks (`default-address-pools` in `/etc/docker/daemon.json`;
by default 172.17.0.0/16 to 172.31.0.0/16, and 192.168.0.0/16): while the instance is stopped,
Docker could give part of a range inside them to another network, and the next start would fail,
or the rule below match that network too. A top-level `networks:` in any of the instance's
`<svc>.override.yaml` files applies to the whole instance:

```yaml
# e.g. in openmrs.override.yaml
networks:
  default:
    ipam:
      config:
        - subnet: 10.255.207.0/24
```

Then, before the first start:

```bash
sudo iptables -I DOCKER-USER -s 10.255.207.0/24 ! -d 10.255.207.0/24 \
    -m conntrack --ctstate NEW -j REJECT
```

This rejects every new connection from the instance's containers to anything outside its own
network, and still lets replies to requests coming in (the published ports, the proxy) out. It's
**untested here**, and has limits:

- It's lost on a reboot or a firewall reload. Making it permanent belongs to the host's
  configuration (Puppet, for a Puppet host).
- It blocks what the copy legitimately needs from outside too: an OCL import, a licence check
  (biometrics), anything the image downloads at startup. Allow those by adding `ACCEPT` rules for
  their addresses before it.
- Services with `network_mode: host` (`advapacs-gateway`) aren't on the instance's network, and
  aren't covered.
- Anything that reaches the outside through another system the copy can reach (a mail relay on the
  host, a database link) isn't covered either.
- It covers IPv4 only (add the same rule with `ip6tables` if the instance's network has IPv6), and
  needs iptables: a host whose Docker uses its nftables firewall has no `DOCKER-USER` chain.
- It blocks the `backups` service's uploads too.

Use it where the copy shouldn't talk to anything, and as a safety net while the checks below are
done. It doesn't replace them: a copy whose integrations are turned off in the application can be
let out later, but one held back only by a firewall rule starts sending as soon as the rule is gone.

### What to look for in the database

Before the first start ([Working on the stopped database](#working-on-the-stopped-database)). Which
of these exist depends on the distribution, its version and its modules, so treat this as where to
look, not a complete list. The other databases in the dump (`OPENMRS_DB_BACKUP_EXTRA_DATABASES`)
need the same look:

- **Scheduled tasks.** What runs on its own once OpenMRS starts. On openmrs-core 2.0 to 2.8, the
  tasks set to start:

  ```sql
  SELECT task_config_id, name, schedulable_class, start_on_startup, started
    FROM scheduler_task_config
   WHERE start_on_startup = 1 OR started = 1;
  ```

  On 2.9 and later, every task, whatever those columns say (below): the same query without the
  `WHERE`.

  Stop those that send anything: exports and pushes, message senders, reminders, sync. How depends
  on the core version's scheduler.

  **openmrs-core 2.0 to 2.8** (a timer scheduler, which reads only these rows): core leaves a task
  turned off (`UPDATE scheduler_task_config SET start_on_startup = 0, started = 0 WHERE ...`)
  alone, though a module can still start one itself (below). Deleting the tasks that send, as for
  2.9, rules that out.

  **openmrs-core 2.9 and later, 3.x included: turning a task off this way doesn't stop it.** These
  schedule tasks with JobRunr, which keeps its own jobs in the database, so the copy has the
  source's. At startup core runs each `start_on_startup` task once, and schedules *every* task that
  has no JobRunr job yet, whatever `started` says: on its repeat interval, at its start time, or,
  with neither, at once (`JobRunrSchedulerService.onStartup` and `scheduleTask`). And a job holds a
  copy of its task, properties included, from when it was scheduled: a job the source scheduled
  runs as it was there, whatever its task's rows now say, and core doesn't reschedule a task that
  already has one, whatever that job's state. So delete the tasks that send, with their
  properties, and then all of JobRunr's jobs; at startup core schedules again, from the rows, the
  tasks that are left:

  ```sql
  DELETE FROM scheduler_task_config_property WHERE task_config_id IN (<their ids>);
  DELETE FROM scheduler_task_config WHERE task_config_id IN (<their ids>);
  DELETE FROM jobrunr_recurring_jobs;
  DELETE FROM jobrunr_jobs;
  ```

  (`jobrunr_` is JobRunr's default table prefix: `SHOW TABLES LIKE '%jobrunr%'` shows the names.)

  On any version, a module that creates its task at startup creates it again, a module can start
  an existing task itself whatever its columns say, and modules can also schedule work of their own
  outside these tables (their own timers): check the tasks, and the logs, after the first start.
- **Global properties that point outward**: addresses, hosts, credentials, recipients, and the
  switches that turn sending on. There are a few hundred, so reading the whole list
  (`SELECT property FROM global_property ORDER BY property`) is the thorough way; this narrows it:

  ```sql
  SELECT property FROM global_property
   WHERE property REGEXP 'url|uri|host|ip|port|address|endpoint|server|remote|api|webhook|email|mail|smtp|sender|sms|phone|password|user|token|key|secret|enabled|recipient|fhir|hl7|dhis|sync|push|export'
   ORDER BY property;
  ```

  The list shows names only; check each one's value yourself. Clear or point elsewhere the ones that
  reach a real system (mail settings, SMS gateways, lab and HL7 or FHIR endpoints, DHIS2 or other
  sync targets, national registries), and turn off features that message people. Set a value
  (`UPDATE global_property SET property_value = '' WHERE property = ...`) rather than deleting the
  row: a module puts back a missing global property with its default at startup. And Initializer
  sets again those the distribution's configuration holds (its `globalproperties` domain) whenever
  that configuration has changed or its checksums are gone (an empty data directory,
  `clear-configuration-checksums`, a newer image): check the configuration for endpoints too, and run
  the query again after the first start.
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
  again. Look for tables named like `%queue%`, `%outbound%`, `%outbox%`, `%message%`,
  `%notification%`, `%alert%`, `%sms%`, `%email%`, and empty the ones holding outgoing work. Core
  2.9 and later has one of its own: `outbox_event`, events not yet delivered (`status` `PENDING`,
  or `PROCESSING`, which it retries), each with its payload.
- **Reports sent on a schedule**: the reporting module's scheduled report requests
  (`reporting_report_request` rows with a `schedule`) and report processors that email or post the
  results (`reporting_report_processor`, whose `configuration` holds the recipients or address).
- **Replication**, after a physical restore: a source that was itself a replica brings its replica
  settings, and the copy's server connects to its primary as soon as it starts, `openmrs-db sql`
  runs included. If the source was one, set `OPENMRS_DB_OPT_skip_slave_start=` in `openmrs-db.env`
  (`skip_replica_start` on MySQL 8.0.26 and later) before the first run, then remove the settings
  (`RESET SLAVE ALL`, or `RESET REPLICA ALL` on MySQL 8.0.22 and later) and the option.
- **Users' own contact details**: notification preferences and addresses stay those of the real
  people.

### What to look for elsewhere

- **The runtime properties and `openmrs.env`.** Mail and integration settings can be runtime
  properties: the source's are set aside, so they apply only if you carry them over
  ([Carrying over runtime properties](restore.md#carrying-over-runtime-properties)). Carry over only
  what the copy should use. A search index kept in an Elasticsearch server (Hibernate Search's
  Elasticsearch backend, set there) is the source's: point the copy at another.
- **The data directory**, when it's restored: the event module's message store (`activemq-data/`)
  holds messages not yet delivered, which go to the modules that subscribed to them at startup (and
  from some, on to another system); delete it, with the instance stopped, if they shouldn't
  (`docker run --rm -v <name>_openmrs-data:/data alpine:3.21 rm -rf /data/activemq-data`). A
  logging configuration there (`log4j2.xml` and the like) can send logs to another system.
- **Other services in the instance**: DHIS2 has `DHIS2_TEST_COPY=true`, which turns off its email,
  SMS, sync and sending jobs at each `pihx <name> start` or `update`, before DHIS2 starts; not after
  a host reboot or a Docker restart, which bring DHIS2 back without it
  ([dhis2](../services/dhis2/README.md#a-copy-of-production)), and not its webhooks, event hooks
  and routes (DHIS2 2.38 and later), which need checking by hand;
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
| patient identifiers (new ones, made from each identifier's row id, with a check digit; it pads them to 6 characters, so from about 24 million identifier rows they'd be cut short and could repeat) | usernames, system ids, providers' own names and identifiers |
| every person's names, staff included (given and family; middle and second family names removed) | other person attributes than the two it names |
| every person's addresses: address1, county/district, coordinates, and address2 where address1 is set (an address2 with no address1 is kept) | other address fields (city, cell, ...) |
| two person attributes, by name (mother's name, phone number) | free text outside `obs`: orders' instructions, notes, allergy comments, visit and encounter attributes |
| contact obs (name, phone, address), by concept UUID | `obs.comments`, complex obs files (`value_complex` names files in the data directory) |
| `idgen_remote_source` (addresses and credentials) | audit and history tables, HL7 and other message queues (they hold whole messages), saved reports and cohorts, modules' own tables, other databases in the dump |

To see what the copy holds, list every column that can hold text, in every table:

```sql
SELECT table_name, column_name, data_type
  FROM information_schema.columns
 WHERE table_schema = 'openmrs'
   AND data_type IN ('char', 'varchar', 'tinytext', 'text', 'mediumtext', 'longtext',
                     'tinyblob', 'blob', 'mediumblob', 'longblob', 'json', 'enum', 'set')
 ORDER BY table_name, column_name;
```

(`information_schema.tables.table_rows` would narrow it to tables with rows, but for InnoDB it's an
estimate that can say 0 for a table that has some: `SELECT COUNT(*)` a table to be sure.) Decide
for each column whether it can hold something identifying. Then also:

- **Identifiers** must still be valid for the distribution (format, check digit) if people will
  search or register patients on the copy. Identifiers of other types (national ids) need their
  own format.
- **Users' passwords and logins** are the source's. Decide who should log in to the copy, and retire
  or reset the rest.
- **Search index**: OpenMRS's Lucene index holds names and identifiers. After changing them in SQL,
  delete the global property `search.indexVersion` (`DELETE FROM global_property WHERE property =
  'search.indexVersion'`): OpenMRS rebuilds the whole index on the next start when it's missing.
  And delete the index itself, so the old one is never served, with the instance stopped:
  `docker run --rm -v <name>_openmrs-data:/data alpine:3.21 rm -rf /data/lucene`.
- **Other databases in the dump** (`OPENMRS_DB_BACKUP_EXTRA_DATABASES`) need the same review.

### The data directory

What `openmrs-data` holds besides the distribution's files (`summary`'s `[data-dir]` section lists
files per directory, without their contents):

- `complex_obs/` (or the directory the global property `obs.complex_obs_dir` names): images,
  scanned documents and attachments. De-identifying them means deleting or replacing them; deleting
  them leaves obs that point to missing files.
- `lucene/`: the search index, above.
- Files that modules write: report outputs, exports, queued messages (e.g. `activemq-data/`), logs.
- `openmrs-runtime.properties.restored` (or `.restored.2`, `.restored.3`, ... when the source was
  itself restored): the source's secrets rather than patient data; delete them once you've taken
  what you need.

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

1. **Still kept to the host** ([Keeping it to the host](#keeping-it-to-the-host)), if it should be, until
   the checks below are done.
2. `pihx <name> start` and `pihx <name> wait`. OpenMRS runs the image's Liquibase changes,
   Initializer and the search index rebuild: a large copy takes a while.
3. Check the logs for connection attempts to systems it shouldn't reach (with the firewall rule,
   refused connections).
4. Check the application: logins, a patient search, a few pages; the distribution's smoke tests.
5. Open it to its users (the normal `OPENMRS_HTTP_PORT`, `pihx <name> start`), and remove the hold
   (`sudo rm /etc/puppet/build-disabled-<instance>`) on a Puppet host.
6. Delete the run directory, `keep.sql`, the `.restored*` runtime properties, `initialize`'s
   `initialize-<service>.log` and, if `openmrs-db sql` left one, `openmrs-db-sql.log` in the
   instance directory: each holds the source's data or secrets.

## Turning this into a command

What a `refresh` (or `copy`) command would have to do, in the order above:

- Hold the instance lock throughout ([One command at a time](instances.md#one-command-at-a-time)),
  and work only on an instance with no running containers.
- Fetch and verify the run (sizes, or a checksum the run carries), or take a directory as
  `initialize` does.
- Keep the chosen target tables, remove only the volumes being restored, `initialize`.
- Run the distribution's own scripts on the stopped database (`openmrs-db sql`): one
  that turns off outbound communication (always, for a copy), and one that de-identifies (when
  asked). The scripts come from the distribution, as DHIS2's test-copy script comes from its
  service, since only the distribution knows its tables. Clear `search.indexVersion` after
  de-identifying, and handle `openmrs-data` as chosen.
- **Fail safe**: if any of those fails, the copy must not start. Leave it stopped, or remove what
  was restored, as `initialize` does on failure.
- Record what the copy holds (which run, when, de-identified or not) where it can be seen, e.g. as
  global properties, as the legacy refresh did (`percona_backup_date`, `percona_restore_date`).
- Run on a schedule only once all of that is in place.
