# Developing this tool

## Code layout

- `bin/pihx` is a short POSIX-sh launcher. It runs the `pihx` Python package from the checkout inside
  the `pihx-runtime` image (Python with PyYAML, the Docker CLI, the Compose plugin and bash), with the checkout and
  `PIHX_HOME` mounted at their own paths so bind mounts resolve on the host, the Docker socket, and
  the caller's uid and terminal. `pihx <instance> ...` hands off to the instance's own `tools`
  directory. The host needs only Docker and a shell. The runtime image is pulled by its content tag
  (below), or built when CI hasn't published it yet.
- `pihx/` is the core, which knows nothing about any product: `instance.py` (the directory and its
  files), `envfile.py` (the env file format), `services.py` (manifests), `compose.py` (running
  Compose on an instance), `volumes.py` (the instance's external volumes, which it creates),
  `lock.py`, `script.py` (running a service's scripts) and `commands/` (`instance_cmds.py`,
  `lifecycle.py`, `initialize.py`, `replace.py`, `archive.py`, `destroy.py`, `summary.py`,
  `wait.py`, `service_cmds.py`, `backups.py`), plus `images.py` (this repo's images, by content tag).
  One exception, by decision (TASKS-597): the core knows the `backups` service, because backing up
  is part of every instance's lifecycle rather than a product's. `commands/backups.py` has its
  commands, `volumes.py` names its volume (which `destroy` keeps and `archive` leaves out), and
  `initialize.py` ignores a run's `backup.log`. No other service may be named in `pihx/`.
- `services/<svc>/` holds everything of one service: manifest, compose file, env defaults,
  restore overlays, summary and commands ([Writing a service](services.md#writing-a-service)). Its
  README is its docs.
- `bin/openmrs-docker` and `openmrs/` are the OpenMRS extension of `pihx`
  ([README](../openmrs/README.md)). The launcher does what needs the host (running Maven), and
  `openmrs/extension.py` runs through `bin/pihx` (`PIHX_EXTENSION`): its `COMMANDS` are the ones it
  adds or takes the place of, and `pihx/cli.py` dispatches every other command to `pihx`'s own, so
  `openmrs-docker` has `pihx`'s command line. `openmrs/` also holds the compose overlays for `--dev`
  and `build` (`modes/`) and the seed image's Dockerfile.
- `setup.sh` installs the tools on a Windows laptop's Ubuntu (WSL) or another Ubuntu machine, for
  people new to the terminal ([README](../README.md)). The tools never run it.
- `completion/pihx.bash` is Tab completion for `pihx` and `openmrs-docker`, which `setup.sh` loads
  from `~/.bashrc`. It works its candidates out from the filesystem and never runs `pihx` (each run
  starts a container). Its command lists copy `pihx/cli.py`'s and `openmrs/extension.py`'s, and
  `test/args/completion.bats` fails when they differ: a new command goes in both.
- `bin/openmrs-utils` and `utils/` are the standalone Bash utilities, which run on the host and also
  work against legacy servers; `utils/lib/` holds their shared helpers and `utils/lib/in-container/`
  the scripts that run inside a container. `utils/lib/mysql/` is the MySQL toolkit, which any MySQL
  service uses through thin files of its own, and which names no product or service
  ([A MySQL service](services.md#a-mysql-service-the-toolkit-in-utilslibmysql)). `bin/openmrs-sdk` wraps
  the OpenMRS SDK.
- `images/<name>/` holds images this repo builds (an image's tag is the hash of its directory,
  `utils/hash-directory.sh`), and `instance.env.defaults` the values every instance starts from.

## Image tags

An image built from this repo is `partnersinhealth/<name>:<tag>`, where the tag is the hash of its
directory (`utils/hash-directory.sh`). `hash-directory.sh <dir>` prints a short content hash of a
directory that comes out the same on every checkout: the first 12 hex digits of the sha256 of the
sorted `<sha256>  <path>` lines of every file in it. Only content and paths count, so CI and every
checkout compute the same tag, and a change to the directory is a new tag, never an overwritten one. `bin/pihx`
runs `partnersinhealth/pihx-runtime:<tag of images/pihx-runtime>`, never `latest`, so a checkout
always runs the image that matches its source. After a change to `images/pihx-runtime`, the first run
builds the new image locally (CI publishes it when the change reaches `main`).

A service's compose file names such an image by `${PIHX_IMAGE_<NAME>}` (upper case, `-` as `_`; e.g.
`PIHX_IMAGE_BACKUP_TOOLS`), which pihx sets to `partnersinhealth/<name>:<tag>` for each image in
`images/` and `services/<svc>/image/` that the instance's compose files name
([`pihx/images.py`](../pihx/images.py)), with `pull_policy: missing` (a content tag never changes, so
it's pulled only when missing). Before `start`, `update`, `pull` and `run-service`, pihx makes sure
each such image the instance runs is here: on the host, pulled, or, not published yet, built from
the checkout. It builds only when the registry says it has no such tag (or repository); any other
failed pull (offline, rate limited) is an error, so a local build never stands in for a published
image. An image whose directory has a `platforms` file isn't built on a host of another platform:
pihx says so instead.

`.github/workflows/build-images.yml` publishes them: [Helper images](ci-workflows.md#helper-images).

## Dependencies

The Python code (`pihx/`, `openmrs/`) uses the standard library and PyYAML, nothing else, and runs
only in `pihx-runtime`, which provides both (Alpine's `python3` and `py3-yaml`). There is no
`requirements.txt`, `pyproject.toml` or virtual environment, by design: the image is the environment,
so every machine, CI run and server runs the same code against the same Python. Nothing runs it with
the host's Python, and the tests don't need Python on the host.

- **Adding a package** is a team decision, since every instance's tools then depend on it. When agreed,
  install it in `images/pihx-runtime/Dockerfile` and add it to the allowed imports in
  `pihx/tests/test_imports.py`, which fails on any other import. The image gets a new tag
  ([Image tags](#image-tags)).
  - Prefer the Alpine `py3-*` package, on the `apk add` line.
  - If Alpine doesn't package it, `pip install` it in the Dockerfile, pinned to an exact version
    (`name==1.2.3`). Alpine's Python is externally managed (PEP 668), so this needs `py3-pip` on the
    `apk add` line and `pip install --no-cache-dir --break-system-packages`.
    `test/static/images.bats` fails on an unpinned package.
  - pip is used only there: never on a host, in a script, or at runtime.
- **Python version:** the code targets the image's Python (3.12 as of `docker:28-cli` on Alpine 3.22).
  Don't use newer language features without moving the image first.

## Testing this project

There are three layers, each run by `test/run`, which needs Docker, git, jq, curl and perl (not
Python: the tests that need it run it in `pihx-runtime`): it fetches
pinned versions of [bats](https://github.com/bats-core/bats-core) and GNU parallel into `test/.deps/`
on first use, and falls back to the `koalaman/shellcheck-alpine` image if `shellcheck` isn't installed.

```bash
test/run unit            # Python unit tests (pihx/tests, openmrs/tests), in pihx-runtime
test/run static          # shellcheck, Compose validation of every service, doc links (seconds)
test/run args            # argument validation and safety checks, with stubs (seconds)
test/run integration     # backup -> restore -> verify and instance round trips against real containers (minutes)
test/run all             # everything: unit first
test/run integration/dump.bats -f '7z'   # one file, filtered by test name
```

- **unit** tests the Python code, and checks every manifest and the conventions of the whole services
  tree (`pihx/tests/test_service_tree.py`). It runs in the `pihx-runtime` image, so it needs only Docker.
- **static** and **args** are bats tests of the scripts and the command line that don't need
  real containers: `static` includes `docs.bats`, which checks that every relative link in `CLAUDE.md`, the README,
  `docs/`, `openmrs/README.md` and every service's README resolves, headings included; `args` includes the
  launcher (`pihx-launcher.bats`) and the build step of `build-images.yml` run with a stub `docker`.
- **integration** drives `pihx` and `openmrs-docker` as a user would, against real Docker, and the
  utilities against real databases.

Tests run in parallel, `TEST_JOBS` at a time (default: the number of CPUs, up to 8; `TEST_JOBS=1`
runs them one at a time). Tests create everything under a unique name prefix (a throwaway `PIHX_HOME`,
random host ports, a placeholder OpenMRS image -- `initialize` only ever starts the database) and
remove it all afterwards, so they don't touch existing instances.

Every Docker container, volume and network a run creates is named `pihxtest<pid of test/run>-...`. If a run
is killed, `test/run` removes its own resources on the way out (Ctrl-C, `kill`, a closed terminal), and the
next run removes those of any earlier run whose process no longer exists (also the old `odt<pid>-` ones).
To clean up by hand without running the tests (it also removes the resources of runs still in progress):

```
for r in 'ps -aq:rm -f' 'volume ls -q:volume rm -f' 'network ls -q:network rm'; do docker ${r%%:*} -f name='^pihxtest[0-9]+-' | xargs -r docker ${r#*:}; done
```

`.github/workflows/test.yml` runs `unit`, `static`, `args` and `integration` on pushes to `main` and on pull
requests that touch `bin/`, `utils/`, `pihx/`, `services/`, `openmrs/`, `images/`,
`instance.env.defaults`, `test/`, `docs/` or the README.
