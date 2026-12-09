"""initialize --replace's set: which of an existing instance's volumes a replace removes, which it
keeps, and the staging volumes an earlier failed run left.

Only the services with an entry in the source are replaced, and of their volumes only those the
restore writes: one an overlay declares, or one a container the restore runs (an overlay's, or one
it depends on, which `up` starts too) mounts read-write. The others are kept, with the volumes of the
restore services that have no entry and the backups volume. What is removed is decided here, so a
doubtful volume is a refusal before anything changes, never left out quietly."""

import dataclasses

from pihx import services as services_module
from pihx import volumes as volumes_module
from pihx.commands import CliError

# The label Compose gives the volumes it creates (e.g. a restore's staging volume).
PROJECT_LABEL = "com.docker.compose.project"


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


def _written(restore, config):
    """The volumes (as compose files name them) the restore writes: those its overlays declare,
    and those a container it runs mounts read-write. It runs the containers the overlays name and,
    since `up` starts them too, those they depend on (e.g. a database a loader connects to)."""
    specs = [config.get("services") or {}] + [d.get("services") or {}
                                              for d in restore.data.values()]
    written = set()
    for data in restore.data.values():
        written |= services_module.overlay_volumes(data)[0]
    todo = list(restore.containers())
    seen = []
    while todo:
        container = todo.pop()
        if container in seen:
            continue
        seen.append(container)
        for services in specs:
            spec = services.get(container) or {}
            written |= {v for v, writable in _mounts(spec) if writable}
            todo += list(spec.get("depends_on") or [])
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
