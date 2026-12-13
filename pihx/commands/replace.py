"""initialize --replace's set: which of an existing instance's volumes a replace removes, which it
keeps, and the staging volumes an earlier failed run left.

Only the services with an entry in the source are replaced, and of their volumes only those the
restore writes: one an overlay declares, or one a container the restore runs (an overlay's, or one
it depends on, which `up` starts too) mounts read-write. The others are kept, with the volumes of the
restore services that have no entry and the backups volume. What is removed is decided here, so a
doubtful volume is a refusal before anything changes, never left out quietly.

And the checks it runs before anything is stopped or deleted (volumes in use elsewhere, space,
images, env files), with what it records of the old volumes (their last image); then the flow
from the list to the removal (run), which initialize's restore_folder calls between its plan and
the restore itself."""

import dataclasses
import os
import shlex
import subprocess
import sys
from pathlib import Path

from pihx import compose as compose_module
from pihx import instance as instance_module
from pihx import images as images_module
from pihx import services as services_module
from pihx import volumes as volumes_module
from pihx.commands import CliError
from pihx.commands import archive as archive_module
from pihx.commands import destroy as destroy_module

# The label Compose gives the volumes it creates (e.g. a restore's staging volume).
PROJECT_LABEL = "com.docker.compose.project"


def note(message):
    print(message, file=sys.stderr)


@dataclasses.dataclass
class ReplaceSet:
    """Sorted volume names: <replace>, removed (after archiving) for the restore to fill again;
    <kept>, left as they are; <staging>, an earlier failed run's, removed without archiving."""
    replace: list
    kept: list
    staging: list


def _refuse(volume, reason):
    raise CliError(f"--replace refuses {volume}: {reason}. Nothing was changed.")


def _mounts(spec):
    """(volume, writable) for each named-volume mount of the container <spec>, in the model's long
    syntax or an overlay's short one (`<volume>:<path>[:ro]`)."""
    found = []
    for volume in (spec or {}).get("volumes") or []:
        if isinstance(volume, str):
            parts = volume.split(":")
            source = parts[0]
            writable = not (len(parts) > 2 and "ro" in parts[2].split(","))
        else:
            if volume.get("type", "volume") != "volume":
                continue
            source = volume.get("source") or ""
            writable = not volume.get("read_only")
        if services_module.VOLUME_NAME.fullmatch(source):
            found.append((source, writable))
    return found


def _specs(restore, config):
    """Each container's specs: the model's (<config>), then each overlay's."""
    return [config.get("services") or {}] + [d.get("services") or {}
                                             for d in restore.data.values()]


def _run_containers(restore, config):
    """The containers the restore runs: those the overlays name and, since `up` starts them too,
    those they depend on (e.g. a database a loader connects to)."""
    specs = _specs(restore, config)
    todo = list(restore.containers())
    seen = []
    while todo:
        container = todo.pop()
        if container in seen:
            continue
        seen.append(container)
        for services in specs:
            todo += list((services.get(container) or {}).get("depends_on") or [])
    return sorted(seen)


def _written(restore, config):
    """The volumes (as compose files name them) the restore writes: those its overlays declare,
    and those a container it runs mounts read-write."""
    written = set()
    for data in restore.data.values():
        written |= services_module.overlay_volumes(data)[0]
    for container in _run_containers(restore, config):
        for services in _specs(restore, config):
            spec = services.get(container) or {}
            written |= {v for v, writable in _mounts(spec) if writable}
    return written


def _name(restore, top, volume):
    """The Docker name of <volume>: the model's, unless an overlay of this run declares it with
    another (the overlays come last, so theirs wins)."""
    spec = dict(top.get(volume) or {})
    for data in restore.data.values():
        spec.update((data.get("volumes") or {}).get(volume) or {})
    if spec.get("name"):
        return spec["name"]
    return volume if spec.get("external") else f"{restore.inst.name}_{volume}"


def written_volumes(restore):
    """The Docker names of the volumes <restore> writes, as replace_set decides what it replaces:
    what a marker records as removed must all be among them, or the run would make the others
    empty (volumes.ensure creates every missing one) and clear the marker."""
    config = restore.model()
    top = config.get("volumes") or {}
    return {_name(restore, top, v) for v in _written(restore, config)}


def replace_set(restore, existing):
    """The ReplaceSet for <restore> on its instance, whose volumes are <existing> (one checked
    listing). Raises CliError, naming the volume, for a candidate (a volume of a service with an
    entry) that may not be the instance's to remove: the backups volume; one not named
    <instance>_<volume>; one only an <svc>.override.yaml gives the service; or an existing one
    with neither the pihx.instance nor the Compose project label of the instance."""
    name = restore.inst.name
    config = restore.model()
    top = config.get("volumes") or {}
    backups = volumes_module.backups_volume(name)
    written = _written(restore, config)

    # The candidates: their Docker name -> their name in the compose files.
    candidates = {}
    for choice in restore.choices:
        svc = choice.service
        own = services_module.parse_yaml(svc.compose_file.read_text()) or {}
        declared, mounted = services_module.overlay_volumes(own)
        in_its_files = declared | mounted
        volumes = {m["source"] for m in restore.own_mounts(config, svc)}
        for overlay in choice.overlays():
            declared, mounted = services_module.overlay_volumes(restore.data[overlay])
            in_its_files |= declared | mounted
            volumes |= declared | mounted
        for volume in sorted(volumes):
            docker_name = _name(restore, top, volume)
            if docker_name == backups:
                _refuse(docker_name, f"it is the backups volume, which a replace never removes, "
                                     f"yet {svc.name} mounts it (see {svc.name}.override.yaml)")
            if docker_name != f"{name}_{volume}":
                _refuse(docker_name, f"{svc.name}'s volume {volume} isn't named "
                                     f"{name}_{volume}, so it may not be {name}'s")
            if volume not in in_its_files:
                _refuse(docker_name, f"only an override, not {svc.name}'s compose.yaml or its "
                                     f"restore overlays, gives {svc.name} the volume {volume}")
            candidates[docker_name] = volume

    present = sorted(n for n in candidates if n in existing)
    if present:
        try:
            labelled = (volumes_module.listed(restore.base, f"label={volumes_module.LABEL}={name}")
                        | volumes_module.listed(restore.base, f"label={PROJECT_LABEL}={name}"))
        except volumes_module.VolumeError as e:
            raise CliError(f"{e}. Nothing was changed.") from None
        for docker_name in present:
            if docker_name not in labelled:
                _refuse(docker_name, f"it carries neither {volumes_module.LABEL}={name} nor "
                                     f"{PROJECT_LABEL}={name}, so it may not be {name}'s")

    staging = sorted(n for n in restore.restore_volumes() if n in existing)
    replace = sorted(n for n in present if candidates[n] in written and n not in staging)
    kept = {n for n in present if candidates[n] not in written}
    # The restore services without an entry keep theirs, which plain initialize would refuse.
    chosen = {c.service.name for c in restore.choices}
    for svc in restore.inst.services:
        if not svc.manifest.restore or svc.name in chosen:
            continue
        volumes = {m["source"] for m in restore.own_mounts(config, svc)}
        for overlay in svc.restore_overlays():
            declared, mounted = services_module.overlay_volumes(
                services_module.read_overlay(overlay))
            volumes |= declared | mounted
        kept |= {_name(restore, top, v) for v in volumes} & existing
    if backups in existing:
        kept.add(backups)
    kept -= set(replace) | set(staging)
    return ReplaceSet(replace=replace, kept=sorted(kept), staging=staging)


# --- the checks before anything changes -----------------------------------------------------------
# Each runs in the plan, and those that can turn false again run once more just before the removal:
# a refusal there still leaves every volume as it was.

def _docker(env, *args):
    return compose_module.docker(["docker", *args], env=env, capture_output=True, text=True)


def in_use_elsewhere(inst, env, volumes):
    """{volume: the names of the containers that use it} for those of <volumes> a container outside
    <inst>'s project uses (e.g. one an operator ran to look inside it). The stop removes only the
    project's containers, so `volume rm` would fail on these part way through. A failed listing is
    a refusal: nothing shows the volume free."""
    found = {}
    for volume in volumes:
        result = _docker(env, "ps", "-a", "--filter", f"volume={volume}", "--format",
                         f'{{{{.Names}}}}\t{{{{.Label "{PROJECT_LABEL}"}}}}')
        if result.returncode != 0:
            raise CliError(f"couldn't list the containers that use {volume}: "
                           f"{(result.stderr or '').strip()}. Nothing was changed.")
        names = []
        for line in result.stdout.splitlines():
            name, _, project = line.partition("\t")
            if name and project != inst.name:
                names.append(name)
        if names:
            found[volume] = sorted(names)
    return found


def check_in_use(inst, env, volumes):
    found = in_use_elsewhere(inst, env, volumes)
    if found:
        used = "; ".join(f"{v} by {', '.join(names)}" for v, names in sorted(found.items()))
        raise CliError(f"--replace refuses: containers outside {inst.name} use its volumes "
                       f"({used}). Remove them ('docker rm <name>') and run it again. Nothing "
                       "was changed.")


def _choice_volumes(restore, config, top, choice):
    """The Docker names of the volumes <choice>'s service mounts or its overlays mount or declare,
    as replace_set finds its candidates."""
    volumes = {m["source"] for m in restore.own_mounts(config, choice.service)}
    for overlay in choice.overlays():
        declared, mounted = services_module.overlay_volumes(restore.data[overlay])
        volumes |= declared | mounted
    return {_name(restore, top, v) for v in volumes}


def replaced_sizes(restore, rset):
    """{volume: KiB} for each volume <rset> replaces, measured in a container."""
    image = restore.images["ALPINE_IMAGE"]
    return {v: archive_module.size_kb(restore.base, image, v) for v in rset.replace}


def space_minimums(restore, rset, sizes=None):
    """{service: KiB}: what each service in the source needs at least, the measured size of the
    volumes of it that <rset> replaces (<sizes>, from replaced_sizes, if the caller has them
    already). Only those replaced count: a kept volume isn't refilled."""
    if sizes is None:
        sizes = replaced_sizes(restore, rset)
    config = restore.model()
    top = config.get("volumes") or {}
    minimums = {}
    for choice in restore.choices:
        mine = _choice_volumes(restore, config, top, choice) & set(rset.replace)
        if mine:
            minimums[choice.service.name] = sum(sizes[v] for v in mine)
    return minimums


def check_images(restore):
    """Every image the restore runs is here, before anything changes: this repo's
    (images_module.ensure), and those of the containers it runs and their dependencies, pulled if
    missing. Otherwise `up` would first pull them after the old volumes are gone, and an offline
    host or a mistyped tag would leave the instance without them. Runs after the prepare hooks,
    whose values the overlays may need."""
    try:
        images_module.ensure(restore.compose)
    except images_module.ImageError as e:
        raise CliError(f"{e}. Nothing was changed.") from None
    containers = _run_containers(restore, restore.model())
    listed = restore.compose.run("--profile", "*", "config", "--images", *containers,
                                 check=False, stdout=subprocess.PIPE, text=True)
    if listed.returncode != 0:
        raise CliError("couldn't list the images the restore runs (Compose's error is above). "
                       "Nothing was changed.")
    env = restore.env()
    for image in sorted(set(listed.stdout.split())):
        if _docker(env, "image", "inspect", image).returncode == 0:
            continue
        note(f"Pulling {image}")
        pulled = _docker(env, "pull", "-q", image)
        if pulled.returncode != 0:
            raise CliError(f"couldn't pull {image}, which the restore runs: "
                           f"{(pulled.stderr or '').strip()}. Nothing was changed.")


def _settings_files(inst):
    """Every file Compose reads for <inst>: its env and override files (any in its directory, so a
    new one shows too), and the tools checkout's env defaults and compose files, which
    configuration management may update as well."""
    files = set(archive_module.instance_files(inst)) | set(inst.env_files())
    files |= set(compose_module.Compose(inst).compose_files())
    return sorted(files)


def _read(path):
    """<path>'s bytes, or None if it isn't there (it may go between being listed and read)."""
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


def snapshot_env(inst, overlays=()):
    """{path: bytes, or None if missing} of the files Compose reads for <inst>, as the run began,
    and of the restore <overlays> the run uses (Restore.overlays: each chosen overlay and its
    `after`), which Compose reads during the restore."""
    return {p: _read(p) for p in sorted(set(_settings_files(inst)) | set(map(Path, overlays)))}


def check_env_unchanged(inst, snapshot, when, outcome="Nothing was deleted."):
    """Refuses if any file Compose reads for <inst>, or any file in <snapshot> (the overlays), was
    edited, added or removed since <snapshot>: the checks were made against those settings, and
    whatever changed them (e.g. configuration management, not held) would start the instance on
    the old ones once the lock is released. <outcome> ends the message: what the refusal leaves."""
    now = {p: _read(p) for p in set(_settings_files(inst)) | set(snapshot)}
    for path in sorted(set(snapshot) | set(now)):
        if snapshot.get(path) != now.get(path):
            raise CliError(f"{path} changed since initialize started ({when}): something else is "
                           f"managing {inst.name}'s files (hold it first). {outcome}")


def last_images(inst, env, volumes):
    """{volume: the image of the newest container that used it, or None} (`docker ps` lists the
    newest first), taken before the stop removes the containers: RESTORE.txt says which image the
    archived volumes go back with. Only a record, so what can't be told is None."""
    found = {}
    for volume in volumes:
        found[volume] = None
        listed = _docker(env, "ps", "-a", "-q", "--filter", f"volume={volume}")
        ids = listed.stdout.split() if listed.returncode == 0 else []
        if not ids:
            continue
        inspected = _docker(env, "inspect", "-f", "{{.Config.Image}}", ids[0])
        if inspected.returncode == 0 and inspected.stdout.strip():
            found[volume] = inspected.stdout.strip()
    return found


# --- the flow: list, confirm, stop, archive, confirm, remove -----------------------------------

# From the list on, every message that stops it says this, and none prints a bare start: the
# operator has usually set the new source's settings (e.g. an image tag) already, and the old
# volumes would start on them.
ENV_WARNING = ("Its env files are as you left them, which may already hold settings for the new "
               "source (e.g. a new image tag). Put back the ones the current volumes were made "
               "with before you start it.")
# The listing's version, before anything happens: what backing out at a prompt leaves.
BACK_OUT_NOTE = ("If you stop here, its volumes stay as they are, but its env files may already hold "
                 "the new source's settings (e.g. a new image tag): put back the old ones before you "
                 "start it.")


@dataclasses.dataclass
class Options:
    """--replace's options: <archive_to>, the directory the launcher resolved for --archive-to
    (None: the default, $PIHX_HOME/<instance>.replaced-<time>); <no_archive>, --no-archive;
    <seed_image>, the image a --from-image run restores from, for the list; <folder>, the
    directory a --from run restores from. The marker records which, for the command that finishes
    the job."""
    archive_to: str = None
    no_archive: bool = False
    seed_image: str = None
    folder: str = None


def source_option(options):
    """The initialize option that names <options>' source, shell-quoted: --from-image <image> or
    --from <dir> (for a --from-image run, <folder> is a temporary copy, gone after it)."""
    if options.seed_image:
        return f"--from-image {shlex.quote(options.seed_image)}"
    if options.folder:
        return f"--from {shlex.quote(str(options.folder))}"
    return "--from <dir>"


def refuse_archive_in_source(options, folder):
    """Refuses an --archive-to equal to or inside the source directory, before anything is asked:
    the archive would become an entry of the source (and a re-run would choke on it)."""
    if options.archive_to is None:
        return
    archive = Path(os.path.realpath(options.archive_to))
    source = Path(os.path.realpath(folder))
    if archive == source or source in archive.parents:
        raise CliError(f"--archive-to {archive} is inside --from {source}: give a directory "
                       "outside the source. Nothing was changed.")


def destination(inst, options):
    """The archive's Destination (not made yet): --archive-to's directory, which the launcher made
    or found empty, or the default $PIHX_HOME/<instance>.replaced-<time>."""
    if options.archive_to is None:
        stamp = archive_module.timestamp()[0]
        return archive_module.Destination(instance_module.home() / f"{inst.name}.replaced-{stamp}")
    path = Path(options.archive_to)
    if not path.is_dir():
        raise CliError(f"--archive-to: {path} isn't a directory. Nothing was changed.")
    # One the launcher made for this run is removed again if the archive fails.
    return archive_module.Destination(path, existing=True,
                                      owned=os.environ.get("PIHX_TO_CREATED") == "1")


def _without_outcome(error):
    """<error>'s message without the "Nothing was changed/deleted." a check ends with, for a
    caller that says itself what state things are in."""
    text = str(error)
    for ending in (" Nothing was changed.", " Nothing was deleted."):
        text = text.removesuffix(ending)
    return text


def _refuse_unsafe(inst, rset):
    """A last guard before anything is asked: replace_set never puts these in what is removed."""
    doomed = set(rset.replace) | set(rset.staging)
    backups = volumes_module.backups_volume(inst.name)
    if backups in doomed or doomed & set(rset.kept):
        raise CliError(f"--replace would remove {backups} or a volume it keeps; refusing. "
                       "Nothing was changed.")


def _print_list(inst, restore, rset, options, dest, running, staging_kb):
    name = inst.name
    width = max([len(v) for v in rset.replace + rset.staging + rset.kept] + [9])
    if running:
        state = f"{name} is running: it is stopped first (its containers removed, not its volumes)."
    else:
        state = f"{name} isn't running (its containers are removed first, not its volumes)."
    print(f"initialize --replace restores {name} from the source in place of its volumes. {state} "
          "It removes:")
    for v in rset.replace:
        print(f"  replace  {v:<{width}}  {volumes_module.human(restore.replaced_kb[v])}")
    for v in rset.staging:
        print(f"  staging  {v:<{width}}  {volumes_module.human(staging_kb[v])}  (an earlier "
              "failed run's; not archived)")
    if rset.kept:
        print("It keeps:")
        for v in rset.kept:
            print(f"  kept     {v}")
    if dest is not None:
        print(f"It archives the replaced volumes to {dest.path}/ first.")
    elif options.no_archive:
        print("No archive (--no-archive): nothing of the removed volumes is kept; the way back is "
              "your own backup.")
    else:
        print("No archive: nothing it replaces, only an earlier failed run's staging volumes.")
    if options.seed_image:
        print(f"The source is the seed image {options.seed_image} (its /seed directory).")
    print(BACK_OUT_NOTE)


def _kept_in(inst, archive):
    """The archive directories the marker names (an earlier run's too: it holds what that run
    removed), or just <archive> (None: no archive) if it names none."""
    marker = instance_module.read_incomplete_marker(inst)
    if marker is not None and marker.archives:
        return marker.archives
    return [] if archive is None else [str(archive)]


def _removal_state(inst, compose, doomed, rset, dest):
    """After the marker is written and the removal has begun: what was removed and what is left,
    where the removed volumes are kept, and what the marker means."""
    try:
        left = sorted(set(doomed) & volumes_module.listed(compose))
        removed = ", ".join(v for v in doomed if v not in left) or "none"
        state = f"Removed: {removed}; left: {', '.join(left) or 'none'}."
    except Exception:
        state = "Which of them were removed couldn't be told ('docker volume ls')."
    kept = _kept_in(inst, dest.path if dest is not None else None)
    if kept:
        where = (f"The archive in {instance_module.archive_dirs(kept)} holds the removed volumes "
                 f"({', '.join(rset.replace)} among them); a re-run archives only what is left, "
                 "so pass --no-archive then.")
    else:
        where = "No archive was made: the way back is your own backup."
    return f"{state} {where} {incomplete(inst)}"


def run(inst, restore, rset, options):
    """initialize --replace from the list to the removal, on the planned <restore> and its
    ReplaceSet <rset>: lists what goes, asks for the instance's name, stops the instance gracefully,
    archives <rset>.replace (unless --no-archive, or there is nothing to replace), asks for
    `replace`, checks again that nothing changed, writes the marker, and removes exactly
    <rset>.replace and <rset>.staging -- never <rset>.kept. Anything that stops it before the
    removal deletes nothing, and every stop (an interrupt too) says what state it leaves. Returns
    the archive's directory, or None without one. The caller holds the lock."""
    name = inst.name
    compose = restore.base
    _refuse_unsafe(inst, rset)
    # Only staging volumes (R empty): nothing to keep, so no archive.
    archiving = not options.no_archive and bool(rset.replace)
    dest = destination(inst, options) if archiving else None
    image = archive_module.alpine_image(inst)
    staging_kb = {v: archive_module.size_kb(compose, image, v) for v in rset.staging}
    running = archive_module.running_containers(inst, compose)
    _print_list(inst, restore, rset, options, dest, running, staging_kb)
    doomed = rset.replace + rset.staging

    # How far it got, for the message an interrupt (Ctrl-C, or SIGHUP/SIGTERM, which initialize
    # turns into one) ends with: Exceptions get their own below.
    phase = "asking"
    stopped = f"{name} is stopped"

    def interrupted():
        if phase == "asking":
            return f"initialize --replace interrupted: nothing was changed. {ENV_WARNING}"
        if phase == "stopping":
            return (f"initialize --replace interrupted: nothing was deleted; {name} may be "
                    f"stopped. {ENV_WARNING}")
        if phase == "archiving":
            return (f"initialize --replace interrupted: nothing was deleted, and the incomplete "
                    f"archive is removed; {stopped}. {ENV_WARNING}")
        if phase == "removing":
            return (f"initialize --replace interrupted while removing volumes. "
                    f"{_removal_state(inst, compose, doomed, rset, dest)} {ENV_WARNING}")
        return f"initialize --replace interrupted: nothing was deleted; {stopped}. {ENV_WARNING}"

    try:
        if dest is not None:
            answer = destroy_module.ask(f"Type the instance's name ({name}) to go on (next: it "
                                        "stops the instance and archives the volumes it replaces): ")
        else:
            answer = destroy_module.ask(f"Type the instance's name ({name}) to go on (next: it "
                                        "stops the instance; no archive is made): ")
        if answer != name:
            raise CliError(f"initialize --replace stopped: nothing was changed. {ENV_WARNING}")

        if dest is not None:
            # The default directory may exist already (e.g. a run in the same second): only one
            # this run made is removed again.
            made_here = dest.existing or not dest.path.exists()
            try:
                dest.make()
            except BaseException as e:
                if made_here:
                    dest.discard()
                if not isinstance(e, Exception):
                    raise
                hint = ""
                if options.archive_to is None and not os.access(dest.path.parent, os.W_OK):
                    hint = (f" ({dest.path.parent} isn't writable, as on a Puppet-managed host: "
                            "give --archive-to=<dir>, or --no-archive if you have a backup of "
                            "your own)")
                raise CliError(f"{e}{hint}. {ENV_WARNING}") from None
            try:
                archive_module.check_space(dest, sum(restore.replaced_kb[v]
                                                     for v in rset.replace))
            except BaseException as e:
                dest.discard()
                if not isinstance(e, Exception):
                    raise
                raise CliError(f"{e} {ENV_WARNING}") from None

        phase = "stopping"
        try:
            destroy_module.graceful_stop(inst, compose)
        except BaseException as e:
            if dest is not None:
                dest.discard()
            if not isinstance(e, Exception):
                raise
            raise CliError(f"{e}. Nothing was deleted; {name} may be stopped. {ENV_WARNING}") \
                from None
        phase = "stopped"
        if dest is not None:
            phase = "archiving"
            _, taken = archive_module.timestamp()
            try:
                kb = archive_module.write(inst, compose, image, rset.replace, dest, taken,
                                          archive_module.REPLACE_COMMAND,
                                          replaced_images=restore.replaced_images)
            except Exception as e:
                raise CliError(f"{e}. Nothing was deleted, and the incomplete archive is "
                               f"removed; {stopped}. {ENV_WARNING}") from None
            stopped += f", and the archive is kept in {dest.path}/"
            phase = "stopped"
            print(f"Archived {', '.join(rset.replace)} to {dest.path}/ "
                  f"({volumes_module.human(kb)}); {archive_module.RESTORE_FILE} there says how "
                  "to put them back.")
        elif options.no_archive:
            print(f"Stopped {name}. No archive was made: once removed, nothing of the volumes is "
                  "kept.")
        else:
            print(f"Stopped {name}. Nothing to archive: only staging volumes are removed.")

        answer = destroy_module.ask(f"Type replace to remove {', '.join(doomed)} and restore "
                                    f"{name} from the source: ")
        if answer != "replace":
            raise CliError(f"initialize --replace stopped: nothing was deleted. {stopped}. "
                           f"{ENV_WARNING}")

        # Since the plan: the operator's (or configuration management's) edits, a container
        # started on the volumes, and the free space may all have changed while the prompts
        # waited. Before the removal, the marker: from then until the restore succeeds, start,
        # update and run-service refuse, since they would create the missing volumes empty.
        try:
            check_env_unchanged(inst, restore.env_snapshot, "before the removal")
            check_in_use(inst, restore.env(), doomed)
            # The archive is on disk now, so the free space measured already counts it.
            restore.check_disk_space(archive_kb=0)
            # Only what is replaced: the staging volumes aren't restored, the restore makes and
            # removes its own.
            instance_module.write_incomplete_marker(inst, dest.path if dest is not None else None,
                                                    rset.replace, source_option(options))
            # From here the marker exists, so an interrupt says what the removal left.
            phase = "removing"
        except Exception as e:
            raise CliError(f"{_without_outcome(e)} Nothing was deleted; {stopped}. "
                           f"{ENV_WARNING}") from None

        try:
            destroy_module.remove_volumes(compose, doomed)
        except Exception as e:
            raise CliError(f"{e}. {_removal_state(inst, compose, doomed, rset, dest)} "
                           f"{ENV_WARNING}") from None
    except BaseException as e:
        if not isinstance(e, Exception):
            note(interrupted())
        raise
    for v in doomed:
        print(f"Removed volume {v}", file=sys.stderr)
    return dest.path if dest is not None else None


def incomplete(inst):
    """What the marker means, for the messages that leave it."""
    marker = inst.dir / instance_module.INCOMPLETE_MARKER
    return (f"{marker} stays, so {inst.name} won't start until "
            f"'{instance_module.finish_command(inst)}' finishes (or the file is removed).")


def after_removal(inst, rset, archive):
    """For a failure after the removal: what is gone and where it is kept (<archive>, or None)."""
    gone = ", ".join(rset.replace + rset.staging)
    kept = _kept_in(inst, archive)
    if kept:
        where = (f"The replaced volumes are in {instance_module.archive_dirs(kept)}, whose "
                 f"{archive_module.RESTORE_FILE} says how to put them back.")
    else:
        where = "They weren't archived: the way back is your own backup."
    return f"--replace removed {gone}, and they aren't restored. {where} {incomplete(inst)} " \
           f"{ENV_WARNING}"


def success(inst, rset, archive):
    name = inst.name
    if archive is not None:
        where = f"the replaced volumes are archived in {archive}/"
    else:
        where = "the replaced volumes weren't archived"
    return (f"Initialized {name}, replacing {', '.join(rset.replace)}; {where}. Keep {name}'s env "
            "files from being changed by whatever manages them until its new settings are there, "
            f"then start it with 'pihx {name} start'.")
