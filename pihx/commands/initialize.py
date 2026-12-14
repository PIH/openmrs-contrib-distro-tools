"""initialize: fills a new instance's volumes from a directory (or an image's /seed directory) before its
first start, each service from its own entry, through the restore overlays its manifest declares.

The directory holds at most one entry per service, named as that service's manifest accepts
(`restore: [{names, overlay, after?}]`); a service with no entry starts empty. Every chosen
overlay (and its `after`) is added to the instance's compose files for one `up` of the containers
they name: a container with a healthcheck must turn healthy (e.g. a database importing a dump),
the others must exit 0. Then everything is brought down and the restore-only volumes go.

Paths are the host's: the launcher mounts the directory at its own path, and the daemon resolves what
the overlays mount."""

import dataclasses
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

from pihx import compose as compose_module, envfile, instance as instance_module, lock, script
from pihx import images as images_module
from pihx import volumes as volumes_module
from pihx import services as services_module
from pihx.commands import CliError
from pihx.commands import archive as archive_module
from pihx.commands import replace as replace_module
from pihx.commands.instance_cmds import tools_dir

USAGE = ("usage: pihx <instance> initialize --from <dir> | --from-image <image> [--pull] "
         "[--replace [--archive-to=<dir> | --no-archive]]")
# What an archive is mounted as, archive.<ext>, so the extractor knows it (utils/lib/in-container/
# extract.sh); tgz is extracted as tar.gz. A .tar.gpg (openmrs-db.mysqlsh.tar.gpg) is decrypted by the
# overlay that takes it.
ARCHIVE_EXTENSIONS = ("7z", "zip", "tar.gz", "tgz", "tar", "tar.gpg")
# The directory a seed image holds.
SEED_DIR = "/seed"
VARIABLE = re.compile(r"(?<!\$)\$\{([A-Za-z_][A-Za-z0-9_]*)")
DEFAULT_TIMEOUT = 3600
# How a restore's own script marks a line of a service's log for initialize to print: the rest of
# the log is kept, not printed (print_restore_message).
RESTORE_MESSAGE = "pihx-restore: "


def note(message):
    print(message, file=sys.stderr)


def print_restore_message(svc, line):
    """Prints <line> of <svc>'s log as `<svc>: <rest>` if it is a RESTORE_MESSAGE line; any other
    line is the tool's or the database's, and only kept in the log."""
    if line.startswith(RESTORE_MESSAGE):
        message = line[len(RESTORE_MESSAGE):].rstrip("\n")
        print(f"{svc}: {message}", file=sys.stderr, flush=True)


@dataclasses.dataclass
class Choice:
    """A directory entry, and the service and restore entry that take it."""
    service: object
    restore: object
    entry: str
    path: Path

    def overlays(self):
        return [self.service.dir / o for o in filter(None, (self.restore.overlay,
                                                             self.restore.after))]


def archive_name_for(name):
    """archive.<ext> for an archive's name, or None if it isn't one."""
    for ext in ARCHIVE_EXTENSIONS:
        if name.endswith(f".{ext}"):
            return f"archive.{'tar.gz' if ext == 'tgz' else ext}"
    return None


def _variable_prefix(service_name):
    return service_name.upper().replace("-", "_")


# The log each backup run holds (services/backups/scripts/backup.sh), ignored as an entry.
RUN_LOG = "backup.log"


class EntryError(CliError):
    """The directory's entries don't fit the instance's services."""


def choose(inst, folder, entries, label=None):
    """The Choice for each of <entries> ((name, "dir" | "file" | None if unknown), in <dir>).
    An entry no service of the instance accepts, or a second entry for one service, is an
    EntryError, naming the directory as <label> if given."""
    where = label or str(folder)
    accepted = {}
    for svc in inst.services:
        for restore in svc.manifest.restore:
            for name in restore.names:
                accepted[name.rstrip("/")] = (svc, restore, name.endswith("/"))
    others = {}
    for name, svc in services_module.all(inst.tools).items():
        if name not in {s.name for s in inst.services}:
            for restore in svc.manifest.restore:
                for n in restore.names:
                    others[n.rstrip("/")] = name
    chosen = {}
    for name, kind in sorted(entries):
        # A backup run's own log: a run directory (copied out or downloaded) restores as it is.
        if name == RUN_LOG and kind != "dir":
            continue
        if name not in accepted:
            if name in others:
                raise EntryError(f"{where}/{name} is for {others[name]}, which isn't part of "
                                 f"{inst.name} (add it with 'pihx {inst.name} add-service "
                                 f"{others[name]}', or leave the entry out)")
            raise EntryError(f"{where}/{name} matches no service of {inst.name}: each entry is "
                             "named as a service's manifest accepts (its `restore` names), and "
                             "nothing else may be in the directory")
        svc, restore, is_dir = accepted[name]
        if kind == "file" and is_dir:
            raise EntryError(f"{where}/{name} must be a directory for {svc.name}")
        if kind == "dir" and not is_dir:
            raise EntryError(f"{where}/{name} must be a file for {svc.name}")
        if svc.name in chosen:
            raise EntryError(f"{where} has two entries for {svc.name}: "
                             f"{chosen[svc.name].entry} and {name}; keep one")
        chosen[svc.name] = Choice(svc, restore, name, folder / name)
    return list(chosen.values())


def restore_variables(choices):
    """For each restored service <SVC> (its name in capitals, '-' as '_'): <SVC>_RESTORE_PATH, the
    entry's host path; <SVC>_RESTORE_NAME, its name; and for an archive <SVC>_RESTORE_ARCHIVE, the
    archive.<ext> name to mount it as."""
    values = {}
    for choice in choices:
        prefix = _variable_prefix(choice.service.name)
        values[f"{prefix}_RESTORE_PATH"] = str(choice.path)
        values[f"{prefix}_RESTORE_NAME"] = choice.entry
        archive = archive_name_for(choice.entry)
        if archive:
            values[f"{prefix}_RESTORE_ARCHIVE"] = archive
    return values


def referenced_variables(path):
    """The names an overlay interpolates (${NAME...}) or passes through from the environment
    (an `environment:` entry with no value)."""
    names = set(VARIABLE.findall(Path(path).read_text()))
    data = services_module.read_overlay(path)
    for spec in (data.get("services") or {}).values():
        env = (spec or {}).get("environment") or []
        if isinstance(env, list):
            names |= {e for e in env if isinstance(e, str) and "=" not in e}
        else:
            names |= {k for k, v in env.items() if v is None}
    return names


def from_folder(arg):
    """The directory --from names, as the host has it: the launcher resolves it (PIHX_FROM) and mounts
    it at that path. Otherwise <arg> against the caller's directory, if it's under a path the
    launcher mounts anyway."""
    resolved = os.environ.get("PIHX_FROM")
    if resolved:
        folder = Path(resolved)
    else:
        cwd = os.environ.get("PIHX_CWD") or os.getcwd()
        folder = Path(os.path.realpath(os.path.join(cwd, arg)))
        mounted = [instance_module.home(), tools_dir()]
        if not any(folder == m or m in folder.parents for m in mounted):
            # The launcher mounts an existing directory outside them, and says so in PIHX_FROM.
            raise CliError(f"--from {arg}: {folder} isn't a directory pihx can see (bin/pihx "
                           "mounts one outside its own paths)")
    if not folder.is_dir():
        raise CliError(f"--from {arg}: {folder} isn't a directory")
    return folder


def _entries(folder):
    found = []
    for entry in sorted(os.listdir(folder)):
        path = folder / entry
        # A link the host resolves (to a path not mounted here) can't be checked here.
        kind = "dir" if path.is_dir() else "file" if path.exists() else None
        found.append((entry, kind))
    return found


@dataclasses.dataclass
class InitArgs:
    """What initialize's command line asks for. pull is True with --pull (only --from-image takes
    it). replace is --replace, which fills the volumes of an instance that already has them; with it,
    archive_to is the directory the launcher resolved for --archive-to (None: the default place) and
    no_archive is --no-archive."""
    option: str
    value: str
    pull: bool = False
    replace: bool = False
    archive_to: str = None
    no_archive: bool = False


def _parse_args(name, args):
    """The InitArgs for initialize's arguments. --archive-to's directory is the host's, which the
    launcher resolves, mounts and passes as PIHX_TO (as for archive --to)."""
    sources = []
    pull = False
    replace = False
    no_archive = False
    archive_to = None
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--pull":
            pull = True
            i += 1
            continue
        if arg == "--replace":
            replace = True
            i += 1
            continue
        if arg == "--no-archive":
            no_archive = True
            i += 1
            continue
        if arg == "--archive-to":
            if i + 1 >= len(args):
                raise CliError(f"--archive-to needs a value ({USAGE})", status=2)
            archive_to = args[i + 1]
            i += 2
            continue
        if arg.startswith("--archive-to="):
            archive_to = arg.split("=", 1)[1]
            i += 1
            continue
        for option in ("--from", "--from-image"):
            if arg == option:
                if i + 1 >= len(args):
                    raise CliError(f"{option} needs a value ({USAGE})", status=2)
                sources.append((option, args[i + 1]))
                i += 1
                break
            if arg.startswith(f"{option}="):
                sources.append((option, arg.split("=", 1)[1]))
                break
        else:
            raise CliError(f"unknown option '{arg}' for initialize ({USAGE})", status=2)
        i += 1
    if len(sources) != 1 or not sources[0][1]:
        raise CliError(USAGE.replace("<instance>", name), status=2)
    if "\n" in sources[0][1]:
        # The marker keeps the source on one line.
        raise CliError(f"{sources[0][0]}: the value can't contain a newline", status=2)
    if pull and sources[0][0] != "--from-image":
        raise CliError(f"--pull is for --from-image ({USAGE})", status=2)
    if (archive_to is not None or no_archive) and not replace:
        raise CliError(f"--archive-to and --no-archive are for --replace ({USAGE})", status=2)
    if archive_to is not None and no_archive:
        raise CliError(f"--archive-to and --no-archive can't be used together ({USAGE})", status=2)
    if archive_to is not None:
        if not archive_to:
            raise CliError(f"--archive-to needs a value ({USAGE})", status=2)
        archive_to = os.environ.get("PIHX_TO")
        if not archive_to:
            raise CliError("--archive-to: run pihx through bin/pihx, which mounts the directory")
    return InitArgs(*sources[0], pull=pull, replace=replace, archive_to=archive_to,
                    no_archive=no_archive)


# --- docker ---------------------------------------------------------------------------------------

def _docker(env, *args, **kwargs):
    kwargs.setdefault("capture_output", True)
    kwargs.setdefault("text", True)
    return compose_module.docker(["docker", *args], env=env, **kwargs)


def list_volumes(env, *filters):
    """The names of the volumes `docker volume ls` lists with <filters>. A failed listing is an
    error, never an empty list: what is removed is decided from it."""
    result = _docker(env, "volume", "ls", "-q", *(a for f in filters for a in ("--filter", f)))
    if result.returncode != 0:
        raise CliError(f"couldn't list Docker's volumes: {(result.stderr or '').strip()}")
    return set(result.stdout.split())


def tool_images(inst):
    """The images utils/lib/images.sh names (ALPINE_IMAGE, P7ZIP_IMAGE, PERCONA_IMAGE_84, ...: *_IMAGE,
    or *_IMAGE_<digits> for a version of a tool), which the overlays run their tools in."""
    text = (inst.tools / "utils" / "lib" / "images.sh").read_text()
    return dict(re.findall(r"^([A-Z][A-Z0-9_]*_IMAGE(?:_[0-9]+)?)=(\S+)", text, re.MULTILINE))


def _bind(path, target):
    """docker run's --mount for <path> on the host, read-only. Unlike -v, it fails when the path
    doesn't exist (e.g. a dangling link), instead of mounting a new empty directory."""
    return ["--mount", f'type=bind,"source={path}",target={target},readonly']


def check_entries(env, images, choices):
    """Each entry exists on the host, as the daemon sees it: a link here may point to a path that
    isn't mounted in pihx's container, and a missing one would otherwise restore nothing."""
    for choice in choices:
        result = _docker(env, "run", "--rm", *_bind(choice.path, "/entry"),
                         images["ALPINE_IMAGE"], "true")
        if result.returncode != 0:
            raise CliError(f"{choice.path} doesn't exist on the host (a dangling link?), so "
                           f"there's nothing to restore {choice.service.name} from: "
                           f"{result.stderr.strip()}")


# --- disk space -----------------------------------------------------------------------------------

_SIZE_SCRIPT = r'''
case "$1" in
    dir) du -sk /s | cut -f1 ;;
    gz) c=$(stat -c %s /s); u=$(tail -c 4 /s | od -An -tu4 | tr -d " ")
        [ "$u" -ge "$c" ] || u=$c; echo $(( (u + 1023) / 1024 )) ;;
    *) echo $(( ($(stat -c %s /s) + 1023) / 1024 )) ;;
esac
'''


def _size_kb(env, images, choice):
    """What restoring <choice> writes, in KiB, measured in containers (the host path may be a link,
    or unreadable to the caller), as (staged, restored): an archive is extracted to a staging volume
    first (its contents), then imported or copied (its contents again); a directory or a file
    (uncompressed) is restored as it is, with nothing staged. None if it can't be told."""
    path, archive = str(choice.path), archive_name_for(choice.entry)
    if archive in ("archive.7z", "archive.zip"):
        result = _docker(env, "run", "--rm", "-e", "ARCHIVE_PASSWORD",
                         *_bind(path, f"/a/{archive}"), images["P7ZIP_IMAGE"], "sh", "-c",
                         f'printf "%s\\n" "${{ARCHIVE_PASSWORD:-}}" | 7z l -slt /a/{archive}')
        if result.returncode != 0:
            return None
        total = sum(int(v) for v in re.findall(r"^Size = (\d+)$", result.stdout, re.MULTILINE))
        kb = (total + 1023) // 1024
        return kb, kb
    mode = ("dir" if _is_dir_entry(choice) else
            "gz" if choice.entry.endswith((".gz", ".tgz")) else "file")
    result = _docker(env, "run", "--rm", *_bind(path, "/s"), images["ALPINE_IMAGE"],
                     "sh", "-c", _SIZE_SCRIPT, "sh", mode)
    kb = result.stdout.strip()
    if result.returncode != 0 or not kb.isdigit():
        return None
    return (int(kb), int(kb)) if archive else (0, int(kb))


def _is_dir_entry(choice):
    return any(n.rstrip("/") == choice.entry and n.endswith("/") for n in choice.restore.names)


_human = volumes_module.human


def check_space(env, images, choices, minimum_kb=None, freed_kb=0, archive_kb=0):
    """Refuses, before any volume exists, if Docker's volumes clearly haven't room (as
    utils/lib/disk-space.sh: needs plus 10%; SKIP_DISK_SPACE_CHECK=true skips it,
    DISK_SPACE_FREE_KB replaces the free space, for tests).

    With --replace, <minimum_kb> is {service: the measured size of its replaced volumes}: each
    service needs at least that, since the old data is a better guide than the entry's estimate (a
    gzip's size wraps at 4 GiB; an imported database outgrows its dump), and an entry that can't
    be estimated no longer skips the check for the others. The removal frees <freed_kb>; the
    archive, <archive_kb> (0 without one), is always taken to share Docker's disk, since two
    filesystems can't be told apart reliably (btrfs subvolumes, ZFS datasets of one pool). That
    may refuse when the archive is on another disk; it never passes when it shouldn't."""
    what = "restoring the instance's volumes"
    sizes = []
    for choice in choices:
        estimate = _size_kb(env, images, choice)
        minimum = None if minimum_kb is None else minimum_kb.get(choice.service.name)
        if estimate is None:
            if minimum_kb is not None:
                if minimum is None:
                    instead = "not counted"
                else:
                    instead = "counting the size of its replaced volumes instead"
                note(f"warning: couldn't estimate the disk space {choice.service.name}'s entry "
                     f"needs; {instead}.")
                estimate = (0, minimum or 0)
            sizes.append(None if estimate is None else sum(estimate))
            continue
        staged, restored = estimate
        # The replaced volumes' size stands in for what is restored, never for what is staged:
        # an archive's staging copy is on disk while the import writes, so it's added on top.
        if minimum is not None:
            restored = max(restored, minimum)
        sizes.append(staged + restored)
    if any(s is None for s in sizes):
        note(f"warning: couldn't estimate the disk space {what} needs; not checked.")
        return
    needed = sum(sizes)
    if needed == 0:
        return
    if os.environ.get("SKIP_DISK_SPACE_CHECK") == "true":
        note(f"Disk space: {what} needs about {_human(needed)}; not checked "
             "(SKIP_DISK_SPACE_CHECK=true).")
        return
    free = os.environ.get("DISK_SPACE_FREE_KB")
    if not free:
        result = _docker(env, "run", "--rm", "-v", "/v", images["ALPINE_IMAGE"], "df", "-Pk", "/v")
        lines = result.stdout.splitlines()
        free = lines[1].split()[3] if result.returncode == 0 and len(lines) > 1 else ""
    if not free.isdigit():
        note("warning: couldn't measure the free space on Docker's volumes; not checked.")
        return
    free = int(free)
    if minimum_kb is None:
        if free < needed + needed // 10:
            raise CliError(f"not enough disk space on Docker's volumes: {what} needs about "
                           f"{_human(needed)} (plus 10%), and {_human(free)} is free. Free up "
                           "space, or set SKIP_DISK_SPACE_CHECK=true to go ahead anyway.")
        note(f"Disk space: {what} needs about {_human(needed)}; {_human(free)} free on Docker's "
             "volumes.")
        return
    available = free + freed_kb - archive_kb
    counted = (f"{_human(free)} free now, plus {_human(freed_kb)} the replaced volumes free"
               + (f", less {_human(archive_kb)} for their archive, assumed to be on Docker's "
                  "disk" if archive_kb else ""))
    if available < needed + needed // 10:
        raise CliError(f"not enough disk space on Docker's volumes: {what} needs about "
                       f"{_human(needed)} (plus 10%), and {_human(max(available, 0))} will be "
                       f"free ({counted}). Free up space, or set SKIP_DISK_SPACE_CHECK=true to "
                       "go ahead anyway. Nothing was changed.")
    note(f"Disk space: {what} needs about {_human(needed)}; {_human(available)} will be free on "
         f"Docker's volumes ({counted}).")


# --- the restore ----------------------------------------------------------------------------------

class Restore:
    """One initialize run on <inst> from <choices>."""

    def __init__(self, inst, choices):
        self.inst = inst
        self.choices = choices
        self.overlays = [o for c in choices for o in c.overlays()]
        self.base = compose_module.Compose(inst)
        self.config = inst.config()
        self.images = tool_images(inst)
        self.extra = {**self.images, **restore_variables(choices)}
        # What the overlays take from the caller, for this run only: values the instance doesn't
        # set (e.g. ARCHIVE_PASSWORD), passed by name, never written anywhere.
        for overlay in self.overlays:
            for name in referenced_variables(overlay):
                if name not in self.config and name not in self.extra and os.environ.get(name):
                    self.extra[name] = os.environ[name]
        self.data = {o: services_module.read_overlay(o) for o in self.overlays}
        self.compose = self._compose()
        # With --replace, what plan_restore finds: the ReplaceSet; the replaced volumes' sizes
        # ({volume: KiB}) and each service's least need from them; the env files as the checks
        # saw them; and the image each replaced volume was last used with.
        self.rset = None
        self.replaced_kb = {}
        self.minimum_kb = {}
        self.env_snapshot = None
        self.replaced_images = {}
        # The containers whose log save_log has kept, by id.
        self.kept_logs = set()

    def check_disk_space(self, archive_kb=0):
        """check_space for this run. With --replace, each service needs at least what its replaced
        volumes hold, their removal frees that, and an archive of <archive_kb> not yet written is
        taken from what is free."""
        if self.rset is None:
            check_space(self.env(), self.images, self.choices)
            return
        check_space(self.env(), self.images, self.choices, minimum_kb=self.minimum_kb,
                    freed_kb=sum(self.replaced_kb.values()), archive_kb=archive_kb)

    def _compose(self):
        return compose_module.Compose(self.inst, extra_files=self.overlays, extra_env=self.extra)

    def env(self):
        return self.compose.environment()

    def _exists(self, volume):
        return _docker(self.env(), "volume", "inspect", volume).returncode == 0

    def project_volumes(self):
        return list_volumes(self.env(), f"label=com.docker.compose.project={self.inst.name}")

    def model(self):
        """The instance's resolved compose model (all profiles), without the overlays: they may
        need values only a restore/prepare hook gives, which runs later."""
        return json.loads(self.base.run("--profile", "*", "config", "--format", "json",
                                        stdout=subprocess.PIPE, text=True).stdout or "{}")

    @staticmethod
    def own_mounts(config, svc):
        """The named-volume mounts (as the model <config> gives them, overrides included) of the
        containers <svc>'s own compose.yaml defines."""
        own = services_module.parse_yaml(svc.compose_file.read_text()).get("services") or {}
        mounts = []
        for container in own:
            for volume in (config.get("services", {}).get(container) or {}).get("volumes", []):
                if volume.get("type") == "volume" and volume.get("source"):
                    mounts.append(volume)
        return mounts

    def volumes_to_be_new(self):
        """The volumes of every service of the instance that declares a restore: those its own
        containers mount and those its overlays mount or declare. Of the external volumes, only
        the instance's own (<instance>_<volume>, as its services declare them): another (e.g. a
        backups volume an override shares) isn't the instance's, so it's left out."""
        config = self.model()
        top = config.get("volumes") or {}

        def name_of(volume):
            spec = top.get(volume) or {}
            if spec.get("external"):
                own = f"{self.inst.name}_{volume}"
                return own if spec.get("name") == own else None
            return spec.get("name") or f"{self.inst.name}_{volume}"

        names = set()
        for svc in self.inst.services:
            if not svc.manifest.restore:
                continue
            for volume in self.own_mounts(config, svc):
                names.add(name_of(volume["source"]))
            for overlay in svc.restore_overlays():
                declared, mounted = services_module.overlay_volumes(
                    services_module.read_overlay(overlay))
                names |= {name_of(v) for v in declared | mounted}
        return sorted(n for n in names if n)

    def refuse_existing_volumes(self):
        # From one checked listing: a volume a failed `inspect` can't show is never taken as absent.
        existing = list_volumes(self.env())
        for volume in self.volumes_to_be_new():
            if volume in existing:
                raise CliError(f"{volume} already exists -- initialize fills a new instance's "
                               "volumes. To replace the volumes of the services in the source, "
                               "archiving them first, run it again with --replace (see "
                               "'pihx help').")

    # --- hooks: services/<svc>/restore/prepare and finish, run in pihx's container ---------------

    def _run_hook(self, svc, hook):
        path = svc.dir / "restore" / hook
        if not path.is_file():
            return None
        result = script.run(self.inst, path, extra_env=self.extra, service=svc,
                            stdout=subprocess.PIPE,
                            text=True, label=f"{svc.name}: restore/{hook}")
        if result.returncode != 0:
            raise CliError(f"{svc.name}: restore/{hook} failed (exit {result.returncode})")
        return result.stdout

    def prepare(self):
        """Each restored service's restore/prepare, before anything is created: its KEY=value lines
        are values for this run only (e.g. openmrs' OPENMRS_DATA_OWNER)."""
        if any((c.service.dir / "restore" / "prepare").is_file() for c in self.choices):
            # A hook may run an image of this repo that an overlay names (mysqlsh-restore-check.sh
            # reads a .tar.gpg in backup-tools): here, or built, before it runs, and its reference
            # (PIHX_IMAGE_<NAME>) among the hook's values.
            try:
                images_module.ensure_named(self.compose, self.overlays)
            except images_module.ImageError as e:
                raise CliError(f"{e}. Nothing was changed.") from None
            self.extra.update(images_module.references(self.inst.tools, self.overlays))
        for choice in self.choices:
            out = self._run_hook(choice.service, "prepare")
            for line in (out or "").splitlines():
                if not line.strip():
                    continue
                match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)=(.*)", line, re.DOTALL)
                if not match:
                    # Never the line: it may hold a secret.
                    raise CliError(f"{choice.service.name}: restore/prepare printed a malformed "
                                   "line (not KEY=value)")
                self.extra[match.group(1)] = match.group(2)
        self.compose = self._compose()

    def finish(self):
        """Each restored service's restore/finish, once its volumes are filled."""
        for choice in self.choices:
            out = self._run_hook(choice.service, "finish")
            if out:
                sys.stderr.write(out)

    # --- the run ----------------------------------------------------------------------------------

    def containers(self):
        """The containers the overlays name, which `up` starts (with their dependencies)."""
        names = []
        for data in self.data.values():
            names += [n for n in (data.get("services") or {}) if n not in names]
        return names

    def sort_containers(self, services):
        """The containers of <services>, as (one_shot, healthy) lists of (service, id): those
        without a healthcheck run once, those with one are waited for to turn healthy."""
        one_shot, healthy = [], []
        for svc in services:
            ids = self.compose.run("ps", "-a", "-q", svc, stdout=subprocess.PIPE,
                                   text=True).stdout.split()
            for cid in ids:
                check = _docker(self.env(), "inspect", "-f",
                                "{{with .Config.Healthcheck}}{{index .Test 0}}{{end}}", cid)
                (healthy if check.stdout.strip() not in ("", "NONE") else one_shot).append(
                    (svc, cid))
        return one_shot, healthy

    def end_run_once(self, svc, cid):
        """Prints run-once container <cid>'s restore messages, waits for it to exit, and keeps its
        log; fails, naming the log, if it exited non-zero."""
        self.follow(svc, cid)
        code = _docker(self.env(), "wait", cid).stdout.strip()
        path = self.save_log(svc, cid)
        if code != "0":
            raise CliError(f"{svc} failed (exit {code or 'unknown'}); its log is in {path}")
        print(f"{svc}'s log of the restore is in {path}", file=sys.stderr)

    def run(self):
        services = self.containers()
        try:
            self.run_containers(services)
        except Exception:
            # The cleanup that follows removes the containers: first keep the logs of those not
            # kept yet, e.g. the database's when the load that ran against it failed (a server
            # that died under the load is the likely cause, and only its log says so).
            self.keep_other_logs(services)
            raise
        self.compose.run("down")

    def run_containers(self, services):
        """Starts <services>, follows the run-once ones to their end and waits for the others to
        turn healthy, keeping each one's log; fails on the first that doesn't."""
        try:
            self.compose.run("up", "-d", *services)
        except compose_module.ComposeError:
            # `up` waits for the run-once containers others depend on (an extract before a load),
            # and fails with one: those that have exited are reported as below, so a failed one
            # names its log, rather than the tail of every log being printed. Never one that
            # hasn't exited: `docker wait` would wait for one never started.
            for svc, cid in self.sort_containers(services)[0]:
                if self.state(cid) == "exited":
                    self.end_run_once(svc, cid)
            raise
        one_shot, healthy = self.sort_containers(services)
        for svc, cid in one_shot:
            self.end_run_once(svc, cid)
        timeout = os.environ.get("PIHX_INITIALIZE_TIMEOUT") or str(DEFAULT_TIMEOUT)
        for svc, cid in healthy:
            # Its output passed on line by line as it comes (a restore can wait an hour), less its
            # hint to read `docker logs`, which is stale: on failure the container is removed next.
            with subprocess.Popen(
                    [str(self.inst.tools / "utils" / "wait-for-healthy.sh"), f"--container={cid}",
                     f"--timeout={timeout}"], env=self.env(), stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT, text=True) as wait:
                for line in wait.stdout:
                    sys.stderr.write(re.sub(r" -- check 'docker logs [^']*'\.", ".", line))
                    sys.stderr.flush()
            if wait.returncode != 0:
                raise CliError(f"{svc} didn't become healthy; its log is in "
                               f"{self.save_log(svc, cid)}")
            self.report(svc, self.save_log(svc, cid))

    def state(self, cid):
        """Container <cid>'s state: created, running, exited, ..."""
        return _docker(self.env(), "inspect", "-f", "{{.State.Status}}", cid).stdout.strip()

    def keep_other_logs(self, services):
        """After a failure: keeps the log of each container of <services> that started and whose
        log isn't kept yet, and says where it is. Never fails: the run's own error is the one to
        report."""
        try:
            one_shot, healthy = self.sort_containers(services)
            for svc, cid in one_shot + healthy:
                if cid in self.kept_logs or self.state(cid) in ("", "created"):
                    continue
                print(f"{svc}'s log of the restore is in {self.save_log(svc, cid)}",
                      file=sys.stderr)
        except (CliError, compose_module.ComposeError, OSError) as e:
            note(f"warning: couldn't keep every restore container's log: {e}")

    def follow(self, svc, cid):
        """While run-once container <cid> runs: prints its RESTORE_MESSAGE lines as they come (a
        load can take hours), as report does. The rest of its log is kept, not printed (save_log):
        a tool's output can quote rows. `docker logs -f` ends when the container stops."""
        argv = ["docker", "logs", "-f", cid]
        compose_module.echo(argv)
        with subprocess.Popen(argv, env=self.env(), stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="replace") as logs:
            for line in logs.stdout:
                print_restore_message(svc, line)

    def report(self, svc, path):
        """After <svc> became healthy: prints what the restore's own scripts said in its log (their
        lines that start with RESTORE_MESSAGE, e.g. hand-routines-to-account.sh's), and where the
        whole log is kept. Only those lines: the rest is the database's, whose messages can quote
        rows."""
        for line in path.read_text().splitlines():
            print_restore_message(svc, line)
        print(f"{svc}'s log of the restore is in {path}", file=sys.stderr)

    def save_log(self, svc, cid):
        """Writes container <cid>'s whole log to initialize-<svc>.log in the instance directory,
        readable by its owner only, and returns its path. Kept rather than printed: a database's
        errors can quote rows. The cleanup that follows removes the container. Bytes that aren't
        UTF-8 (a latin1 row in an error) are replaced, as follow does: a log that couldn't be
        decoded would otherwise hide the error it was kept to explain."""
        path = self.inst.dir / f"initialize-{svc}.log"
        logs = _docker(self.env(), "logs", cid, capture_output=False, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, errors="replace")
        path.touch(mode=0o600)
        path.chmod(0o600)
        path.write_text(logs.stdout or "")
        self.kept_logs.add(cid)
        return path

    def remove_volumes(self, names):
        """Removes those of <names> that exist; returns those still there."""
        present = [n for n in names if self._exists(n)]
        if present:
            _docker(self.env(), "volume", "rm", *present)
        return [n for n in present if self._exists(n)]

    def restore_volumes(self):
        declared = set()
        for data in self.data.values():
            declared |= services_module.overlay_volumes(data)[0]
        return [f"{self.inst.name}_{v}" for v in sorted(declared)]


def _leftovers(volumes):
    text = ", ".join(volumes)
    if any(v.endswith("_db-init") for v in volumes):
        text += " (db-init holds a full copy of the restored dump)"
    return text


def refuse_unrestored(restore):
    """With the marker of an initialize --replace that removed volumes and didn't restore them,
    refuses a run whose restore doesn't write every one of them, before anything is created: it
    would create the others empty (volumes.ensure makes every missing volume), clear the marker,
    and the next start would run on them. A marker an older pihx wrote doesn't say which volumes
    it removed, so no source can be shown to restore them all: it is refused too, and removing it
    (after checking) is the way on."""
    marker = instance_module.read_incomplete_marker(restore.inst)
    if marker is None:
        return
    if marker.volumes is None:
        raise CliError(f"{marker.path} doesn't say which volumes the initialize --replace that "
                       "left it removed (an older pihx wrote it), so initialize can't tell whether "
                       "this source restores them all. Check that it does, remove the file, and "
                       "run this again. Nothing was changed.")
    missing = sorted(set(marker.volumes) - replace_module.written_volumes(restore))
    if missing:
        raise CliError(f"{marker.path} records that an earlier initialize --replace removed "
                       f"{', '.join(marker.volumes)}, and this source doesn't restore "
                       f"{', '.join(missing)}, which it would create empty. Restore from a source "
                       "with an entry for each of them. Nothing was changed.")


def plan_restore(inst, folder, label=None, replacing=None):
    """Chooses the entries in <dir> (named <label> in messages) and checks everything that can be
    checked before anything changes; returns the Restore. Without --replace (<replacing> None), a
    volume the restore would fill that exists already is refused first, before any check, hook
    or pull. With it (<replacing>, the replace.Options), the volumes it replaces are found and
    checked instead (Restore.rset), and so is what else must hold before they go: no other
    container uses them, the room for the restore (and the archive), the images, and the files
    Compose reads, snapshotted. Either way, a marker an earlier --replace left must record only
    volumes this run restores (refuse_unrestored)."""
    choices = choose(inst, folder, _entries(folder), label)
    if not choices:
        raise CliError(f"{label or folder} holds nothing to restore for {inst.name}")
    for choice in choices:
        note(f"{choice.service.name}: {choice.entry}")
    # With --replace, the files Compose reads as the run began: before the Restore reads the env
    # files, and before the sizing, the prepare hooks and the pulls, which can take minutes. The
    # overlays the run uses (Restore.overlays) are known once the entries are chosen.
    snapshot = None
    if replacing is not None:
        snapshot = replace_module.snapshot_env(inst, [o for c in choices for o in c.overlays()])
    restore = Restore(inst, choices)
    restore.env_snapshot = snapshot
    if replacing is None:
        restore.refuse_existing_volumes()
    else:
        restore.rset = replace_module.replace_set(restore, list_volumes(restore.env()))
        replace_module.check_in_use(inst, restore.env(),
                                    restore.rset.replace + restore.rset.staging)
    refuse_unrestored(restore)
    check_entries(restore.env(), restore.images, choices)
    if replacing is None:
        check_space(restore.env(), restore.images, choices)
    else:
        restore.replaced_kb = replace_module.replaced_sizes(restore, restore.rset)
        restore.minimum_kb = replace_module.space_minimums(restore, restore.rset,
                                                           restore.replaced_kb)
        # The archive isn't written yet: what it holds, uncompressed, is the most it can take.
        archive_kb = 0 if replacing.no_archive else sum(restore.replaced_kb.values())
        restore.check_disk_space(archive_kb=archive_kb)
    restore.prepare()
    if replacing is not None:
        replace_module.check_images(restore)
        # Before the stop removes the containers that used them.
        restore.replaced_images = replace_module.last_images(inst, restore.env(),
                                                             restore.rset.replace)
    return restore


def execute_restore(inst, restore):
    """Fills the volumes as <restore> plans: creates them, runs the overlays, then the finish
    hooks. On failure (or an interrupt) it removes what it made, and puts the env files back."""
    # Taken here, after any --replace removal, not in the plan: the replaced volumes, made again by
    # this run, then count as new, so a failure cleans them up too (M6). And before anything is
    # created: a failed listing stops here, so cleanup never takes another service's volumes (e.g.
    # petl-data) for new ones.
    before = restore.project_volumes()
    env_files = {p: p.read_bytes() for p in inst.dir.glob("*.env")}
    # An overlay may run one of this repo's images (e.g. backup-tools): here, or built, before anything
    # is created.
    images_module.ensure(restore.compose)
    # The instance's external volumes this run creates (those of the restored services, refused
    # above if they existed, and any other service's still missing), recorded as each is made.
    created = []
    try:
        volumes_module.ensure(restore.compose, created)
        restore.run()
        left = restore.remove_volumes(restore.restore_volumes())
        if left:
            # The restore itself worked: destroy would remove it too.
            note(f"warning: couldn't remove the staging volume(s) {_leftovers(left)}; remove "
                 "them with 'docker volume rm'.")
        restore.finish()
    except BaseException as e:
        # Restore.run has kept each restore container's log and said where (a database's output
        # can quote rows, so none is printed here). Compose's 10 s, not a service's own
        # stop_grace_period (openmrs-db's restore gives its server an hour to stop after an
        # import): what it made is removed next, and a database still importing doesn't stop on
        # SIGTERM (the image's entrypoint script is PID 1), so the whole period would be waited out.
        restore.compose.run("down", "--timeout", "10", check=False, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
        # Only volumes shown to be new: the restore's own (refused above if they existed), the
        # external ones it created, and those a successful listing finds that the one before
        # didn't.
        made = set(restore.restore_volumes()) | set(created)
        try:
            made |= restore.project_volumes() - before
        except CliError as listing:
            # Not `destroy`: it refuses on a Puppet host, and would also remove the instance
            # directory and volumes this run didn't make.
            note(f"warning: {listing}; removing only the restore's staging volumes, so "
                 "others it made may be left ('docker volume ls --filter "
                 f"label={volumes_module.LABEL}={inst.name}' lists the instance's volumes).")
        left = restore.remove_volumes(sorted(made))
        # A finish hook may have written to an env file before a later one failed.
        for path in inst.dir.glob("*.env"):
            if path not in env_files:
                path.unlink()
        for path, content in env_files.items():
            if path.read_bytes() != content:
                path.write_bytes(content)
        if not isinstance(e, Exception):
            raise
        if left:
            raise CliError(f"initialize failed: {e}. Couldn't remove {_leftovers(left)}: run "
                           f"'docker volume rm {' '.join(left)}' before retrying.") from None
        raise CliError(f"initialize failed: {e}. The containers and volumes it made are "
                       "removed.") from None


def restore_folder(inst, folder, label=None, replace=None):
    """Restores <inst>'s services from the entries in <dir> (named <label> in messages); with
    <replace> (replace.Options, for --replace), in place of the volumes they have. The caller holds
    the instance lock. Returns the message for a replace's success, or None."""
    if replace is not None:
        replace_module.refuse_archive_in_source(replace, folder)
        replace = dataclasses.replace(replace, folder=str(folder))
    restore = plan_restore(inst, folder, label, replace)
    rset = restore.rset
    if rset is None or not (rset.replace or rset.staging):
        if rset is not None:
            # Plain initialize only gets here on an instance with no restore volumes, which is
            # never running. --replace can, and the restore ends with a `down` of the project.
            if archive_module.running_containers(inst, restore.base):
                raise CliError(f"--replace: nothing to replace, but {inst.name} is running, and "
                               f"the restore would stop it: stop it first ('pihx {inst.name} "
                               "stop'), then run this again. Nothing was changed.")
            note(f"--replace: nothing to replace (none of the volumes the source fills exists); "
                 f"initializing {inst.name} as usual.")
        execute_restore(inst, restore)
        # One a --replace left is done with: refuse_unrestored found every volume it records
        # among those this run restores.
        instance_module.clear_incomplete_marker(inst)
        return None
    archive = replace_module.run(inst, restore, rset, replace)
    try:
        replace_module.check_env_unchanged(inst, restore.env_snapshot, "before the restore",
                                           outcome="Nothing was restored.")
        execute_restore(inst, restore)
    except BaseException as e:
        text = replace_module.after_removal(inst, rset, archive)
        if not isinstance(e, Exception):
            note(text)
            raise
        raise CliError(f"{e} {text}") from None
    instance_module.clear_incomplete_marker(inst)
    if not rset.replace:
        return None
    return replace_module.success(inst, rset, archive)


# --- seed images ----------------------------------------------------------------------------------

def _pull_seed(image, env, pull):
    """Pulls <image> if it isn't here, or with <pull> (--pull), so a copy here from an earlier run
    doesn't stand in for a newer one; a failed --pull of an image that is here (offline, or one
    built here and in no registry) uses that copy, with a warning. Returns whether the image wasn't
    here before, so is removed after the restore."""
    here = _docker(env, "image", "inspect", image).returncode == 0
    if here and not pull:
        return False
    note(f"Pulling {image}")
    result = _docker(env, "pull", "-q", image)
    if result.returncode != 0:
        if not here:
            raise CliError(f"couldn't pull {image}: {result.stderr.strip()}")
        note(f"warning: couldn't pull {image} ({result.stderr.strip()}); using the copy here")
    return not here


def _copy_seed(inst, image, env):
    """Copies <image>'s /seed directory into a new temporary directory in the instance directory (under
    PIHX_HOME, mounted at its host path, so the restore containers can mount what's in it; and the
    instance's own, so writable where PIHX_HOME isn't, e.g. /home). Returns the directory."""
    folder = Path(tempfile.mkdtemp(prefix=".seed-", dir=inst.dir))
    try:
        created = _docker(env, "create", image, "none")
        if created.returncode != 0:
            raise CliError(f"couldn't create a container of {image}: {created.stderr.strip()}")
        cid = created.stdout.strip()
        try:
            copied = _docker(env, "cp", f"{cid}:{SEED_DIR}/.", f"{folder}/")
            if copied.returncode != 0:
                raise CliError(f"{image} has no {SEED_DIR} directory to restore from: "
                               f"{copied.stderr.strip()}")
        finally:
            _docker(env, "rm", cid)
    except BaseException:
        shutil.rmtree(folder, ignore_errors=True)
        raise
    return folder


class SeedError(CliError):
    """An image's /seed directory holds entries no service of the instance restores (an extension may
    say what such a seed probably is)."""


def restore_image(inst, image, pull=False, replace=None):
    """Restores <inst>'s services from <image>'s /seed directory, copied into a temporary directory,
    pulling it first if it isn't here, or with <pull>; with <replace> (replace.Options), in place of
    the volumes they have, its prompts asked while the copy exists, so it is removed however they
    end. The caller holds the instance lock. Returns what restore_folder does."""
    env = compose_module.Compose(inst).environment()
    pulled = _pull_seed(image, env, pull)
    folder = _copy_seed(inst, image, env)
    if replace is not None:
        replace = dataclasses.replace(replace, seed_image=image)
    try:
        message = restore_folder(inst, folder, label=f"{image}:{SEED_DIR}", replace=replace)
    except EntryError as e:
        held = ", ".join(sorted(os.listdir(folder))) or "nothing"
        raise SeedError(f"{image} isn't a seed this version restores: its {SEED_DIR} holds "
                        f"{held} ({e})") from None
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    # A seed is used once: removed if it wasn't here before this run, kept if it was (e.g. built
    # locally, and maybe in no registry).
    if pulled and _docker(env, "image", "rm", image).returncode == 0:
        note(f"Removed {image}, pulled for this command")
    return message


def _interrupted(signum, frame):
    raise KeyboardInterrupt


# A hangup (an SSH session dropped) or a TERM: turned into an interrupt, so the cleanup of a failed
# restore runs. A KILL can't be caught; the marker of a --replace is there for that.
CAUGHT_SIGNALS = (signal.SIGHUP, signal.SIGTERM)


def cmd_initialize(name, args):
    parsed = _parse_args(name, args)
    option, value, pull = parsed.option, parsed.value, parsed.pull
    replace = None
    if parsed.replace:
        replace = replace_module.Options(archive_to=parsed.archive_to,
                                         no_archive=parsed.no_archive)
    inst = instance_module.open(instance_module.home(), name, tools=tools_dir())
    previous = {s: signal.signal(s, _interrupted) for s in CAUGHT_SIGNALS}
    try:
        with lock.hold(inst, lock.wait_seconds(), command="initialize"):
            if option == "--from":
                message = restore_folder(inst, from_folder(value), replace=replace)
            else:
                message = restore_image(inst, value, pull, replace=replace)
    finally:
        for s, handler in previous.items():
            # None: a handler not set from Python, which can't be put back; the default stands in.
            signal.signal(s, signal.SIG_DFL if handler is None else handler)
    print(message or f"Initialized {name}.")
    return 0
