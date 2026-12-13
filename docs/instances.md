# Running an instance

An instance is a directory under `PIHX_HOME` (default `~/pihx`) with an env file for each of its
services ([An instance's files](env.md)), run as one Docker Compose project named after the
instance. `pihx` is the general tool. `openmrs-docker` is a `pihx` extension that can be used in
place of `pihx`: it does everything `pihx` does, with the same command line, plus OpenMRS development
commands (OpenMRS's default services, building a distribution from source; [The openmrs-docker
extension](../openmrs/README.md)). Run either with no arguments for every command and option. (`~/openmrs` is the OpenMRS SDK's directory, which is why instances
aren't kept there.)

An instance runs as the user who owns its directory, so the files pihx makes in it are that user's:
`pihx <name> ...` from anyone else (root, say) is refused, naming the user to run it as.

## Creating an instance

Each distribution has its own published image and, if it uses one, its own PIH config profiles; its
README lists them. `OPENMRS_IMAGE_NAME` is required for an instance with the `openmrs` service.
`OPENMRS_PIH_CONFIG` is optional, since not every distro uses one, but a distro that needs it fails at
startup without it. The instance name is also its Compose project name, so it must be lowercase
letters, digits, `-` and `_`, starting with a letter or digit, and not `list`, `help` or `version`.
`create` takes the values you set in your shell ([An instance's files](env.md#where-values-come-from)):

```bash
OPENMRS_IMAGE_NAME=partnersinhealth/lesotho-emr \
OPENMRS_PIH_CONFIG=lesotho,lesotho-kol-ci \
OPENMRS_HTTP_PORT=9090 \
openmrs-docker <name> create

# the same with pihx, which needs the services named:
OPENMRS_IMAGE_NAME=partnersinhealth/lesotho-emr \
pihx <name> create --services=openmrs-db,openmrs
```

A settings file you `export` from and `source` first works too ([An instance's
files](env.md#where-values-come-from)). `--services=<comma-separated>` chooses the services
(`openmrs-docker`'s default is `openmrs-db,openmrs`), and others are added later with
`add-service` ([Services](services.md)). Before the first start, [`initialize`](restore.md) can fill the
instance's volumes from a seed image or a backup, which is much faster than OpenMRS building them up
itself.

If volumes named `<name>_...` already exist (left by an earlier instance of that name, or one you
are converting in place), `create` warns and lists them: the new instance uses them, and `destroy`
would remove them.

## Volumes

An instance's data is in Docker volumes named `<name>_<volume>` (e.g. `lesotho_db-data`), declared
in the services' compose files as external: Compose never creates or removes them. `pihx` creates
the missing ones, labelled `pihx.instance=<name>`, before anything starts containers (`start`,
`update`, `run-service`, `initialize`, a service command's own start), and only `destroy` and
`initialize --replace` remove them, after archiving them (unless `--no-archive`). So a `docker compose ... down -v` typed by hand leaves the data where
it is, and a bare `docker compose ... up` on an instance whose volumes don't exist fails
(`external volume "<name>_<volume>" not found`) instead of starting on new, empty ones. Volumes
Compose made before (an existing instance, or one converted in place) have the same names and keep
working unchanged. `remove-service` keeps a service's volumes. An instance with the `backups` service
also has `<name>_backups`, which holds its backup runs ([Backups](backups.md)).

## Archive and destroy

```bash
pihx <name> stop
pihx <name> archive [--to=<dir>]
```

`archive` takes a full, cold copy of a stopped instance (it refuses while any of its containers is
running, and holds the instance lock throughout): one `<volume>.tar.gz` per volume (the whole
volume, owners and permissions kept), including volumes of services removed since and older
Compose-made ones (labelled `com.docker.compose.project=<name>`); copies of the instance's env and
override files (mode 0600, the directory 0700); and `RESTORE.txt`, the exact commands that recreate
the instance from them (`mkdir` the instance directory, copy the files back, link `tools`,
`docker volume create` and untar each volume, `pihx <name> start`). It goes to
`$PIHX_HOME/<name>.archive-<UTC time>/`, or to `--to`, a new or empty directory. It checks there's
room for the volumes first, reads every archive back, and if anything fails removes what it wrote,
so a directory it leaves is complete. It leaves out the backups volume, `<name>_backups`: its runs are
copies of the other volumes, and `copy-backup` takes one out ([Backups](backups.md)).

`destroy` is for development and test instances. It lists the instance directory and every volume
it would delete, with their sizes, and asks you to type the instance's name; then it stops the
instance, archives it as above to `$PIHX_HOME/<name>.destroyed-<UTC time>/`, prints where and how
big, and asks you to type `delete`. Only then does it remove exactly the volumes it listed, and the
instance directory (keeping a real `tools` directory, and the instance directory with it). Any
other answer, or no input, stops it: before the archive with nothing changed, after it with the
instance stopped and its archive and volumes kept. There's no `--force`. It needs `PIHX_HOME` to be
writable, so it refuses on a Puppet host, whose `PIHX_HOME` isn't; and it refuses a directory without
`instance.env`.

`destroy` keeps the backups volume, `<name>_backups`, and doesn't archive it, so the runs in it can
restore the instance once it's created again ([Restoring](backups.md#restoring)); it says so.
`destroy --include-backups` archives and removes it like the other volumes.

`destroy --no-archive` is for throwaway instances, such as the one pihemr's `scripts/ocl-load-test.sh`
leaves after each run, whose archive you would only delete by hand. It skips the archive and the
space check, and nothing else: it still lists what it will delete, asks for the instance's name, stops
the instance, and asks for `delete`, and its prompts say that no archive is made and nothing is kept.
It still refuses where `PIHX_HOME` isn't writable, and keeps the backups volume unless
`--include-backups` (which then deletes it, unarchived). It isn't a `--force`: `destroy` always asks.

`initialize --replace` is the other command that removes data volumes, and the one for a production
instance, where `destroy` refuses. `initialize` refuses volumes that already exist, unless given
`--replace`. `--replace` replaces only the volumes of the services in its source, never the backups
volume. It lists them, asks for the instance's name, archives them (unless `--no-archive`), and asks
for `replace` before removing them. Until the restore succeeds, a marker keeps the instance from
starting. On failure it removes only what it made ([Restore](services.md#restore)).

## Starting, stopping and logs

```bash
pihx <name> start
pihx <name> wait      # until OpenMRS has started (its /health/started endpoint)
```

When `wait` finishes, go to `http://localhost:8080/openmrs` (or the instance's `OPENMRS_HTTP_PORT`).

```bash
pihx <name> logs [service]   # follow the logs, of every service by default
pihx <name> status           # the containers, and the command holding the lock, if any
pihx <name> stop             # removes the containers; the data stays in the volumes
pihx <name> compose <args>   # inspect with docker compose: `config`, `ps`, `exec openmrs-db sh`, ...
pihx <name> archive          # a full copy of the stopped instance ([Archive and destroy](#archive-and-destroy))
pihx <name> destroy          # archives it, then removes its containers, volumes and directory; asks twice
pihx <name> destroy --no-archive  # the same without the archive, for a throwaway instance
pihx list                    # the instances, with their services and the tools directory each runs
pihx <name> config           # the merged values, secrets masked
```

`restart` restarts the containers in place, so it doesn't pick up changes to the env files; `start`
does. `restart <service>...` restarts only those services' containers (by their compose names, e.g.
`modality-simulator`), e.g. for a service that reads a mounted config file only at startup.

Each container's log is Docker's, kept and rotated as the host's Docker is set up to (Docker's own
default, `json-file`, doesn't rotate; servers set the `local` driver, which does). It lasts as long as
the container: `stop`, and a `start` or `update` that recreates a container (a new image, a changed
setting), start it over. Keeping logs longer means shipping them off the host.

## Updating

```bash
pihx <name> update    # pulls the latest images, and recreates the containers that changed
```

`update` pulls, brings the instance up (removing the containers of services whose env file is gone),
checks that each service's setup containers succeeded, and then removes the images the recreated
containers were made from, so repeated deploys don't pile them up: one a pull of the same tag
replaced (left untagged), or one a registry has (it can be pulled again), e.g. the previous version
after a tag change. pihx asks the registry by pulling the image by its digest, which fetches only
its manifest; no answer within a minute, or no access, counts as not having it. Never a local build
still tagged, which no registry has, nor an image
another container is made from (another instance on the same version): Docker refuses those, and
they're left quietly. `start` removes them too.

An instance runs the service files of its own `tools` directory ([An instance's
files](env.md#the-tools-directory)), so there is nothing to sync: updating the tool updates its
instances, once the containers are recreated.

## Building a distro from source (developers)

`openmrs-docker`: set `OPENMRS_DISTRO_DIR` (at `create`, or later in `openmrs.env`) to the distro's
Maven project (an absolute path), then:

- `start --build` or `update --build` builds the distro (`mvn clean package`, on the host) and its
  image first; `build` does only that.
- `start --dev` or `update --dev` runs the image with what you last built mounted over its distro,
  and with Java debugging on `OPENMRS_DEBUG_PORT`.

## Compose on the instance

`pihx <name> compose <subcommand> [args...]` inspects the instance with `docker compose`, using what
pihx's own commands use: the instance's project name, project directory, env files and compose files.
The subcommand (first, before any option) is one of `config`, `ps`, `images`, `top`, `port`, `logs`,
`events`, `ls`, `version` and `exec`; its arguments go to Compose untouched, and its exit status is
the command's. The others (`up`, `down`, `run`, ...) are refused with the managed command to use,
and so is `config -o`/`--output`, which could overwrite one of the instance's files: redirect the
output instead.

**`compose config` prints every secret unmasked** (passwords in the services' environment), unlike
`pihx <name> config`: don't paste its output anywhere, and delete any copy you redirect it to.

```bash
pihx <name> compose config            # the resolved model: what runs for each service
pihx <name> compose config openmrs    # one service's
pihx <name> compose ps
pihx <name> compose exec openmrs-db sh
```

It doesn't take the instance lock, so use the managed commands to change the instance. Values a service's start script decides (e.g.
`create-tables`) aren't computed, since that could start containers: those variables are passed
empty, as when the script fails, so `config` shows the fail-closed default.

## One command at a time

Every command that changes an instance (`initialize`, `start`, `stop`, `restart`, `update`, `pull`,
`add-service`, `remove-service`, `use-tools`, `archive`, `destroy`, `backup`, `upload-backups`, `summary`
(which may start a server on a stopped instance's volume), a job's
`run-service` and a service's commands unless they say `# pihx: no-lock`) holds a lock on it until it exits, and refuses to run while another
command holds it, naming that command:

```
error: <name> is busy: initialize (pid 12345, started 2026-09-30 11:39:19) -- run this again once that finishes.
```

So on a puppet-managed host, the `update` puppet runs on every apply fails, and changes nothing, while an `initialize`, `reset-accounts` or PETL run is in progress. With
`PIHX_LOCK_WAIT=<seconds>` set, a command waits up to that long for the lock instead, and then fails
naming the holder (puppet's deploys wait an hour). A job (PETL) holds the lock for its whole run, so a
deploy can't restart MySQL under a PETL run. Such a run is against the running instance: it runs the
setup services first (account and login setup), and starts, stops or recreates none of the
instance's containers, so `openmrs-db` (and `sqlserver`, if it has one) must be running. It doesn't
need OpenMRS: PETL also runs against restored databases with no OpenMRS. For other services (the
smoke tests) it refuses while the instance is busy but doesn't hold the lock. `status`, `logs`, `compose` and
`wait` never wait for it (nor `list-backups` and `copy-backup`, which only read). The backups service's
scheduled jobs run in its container, which can't see the lock: `stop`, `initialize` and `destroy`
stop that container with the rest ([Backups](backups.md#commands)). The lock is released however its holder exits, so there's nothing to
clean up after a crash. It uses `flock`.

## Changing the database passwords

Editing `OPENMRS_DB_PASSWORD` or `OPENMRS_DB_ROOT_PASSWORD` changes nothing in an existing database by
itself: see [`reset-accounts`](../services/openmrs-db/README.md#changing-the-passwords).

## Updating this tool, and pinning it

The tool is a git clone, so `git pull` in it updates it, and `git checkout <commit/branch/tag>` pins
it. Each instance runs its own `tools` directory, so to keep some instances on a stable
version while you work on the tool in another checkout (e.g. a `git worktree` on `main`), point them
at it with `pihx <name> use-tools <dir>`. The first run with a new version of
`images/pihx-runtime` pulls that image (or builds it, when CI hasn't published it yet).

## Troubleshooting on Windows

**"Permission denied" connecting to Docker:** close the Ubuntu terminal and reopen it from the Start
Menu. The docker group the setup script added you to only applies to new sessions.

**OpenMRS runs very slowly or runs out of memory:** WSL2 limits its memory by default. Create or edit
`C:\Users\<YourName>\.wslconfig` with the following, then restart WSL (`wsl --shutdown` in
PowerShell):

```
[wsl2]
memory=8GB
```
