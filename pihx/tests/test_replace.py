"""initialize --replace's set, against this checkout's services (services/), with Compose's model
built from the instance's compose files here and Docker's volumes faked."""

import json
import os
import subprocess
from pathlib import Path
from unittest import mock

from pihx import compose, instance, services
from pihx.commands import CliError, initialize, replace
from pihx.tests.fixtures import TempDirTest, add_service, write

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
