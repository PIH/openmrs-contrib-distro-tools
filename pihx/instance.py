"""Instances: a directory under PIHX_HOME holding instance.env, one <svc>.env per service (its
presence makes the service part of the instance), optional <svc>.override.yaml, .lock, and tools,
the tools directory the instance runs."""

import dataclasses
import datetime
import os
import re
import tempfile
from pathlib import Path

from pihx import compose, envfile, services as services_module

INSTANCE_ENV = "instance.env"
INSTANCE_DEFAULTS = "instance.env.defaults"
# Written before initialize --replace removes volumes, removed when the restore finishes.
INCOMPLETE_MARKER = ".initialize-incomplete"
# Global commands come first on the command line, so no instance can take their names.
RESERVED_NAMES = frozenset({"list", "help", "version"})
INSTANCE_NAME = re.compile(r"[a-z0-9][a-z0-9_-]*")


def instance_name_error(name):
    """Why <name> can't be an instance name, or None if it can."""
    if name in RESERVED_NAMES:
        return f"'{name}' is a pihx command, so it can't name an instance"
    if not INSTANCE_NAME.fullmatch(name):
        return (f"invalid instance name '{name}': it must be lowercase letters, digits, '-' and "
                "'_', starting with a letter or digit")
    return None


class InstanceError(Exception):
    """An instance is missing or its files are invalid; the message names the file. A usage error
    (e.g. no such instance) exits 2."""

    def __init__(self, message, status=1):
        super().__init__(message)
        self.status = status


@dataclasses.dataclass
class Instance:
    name: str
    dir: Path
    tools: Path
    services: list

    def env_files(self):
        """The env files whose values the instance sees, later ones winning: the tools directory's
        instance.env.defaults, every service's defaults, then every <svc>.env, then instance.env
        (if present)."""
        files = []
        if (self.tools / INSTANCE_DEFAULTS).is_file():
            files.append(self.tools / INSTANCE_DEFAULTS)
        files += [s.dir / "env.defaults" for s in self.services]
        files += [self.dir / f"{s.name}.env" for s in self.services]
        if (self.dir / INSTANCE_ENV).is_file():
            files.append(self.dir / INSTANCE_ENV)
        return files

    def config(self):
        """The instance's merged values, as Compose's interpolation sees them: env files read in
        order with `$` references expanded, in the environment pihx runs Compose with."""
        try:
            return envfile.merge(self.env_files(), compose.environment(self))
        except ValueError as e:
            raise InstanceError(str(e)) from None


def open(home, name, tools=None):
    """The instance <name> under <home>. <tools> is the tools directory it runs: by default PIHX_TOOLS,
    since the launcher has already handed off to the instance's own tools directory (resolved on the
    host, not here)."""
    error = instance_name_error(name)
    if error:
        raise InstanceError(error)
    instance_dir = Path(home).absolute() / name
    if not instance_dir.is_dir():
        raise InstanceError(f"no instance '{name}': {instance_dir} doesn't exist", status=2)
    if tools is None:
        tools = os.environ.get("PIHX_TOOLS")
        if not tools:
            raise InstanceError("PIHX_TOOLS isn't set (run pihx through bin/pihx)")
    # Not resolved: the host may resolve it differently.
    tools = Path(tools).absolute()
    found = []
    for env_file in sorted(instance_dir.glob("*.env")):
        # A dotfile (e.g. `.env`) is no service's: Python's glob matches it, unlike a shell's.
        if env_file.name == INSTANCE_ENV or env_file.name.startswith("."):
            continue
        svc = env_file.name[:-len(".env")]
        if not (tools / "services" / svc).is_dir():
            raise InstanceError(f"{env_file}: there's no service '{svc}' in {tools / 'services'}")
        try:
            found.append(services_module.load(tools, svc))
        except services_module.ServiceError as e:
            raise InstanceError(f"{env_file}: {e}") from None
    _refuse_start_values(instance_dir, found)
    return Instance(name=name, dir=instance_dir, tools=tools, services=found)


def _refuse_start_values(instance_dir, services):
    """A variable a service's start-env script sets (e.g. OPENMRS_DB_FOUND_EMPTY) is decided at
    each start: in an env file it would stand in whenever the script gives none, or for a plain
    `docker compose up`. A file that can't be parsed is left for config() to report."""
    owners = {name: (svc, entry.script) for svc in services for entry in svc.manifest.start_env
              for name in entry.sets}
    if not owners:
        return
    for env_file in sorted(instance_dir.glob("*.env")):
        if env_file.name.startswith("."):
            continue
        try:
            names = envfile.parse(env_file.read_text())
        except (OSError, ValueError):
            continue
        for name in sorted(set(names) & set(owners)):
            svc, script = owners[name]
            raise InstanceError(f"{env_file}: {name} can't be set in a file: {svc.name}'s "
                                f"{script} decides it at each start. Remove it from the file.")


def home():
    """PIHX_HOME, the directory holding the instances (default ~/pihx)."""
    return Path(os.environ.get("PIHX_HOME") or Path.home() / "pihx").absolute()


@dataclasses.dataclass
class IncompleteMarker:
    """The marker's contents: <archives>, the directories holding what was removed, oldest first
    (empty if nothing was archived); <archive>, the first of them or "none" (the one holding what
    the first run removed); <volumes>, the sorted names of the volumes removed and not yet
    restored, or None for a marker an older pihx wrote, which doesn't say; <source>, the
    initialize option that names the source (e.g. `--from /home/x/run`, shell-quoted), or None if
    it doesn't say."""
    path: Path
    archives: list
    volumes: list
    source: str

    @property
    def archive(self):
        return self.archives[0] if self.archives else "none"


def read_incomplete_marker(inst):
    """<inst>'s IncompleteMarker, or None if there is none."""
    path = inst.dir / INCOMPLETE_MARKER
    try:
        lines = path.read_text().splitlines()
    except FileNotFoundError:
        return None
    fields = {}
    archives = []
    for line in lines:
        key, sep, value = line.partition("=")
        if key == "archive" and sep:
            if value and value != "none":
                archives.append(value)
        elif sep:
            fields[key] = value
    volumes = None
    if "volumes" in fields:
        volumes = sorted(v for v in fields["volumes"].split(",") if v)
    return IncompleteMarker(path=path, archives=archives, volumes=volumes,
                            source=fields.get("source") or None)


def write_incomplete_marker(inst, archive, volumes=(), source=None):
    """Records that <volumes> were removed and not yet restored: while the file exists, start,
    update and run-service refuse, because they would create the missing volumes empty and start on
    them, and initialize refuses a source that doesn't restore them all. <archive> is the directory
    holding what was removed, or None if nothing was archived; <source>, the option naming the
    source (`--from <dir>` or `--from-image <image>`), for the command that finishes the job.
    Rewriting it (a re-run after a partial removal) keeps the volumes the earlier one records, which
    are still missing, and its archives, oldest first: the first holds what the first run removed,
    and a later one what that run did. The file is written whole under another name and renamed, so
    a failure leaves the earlier marker, never a half-written one."""
    old = read_incomplete_marker(inst)
    volumes = set(volumes)
    archives = []
    if old is not None:
        volumes |= set(old.volumes or [])
        archives = list(old.archives)
    if archive is not None:
        archives.append(str(archive))
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    text = "".join(f"archive={a}\n" for a in archives) if archives else "archive=none\n"
    text += f"time={now}\nvolumes={','.join(sorted(volumes))}\n"
    if source:
        text += f"source={source}\n"
    path = inst.dir / INCOMPLETE_MARKER
    # mkstemp makes the file 0600, as the marker should be.
    fd, temp = tempfile.mkstemp(prefix=f"{INCOMPLETE_MARKER}.tmp-", dir=inst.dir)
    try:
        with os.fdopen(fd, "w") as out:
            out.write(text)
        os.replace(temp, path)
    except BaseException:
        Path(temp).unlink(missing_ok=True)
        raise


def clear_incomplete_marker(inst):
    """Removes the marker; nothing to do if it isn't there."""
    (inst.dir / INCOMPLETE_MARKER).unlink(missing_ok=True)


def finish_command(inst):
    """The command that finishes what the marker records: --replace again, from the source it
    names (`--from <dir>` if it doesn't say)."""
    marker = read_incomplete_marker(inst)
    source = (marker.source if marker is not None else None) or "--from <dir>"
    return f"pihx {inst.name} initialize {source} --replace"


def archive_dirs(archives):
    """<archives> as the messages name them: each with a trailing /, comma-separated."""
    return ", ".join(f"{a}/" for a in archives)


def refuse_if_incomplete(inst, command):
    """Raises InstanceError if the marker exists, naming <command> as what is refused. Call it
    inside the lock, before any Compose or docker call."""
    marker = read_incomplete_marker(inst)
    if marker is None:
        return
    if not marker.archives:
        where = "they weren't archived: use your own backup"
    else:
        where = (f"the volumes it replaced are in {archive_dirs(marker.archives)}, whose "
                 "RESTORE.txt says how to put them back")
    raise InstanceError(
        f"{inst.name}'s last initialize didn't finish: some of its volumes were removed and not "
        f"restored, so {command} would start it on missing or empty data. Finish it with "
        f"'{finish_command(inst)}' ({where}). Remove {marker.path} to override.")
