"""initialize --replace's set and the checks it runs before anything changes, against this
checkout's services (services/), with Compose's model built from the instance's compose files here
and Docker faked."""

import contextlib
import functools
import json
import os
import shutil
import signal
import subprocess
from pathlib import Path
from unittest import mock

from pihx import compose, instance, services
from pihx.commands import CliError, initialize, replace
from pihx.tests import test_initialize
from pihx.tests.fixtures import TempDirTest, add_service, two_service_instance, write

TOOLS = Path(__file__).resolve().parents[2]


def done(stdout="", returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr="")


def _mount(volume):
    """A short-syntax mount (`source:target[:ro]`) in the model's long syntax."""
    if not isinstance(volume, str):
        return volume
    parts = volume.split(":")
    kind = "volume" if services.VOLUME_NAME.fullmatch(parts[0]) else "bind"
    mount = {"type": kind, "source": parts[0], "target": parts[1]}
    if len(parts) > 2 and "ro" in parts[2].split(","):
        mount["read_only"] = True
    return mount


def model_of(files, name):
    """What `docker compose config --format json` gives for <files>, as far as replace_set reads
    it: each container's mounts (long syntax) and depends_on, and each volume's name."""
    model = {"services": {}, "volumes": {}}
    for path in files:
        data = services.parse_yaml(path.read_text().replace("${SERVICE_NAME}", name)) or {}
        for container, spec in (data.get("services") or {}).items():
            spec = spec or {}
            merged = model["services"].setdefault(container, {})
            merged.setdefault("volumes", []).extend(_mount(v) for v in spec.get("volumes") or [])
            depends = spec.get("depends_on") or {}
            merged.setdefault("depends_on", {}).update(
                {d: {} for d in depends} if isinstance(depends, list) else depends)
        for volume, spec in (data.get("volumes") or {}).items():
            model["volumes"].setdefault(volume, {}).update(spec or {})
    for volume, spec in model["volumes"].items():
        spec.setdefault("name", volume if spec.get("external") else f"{name}_{volume}")
    return model


class ReplaceSetTest(TempDirTest):
    def setUp(self):
        super().setUp()
        self.home = self.root / "home"
        patcher = mock.patch.dict(os.environ, {"PIHX_HOME": str(self.home),
                                               "PIHX_TOOLS": str(TOOLS),
                                               "PIHX_CWD": str(self.root)}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        # The existing volumes, with their labels.
        self.volumes = {}

    def exist(self, *names, labels=None):
        for name in names:
            self.volumes[name] = {"pihx.instance": "kz"} if labels is None else labels

    def fake_docker(self, argv, **kwargs):
        if argv[1:3] == ["volume", "ls"]:
            wanted = [a[len("label="):].split("=", 1) for a in argv if a.startswith("label=")]
            return done("".join(f"{n}\n" for n, labels in sorted(self.volumes.items())
                                if all(labels.get(k) == v for k, v in wanted)))
        if argv[1:3] == ["volume", "inspect"]:
            return done(returncode=0 if argv[3] in self.volumes else 1)
        return done()

    def replace_set(self, services_, entries, overrides=None, tools=TOOLS):
        """replace_set for the instance kz with <services_>, the <overrides> ({file: text}) and a
        source holding <entries> ((name, kind))."""
        for svc in services_:
            write(self.home / "kz" / f"{svc}.env", "")
        for name, text in (overrides or {}).items():
            write(self.home / "kz" / name, text)
        inst = instance.open(self.home, "kz", tools=tools)
        choices = initialize.choose(inst, Path("/source"), list(entries))
        restore = initialize.Restore(inst, choices)
        model = model_of(restore.base.compose_files(), "kz")

        def fake_run(compose_self, *args, **kwargs):
            return done(json.dumps(model))
        with mock.patch.object(compose.Compose, "run", fake_run), \
                mock.patch.object(initialize.subprocess, "run", self.fake_docker):
            return replace.replace_set(restore, set(self.volumes))

    def assert_refused(self, services_, entries, overrides, *fragments):
        with self.assertRaises(CliError) as raised:
            self.replace_set(services_, entries, overrides)
        message = str(raised.exception)
        for fragment in fragments:
            self.assertIn(fragment, message)
        self.assertTrue(message.endswith("Nothing was changed."), message)

    def test_a_dump_only_replaces_db_data(self):
        self.exist("kz_db-data", "kz_openmrs-data", "kz_sqlserver-data", "kz_biometrics-data",
                   "kz_biometrics-licensing", "kz_backups")
        found = self.replace_set(["openmrs-db", "openmrs", "sqlserver", "biometrics", "backups"],
                                 [("openmrs-db.sql.gz", "file")])
        self.assertEqual(found.replace, ["kz_db-data"])
        self.assertEqual(found.kept, ["kz_backups", "kz_biometrics-data",
                                      "kz_biometrics-licensing", "kz_openmrs-data",
                                      "kz_sqlserver-data"])
        self.assertEqual(found.staging, [])

    def test_a_volume_no_chosen_overlay_writes_is_kept(self):
        # biometrics' restore fills biometrics-data; biometrics-licensing (the licence's machine
        # identity) only its own container mounts, which the restore doesn't run.
        self.exist("kz_biometrics-data", "kz_biometrics-licensing", "kz_backups")
        found = self.replace_set(["biometrics", "backups"], [("biometrics.db.7z", "file")])
        self.assertEqual(found.replace, ["kz_biometrics-data"])
        self.assertEqual(found.kept, ["kz_backups", "kz_biometrics-licensing"])

    def test_dhis2_wars_is_kept(self):
        # dhis2's restore fills dhis2-data; dhis2-wars (the war files setup copies) stays.
        self.exist("kz_dhis2-data", "kz_dhis2-wars", "kz_dhis2-db-data")
        found = self.replace_set(["dhis2", "dhis2-db"], [("dhis2.7z", "file")])
        self.assertEqual(found.replace, ["kz_dhis2-data"])
        self.assertEqual(found.kept, ["kz_dhis2-db-data", "kz_dhis2-wars"])

    def test_a_volume_the_restore_mounts_only_read_only_is_kept(self):
        tools = self.root / "tools"
        write(tools / "utils" / "lib" / "images.sh", "ALPINE_IMAGE=alpine:3.21\n")
        svc = add_service(tools, "store", "description: A store\nrestore:\n"
                          "  - names: [store.tar]\n    overlay: restore/load.yaml\n")
        write(svc / "compose.yaml",
              "services:\n  store:\n    image: alpine\n    volumes:\n"
              "      - data:/data\n      - cache:/cache\n"
              "volumes:\n  data:\n    external: true\n    name: ${SERVICE_NAME}_data\n"
              "  cache:\n    external: true\n    name: ${SERVICE_NAME}_cache\n")
        write(svc / "restore" / "load.yaml",
              "services:\n  load:\n    image: alpine\n    volumes:\n"
              "      - data:/target\n      - cache:/cache:ro\n")
        self.exist("kz_data", "kz_cache")
        found = self.replace_set(["store"], [("store.tar", "file")], tools=tools)
        self.assertEqual(found.replace, ["kz_data"])
        self.assertEqual(found.kept, ["kz_cache"])

    def test_a_volume_a_dependency_of_the_restore_writes_is_replaced(self):
        # openhim's overlay mounts no volume: it loads the archive into mongo-db, which it depends
        # on, and `up` starts.
        self.exist("kz_mongo-data")
        found = self.replace_set(["openhim"], [("openhim.archive.7z", "file")])
        self.assertEqual(found.replace, ["kz_mongo-data"])
        self.assertEqual(found.kept, [])

    def test_each_service_s_restore_replaces_its_data(self):
        for services_, entry, replaced in [
                (["openmrs-db"], ("openmrs-db.sql.gz", "file"), "kz_db-data"),
                (["openmrs-db"], ("openmrs-db.sql.7z", "file"), "kz_db-data"),
                (["openmrs-db"], ("openmrs-db.percona.7z", "file"), "kz_db-data"),
                (["openmrs-db"], ("openmrs-db.datadir", "dir"), "kz_db-data"),
                (["openmrs"], ("openmrs.tar.gz", "file"), "kz_openmrs-data"),
                (["openmrs"], ("openmrs", "dir"), "kz_openmrs-data"),
                (["dhis2-db"], ("dhis2-db.sql.gz", "file"), "kz_dhis2-db-data"),
                (["dhis2-db"], ("dhis2-db.sql.7z", "file"), "kz_dhis2-db-data"),
                (["sqlserver"], ("sqlserver.7z", "file"), "kz_sqlserver-data")]:
            with self.subTest(entry=entry[0]):
                self.setUp()
                self.exist(replaced)
                found = self.replace_set(services_, [entry])
                self.assertEqual(found.replace, [replaced])
                self.assertEqual(found.kept, [])

    def test_an_override_mounting_backups_is_refused(self):
        self.exist("kz_db-data", "kz_backups")
        self.assert_refused(
            ["openmrs-db", "backups"], [("openmrs-db.sql.gz", "file")],
            {"openmrs-db.override.yaml":
             "services:\n  openmrs-db:\n    volumes:\n      - backups:/backups:ro\n"},
            "kz_backups", "backups volume")

    def test_a_volume_only_an_override_gives_the_service_is_refused(self):
        self.exist("kz_db-data", "kz_scratch")
        self.assert_refused(
            ["openmrs-db"], [("openmrs-db.sql.gz", "file")],
            {"openmrs-db.override.yaml":
             "services:\n  openmrs-db:\n    volumes:\n      - scratch:/scratch\n"
             "volumes:\n  scratch:\n    external: true\n    name: kz_scratch\n"},
            "kz_scratch", "override")

    def test_a_foreign_named_volume_is_refused(self):
        for label, override in [
                ("not external", "services:\n  openmrs-db:\n    volumes:\n"
                                 "      - shared:/shared\n"
                                 "volumes:\n  shared:\n    name: other_shared\n"),
                ("external", "volumes:\n  db-data:\n    external: true\n"
                             "    name: other_db-data\n")]:
            with self.subTest(label):
                self.setUp()
                self.exist("kz_db-data", "other_db-data", "other_shared")
                self.assert_refused(["openmrs-db"], [("openmrs-db.sql.gz", "file")],
                                    {"openmrs-db.override.yaml": override},
                                    "other_", "isn't named kz_")

    def test_an_unlabelled_volume_is_refused(self):
        self.exist("kz_db-data", labels={})
        self.assert_refused(["openmrs-db"], [("openmrs-db.sql.gz", "file")], None,
                            "kz_db-data", "pihx.instance=kz",
                            "com.docker.compose.project=kz")

    def test_either_label_will_do(self):
        for labels in ({"pihx.instance": "kz"}, {"com.docker.compose.project": "kz"}):
            with self.subTest(labels=labels):
                self.setUp()
                self.exist("kz_db-data", labels=labels)
                found = self.replace_set(["openmrs-db"], [("openmrs-db.sql.gz", "file")])
                self.assertEqual(found.replace, ["kz_db-data"])

    def test_a_volume_of_another_instance_s_label_is_refused(self):
        self.exist("kz_db-data", labels={"pihx.instance": "other",
                                         "com.docker.compose.project": "other"})
        self.assert_refused(["openmrs-db"], [("openmrs-db.sql.gz", "file")], None,
                            "kz_db-data")

    def test_staging_volumes_are_listed_apart(self):
        # Left by an earlier failed run.
        self.exist("kz_db-data", "kz_db-init", labels={"com.docker.compose.project": "kz"})
        found = self.replace_set(["openmrs-db"], [("openmrs-db.sql.7z", "file")])
        self.assertEqual(found.replace, ["kz_db-data"])
        self.assertEqual(found.staging, ["kz_db-init"])
        self.assertEqual(found.kept, [])

    def test_nothing_existing_gives_an_empty_set(self):
        found = self.replace_set(["openmrs-db", "openmrs", "backups"],
                                 [("openmrs-db.sql.gz", "file"), ("openmrs.tar.gz", "file")])
        self.assertEqual(found, replace.ReplaceSet(replace=[], kept=[], staging=[]))


class ChecksTest(ReplaceSetTest):
    """The checks initialize --replace runs before anything changes, with Docker faked: its
    containers (newest first, as `docker ps` lists them), images and volumes' sizes."""

    def setUp(self):
        super().setUp()
        # {id, name, project, image, volumes}
        self.containers = []
        self.images_here = {"alpine:3.21"}
        self.failing_pulls = set()
        self.sizes = {}
        self.entry_kb = "0"
        self.config_images = ""
        self.docker_calls = []
        self.compose_calls = []

    def fake_docker(self, argv, **kwargs):
        self.docker_calls.append(argv[1:])
        args = argv[1:]
        if args[:2] == ["ps", "-a"]:
            volume = args[args.index("--filter") + 1][len("volume="):]
            found = [c for c in self.containers if volume in c["volumes"]]
            if "-q" in args:
                return done("".join(f"{c['id']}\n" for c in found))
            return done("".join(f"{c['name']}\t{c['project']}\n" for c in found))
        if args[:1] == ["inspect"]:
            found = [c for c in self.containers if c["id"] == args[-1]]
            return done(f"{found[0]['image']}\n" if found else "", returncode=0 if found else 1)
        if args[:2] == ["image", "inspect"]:
            return done(returncode=0 if args[2] in self.images_here else 1)
        if args[:1] == ["pull"]:
            if args[-1] in self.failing_pulls:
                return subprocess.CompletedProcess([], 1, stdout="", stderr="manifest unknown")
            self.images_here.add(args[-1])
            return done()
        if args[:1] == ["run"] and "du" in args:
            volume = [a for a in args if a.startswith("type=volume,")][0].split(",")[1][7:]
            return done(f"{self.sizes[volume]}\t/v\n")
        if args[:1] == ["run"]:
            return done(f"{self.entry_kb}\n")
        return super().fake_docker(argv, **kwargs)

    def restore(self, services_, entries):
        for svc in services_:
            write(self.home / "kz" / f"{svc}.env", "")
        inst = instance.open(self.home, "kz", tools=TOOLS)
        choices = initialize.choose(inst, Path("/source"), list(entries))
        return initialize.Restore(inst, choices)

    def patched(self, restore):
        """Docker and Compose faked for <restore>'s instance."""
        model = model_of(restore.base.compose_files() + restore.overlays, "kz")

        def fake_run(compose_self, *args, **kwargs):
            self.compose_calls.append(args)
            if "--images" in args:
                return done(self.config_images)
            return done(json.dumps(model))
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.object(compose.Compose, "run", fake_run))
        stack.enter_context(mock.patch.object(initialize.subprocess, "run", self.fake_docker))
        return stack

    def container(self, cid, name, project, image, *volumes):
        self.containers.append({"id": cid, "name": name, "project": project, "image": image,
                                "volumes": volumes})

    def test_a_volume_mounted_by_another_project_is_refused(self):
        self.container("c1", "kz-openmrs-db-1", "kz", "mysql:5.6", "kz_db-data")
        self.container("c2", "inspect-db", "", "alpine:3.21", "kz_db-data")
        self.container("c3", "other-db-1", "other", "mysql:8.4", "kz_db-data")
        restore = self.restore(["openmrs-db"], [("openmrs-db.sql.gz", "file")])
        with self.patched(restore):
            found = replace.in_use_elsewhere(restore.inst, restore.env(),
                                             ["kz_db-data", "kz_openmrs-data"])
            self.assertEqual(found, {"kz_db-data": ["inspect-db", "other-db-1"]})
            with self.assertRaises(CliError) as raised:
                replace.check_in_use(restore.inst, restore.env(), ["kz_db-data"])
        message = str(raised.exception)
        self.assertIn("kz_db-data", message)
        self.assertIn("inspect-db", message)
        self.assertIn("other-db-1", message)
        self.assertNotIn("kz-openmrs-db-1", message)
        self.assertTrue(message.endswith("Nothing was changed."), message)

    def test_project_containers_do_not_count_as_in_use(self):
        self.container("c1", "kz-openmrs-db-1", "kz", "mysql:5.6", "kz_db-data")
        restore = self.restore(["openmrs-db"], [("openmrs-db.sql.gz", "file")])
        with self.patched(restore):
            self.assertEqual(replace.in_use_elsewhere(restore.inst, restore.env(),
                                                      ["kz_db-data"]), {})
            replace.check_in_use(restore.inst, restore.env(), ["kz_db-data"])

    def test_space_uses_the_replaced_volume_size_when_larger(self):
        gb = 1024 * 1024
        self.exist("kz_db-data", "kz_openmrs-data")
        self.sizes = {"kz_db-data": 30 * gb}
        self.entry_kb = str(gb)
        os.environ["DISK_SPACE_FREE_KB"] = str(20 * gb)
        restore = self.restore(["openmrs-db", "openmrs"], [("openmrs-db.sql.gz", "file")])
        rset = replace.ReplaceSet(replace=["kz_db-data"], kept=["kz_openmrs-data"], staging=[])
        with self.patched(restore):
            minimums = replace.space_minimums(restore, rset)
            self.assertEqual(minimums, {"openmrs-db": 30 * gb})
            # Not measured: a kept volume.
            self.assertFalse(any("kz_openmrs-data" in " ".join(c) for c in self.docker_calls))
            # The entry's estimate alone passes.
            initialize.check_space(restore.env(), restore.images, restore.choices)
            with self.assertRaises(CliError) as raised:
                initialize.check_space(restore.env(), restore.images, restore.choices,
                                       minimum_kb=minimums)
            self.assertIn("30.0G", str(raised.exception))
            self.assertTrue(str(raised.exception).endswith("Nothing was changed."))
            # The replaced volumes' space, freed by their removal, counts.
            initialize.check_space(restore.env(), restore.images, restore.choices,
                                   minimum_kb=minimums, freed_kb=30 * gb)

    def test_space_always_counts_the_archive(self):
        # Wherever it goes: two filesystems can't be told apart reliably (btrfs subvolumes, ZFS
        # datasets of one pool), so it's taken to share Docker's disk.
        gb = 1024 * 1024
        self.entry_kb = str(gb)
        os.environ["DISK_SPACE_FREE_KB"] = str(20 * gb)
        restore = self.restore(["openmrs-db"], [("openmrs-db.sql.gz", "file")])
        check = functools.partial(initialize.check_space, restore.env(), restore.images,
                                  restore.choices, minimum_kb={"openmrs-db": 10 * gb},
                                  freed_kb=10 * gb)
        with self.patched(restore):
            check(archive_kb=0)
            with self.assertRaises(CliError) as raised:
                check(archive_kb=25 * gb)
        self.assertIn("less 25.0G for their archive", str(raised.exception))
        self.assertIn("assumed to be on Docker's disk", str(raised.exception))
        self.assertTrue(str(raised.exception).endswith("Nothing was changed."))
        self.assertFalse(any("stat" in c for c in self.docker_calls))

    def test_a_missing_image_is_pulled_and_a_failed_pull_refuses(self):
        restore = self.restore(["openmrs-db"], [("openmrs-db.sql.7z", "file")])
        self.config_images = "alpine:3.21\nmysql:8.4\n"
        with self.patched(restore), \
                mock.patch.object(replace.images_module, "ensure") as ensure:
            replace.check_images(restore)
            ensure.assert_called_once_with(restore.compose)
            images = [c for c in self.compose_calls if "--images" in c]
            self.assertEqual(len(images), 1)
            self.assertIn("restore-mysql-dump-archive", images[0])
            self.assertIn("openmrs-db", images[0])
            self.assertEqual([c for c in self.docker_calls if c[0] == "pull"],
                             [["pull", "-q", "mysql:8.4"]])

            self.images_here = {"alpine:3.21"}
            self.failing_pulls = {"mysql:8.4"}
            with self.assertRaises(CliError) as raised:
                replace.check_images(restore)
        self.assertIn("mysql:8.4", str(raised.exception))
        self.assertTrue(str(raised.exception).endswith("Nothing was changed."))

    def test_env_change_is_refused(self):
        # Every file Compose reads for the instance: its own and the tools checkout's, which
        # configuration management may update too.
        cases = [(lambda i: write(i.dir / "db.env", "TAG=5.6\n"), "home/kz/db.env"),
                 (lambda i: write(i.dir / "new.env", ""), "home/kz/new.env"),
                 (lambda i: (i.dir / "app.override.yaml").unlink(), "home/kz/app.override.yaml"),
                 (lambda i: write(i.tools / "instance.env.defaults", "TZ=x\n"),
                  "tools/instance.env.defaults"),
                 (lambda i: write(i.tools / "services" / "db" / "env.defaults", "X=1\n"),
                  "tools/services/db/env.defaults"),
                 (lambda i: write(i.tools / "services" / "db" / "compose.yaml", "services: {}\n"),
                  "tools/services/db/compose.yaml"),
                 (lambda i: write(i.tools / "services" / "app" / "with-db.yaml", "x: 1\n"),
                  "tools/services/app/with-db.yaml")]
        for n, (change, name) in enumerate(cases):
            with self.subTest(name=name):
                root = self.root / f"case{n}"
                home, tools = two_service_instance(root)
                inst = instance.open(home, "kz", tools=tools)
                snapshot = replace.snapshot_env(inst)
                # Other files of the instance directory aren't its settings.
                write(inst.dir / ".initialize-incomplete", "x")
                write(inst.dir / "notes.txt", "changed\n")
                replace.check_env_unchanged(inst, snapshot, "before the stop")
                change(inst)
                with self.assertRaises(CliError) as raised:
                    replace.check_env_unchanged(inst, snapshot, "before the removal")
                self.assertEqual(
                    str(raised.exception),
                    f"{root / name} changed since initialize started (before the removal): "
                    "something else is managing kz's files (hold it first). Nothing was deleted.")

    def test_a_changed_restore_overlay_is_refused(self):
        # The overlays the run uses, and their `after`: Compose reads them during the restore.
        for name in ("datadir.yaml", "reset.yaml"):
            with self.subTest(name=name):
                home, tools = two_service_instance(self.root / name)
                inst = instance.open(home, "kz", tools=tools)
                choices = initialize.choose(inst, Path("/f"), [("db.datadir", "dir")])
                overlays = [o for c in choices for o in c.overlays()]
                snapshot = replace.snapshot_env(inst, overlays)
                self.assertIn(tools / "services" / "db" / "restore" / "reset.yaml", snapshot)
                # One the run doesn't use isn't its business.
                write(tools / "services" / "db" / "restore" / "dump.yaml", "x: 1\n")
                replace.check_env_unchanged(inst, snapshot, "before the stop")
                changed = write(tools / "services" / "db" / "restore" / name, "x: 1\n")
                with self.assertRaises(CliError) as raised:
                    replace.check_env_unchanged(inst, snapshot, "before the stop")
                self.assertIn(f"{changed} changed", str(raised.exception))

    def test_a_file_that_vanishes_while_read_is_a_change(self):
        home, tools = two_service_instance(self.root)
        inst = instance.open(home, "kz", tools=tools)
        gone = inst.dir / "gone.env"
        listed = [*replace.archive_module.instance_files(inst), gone]
        # Listed, then removed before it is read.
        with mock.patch.object(replace.archive_module, "instance_files", return_value=listed):
            snapshot = replace.snapshot_env(inst)
            write(gone, "")
            with self.assertRaises(CliError) as raised:
                replace.check_env_unchanged(inst, snapshot, "before the stop")
        self.assertIn(f"{gone} changed", str(raised.exception))

    def test_the_volumes_a_restore_writes(self):
        # What a marker's volumes are checked against: a dump-only source doesn't write
        # openmrs-data, which a run with the data directory too removed.
        cases = [([("openmrs-db.sql.gz", "file")], {"kz_db-data"}),
                 ([("openmrs-db.sql.gz", "file"), ("openmrs.tar.gz", "file")],
                  {"kz_db-data", "kz_openmrs-data"})]
        for entries, expected in cases:
            with self.subTest(entries=entries):
                restore = self.restore(["openmrs-db", "openmrs"], entries)
                with self.patched(restore):
                    written = replace.written_volumes(restore)
                self.assertEqual(written & {"kz_db-data", "kz_openmrs-data"}, expected)

    def test_last_images_without_containers_is_none(self):
        # Newest first: the latest container's image.
        self.container("c2", "kz-openmrs-db-1", "kz", "mysql:8.4", "kz_db-data")
        self.container("c1", "kz-openmrs-db-old", "kz", "mysql:5.6", "kz_db-data")
        restore = self.restore(["openmrs-db"], [("openmrs-db.sql.gz", "file")])
        with self.patched(restore):
            found = replace.last_images(restore.inst, restore.env(),
                                        ["kz_db-data", "kz_openmrs-data"])
        self.assertEqual(found, {"kz_db-data": "mysql:8.4", "kz_openmrs-data": None})


# --- the flow: list, confirm, archive, remove, restore ---------------------------------------------

ENV_WARNING = ("Its env files are as you left them, which may already hold settings for the new "
               "source (e.g. a new image tag). Put back the ones the current volumes were made "
               "with before you start it.")


class ReplaceFlowTest(test_initialize.InitializeCommandTest):
    """initialize --replace from the command line, on the fixture checkout's db (its own container
    mounts db-data; its dump overlay runs it, and an unpack container with a db-init staging
    volume), with Docker, Compose and the typed answers faked."""

    def setUp(self):
        super().setUp()
        db = self.tools / "services" / "db"
        write(db / "compose.yaml",
              "services:\n  db:\n    image: alpine\n    volumes: [db-data:/d]\n"
              "volumes:\n  db-data:\n    external: true\n    name: kz_db-data\n")
        write(db / "restore" / "dump.yaml",
              "services:\n  db: {}\n  unpack:\n    image: alpine\n    volumes: [db-init:/t]\n"
              "volumes:\n  db-init:\n")
        self.config = {"services": {"db": {"volumes": [
            {"type": "volume", "source": "db-data", "target": "/d"}]}},
            "volumes": {"db-data": {"name": "kz_db-data", "external": True}}}
        # name -> labels
        self.volumes = {"kz_db-data": {"pihx.instance": "kz"},
                        "kz_backups": {"pihx.instance": "kz"},
                        "kz_petl-data": {"pihx.instance": "kz"}}
        self.running = ["c1"]
        # volume -> "<container>\t<project>" lines of the containers that use it
        self.users = {}
        self.marker = self.home / "kz" / ".initialize-incomplete"
        # Whether the marker was there at each `volume rm`.
        self.marker_at_rm = []
        self.set_env({"DISK_SPACE_FREE_KB": "100000000"})
        self.answers = []
        self.prompts = []

    def fake_docker(self, argv, **kwargs):
        if argv[0] == "tar":
            return done()
        if argv[0] != "docker":
            return super().fake_docker(argv, **kwargs)
        args = argv[1:]
        self.docker_calls.append(args)
        if args[:2] == ["volume", "ls"]:
            wanted = [a[len("label="):].split("=", 1) for a in args if a.startswith("label=")]
            return done("".join(f"{n}\n" for n, labels in sorted(self.volumes.items())
                                if all(labels.get(k) == v for k, v in wanted)))
        if args[:2] == ["volume", "inspect"]:
            return done(returncode=0 if args[2] in self.volumes else 1)
        if args[:2] == ["volume", "rm"]:
            self.marker_at_rm.append(self.marker.exists())
            for name in args[2:]:
                self.volumes.pop(name, None)
            return done()
        if args[:2] == ["volume", "create"]:
            self.volumes[args[-1]] = {"pihx.instance": "kz"}
            return done()
        if args[:2] == ["ps", "-a"] and "--format" in args:
            volume = args[args.index("--filter") + 1][len("volume="):]
            return done(self.users.get(volume, ""))
        if args[:2] == ["ps", "-q"]:
            return done("".join(f"{c}\n" for c in self.running))
        if args[:1] == ["run"] and "du" in args:
            return done("2048\t/v\n")
        if args[:1] == ["run"] and "-czf" in args:
            kwargs["stdout"].write(b"archive")
            return subprocess.CompletedProcess([], 0, stdout=None, stderr=b"")
        if args[:1] == ["run"]:
            return done("1024\n")
        if args[:1] == ["wait"]:
            return done("0\n")
        return done()

    def ask(self, prompt):
        self.prompts.append(prompt)
        if not self.answers:
            raise EOFError()
        answer = self.answers.pop(0)
        return answer() if callable(answer) else answer

    def replace(self, *answers, args=()):
        """initialize --from <folder> --replace <args>, answering <answers> (a callable is called
        for its answer), then the end of input. Returns (status, stdout, stderr)."""
        return self.initialize(*answers, args=["--replace", *args])

    def initialize(self, *answers, args=()):
        """initialize --from <folder> <args>, as replace() runs it."""
        self.answers = list(answers)

        def fake_run(compose_self, *a, **kwargs):
            self.compose_calls.append(a)
            if "--images" in a:
                return done("alpine:3.21\n")
            if "config" in a:
                return done(json.dumps(self.config))
            if "stop" in a:
                self.running = []
            return done()
        with mock.patch.object(compose.Compose, "run", fake_run), \
                mock.patch.object(initialize.subprocess, "run", self.fake_docker), \
                mock.patch("builtins.input", self.ask):
            return test_initialize.run(["kz", "initialize", "--from", str(self.folder), *args])

    def archives(self):
        return sorted(p for p in self.home.iterdir() if ".replaced-" in p.name)

    def stops(self):
        """The graceful stop's calls (not the restore's own `down`)."""
        return [c for c in self.compose_calls if "stop" in c or "--remove-orphans" in c]

    def assert_untouched(self):
        self.assertEqual(self.removed_volumes(), [])
        self.assertIn("kz_db-data", self.volumes)
        self.assertFalse(self.marker.exists())

    def assert_no_bare_start(self, *texts):
        for text in texts:
            self.assertNotIn("'pihx kz start'", text)

    def test_wrong_name_changes_nothing_and_warns_about_env(self):
        status, out, err = self.replace("kx")
        self.assertEqual(status, 1)
        self.assertEqual(len(self.prompts), 1)
        self.assertIn("kz", self.prompts[0])
        self.assertIn("nothing was changed", err)
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assertEqual(self.stops(), [])
        self.assertEqual(self.archives(), [])
        self.assertFalse(any("-czf" in c for c in self.docker_calls))
        self.assert_untouched()
        # The list came first: what goes, what stays, and where the archive goes.
        self.assertIn("kz_db-data", out)
        self.assertIn("kz_backups", out)
        self.assertIn(f"{self.home}/kz.replaced-", out)

    def test_eof_at_either_prompt_stops(self):
        for answers, outcome in [((), "nothing was changed"), (("",), "nothing was changed"),
                                 (("kz",), "nothing was deleted"),
                                 (("kz", ""), "nothing was deleted")]:
            with self.subTest(answers=answers):
                self.compose_calls.clear()
                self.prompts.clear()
                for folder in self.archives():
                    shutil.rmtree(folder)
                self.running = ["c1"]
                status, out, err = self.replace(*answers)
                self.assertEqual(status, 1)
                self.assertIn(outcome, err)
                self.assertIn(ENV_WARNING, err)
                self.assert_no_bare_start(out, err)
                self.assert_untouched()
                if len(answers) < 1 or answers[0] != "kz":
                    self.assertEqual(self.stops(), [])

    def test_entry_refusal_comes_before_any_prompt(self):
        write(self.folder / "before.txt", "")
        status, _, err = self.replace("kz", "replace")
        self.assertEqual(status, 1)
        self.assertIn("before.txt", err)
        self.assertEqual(self.prompts, [])
        self.assertEqual(self.stops(), [])
        self.assert_untouched()

    def test_already_stopped_instance(self):
        self.running = []
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 0, err)
        self.assertIn("isn't running", out)
        self.assertNotIn("is running", out)
        self.assertEqual(self.removed_volumes(), [["kz_db-data"]])

    def test_not_typing_replace_keeps_archive_and_volumes(self):
        status, out, err = self.replace("kz", "no")
        self.assertEqual(status, 1)
        self.assertIn("nothing was deleted", err)
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assert_untouched()
        # Stopped gracefully, then its containers removed.
        self.assertIn(("--profile", "*", "stop", "-t", "300"), self.compose_calls)
        [folder] = self.archives()
        self.assertTrue((folder / "kz_db-data.tar.gz").is_file())
        self.assertIn("pihx kz initialize --replace", (folder / "RESTORE.txt").read_text())
        self.assertIn(str(folder), err)

    def test_no_archive_skips_destination_and_write_but_keeps_both_prompts(self):
        status, out, err = self.replace("kz", "replace", args=["--no-archive"])
        self.assertEqual(status, 0, err)
        self.assertEqual(len(self.prompts), 2)
        self.assertIn("replace", self.prompts[1])
        self.assertEqual(self.archives(), [])
        self.assertFalse(any("-czf" in c for c in self.docker_calls))
        self.assertIn("--no-archive", out)
        self.assertIn("weren't archived", out)
        self.assertEqual(self.removed_volumes(), [["kz_db-data"]])

    def test_listing_says_what_backing_out_leaves_and_the_prompt_says_it_goes_on(self):
        status, out, err = self.replace("kz", "replace", args=["--no-archive"])
        self.assertEqual(status, 0, err)
        self.assertIn("If you stop here, its volumes stay as they are, but its env files may already "
                      "hold the new source's settings (e.g. a new image tag): put back the old ones "
                      "before you start it.", out)
        self.assertNotIn(ENV_WARNING, out)
        self.assertEqual(self.prompts[0], "Type the instance's name (kz) to go on (next: it stops the "
                                          "instance; no archive is made): ")

    def test_the_archiving_prompt_says_it_goes_on(self):
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 0, err)
        self.assertEqual(self.prompts[0], "Type the instance's name (kz) to go on (next: it stops the "
                                          "instance and archives the volumes it replaces): ")

    def test_env_change_after_prompt_refuses_before_removal(self):
        def change():
            write(self.home / "kz" / "db.env", "TAG=other\n")
            return "replace"
        status, out, err = self.replace("kz", change)
        self.assertEqual(status, 1)
        self.assertIn("db.env changed since initialize started", err)
        self.assertIn("Nothing was deleted", err)
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assert_untouched()

    def test_marker_written_before_removal_and_cleared_on_success(self):
        # An earlier failed run's staging volume goes too, unarchived.
        self.volumes["kz_db-init"] = {"com.docker.compose.project": "kz"}
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 0, err)
        # Exactly the replaced and staging volumes, never the backups volume or another
        # service's.
        self.assertEqual(self.removed_volumes()[0], ["kz_db-data", "kz_db-init"])
        self.assertTrue(self.marker_at_rm[0])
        self.assertFalse(any("kz_backups" in r or "kz_petl-data" in r
                             for r in self.removed_volumes()))
        self.assertIn("kz_backups", self.volumes)
        self.assertFalse(self.marker.exists())
        [folder] = self.archives()
        self.assertTrue((folder / "kz_db-data.tar.gz").is_file())
        self.assertFalse((folder / "kz_db-init.tar.gz").exists())
        self.assertIn(
            f"Initialized kz, replacing kz_db-data; the replaced volumes are archived in {folder}/. "
            "Keep kz's env files from being changed by whatever manages them until its new "
            "settings are there, then start it with 'pihx kz start'.", out)
        # db-data is made again for the restore.
        self.assertIn("kz_db-data", self.volumes)

    def test_failed_restore_keeps_marker_and_names_archive(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        self.hooks["finish"] = lambda: done(returncode=1)
        for args in ([], ["--no-archive"]):
            with self.subTest(args=args):
                self.volumes["kz_db-data"] = {"pihx.instance": "kz"}
                self.marker.unlink(missing_ok=True)
                status, out, err = self.replace("kz", "replace", args=args)
                self.assertEqual(status, 1)
                self.assertIn("db: restore/finish failed", err)
                self.assertTrue(self.marker.exists())
                marker = instance.read_incomplete_marker(self.inst)
                self.assertEqual(marker.volumes, ["kz_db-data"])
                self.assertEqual(marker.source, f"--from {self.folder}")
                self.assertIn(f"'pihx kz initialize --from {self.folder} --replace'", err)
                # The restore's new db-data is cleaned up.
                self.assertNotIn("kz_db-data", self.volumes)
                self.assertIn("kz_backups", self.volumes)
                self.assertIn("kz_db-data", err)
                self.assertIn(ENV_WARNING, err)
                self.assert_no_bare_start(out, err)
                if args:
                    self.assertIn("your own backup", err)
                else:
                    self.assertIn(f"{self.archives()[-1]}/", err)
                    self.assertIn("RESTORE.txt", err)

    def test_a_failed_re_run_names_the_archive_of_the_first_run(self):
        # The marker already holds an earlier run's archive; this run makes none (--no-archive).
        instance.write_incomplete_marker(self.inst, "/home/x/kz.replaced-first", ["kz_db-data"])
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        self.hooks["finish"] = lambda: done(returncode=1)
        status, out, err = self.replace("kz", "replace", args=["--no-archive"])
        self.assertEqual(status, 1)
        self.assertIn("/home/x/kz.replaced-first/", err)
        self.assertNotIn("your own backup", err)
        self.assertEqual(instance.read_incomplete_marker(self.inst).archive,
                         "/home/x/kz.replaced-first")

    def test_partial_removal_names_what_is_left_and_keeps_the_marker(self):
        self.volumes["kz_db-init"] = {"com.docker.compose.project": "kz"}
        real = self.fake_docker

        def stuck(argv, **kwargs):
            result = real(argv, **kwargs)
            if argv[1:3] == ["volume", "rm"]:
                self.volumes["kz_db-init"] = {}
            return result
        self.fake_docker = stuck
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 1)
        self.assertIn("kz_db-init", err)
        self.assertIn("--no-archive", err)
        self.assertTrue(self.marker.exists())
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assertFalse(any("up" in c for c in self.compose_calls))

    def interrupt(self):
        raise KeyboardInterrupt

    def test_an_interrupt_at_the_replace_prompt_says_the_state(self):
        status, out, err = self.replace("kz", self.interrupt)
        self.assertEqual(status, 130, err)
        [folder] = self.archives()
        self.assertIn("nothing was deleted", err)
        self.assertIn(f"the archive is kept in {folder}/", err)
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assert_untouched()

    def test_an_interrupt_at_the_name_prompt_changes_nothing(self):
        status, out, err = self.replace(self.interrupt)
        self.assertEqual(status, 130, err)
        self.assertIn("nothing was changed", err)
        self.assertIn(ENV_WARNING, err)
        self.assertEqual(self.stops(), [])
        self.assert_untouched()

    def test_an_interrupt_during_the_removal_says_what_is_left(self):
        real = self.fake_docker

        def interrupted(argv, **kwargs):
            if argv[1:3] == ["volume", "rm"]:
                raise KeyboardInterrupt
            return real(argv, **kwargs)
        self.fake_docker = interrupted
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 130, err)
        self.assertIn("interrupted while removing volumes", err)
        self.assertIn("left: kz_db-data", err)
        self.assertIn(f"{self.archives()[0]}/", err)
        self.assertTrue(self.marker.exists())
        self.assertIn(ENV_WARNING, err)
        self.assert_no_bare_start(out, err)
        self.assertFalse(any("up" in c for c in self.compose_calls))

    def test_any_failure_just_before_the_removal_deletes_nothing(self):
        with mock.patch.object(instance, "write_incomplete_marker",
                               side_effect=PermissionError("denied")):
            status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 1)
        self.assertIn("denied", err)
        self.assertIn("Nothing was deleted; kz is stopped", err)
        self.assertIn(ENV_WARNING, err)
        self.assert_untouched()

    def test_only_staging_volumes_make_no_archive(self):
        del self.volumes["kz_db-data"]
        self.volumes["kz_db-init"] = {"com.docker.compose.project": "kz"}
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 0, err)
        self.assertEqual(len(self.prompts), 2)
        self.assertEqual(self.archives(), [])
        self.assertFalse(any("-czf" in c for c in self.docker_calls))
        self.assertIn("Nothing to archive", out)
        self.assertEqual(self.removed_volumes()[0], ["kz_db-init"])

    def test_an_archive_directory_is_removed_however_its_making_fails(self):
        real = initialize.replace_module.archive_module.Destination.make

        def make(dest):
            real(dest)
            raise KeyboardInterrupt
        with mock.patch.object(initialize.replace_module.archive_module.Destination, "make",
                               make):
            status, _, err = self.replace("kz", "replace")
        self.assertEqual(status, 130, err)
        self.assertEqual(self.archives(), [])
        self.assertIn("nothing was changed", err)
        self.assertEqual(self.stops(), [])

    def test_replace_with_empty_set_notes_and_proceeds(self):
        # A run that removed the volumes and then failed: R is gone, and the marker is there.
        del self.volumes["kz_db-data"]
        self.running = []
        instance.write_incomplete_marker(self.inst, None, ["kz_db-data"], "--from /x")
        status, out, err = self.replace()
        self.assertEqual(status, 0, err)
        self.assertEqual(self.prompts, [])
        self.assertIn("nothing to replace", err)
        self.assertEqual(self.stops(), [])
        self.assertFalse(self.marker.exists())
        self.assertIn("Initialized kz.", out)

    # --- a marker an earlier run left ---------------------------------------------------------

    def created_volumes(self):
        return [c for c in self.docker_calls if c[:2] == ["volume", "create"]]

    def test_a_source_that_does_not_restore_every_removed_volume_is_refused(self):
        # The review's scenario: a --replace from a dump and a data directory removed both volumes
        # and its restore failed. A source with only the dump would make the other one empty, and
        # clear the marker, so the next start would run on it.
        del self.volumes["kz_db-data"]
        self.running = []
        instance.write_incomplete_marker(self.inst, None, ["kz_db-data", "kz_app-data"],
                                         "--from /x")
        before = self.marker.read_text()
        for args in (["--replace", "--no-archive"], ["--replace"], []):
            with self.subTest(args=args):
                self.docker_calls.clear()
                self.compose_calls.clear()
                status, out, err = self.initialize(args=args)
                self.assertEqual(status, 1)
                self.assertIn("kz_app-data", err)
                self.assertIn(str(self.marker), err)
                self.assertIn("Nothing was changed", err)
                self.assert_no_bare_start(out, err)
                self.assertEqual(self.prompts, [])
                self.assertEqual(self.created_volumes(), [])
                self.assertEqual(self.up_calls(), [])
                self.assertEqual(self.marker.read_text(), before)

    def test_a_source_that_restores_every_removed_volume_clears_the_marker(self):
        del self.volumes["kz_db-data"]
        self.running = []
        for args in (["--replace"], []):
            with self.subTest(args=args):
                instance.write_incomplete_marker(self.inst, None, ["kz_db-data"], "--from /x")
                status, out, err = self.initialize(args=args)
                self.assertEqual(status, 0, err)
                self.assertFalse(self.marker.exists())
                self.assertIn("Initialized kz.", out)
                # Made again by the restore; gone for the next case.
                del self.volumes["kz_db-data"]

    def test_an_older_marker_without_the_volume_list_is_refused(self):
        # Which volumes it removed can't be told, so any source might leave one empty.
        del self.volumes["kz_db-data"]
        self.running = []
        write(self.marker, "archive=none\ntime=2026-12-01T00:00:00Z\n")
        for args in (["--replace"], []):
            with self.subTest(args=args):
                status, out, err = self.initialize(args=args)
                self.assertEqual(status, 1)
                self.assertIn(str(self.marker), err)
                self.assertIn("which volumes", err)
                self.assertIn("Nothing was changed", err)
                self.assertEqual(self.created_volumes(), [])
                self.assertEqual(self.up_calls(), [])
                self.assertTrue(self.marker.exists())

    def test_a_change_during_the_planning_steps_is_refused(self):
        # The snapshot is taken before the sizing, the prepare hooks and the pulls: an edit while
        # they run (they can take minutes) is caught before the removal.
        write(self.tools / "services" / "db" / "restore" / "prepare", "")
        env = self.home / "kz" / "db.env"

        def changing_prepare():
            write(env, "TAG=prepare\n")
            return done()
        self.hooks["prepare"] = changing_prepare
        status, out, err = self.replace("kz", "replace")
        self.assertEqual(status, 1)
        self.assertIn("db.env changed since initialize started", err)
        self.assertIn("Nothing was deleted", err)
        self.assert_untouched()

        # The same during the sizing of the replaced volumes, before the prepare hooks (no
        # archive: the first case's directory is still there).
        self.hooks["prepare"] = lambda: done()
        real = self.fake_docker

        def changing_du(argv, **kwargs):
            if argv[1:2] == ["run"] and "du" in argv:
                write(env, "TAG=sizing\n")
            return real(argv, **kwargs)
        self.fake_docker = changing_du
        status, out, err = self.replace("kz", "replace", args=["--no-archive"])
        self.assertEqual(status, 1)
        self.assertIn("db.env changed since initialize started", err)
        self.assert_untouched()

    def test_replace_with_nothing_to_replace_refuses_a_running_instance(self):
        del self.volumes["kz_db-data"]
        self.running = ["c1"]
        status, out, err = self.replace()
        self.assertEqual(status, 1)
        self.assertIn("nothing to replace, but kz is running", err)
        self.assertIn("pihx kz stop", err)
        self.assertIn("Nothing was changed", err)
        self.assertEqual(self.prompts, [])
        self.assertEqual(self.stops(), [])
        self.assertFalse(any("up" in c for c in self.compose_calls))
        self.assertNotIn("Initialized", out)

    def test_sigterm_runs_cleanup(self):
        original = signal.getsignal(signal.SIGTERM)

        def terminated(restore):
            # Never the real default: it would end the test run.
            if signal.getsignal(signal.SIGTERM) in (signal.SIG_DFL, original):
                raise AssertionError("no SIGTERM handler installed")
            os.kill(os.getpid(), signal.SIGTERM)
        with mock.patch.object(initialize.Restore, "run", terminated):
            status, _, err = self.replace("kz", "replace")
        self.assertEqual(status, 130, err)
        # The cleanup ran: the restore's containers and new volumes are removed.
        self.assertIn(("down", "--timeout", "10"), self.compose_calls)
        self.assertNotIn("kz_db-data", self.volumes)
        self.assertTrue(self.marker.exists())
        self.assertEqual(signal.getsignal(signal.SIGTERM), original)

    def test_archive_to_inside_from_is_refused(self):
        inside = self.folder / "archive"
        for target in (self.folder, inside):
            with self.subTest(target=target):
                target.mkdir(exist_ok=True)
                self.set_env({"DISK_SPACE_FREE_KB": "100000000", "PIHX_TO": str(target)})
                status, _, err = self.replace("kz", "replace", args=[f"--archive-to={target}"])
                self.assertEqual(status, 1)
                self.assertIn("--archive-to", err)
                self.assertIn("--from", err)
                self.assertEqual(self.prompts, [])
                self.assert_untouched()


# InitializeCommandTest's own tests run in test_initialize, not again here.
for _name in [n for n in vars(test_initialize.InitializeCommandTest) if n.startswith("test_")]:
    if _name not in vars(ReplaceFlowTest):
        setattr(ReplaceFlowTest, _name, None)
