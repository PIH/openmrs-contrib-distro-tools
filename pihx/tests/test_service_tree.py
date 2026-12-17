"""The services in this checkout (services/): every one loads, and they follow the conventions the
core and the other services rely on.

The container env convention: a service's containers get only its own env.defaults and its
<svc>.env (and what its compose file passes under `environment:`). instance.env holds
instance-wide values such as TZ, which a compose file passes explicitly. Another service's values
reach a container only through `environment:` or a with-file: services/<a>/with-<b>.yaml is added
to the compose files only when the instance has both a and b (after every service's compose.yaml,
before the instance's override files), so a service names another's variables in its own with-file,
never in the other service's files. env.defaults holds literal defaults, no references to other
variables."""

import os
import re
import unittest
from pathlib import Path

import yaml

from pihx import envfile, services

TOOLS = Path(__file__).resolve().parents[2]
SERVICES = services.all(TOOLS)
PLAIN_LINE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=[^\n]*")
# (A `$$` is a literal $, for the shell in the container.)
VARIABLE = re.compile(r"(?<!\$)\$\{([A-Za-z_][A-Za-z0-9_]*)([^}]*)\}")
# What pihx sets for Compose, and instance.env.defaults gives every instance.
PROVIDED = {"SERVICE_NAME", "PIHX_TOOLS", "PIHX_INSTANCE_DIR", "PIHX_INSTANCE", "PIHX_BACKUP_PLAN", "TZ"}


def compose(svc):
    return yaml.safe_load(svc.compose_file.read_text())


def containers(svc):
    return compose(svc)["services"].items()


def closure(name):
    """<name> and the services it requires, recursively."""
    found = []
    for n in [name] + SERVICES[name].manifest.requires:
        for c in (closure(n) if n != name else [name]):
            if c not in found:
                found.append(c)
    return found


class ServiceTreeTest(unittest.TestCase):
    def test_every_service_loads(self):
        self.assertEqual(
            set(SERVICES),
            {"openmrs-db", "openmrs", "openmrs-smoke-tests", "openhim", "openhim-advapacs-mediator",
             "advapacs-gateway", "modality-simulator", "biometrics", "sqlserver", "petl", "backups",
             "dhis2-db", "dhis2"})

    def test_manifests_follow_the_old_directives(self):
        self.assertEqual(SERVICES["openmrs-db"].manifest.setup, ["openmrs-db-accounts"])
        self.assertEqual(SERVICES["openmrs-db"].manifest.capture_env, ["OPENMRS_DB_OPT_", "OPENMRS_DB_ACCOUNT_"])
        self.assertEqual(SERVICES["openmrs"].manifest.capture_env, ["OMRS_EXTRA_"])
        self.assertEqual(SERVICES["openmrs"].manifest.requires, ["openmrs-db"])
        self.assertEqual(SERVICES["sqlserver"].manifest.setup, ["sqlserver-setup"])
        self.assertTrue(SERVICES["petl"].manifest.job)
        self.assertEqual([n for n, s in SERVICES.items() if s.manifest.job], ["petl"])

    def test_setup_names_are_containers_of_the_service(self):
        for name, svc in SERVICES.items():
            for setup in svc.manifest.setup:
                self.assertIn(setup, compose(svc)["services"], f"{name}: setup {setup}")

    def test_env_defaults_are_plain_key_value_lines(self):
        for name, svc in SERVICES.items():
            for number, line in enumerate((svc.dir / "env.defaults").read_text().splitlines(), 1):
                if line.strip() and not line.startswith("#"):
                    self.assertRegex(line, PLAIN_LINE, f"{name}/env.defaults:{number}")
                    value = line.split("=", 1)[1]
                    # literal only: a single-quoted `${...}` is for the application (e.g. PETL's
                    # ${user.timezone}), anything else would be a reference Compose expands
                    if not (value.startswith("'") and value.endswith("'")):
                        self.assertNotIn("$", value, f"{name}/env.defaults:{number}: a reference "
                                         "to another variable (defaults are literals)")
                    self.assertNotRegex(line, r"=\s*[\"']?\$\{[A-Za-z_]+:?[-?]",
                                        f"{name}/env.defaults:{number}: a ${{VAR:-default}} wrapper")

    def test_no_defaults_set_what_a_start_env_script_sets(self):
        start_values = {n for s in SERVICES.values() for e in s.manifest.start_env for n in e.sets}
        self.assertIn("OPENMRS_DB_FOUND_EMPTY", start_values)
        for name, svc in SERVICES.items():
            self.assertFalse(start_values & set(svc.defaults), name)

    def test_no_variable_is_defined_by_two_services(self):
        owner = {}
        for name, svc in SERVICES.items():
            for var in svc.defaults:
                self.assertNotIn(var, owner, f"{var} is defined by {owner.get(var)} and {name}")
                owner[var] = name
        instance_defaults = envfile.parse((TOOLS / "instance.env.defaults").read_text())
        self.assertEqual(list(instance_defaults), ["TZ"])
        self.assertFalse(set(instance_defaults) & set(owner))

    def test_each_container_has_its_service_defaults_and_instance_file(self):
        for name, svc in SERVICES.items():
            expected = [
                {"path": f"${{PIHX_TOOLS}}/services/{name}/env.defaults"},
                {"path": f"${{PIHX_INSTANCE_DIR}}/{name}.env", "required": False}]
            for container, spec in containers(svc):
                self.assertEqual(spec.get("env_file"), expected, f"{name}: {container}")

    def test_no_relative_paths(self):
        for name, svc in SERVICES.items():
            for container, spec in containers(svc):
                for volume in spec.get("volumes", []):
                    source = volume.split(":")[0] if isinstance(volume, str) else volume.get("source", "")
                    self.assertFalse(source.startswith((".", "~")),
                                     f"{name}: {container}: relative volume {volume} (Compose "
                                     "resolves it against the instance directory)")
                self.assertNotIn("build", spec, f"{name}: {container}")
                for entry in spec.get("env_file", []):
                    path = entry["path"] if isinstance(entry, dict) else entry
                    self.assertTrue(path.startswith(("${PIHX_TOOLS}/", "${PIHX_INSTANCE_DIR}/")),
                                    f"{name}: {container}: env_file {path}")

    def test_every_variable_has_a_default_or_says_what_happens_when_unset(self):
        """${VAR} alone is for variables the service's own defaults, those of a service it
        requires, instance.env.defaults or pihx give; the others use :- or :? (Compose blanks a
        bare unset one with only a warning)."""
        for name, svc in SERVICES.items():
            known = set(PROVIDED)
            for n in closure(name):
                known |= set(SERVICES[n].defaults)
            # (A bare reference is fine once the file requires the variable elsewhere.)
            known |= set(re.findall(r"\$\{([A-Za-z_][A-Za-z0-9_]*):\?", svc.compose_file.read_text()))
            files = [svc.compose_file, *svc.with_files.values()]
            lines = [(f, n, line) for f in files for n, line in enumerate(f.read_text().splitlines(), 1)]
            for file, number, line in lines:
                if line.lstrip().startswith("#"):
                    continue
                for var, rest in VARIABLE.findall(line):
                    if not rest:
                        self.assertIn(var, known, f"{file.name}:{number}: bare ${{{var}}} "
                                      "with no default in this service or one it requires")
                    else:
                        self.assertRegex(rest, r"^:[-?]", f"{file.name}:{number}: ${{{var}}}")

    def test_variables_without_a_default_keep_a_guard(self):
        """A value the instance must set stays out of env.defaults and is required (:?) in
        compose.yaml, so a missing one fails `docker compose config` with a message."""
        for name, svc in SERVICES.items():
            guarded = set(re.findall(r"\$\{([A-Za-z_][A-Za-z0-9_]*):\?", svc.compose_file.read_text()))
            self.assertFalse(guarded & set(svc.defaults), f"{name}: guarded and defaulted: "
                             f"{sorted(guarded & set(svc.defaults))}")
        self.assertEqual(
            {n: sorted(re.findall(r"\$\{([A-Za-z_][A-Za-z0-9_]*):\?", s.compose_file.read_text()))
             for n, s in SERVICES.items()} | {"x": []},
            {"openmrs-db": [], "openmrs": ["OPENMRS_IMAGE_NAME"], "openmrs-smoke-tests": [],
             "openhim": ["OPENHIM_PASSWORD"],
             "openhim-advapacs-mediator": ["ADVAPACS_MEDIATOR_ACCESSION_NUMBER_SYSTEM",
                                           "ADVAPACS_MEDIATOR_ADVAPACS_CLIENT_ID",
                                           "ADVAPACS_MEDIATOR_ADVAPACS_CLIENT_SECRET",
                                           "ADVAPACS_MEDIATOR_INBOUND_SECRET",
                                           "ADVAPACS_MEDIATOR_OPENHIM_INBOUND_CLIENT_PASSWORD",
                                           "ADVAPACS_MEDIATOR_OPENMRS_PASSWORD",
                                           "ADVAPACS_MEDIATOR_OPENMRS_USERNAME",
                                           "ADVAPACS_MEDIATOR_PATIENT_IDENTIFIER_SYSTEM",
                                           "ADVAPACS_MEDIATOR_PLACER_ORDER_NUMBER_SYSTEM",
                                           "OPENHIM_PASSWORD"],
             "advapacs-gateway": ["ADVAPACS_GATEWAY_ACCESS_KEY_ID", "ADVAPACS_GATEWAY_ACCESS_KEY_SECRET",
                                  "ADVAPACS_GATEWAY_REGION"],
             "modality-simulator": [],
             "biometrics": ["BIOMETRICS_LICENSE_BASE64"],
             "sqlserver": ["SQLSERVER_SA_PASSWORD"], "petl": ["PETL_MYSQL_PASSWORD"],
             "backups": ["BACKUP_ARCHIVE_PASSWORD", "PIHX_IMAGE_BACKUP_TOOLS"],
             "dhis2-db": ["DHIS2_DB_PASSWORD"],
             "dhis2": ["DHIS2_DB_PASSWORD", "DHIS2_DB_PASSWORD", "DHIS2_VERSION"], "x": []})

    def test_a_service_does_not_name_another_services_variables_outside_a_with_file(self):
        for name in ("openmrs-db", "sqlserver"):
            for f in (SERVICES[name].dir / "compose.yaml", SERVICES[name].dir / "env.defaults"):
                self.assertNotIn("PETL", f.read_text(), f"{f}: PETL belongs in petl/with-{name}.yaml")
        self.assertEqual(sorted(SERVICES["petl"].with_files), ["openmrs-db", "sqlserver"])

    def test_with_files_name_services_that_exist_and_add_only_to_their_services(self):
        for name, svc in SERVICES.items():
            for other, f in svc.with_files.items():
                self.assertIn(other, SERVICES, f)
                added = yaml.safe_load(f.read_text())["services"]
                for container in added:
                    self.assertIn(container, compose(SERVICES[other])["services"], f"{f}: {container}")

    def test_smoke_tests_clean_their_mounted_output_directory(self):
        """Maven's clean empties target/ (the output directory's mount), so a run doesn't reuse an
        older image's ChromeDriver; failing to remove the mount point itself mustn't fail the run."""
        spec = compose(SERVICES["openmrs-smoke-tests"])["services"]["openmrs-smoke-tests"]
        self.assertEqual(spec["environment"]["MAVEN_GOALS"].split(),
                         ["clean", "verify", "-Dmaven.clean.failOnError=false"])
        self.assertIn("${SMOKE_TESTS_OUTPUT_DIR}:/smoketests/target", spec["volumes"])

    def test_openmrs_waits_for_health_and_fails_on_unhealthy(self):
        labels = compose(SERVICES["openmrs"])["services"]["openmrs"]["labels"]
        self.assertEqual(labels["pihx.wait"], "fail-on-unhealthy")

    def test_container_names_are_the_instance_name_and_the_service(self):
        for name, svc in SERVICES.items():
            for container, spec in containers(svc):
                if container != "openmrs-smoke-tests":   # never had one: it's run, not kept
                    self.assertEqual(spec.get("container_name"), f"${{SERVICE_NAME}}-{container}",
                                     f"{name}: {container}")

    def test_scripts_the_compose_files_mount_exist(self):
        for name, svc in SERVICES.items():
            text = "".join(f.read_text() for f in [svc.compose_file, *svc.with_files.values()])
            for mounted in re.findall(r"\$\{PIHX_TOOLS\}/((?:services|utils)/[^:\s]+):", text):
                self.assertTrue((TOOLS / mounted).exists(), f"{name}: {mounted} doesn't exist")
                # A file in, or the whole of, its own scripts or server options directory, the
                # in-container library or the MySQL toolkit.
                self.assertTrue(f"{mounted}/".startswith((f"services/{name}/scripts/",
                                                          f"services/{name}/options/",
                                                          "utils/lib/in-container/", "utils/lib/mysql/")),
                                f"{name}: {mounted}")

    def test_every_service_says_what_happens_to_its_data(self):
        """A script runs in the backups container; none: nothing to back up; absent: not backed up
        (named in each run's log and status), so a new service can't go unbacked-up unnoticed."""
        self.assertEqual({n: s.manifest.backup for n, s in SERVICES.items()}, {
            "openmrs-db": "scripts/backup.sh", "openmrs": "scripts/backup.sh",
            "openhim": "scripts/backup.sh", "biometrics": "scripts/backup.sh",
            "sqlserver": "scripts/backup.sh",
            "petl": "none", "openmrs-smoke-tests": "none", "openhim-advapacs-mediator": "none",
            "modality-simulator": "none", "backups": "none", "advapacs-gateway": "none",
            "dhis2-db": "scripts/backup.sh", "dhis2": "scripts/backup.sh"})

    def test_a_backup_script_is_mounted_by_its_with_backups_file(self):
        """The backups service runs /opt/backup-services/<svc>/backup.sh for a service whose plan says
        script; the service's with-backups.yaml mounts its scripts directory there, with what it needs.
        So the manifest's script is always scripts/backup.sh."""
        for name, svc in SERVICES.items():
            backup = svc.manifest.backup
            if backup in (None, "none"):
                self.assertNotIn("backups", svc.with_files, name)
                continue
            self.assertTrue(os.access(svc.dir / backup, os.X_OK), f"{name}: {backup}")
            self.assertIn("backups", svc.with_files, f"{name} needs with-backups.yaml")
            spec = yaml.safe_load(svc.with_files["backups"].read_text())["services"]["backups"]
            self.assertEqual(backup, "scripts/backup.sh", name)
            self.assertIn(f"${{PIHX_TOOLS}}/services/{name}/scripts:/opt/backup-services/{name}:ro",
                          spec["volumes"], name)
            # Its data volumes only read-only: the backup never changes what it backs up. Except
            # these, each saying why in its with-backups.yaml: SQLite locks in its volume (and can't
            # read a WAL database read-only), and SQL Server writes its .bak into its volume.
            read_write = {"biometrics": "biometrics-data:", "sqlserver": "sqlserver-data:"}
            for volume in spec["volumes"]:
                if not volume.startswith("$") and not volume.startswith(read_write.get(name, "-")):
                    self.assertTrue(volume.endswith(":ro"), f"{name}: {volume}")

    def test_the_backups_service_mounts_its_jobs_and_runs_a_content_tagged_image(self):
        spec = compose(SERVICES["backups"])["services"]["backups"]
        self.assertTrue(spec["image"].startswith("${PIHX_IMAGE_BACKUP_TOOLS:?"), spec["image"])
        self.assertEqual(spec["pull_policy"], "missing")
        self.assertIn("${PIHX_TOOLS}/services/backups/scripts:/opt/backup:ro", spec["volumes"])
        self.assertIn("backups:/backups", spec["volumes"])
        self.assertEqual(spec["environment"]["BACKUP_PLAN"], "${PIHX_BACKUP_PLAN}")

    def test_the_backups_container_mounts_only_directories_of_the_tools_checkout(self):
        """It runs for months and reads its scripts on every job. git replaces a file it updates, and
        a container keeps the file it was started with, so a single-file mount would run old scripts
        after a deploy until the container restarted. A directory mount sees the update."""
        specs = [compose(SERVICES["backups"])["services"]["backups"]]
        for name, svc in SERVICES.items():
            if "backups" in svc.with_files:
                specs.append(yaml.safe_load(svc.with_files["backups"].read_text())["services"]["backups"])
        for spec in specs:
            for volume in spec["volumes"]:
                if volume.startswith("${PIHX_TOOLS}/"):
                    source = TOOLS / volume.split(":")[0][len("${PIHX_TOOLS}/"):]
                    self.assertTrue(source.is_dir(), volume)

    def test_restore_entries_are_named_after_their_service(self):
        restore = {name: [(r.names, r.overlay, r.after) for r in svc.manifest.restore]
                   for name, svc in SERVICES.items() if svc.manifest.restore}
        self.assertEqual(restore, {
            "openmrs-db": [
                (["openmrs-db.sql", "openmrs-db.sql.gz"], "restore/dump.yaml", None),
                (["openmrs-db.sql.7z", "openmrs-db.sql.zip"], "restore/dump-archive.yaml", None),
                (["openmrs-db.percona/", "openmrs-db.percona.7z", "openmrs-db.percona.zip",
                  "openmrs-db.percona.tar.gz", "openmrs-db.percona.tgz", "openmrs-db.percona.tar"],
                 "restore/percona.yaml", "restore/reset-accounts.yaml"),
                (["openmrs-db.datadir/"], "restore/datadir.yaml", "restore/reset-accounts.yaml"),
                (["openmrs-db.mysqlsh/", "openmrs-db.mysqlsh.tar"], "restore/mysqlsh.yaml", None),
                (["openmrs-db.mysqlsh.tar.gpg"], "restore/mysqlsh.yaml", "restore/mysqlsh-gpg.yaml")],
            "openmrs": [
                (["openmrs.7z", "openmrs.tar.gz", "openmrs.tgz", "openmrs.tar", "openmrs.zip"],
                 "restore/archive.yaml", None),
                (["openmrs/"], "restore/directory.yaml", None)],
            "biometrics": [(["biometrics.db.7z", "biometrics.db"], "restore/archive.yaml", None)],
            "openhim": [(["openhim.archive.7z", "openhim.archive"], "restore/archive.yaml", None)],
            "sqlserver": [(["sqlserver.7z"], "restore/archive.yaml", None)],
            "dhis2-db": [
                (["dhis2-db.sql", "dhis2-db.sql.gz"], "restore/dump.yaml", None),
                (["dhis2-db.sql.7z", "dhis2-db.sql.zip"], "restore/dump-archive.yaml", None)],
            "dhis2": [
                (["dhis2.7z", "dhis2.tar.gz", "dhis2.tgz", "dhis2.tar", "dhis2.zip"],
                 "restore/archive.yaml", None)]})
        for name, svc in SERVICES.items():
            for restore in svc.manifest.restore:
                for entry in restore.names:
                    self.assertRegex(entry, rf"^{re.escape(name)}(\.|/|$)", f"{name}: {entry}")

    def test_restore_overlays_name_their_containers_and_mount_what_exists(self):
        for name, svc in SERVICES.items():
            for overlay in svc.restore_overlays():
                data = services.read_overlay(overlay)
                text = overlay.read_text()
                for container, spec in data.get("services", {}).items():
                    if "image" in spec:
                        self.assertEqual(spec.get("container_name"),
                                         f"${{SERVICE_NAME}}-{container}", f"{overlay}: {container}")
                for mounted in re.findall(r"\$\{PIHX_TOOLS\}/([^:\s]+):", text):
                    self.assertTrue((TOOLS / mounted).is_file(), f"{overlay}: {mounted}")
                self.assertNotIn("DISTRO_TOOLS_UTILS_DIR", text, overlay)
                # Its service's own volumes, and the staging volumes it declares.
                declared, used = services.overlay_volumes(data)
                own = set((compose(svc).get("volumes") or {}).keys())
                self.assertLessEqual(used - declared, own, overlay)
                self.assertFalse(declared & own, overlay)

    def test_every_volume_is_external_and_named_as_compose_named_it(self):
        """So no `docker compose down -v` deletes data, and existing volumes keep working: pihx
        creates them (pihx/volumes.py). Only restore overlays' staging volumes are Compose's."""
        for name, svc in SERVICES.items():
            for volume, spec in (compose(svc).get("volumes") or {}).items():
                self.assertEqual(spec, {"external": True, "name": f"${{SERVICE_NAME}}_{volume}"},
                                 f"{name}: {volume}")
            for overlay in svc.restore_overlays():
                for volume, spec in (services.read_overlay(overlay).get("volumes") or {}).items():
                    self.assertFalse((spec or {}).get("external"), f"{overlay}: {volume}")

    def test_no_comment_directives_are_left(self):
        for name, svc in SERVICES.items():
            text = (svc.dir / "env.defaults").read_text()
            self.assertNotRegex(text, r"(?m)^# (container-env|setup-services|run-service|capture-env)")


if __name__ == "__main__":
    unittest.main()
