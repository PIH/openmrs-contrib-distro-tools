"""initialize --replace's set: which of an existing instance's volumes a replace removes, which it
keeps, and the staging volumes an earlier failed run left.

Only the services with an entry in the source are replaced, and of their volumes only those the
restore writes: one an overlay declares, or one a container the restore runs (an overlay's, or one
it depends on, which `up` starts too) mounts read-write. The others are kept, with the volumes of the
restore services that have no entry and the backups volume. What is removed is decided here, so a
doubtful volume is a refusal before anything changes, never left out quietly.

And the checks it runs before anything is stopped or deleted (volumes in use elsewhere, space,
images, env files), with what it records of the old volumes (their last image)."""

import dataclasses
import subprocess
import sys
from pathlib import Path

from pihx import compose as compose_module
from pihx import images as images_module
from pihx import services as services_module
from pihx import volumes as volumes_module
from pihx.commands import CliError
from pihx.commands import archive as archive_module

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


def archive_on_docker_filesystem(env, images, folder):
    """Whether the archive directory <folder> (or, until it is made, the nearest directory above it)
    is on the filesystem of Docker's volumes, so the archive takes space the restore needs. Told
    from the device of each, as a container sees them, as check_space measures the free space.
    When it can't be told, it is taken to be the same: that never overstates the free space."""
    here = Path(folder)
    while not here.is_dir() and here != here.parent:
        here = here.parent
    result = _docker(env, "run", "--rm", "-v", "/v",
                     "--mount", f'type=bind,"source={here}",target=/a,readonly',
                     images["ALPINE_IMAGE"], "stat", "-c", "%d", "/v", "/a")
    devices = result.stdout.split() if result.returncode == 0 else []
    if len(devices) != 2 or not all(d.isdigit() for d in devices):
        note(f"warning: couldn't tell whether {folder} is on the filesystem of "
             "Docker's volumes; counting the archive against their free space.")
        return True
    return devices[0] == devices[1]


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


def snapshot_env(inst):
    """{path: bytes} of <inst>'s env and override files, as the run began."""
    return {p: p.read_bytes() for p in archive_module.instance_files(inst)}


def check_env_unchanged(inst, snapshot, when):
    """Refuses if any env or override file was edited, added or removed since <snapshot>: the
    checks were made against those settings, and whatever changed them (e.g. configuration
    management, not held) would start the instance on the old ones once the lock is released."""
    now = {p: p.read_bytes() for p in archive_module.instance_files(inst)}
    for path in sorted(set(snapshot) | set(now)):
        if snapshot.get(path) != now.get(path):
            raise CliError(f"{path} changed since initialize started ({when}): something else is "
                           f"managing {inst.name}'s files (hold it first). Nothing was deleted.")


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
