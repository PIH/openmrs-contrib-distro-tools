import contextlib
import dataclasses
import io
import json
import os
import subprocess
import unittest
from pathlib import Path
from unittest import mock

from pihx import compose, instance
from pihx.commands import CliError, initialize
from pihx.tests.fixtures import add_service, two_service_instance, write
from pihx.tests.test_instance_cmds import CommandTest, run


def done(stdout="", returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr="")


class InitializeTest(CommandTest):
    """The fixture checkout: db accepts db.sql, db.sql.gz (restore/dump.yaml) and db.datadir/
    (restore/datadir.yaml, then restore/reset.yaml); app accepts nothing."""

    def setUp(self):
        super().setUp()
        self.home, self.tools = two_service_instance(self.root)
        self.set_env({})
        self.inst = instance.open(self.home, "kz", tools=self.tools)

    def choose(self, *entries):
        return initialize.choose(self.inst, Path("/f"), list(entries))

    def assert_choice_error(self, entries, *fragments):
        with self.assertRaises(CliError) as raised:
            self.choose(*entries)
        for fragment in fragments:
            self.assertIn(fragment, str(raised.exception))


class ChooseTest(InitializeTest):
    def test_archive_names(self):
        for name, archive in [("db.7z", "archive.7z"), ("db.sql.7z", "archive.7z"),
                              ("x.zip", "archive.zip"), ("x.tar.gz", "archive.tar.gz"),
                              ("x.tgz", "archive.tar.gz"), ("x.tar", "archive.tar"),
                              ("x.tar.gpg", "archive.tar.gpg"),
                              ("x.sql", None), ("x.sql.gz", None), ("x", None)]:
            with self.subTest(name=name):
                self.assertEqual(initialize.archive_name_for(name), archive)

    def test_an_entry_is_matched_to_its_service(self):
        [choice] = self.choose(("db.sql.gz", "file"))
        self.assertEqual(choice.service.name, "db")
        self.assertEqual(choice.restore.overlay, "restore/dump.yaml")
        self.assertEqual(choice.path, Path("/f/db.sql.gz"))

    def test_a_directory_entry_is_named_without_its_slash(self):
        [choice] = self.choose(("db.datadir", "dir"))
        self.assertEqual(choice.restore.after, "restore/reset.yaml")
        # A link the host resolves can't be told apart here: its name decides.
        [choice] = self.choose(("db.datadir", None))
        self.assertEqual(choice.entry, "db.datadir")

    def test_an_entry_of_the_wrong_kind_is_an_error(self):
        self.assert_choice_error([("db.datadir", "file")], "db.datadir", "a directory")
        self.assert_choice_error([("db.sql", "dir")], "db.sql", "a file")

    def test_two_entries_for_one_service_is_an_error(self):
        self.assert_choice_error([("db.sql", "file"), ("db.datadir", "dir")],
                                 "db.datadir", "db.sql", "db")

    def test_a_backup_run_s_log_is_ignored(self):
        """A run directory of the backups service (copy-backup, or downloaded) restores as it is."""
        [choice] = self.choose(("db.sql.gz", "file"), ("backup.log", "file"))
        self.assertEqual(choice.service.name, "db")
        self.assert_choice_error([("backup.log", "dir")], "backup.log", "no service")

    def test_an_entry_for_no_service_is_an_error(self):
        self.assert_choice_error([("db.sql", "file"), ("notes.txt", "file")], "notes.txt",
                                 "no service")

    def test_an_entry_for_a_service_the_instance_lacks_is_an_error(self):
        add_service(self.tools, "cache", "description: c\nrestore:\n"
                    "  - names: [cache.tar]\n    overlay: restore/x.yaml\n",
                    files=["restore/x.yaml"])
        self.assert_choice_error([("cache.tar", "file")], "cache.tar", "cache", "isn't part of kz")

    def test_a_service_without_an_entry_starts_empty(self):
        self.assertEqual(self.choose(), [])

    def test_restore_variables(self):
        choices = self.choose(("db.sql", "file"))
        self.assertEqual(initialize.restore_variables(choices),
                         {"DB_RESTORE_PATH": "/f/db.sql", "DB_RESTORE_NAME": "db.sql"})
        (self.tools / "services" / "db" / "service.yaml").write_text(
            "description: d\nrestore:\n  - names: [db.percona.7z]\n"
            "    overlay: restore/dump.yaml\n")
        (self.home / "kz" / "app.env").unlink()
        add_service(self.tools, "my-app", "description: a\nrestore:\n"
                    "  - names: [my-app/]\n    overlay: restore/x.yaml\n",
                    files=["restore/x.yaml"])
        write(self.home / "kz" / "my-app.env", "")
        self.inst = instance.open(self.home, "kz", tools=self.tools)
        choices = self.choose(("db.percona.7z", "file"), ("my-app", "dir"))
        self.assertEqual(initialize.restore_variables(choices), {
            "DB_RESTORE_PATH": "/f/db.percona.7z", "DB_RESTORE_NAME": "db.percona.7z",
            "DB_RESTORE_ARCHIVE": "archive.7z",
            "MY_APP_RESTORE_PATH": "/f/my-app", "MY_APP_RESTORE_NAME": "my-app"})

    def test_referenced_variables(self):
        overlay = write(self.root / "o.yaml",
                        "services:\n  x:\n    image: ${P7ZIP_IMAGE:?must be set}\n"
                        "    environment:\n      - ARCHIVE_PASSWORD\n      - NAME=${DB_RESTORE_NAME}\n"
                        "    command: [sh, -c, 'echo $$NOT_THIS ${OWNER-x}']\n"
                        "  y:\n    environment: {MAPPED: null, SET: '1'}\n")
        self.assertEqual(initialize.referenced_variables(overlay),
                         {"P7ZIP_IMAGE", "ARCHIVE_PASSWORD", "DB_RESTORE_NAME", "OWNER", "MAPPED"})


class ToolImagesTest(InitializeTest):
    def test_every_image_variable_is_read_including_a_versioned_one(self):
        write(self.tools / "utils" / "lib" / "images.sh",
              "# PERCONA_IMAGE=commented\nALPINE_IMAGE=alpine:3.21\nPERCONA_IMAGE=p:2.4\n"
              "PERCONA_IMAGE_84=percona/percona-xtrabackup:8.4\nNOT_AN_IMAGE_NAME=x\n")
        self.assertEqual(initialize.tool_images(self.inst), {
            "ALPINE_IMAGE": "alpine:3.21", "PERCONA_IMAGE": "p:2.4",
            "PERCONA_IMAGE_84": "percona/percona-xtrabackup:8.4"})


class CheckSpaceTest(InitializeTest):
    """check_space as plain initialize calls it, and with --replace's arguments."""

    def setUp(self):
        super().setUp()
        self.choices = self.choose(("db.sql", "file"))
        self.images = {"ALPINE_IMAGE": "alpine:3.21"}
        self.size, self.df = "2048\n", ""
        # Entries whose size can't be told: their paths.
        self.unknown = set()
        self.runs = []

    def fake_docker(self, argv, **kwargs):
        self.runs.append(argv[1:])
        if "df" in argv:
            return done(self.df)
        if any(f'"source={p}"' in a for p in self.unknown for a in argv):
            return done("x\n")
        return done(self.size)

    def check(self, **replace_args):
        err = io.StringIO()
        with mock.patch.object(initialize.subprocess, "run", self.fake_docker), \
                contextlib.redirect_stderr(err):
            initialize.check_space({}, self.images, self.choices, **replace_args)
        return err.getvalue()

    def test_without_the_new_arguments_it_behaves_as_before(self):
        self.set_env({"DISK_SPACE_FREE_KB": "2000"})
        with self.assertRaises(CliError) as raised:
            self.check()
        self.assertEqual(str(raised.exception),
                         "not enough disk space on Docker's volumes: restoring the instance's "
                         "volumes needs about 2.0M (plus 10%), and 2.0M is free. Free up space, "
                         "or set SKIP_DISK_SPACE_CHECK=true to go ahead anyway.")
        self.set_env({"DISK_SPACE_FREE_KB": "3000"})
        self.assertEqual(self.check(), "Disk space: restoring the instance's volumes needs about "
                                       "2.0M; 2.9M free on Docker's volumes.\n")
        # Measured in a container on Docker's volumes when not given.
        self.set_env({})
        self.df = ("Filesystem 1024-blocks Used Available Capacity Mounted on\n"
                   "/dev/sda1 100 1 1000 1% /v\n")
        with self.assertRaises(CliError):
            self.check()
        self.assertIn(["run", "--rm", "-v", "/v", "alpine:3.21", "df", "-Pk", "/v"], self.runs)
        self.size = "x\n"
        self.assertEqual(self.check(), "warning: couldn't estimate the disk space restoring the "
                                       "instance's volumes needs; not checked.\n")

    def test_an_entry_without_an_estimate_needs_its_replaced_volumes_size(self):
        self.unknown = {self.choices[0].path}
        self.set_env({"DISK_SPACE_FREE_KB": "3000"})
        with self.assertRaises(CliError) as raised:
            self.check(minimum_kb={"db": 4096})
        self.assertIn("needs about 4.0M", str(raised.exception))
        self.set_env({"DISK_SPACE_FREE_KB": "5000"})
        self.assertIn("warning: couldn't estimate the disk space db's entry needs; counting the "
                      "size of its replaced volumes instead.", self.check(minimum_kb={"db": 4096}))

    def test_an_archives_staging_copy_is_counted_on_top_of_its_replaced_volumes_size(self):
        # A 2.0M archive: 2.0M staged, then 2.0M imported, but the replaced volumes held 4.0M, so
        # the import is counted as 4.0M, and the staging copy still on disk is added: 6.0M.
        self.choices = [dataclasses.replace(self.choices[0], entry="db.tar",
                                            path=Path("/f/db.tar"))]
        self.set_env({"DISK_SPACE_FREE_KB": "5000"})
        with self.assertRaises(CliError) as raised:
            self.check(minimum_kb={"db": 4096})
        self.assertIn("needs about 6.0M", str(raised.exception))
        # Without --replace, as before: twice the archive's contents.
        self.assertIn("needs about 4.0M", self.check())

    def test_an_entry_with_neither_an_estimate_nor_a_minimum_still_checks_the_others(self):
        # A second service's entry, whose size can't be told, and with no volume replaced.
        app = next(s for s in self.inst.services if s.name == "app")
        other = dataclasses.replace(self.choices[0], service=app, path=Path("/f/app.tar"))
        self.choices.append(other)
        self.unknown = {other.path}
        self.set_env({"DISK_SPACE_FREE_KB": "3000"})
        with self.assertRaises(CliError) as raised:
            self.check(minimum_kb={"db": 4096})
        self.assertIn("needs about 4.0M", str(raised.exception))
        self.set_env({"DISK_SPACE_FREE_KB": "5000"})
        self.assertIn("warning: couldn't estimate the disk space app's entry needs; not counted.",
                      self.check(minimum_kb={"db": 4096}))


class FromDirectoryTest(InitializeTest):
    def test_the_launchers_resolved_directory_is_used(self):
        folder = self.root / "elsewhere"
        folder.mkdir()
        self.set_env({"PIHX_FROM": str(folder)})
        self.assertEqual(initialize.from_folder("./typed"), folder)

    def test_a_relative_directory_resolves_against_the_callers_directory(self):
        folder = self.home / "runs" / "one"
        folder.mkdir(parents=True)
        self.set_env({"PIHX_CWD": str(self.home / "runs")})
        self.assertEqual(initialize.from_folder("./one"), folder)

    def test_a_directory_outside_the_mounted_paths_is_an_error(self):
        with self.assertRaises(CliError) as raised:
            initialize.from_folder("/")
        self.assertIn("bin/pihx", str(raised.exception))

    def test_a_missing_directory_is_an_error(self):
        with self.assertRaises(CliError) as raised:
            initialize.from_folder(str(self.home / "nosuch"))
        self.assertIn("isn't a directory", str(raised.exception))


class InitializeCommandTest(InitializeTest):
    def setUp(self):
        super().setUp()
        self.docker_calls = []
        self.existing_volumes = set()
        self.failing_listings = 0
        self.hooks, self.hook_envs, self.compose_envs = {}, {}, []
        # What `compose ps -a -q <service>` lists: none, unless a test names one.
        self.container_ids = {}
        self.failing_up = False
        # db's own container mounts db-data; a shared, external volume isn't the instance's.
        self.config = {"services": {"db": {"volumes": [
            {"type": "volume", "source": "db-data", "target": "/d"},
            {"type": "volume", "source": "backups", "target": "/b"},
            {"type": "bind", "source": "/x", "target": "/x"}]}},
            "volumes": {"db-data": {"name": "kz_db-data"},
                        "backups": {"name": "backups", "external": True}}}
        self.folder = write(self.home / "run" / "db.sql", "").parent
        write(self.tools / "utils" / "lib" / "images.sh", "ALPINE_IMAGE=alpine:3.21\n")

    def fake_docker(self, argv, **kwargs):
        self.docker_calls.append(argv[1:] if argv[0] == "docker" else argv)
        if argv[0] != "docker":
            hook = Path(argv[0]).name
            self.hook_envs[hook] = kwargs.get("env", {})
            return self.hooks.get(hook, lambda: done())()
        if argv[1:3] == ["volume", "inspect"]:
            return done(returncode=0 if argv[3] in self.existing_volumes else 1)
        if argv[1:3] == ["volume", "ls"]:
            if self.failing_listings:
                self.failing_listings -= 1
                return done(returncode=1)
            names = self.existing_volumes
            if "label=com.docker.compose.project=kz" in argv:
                names = {n for n in names if n.startswith("kz_")}
            return done("".join(f"{n}\n" for n in sorted(names)))
        return done()

    def run_pihx(self, *argv):
        def fake_run(compose_self, *args, **kwargs):
            self.compose_calls.append(args)
            self.compose_envs.append(compose_self.environment())
            if "config" in args:
                return done(json.dumps(self.config))
            if "ps" in args:
                return done(self.container_ids.get(args[-1], ""))
            if "up" in args and self.failing_up:
                raise compose.ComposeError()
            return done()
        with mock.patch.object(compose.Compose, "run", fake_run), \
                mock.patch.object(initialize.subprocess, "run", self.fake_docker):
            return run(list(argv))

    def up_calls(self):
        return [c for c in self.compose_calls if "up" in c]

    def test_a_source_is_required_and_only_one(self):
        for argv in ([], ["--from", "a", "--from-image", "b"], ["--from"], ["--other"]):
            with self.subTest(argv=argv):
                status, _, err = self.run_pihx("kz", "initialize", *argv)
                self.assertEqual(status, 2, err)
                self.assertEqual(self.compose_calls, [])

    def test_an_existing_volume_of_a_restoring_service_is_refused(self):
        # Not one the overlay names: the dump overlay only adds a file to the db container.
        for existing in ("kz_db-data", "kz_db-init"):
            with self.subTest(existing=existing):
                (self.tools / "services" / "db" / "restore" / "dump.yaml").write_text(
                    "services:\n  db: {}\n  unpack:\n    volumes: [db-init:/t]\n"
                    "volumes:\n  db-init:\n")
                self.existing_volumes = {existing, "backups"}
                status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
                self.assertEqual(status, 1)
                self.assertIn(f"{existing} already exists", err)
                self.assertIn("--replace", err)
                self.assertNotIn("destroy", err)
                self.assertEqual(self.up_calls(), [])

    def test_an_external_volume_is_not_refused(self):
        self.existing_volumes = {"backups"}
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertEqual(len(self.up_calls()), 1)

    def test_prepare_gives_values_for_this_run_and_a_failing_hook_names_its_service(self):
        write(self.tools / "services" / "db" / "restore" / "prepare", "")
        self.hooks["prepare"] = lambda: done("DB_OWNER=1:2\n\n")
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertEqual(self.compose_envs[-1]["DB_OWNER"], "1:2")
        # The hook gets the script environment and the instance's values.
        self.assertEqual(self.hook_envs["prepare"]["PIHX_INSTANCE"], "kz")
        self.assertEqual(self.hook_envs["prepare"]["DB_PASSWORD"], "secret $x")
        for result, fragment in [(done(returncode=3), "db: restore/prepare failed (exit 3)"),
                                 (done("not a value\n"), "printed a malformed line"),
                                 (done("BAD NAME=s3cret\n"), "printed a malformed line")]:
            with self.subTest(fragment=fragment):
                self.compose_calls.clear()
                self.hooks["prepare"] = lambda: result
                status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
                self.assertEqual(status, 1)
                self.assertIn(fragment, err)
                self.assertNotIn("not a value", err)
                self.assertNotIn("BAD NAME", err)
                self.assertNotIn("s3cret", err)
                self.assertEqual(self.up_calls(), [])

    def test_prepare_readies_only_the_images_the_overlays_name_and_passes_their_references(self):
        write(self.tools / "services" / "db" / "restore" / "prepare", "")
        write(self.tools / "images" / "backup-tools" / "Dockerfile", "FROM alpine\n")
        overlay = self.tools / "services" / "db" / "restore" / "dump.yaml"
        # No image of this repo in the overlay: nothing is readied, and the hook gets no reference.
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertNotIn("PIHX_IMAGE_BACKUP_TOOLS", self.hook_envs["prepare"])
        # One that names it: made ready before the hook runs, and its reference is the hook's.
        overlay.write_text("services:\n  db:\n    image: ${PIHX_IMAGE_BACKUP_TOOLS:?}\n")
        with mock.patch.object(initialize.images_module, "ensure_named") as ensure, \
                mock.patch.object(initialize.images_module, "_tag", return_value="abc123"):
            status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        ensure.assert_called_once()
        self.assertEqual(self.hook_envs["prepare"]["PIHX_IMAGE_BACKUP_TOOLS"],
                         "partnersinhealth/backup-tools:abc123")

    def test_an_image_that_cant_be_made_ready_fails_before_the_hook_runs(self):
        write(self.tools / "services" / "db" / "restore" / "prepare", "")
        self.hook_envs.clear()
        error = initialize.images_module.ImageError("couldn't pull x")
        with mock.patch.object(initialize.images_module, "ensure_named", side_effect=error):
            status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("couldn't pull x. Nothing was changed.", err)
        self.assertNotIn("prepare", self.hook_envs)
        self.assertEqual(self.up_calls(), [])

    def test_a_failing_finish_is_cleaned_up_like_a_failed_restore(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        db_env = self.home / "kz" / "db.env"
        before = db_env.read_text()

        def finish():
            db_env.write_text(before + "WRITTEN=1\n")
            write(self.home / "kz" / "new.env", "")
            self.existing_volumes = {"kz_db-data"}
            return done(returncode=1)
        self.hooks["finish"] = finish
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("db: restore/finish failed (exit 1)", err)
        self.assertEqual(db_env.read_text(), before)
        self.assertFalse((self.home / "kz" / "new.env").exists())
        # Not the services' own stop_grace_period: a database still importing would wait it out.
        self.assertEqual(self.compose_calls[-1], ("down", "--timeout", "10"))

    def test_a_volume_left_after_a_failure_is_named_with_the_command_to_remove_it(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")

        def finish():
            self.existing_volumes = {"kz_db-init"}
            return done(returncode=1)
        self.hooks["finish"] = finish
        (self.tools / "services" / "db" / "restore" / "dump.yaml").write_text(
            "services:\n  unpack:\n    volumes: [db-init:/t]\nvolumes:\n  db-init:\n")
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("Couldn't remove kz_db-init (db-init holds a full copy", err)
        self.assertIn("'docker volume rm kz_db-init' before retrying", err)
        self.assertNotIn("destroy", err)

    def removed_volumes(self):
        return [c[2:] for c in self.docker_calls if c[:2] == ["volume", "rm"]]

    def test_a_failure_removes_only_volumes_shown_to_be_new(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        self.existing_volumes = {"kz_petl-data"}

        def finish():
            self.existing_volumes = {"kz_petl-data", "kz_db-data"}
            return done(returncode=1)
        self.hooks["finish"] = finish
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1, err)
        self.assertEqual(self.removed_volumes(), [["kz_db-data"]])

    def test_a_failed_listing_before_the_restore_removes_nothing(self):
        self.existing_volumes = {"kz_petl-data", "kz_sqlserver-data"}
        # The first listing (the existence check) works; the snapshot's fails.
        self.failing_listings = 1
        real = initialize.Restore.refuse_existing_volumes

        def refuse(restore):
            self.failing_listings = 0
            real(restore)
            self.failing_listings = 1
        with mock.patch.object(initialize.Restore, "refuse_existing_volumes", refuse):
            status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("couldn't list Docker's volumes", err)
        self.assertEqual(self.removed_volumes(), [])
        self.assertEqual(self.up_calls(), [])

    def test_a_failed_listing_after_a_failure_removes_only_the_staging_volumes(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        (self.tools / "services" / "db" / "restore" / "dump.yaml").write_text(
            "services:\n  unpack:\n    volumes: [db-init:/t]\nvolumes:\n  db-init:\n")
        self.existing_volumes = {"kz_petl-data"}

        def finish():
            self.existing_volumes = {"kz_petl-data", "kz_db-init"}
            self.failing_listings = 1
            return done(returncode=1)
        self.hooks["finish"] = finish
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("removing only the restore's staging volumes", err)
        self.assertIn("'docker volume ls --filter label=pihx.instance=kz'", err)
        self.assertNotIn("destroy", err)
        self.assertEqual(self.removed_volumes(), [["kz_db-init"]])

    def test_a_failed_listing_refuses_before_anything_is_made(self):
        self.failing_listings = 1
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("couldn't list Docker's volumes", err)
        self.assertEqual(self.removed_volumes(), [])
        self.assertEqual(self.up_calls(), [])

    def test_plain_initialize_still_refuses_before_checks(self):
        # M1: without --replace, an existing volume is refused before any check, hook or pull.
        self.existing_volumes = {"kz_db-data"}
        with mock.patch.object(initialize, "check_entries") as check_entries, \
                mock.patch("builtins.input") as typed:
            status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("kz_db-data already exists", err)
        check_entries.assert_not_called()
        typed.assert_not_called()
        self.assertEqual(self.up_calls(), [])

    def test_plain_initialize_clears_a_marker_on_success(self):
        # Finishing what an initialize --replace left: its volumes are gone, so no --replace.
        # The dump's restore runs db, which mounts db-data: every volume the marker records.
        write(self.tools / "services" / "db" / "restore" / "dump.yaml", "services:\n  db: {}\n")
        marker = write(self.home / "kz" / ".initialize-incomplete",
                       "archive=none\ntime=2026-12-01T00:00:00Z\nvolumes=kz_db-data\n"
                       "source=--from /x\n")
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertFalse(marker.exists())

    def test_plain_initialize_refuses_a_marker_whose_volumes_it_does_not_restore(self):
        write(self.tools / "services" / "db" / "restore" / "dump.yaml", "services:\n  db: {}\n")
        marker = write(self.home / "kz" / ".initialize-incomplete",
                       "archive=none\ntime=2026-12-01T00:00:00Z\nvolumes=kz_app-data,kz_db-data\n"
                       "source=--from /x\n")
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("kz_app-data", err)
        self.assertEqual(self.up_calls(), [])
        self.assertFalse(any(c[:2] == ["volume", "create"] for c in self.docker_calls))
        self.assertTrue(marker.exists())

    def test_an_empty_directory_is_an_error(self):
        (self.home / "empty").mkdir()
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.home / "empty"))
        self.assertEqual(status, 1)
        self.assertIn("nothing to restore", err)


class ExternalVolumesTest(InitializeCommandTest):
    """The services' volumes are external: initialize refuses an existing one of a restored
    service, creates the missing ones (labelled) before its first `up`, and after a failure removes
    exactly those it created."""

    def setUp(self):
        super().setUp()
        self.config["volumes"] = {
            "db-data": {"name": "kz_db-data", "external": True},
            # Another service's.
            "petl-data": {"name": "kz_petl-data", "external": True},
            "backups": {"name": "backups", "external": True}}
        self.ups_at_create = []

    def fake_docker(self, argv, **kwargs):
        if argv[1:3] == ["volume", "create"]:
            self.docker_calls.append(argv[1:])
            # How many `up`s had run when it was created.
            self.ups_at_create.append(len(self.up_calls()))
            self.existing_volumes = self.existing_volumes | {argv[-1]}
            return done()
        if argv[1:3] == ["volume", "rm"]:
            self.existing_volumes = self.existing_volumes - set(argv[3:])
        return super().fake_docker(argv, **kwargs)

    def creates(self):
        return [c[-1] for c in self.docker_calls if c[:2] == ["volume", "create"]]

    def test_an_existing_external_volume_of_a_restored_service_is_refused(self):
        self.existing_volumes = {"kz_db-data"}
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("kz_db-data already exists", err)
        self.assertEqual(self.creates(), [])
        self.assertEqual(self.removed_volumes(), [])
        self.assertEqual(self.up_calls(), [])

    def test_the_missing_volumes_are_created_labelled_before_the_first_up(self):
        self.existing_volumes = {"backups", "kz_petl-data"}
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertEqual([c for c in self.docker_calls if c[:2] == ["volume", "create"]],
                         [["volume", "create", "--label", "pihx.instance=kz", "kz_db-data"]])
        self.assertEqual(self.ups_at_create, [0])
        self.assertEqual(len(self.up_calls()), 1)
        self.assertEqual(self.removed_volumes(), [])

    def test_a_failure_removes_exactly_the_volumes_it_created(self):
        write(self.tools / "services" / "db" / "restore" / "finish", "")
        self.hooks["finish"] = lambda: done(returncode=1)
        for existing, removed in (({"backups"}, ["kz_db-data", "kz_petl-data"]),
                                  ({"backups", "kz_petl-data"}, ["kz_db-data"])):
            with self.subTest(existing=existing):
                self.docker_calls.clear()
                self.existing_volumes = set(existing)
                status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
                self.assertEqual(status, 1)
                self.assertIn("db: restore/finish failed", err)
                self.assertEqual(self.removed_volumes(), [removed])
                self.assertEqual(self.existing_volumes, existing)

    def test_a_volume_that_cannot_be_created_removes_those_created_before_it(self):
        self.existing_volumes = {"backups"}
        real = self.fake_docker

        def failing(argv, **kwargs):
            if argv[1:3] == ["volume", "create"] and argv[-1] == "kz_petl-data":
                self.docker_calls.append(argv[1:])
                return done(returncode=1)
            return real(argv, **kwargs)
        self.fake_docker = failing
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("couldn't create the volume kz_petl-data", err)
        self.assertEqual(self.removed_volumes(), [["kz_db-data"]])
        self.assertEqual(self.up_calls(), [])


class RunOnceFakes:
    """Fakes for a restore with a run-once container (no healthcheck), load-x, whose log holds a
    restore line and a row."""

    LOG = "pihx-restore: Loading x\nrow 42 secret\n"

    def setUp(self):
        super().setUp()
        self.existing_volumes = {"backups"}
        (self.tools / "services" / "db" / "restore" / "dump.yaml").write_text(
            "services:\n  load-x: {}\n")
        self.container_ids = {"load-x": "cid1\n"}
        self.exit_code = 0
        self.followed = []

    def fake_docker(self, argv, **kwargs):
        if argv[1:2] == ["inspect"] and "{{.State.Status}}" in argv:
            return done("exited\n")
        if argv[1:2] == ["inspect"]:
            return done("\n")
        if argv[1:2] == ["wait"]:
            return done(f"{self.exit_code}\n")
        if argv[1:2] == ["logs"]:
            self.docker_calls.append(argv[1:])
            return done(self.LOG)
        return super().fake_docker(argv, **kwargs)

    def fake_popen(self, argv, **kwargs):
        self.followed.append(argv)
        process = mock.MagicMock()
        process.__enter__.return_value = process
        process.stdout = io.StringIO(self.LOG)
        process.returncode = 0
        process.wait.return_value = 0
        return process

    def run_pihx(self, *argv):
        with mock.patch.object(initialize.subprocess, "Popen", self.fake_popen):
            return super().run_pihx(*argv)

    def log(self):
        return self.home / "kz" / "initialize-load-x.log"


class RunOnceContainerTest(RunOnceFakes, InitializeCommandTest):
    """A run-once restore container: only its RESTORE_MESSAGE lines are printed, and its whole log
    is kept, as for a healthchecked one."""

    def test_a_run_once_container_shows_only_its_restore_lines(self):
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertEqual(self.followed, [["docker", "logs", "-f", "cid1"]])
        self.assertIn("load-x: Loading x", err)
        self.assertNotIn("row 42 secret", err)

    def test_a_run_once_container_s_log_is_kept_owner_only(self):
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 0, err)
        self.assertEqual(self.log().stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.log().read_text(), self.LOG)

    def test_a_failed_run_once_container_names_its_log(self):
        self.exit_code = 3
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("load-x failed (exit 3)", err)
        self.assertIn("initialize-load-x.log", err)
        self.assertNotIn("row 42 secret", err)
        self.assertEqual(self.log().read_text(), self.LOG)

    def test_a_failed_dependency_that_stops_up_names_its_log_not_compose_s_tail(self):
        # `up` waits for a run-once container another depends on (an extract before a load), and
        # fails with it.
        self.failing_up, self.exit_code = True, 3
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("load-x: Loading x", err)
        self.assertIn("load-x failed (exit 3)", err)
        self.assertIn("initialize-load-x.log", err)
        self.assertNotIn("row 42 secret", err)
        self.assertEqual([c for c in self.compose_calls if "logs" in c], [])


class FailedRestoreLogsTest(RunOnceFakes, InitializeCommandTest):
    """When a restore fails, every restore container that started keeps its log before `down`
    removes it: db (healthchecked) is the server a run-once loader, load-x, runs against."""

    DB_LOG = "db: out of memory\nrow 7 secret\n"

    def setUp(self):
        super().setUp()
        (self.tools / "services" / "db" / "restore" / "dump.yaml").write_text(
            "services:\n  db: {}\n  load-x: {}\n")
        self.container_ids = {"db": "cid2\n", "load-x": "cid1\n"}
        self.db_state = "exited"

    def fake_docker(self, argv, **kwargs):
        if argv[1:2] == ["inspect"] and argv[-1] == "cid2":
            if "{{.State.Status}}" in argv:
                return done(f"{self.db_state}\n")
            return done("CMD-SHELL\n")
        if argv[1:2] == ["logs"] and argv[-1] == "cid2":
            self.docker_calls.append(argv[1:])
            self.db_log_errors = kwargs.get("errors")
            self.down_before_db_log = any("down" in c for c in self.compose_calls)
            return done(self.DB_LOG)
        return super().fake_docker(argv, **kwargs)

    def db_log(self):
        return self.home / "kz" / "initialize-db.log"

    def test_a_failed_load_keeps_the_server_s_log(self):
        self.exit_code = 1
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("load-x failed (exit 1)", err)
        self.assertIn("initialize-db.log", err)
        self.assertNotIn("row 7 secret", err)
        self.assertEqual(self.db_log().read_text(), self.DB_LOG)
        self.assertEqual(self.db_log().stat().st_mode & 0o777, 0o600)
        # A log with bytes that aren't UTF-8 is kept, not an error that hides the load's.
        self.assertEqual(self.db_log_errors, "replace")
        # Kept before `down` removes the containers.
        self.assertFalse(self.down_before_db_log)
        self.assertTrue(any("down" in c for c in self.compose_calls))

    def test_a_failed_up_keeps_every_started_container_s_log_and_prints_none(self):
        self.failing_up = True
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertIn("initialize-db.log", err)
        self.assertIn("initialize-load-x.log", err)
        self.assertNotIn("row 7 secret", err)
        self.assertNotIn("row 42 secret", err)
        self.assertEqual(self.db_log().read_text(), self.DB_LOG)
        self.assertEqual([c for c in self.compose_calls if "logs" in c], [])

    def test_a_container_never_started_has_no_log_kept(self):
        self.failing_up, self.db_state = True, "created"
        status, _, err = self.run_pihx("kz", "initialize", "--from", str(self.folder))
        self.assertEqual(status, 1)
        self.assertFalse(self.db_log().exists())
        self.assertNotIn("initialize-db.log", err)


class SeedPullTest(InitializeTest):
    """--from-image pulls a seed that isn't here; with --pull, one that is too, so a copy from an
    earlier run doesn't stand in for a newer one. The restore itself is faked."""

    def setUp(self):
        super().setUp()
        self.docker_calls = []
        self.pull_returncode = 0

    def restore(self, here, pull=False):
        """restore_image, the seed here or not. Returns (error or None, stderr)."""
        def fake_docker(argv, **kwargs):
            self.docker_calls.append(argv[1:])
            if argv[1:3] == ["image", "inspect"]:
                return done(returncode=0 if here else 1)
            if argv[1] == "pull":
                return done(returncode=self.pull_returncode)
            return done()
        folder = self.home / "kz" / ".seed-x"
        folder.mkdir(parents=True, exist_ok=True)
        error, err = None, io.StringIO()
        with mock.patch.object(initialize.subprocess, "run", fake_docker), \
                mock.patch.object(initialize, "_copy_seed", return_value=folder), \
                mock.patch.object(initialize, "restore_folder"), contextlib.redirect_stderr(err):
            try:
                initialize.restore_image(self.inst, "seed", pull=pull)
            except CliError as e:
                error = e
        return error, err.getvalue()

    def pulls(self):
        return [c[1:] for c in self.docker_calls if c[0] == "pull"]

    def removed(self):
        return [c[2:] for c in self.docker_calls if c[:2] == ["image", "rm"]]

    def test_a_seed_here_is_used_as_is_without_pull(self):
        self.assertIsNone(self.restore(here=True)[0])
        self.assertEqual(self.pulls(), [])
        self.assertEqual(self.removed(), [])

    def test_a_seed_here_is_pulled_with_pull_and_kept(self):
        self.assertIsNone(self.restore(here=True, pull=True)[0])
        self.assertEqual(self.pulls(), [["-q", "seed"]])
        self.assertEqual(self.removed(), [])

    def test_a_seed_not_here_is_pulled_and_removed_after(self):
        error, err = self.restore(here=False)
        self.assertIsNone(error)
        self.assertEqual(self.pulls(), [["-q", "seed"]])
        self.assertEqual(self.removed(), [["seed"]])
        self.assertIn("Removed seed, pulled for this command", err)

    def test_a_failed_pull_uses_the_copy_here_with_a_warning(self):
        self.pull_returncode = 1
        error, err = self.restore(here=True, pull=True)
        self.assertIsNone(error)
        self.assertIn("warning: couldn't pull seed", err)
        self.assertIn("using the copy here", err)
        self.assertEqual(self.removed(), [])

    def test_a_failed_pull_of_a_seed_not_here_is_an_error(self):
        self.pull_returncode = 1
        for pull in (False, True):
            error, _ = self.restore(here=False, pull=pull)
            self.assertIn("couldn't pull seed", str(error))

    def test_pull_is_parsed_only_with_from_image(self):
        self.assertEqual(initialize._parse_args("kz", ["--from-image", "s", "--pull"]),
                         initialize.InitArgs("--from-image", "s", pull=True))
        self.assertEqual(initialize._parse_args("kz", ["--pull", "--from-image=s"]),
                         initialize.InitArgs("--from-image", "s", pull=True))
        self.assertEqual(initialize._parse_args("kz", ["--from-image", "s"]),
                         initialize.InitArgs("--from-image", "s"))
        with self.assertRaises(CliError) as raised:
            initialize._parse_args("kz", ["--from", "d", "--pull"])
        self.assertIn("--pull is for --from-image", str(raised.exception))


class ParseArgsTest(unittest.TestCase):
    def parse(self, *args, archive_to=None):
        env = {"PIHX_TO": archive_to} if archive_to else {}
        with mock.patch.dict(os.environ, env):
            if not archive_to:
                os.environ.pop("PIHX_TO", None)
            return initialize._parse_args("kz", list(args))

    def refused(self, *args):
        with self.assertRaises(CliError) as raised:
            self.parse(*args, archive_to="/x")
        self.assertEqual(raised.exception.status, 2)

    def test_replace_alone_archives_to_the_default_place(self):
        parsed = self.parse("--from", "d", "--replace")
        self.assertTrue(parsed.replace)
        self.assertFalse(parsed.no_archive)
        self.assertIsNone(parsed.archive_to)

    def test_replace_without_archiving(self):
        self.assertTrue(self.parse("--from", "d", "--replace", "--no-archive").no_archive)

    def test_archive_to_is_the_launchers_resolved_path(self):
        for argv in (["--archive-to=/x"], ["--archive-to", "/x"]):
            with self.subTest(argv=argv):
                parsed = self.parse("--from", "d", "--replace", *argv, archive_to="/abs/x")
                self.assertEqual(parsed.archive_to, "/abs/x")
        self.assertEqual(self.parse("--from", "d", "--replace", "--archive-to=/x",
                                    archive_to="/x").archive_to, "/x")

    def test_archive_to_needs_the_launcher(self):
        with self.assertRaises(CliError) as raised:
            self.parse("--from", "d", "--replace", "--archive-to=/x")
        self.assertIn("bin/pihx", str(raised.exception))

    def test_replace_with_an_image(self):
        parsed = self.parse("--from-image", "i", "--pull", "--replace")
        self.assertEqual((parsed.option, parsed.pull, parsed.replace), ("--from-image", True, True))

    def test_options_that_make_no_sense_are_refused(self):
        self.refused("--from", "d", "--archive-to=/x")
        self.refused("--from", "d", "--no-archive")
        self.refused("--from", "d", "--replace", "--archive-to=/x", "--no-archive")
        self.refused("--from", "d", "--force")
        self.refused("--from", "d", "--replace", "--archive-to")

    def test_a_source_with_a_newline_is_refused_with_a_plain_error(self):
        # The marker is one key=value per line: a newline would split the source.
        for option in ("--from", "--from-image"):
            for argv in ([option, "a\nvolumes="], [f"{option}=a\nb"]):
                with self.subTest(argv=argv):
                    with self.assertRaises(CliError) as raised:
                        self.parse(*argv, "--replace")
                    self.assertIn("newline", str(raised.exception))


# InitializeCommandTest's own tests run there, not again here.
for _name in [n for n in vars(InitializeCommandTest) if n.startswith("test_")]:
    if _name not in vars(ExternalVolumesTest):
        setattr(ExternalVolumesTest, _name, None)
