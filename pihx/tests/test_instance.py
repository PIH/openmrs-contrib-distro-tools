import os
from unittest import mock

from pihx import instance
from pihx.tests.fixtures import TempDirTest, two_service_instance, write


class InstanceTest(TempDirTest):
    def setUp(self):
        super().setUp()
        self.home, self.tools = two_service_instance(self.root)

    def open(self, name="kz"):
        return instance.open(self.home, name, tools=self.tools)

    def test_services_are_the_env_files_present(self):
        kz = self.open()
        self.assertEqual(kz.name, "kz")
        self.assertEqual(kz.dir, self.home / "kz")
        self.assertEqual(kz.tools, self.tools)
        self.assertEqual([s.name for s in kz.services], ["app", "db"])

        (self.home / "kz" / "app.env").unlink()
        self.assertEqual([s.name for s in self.open().services], ["db"])

    def test_dotfiles_are_not_services(self):
        write(self.home / "kz" / ".env", "X=1\n")
        write(self.home / "kz" / ".app.env", "X=1\n")
        self.assertEqual([s.name for s in self.open().services], ["app", "db"])

    def test_a_variable_a_start_env_script_sets_is_refused_in_any_env_file(self):
        write(self.tools / "services" / "app" / "start" / "values", "")
        manifest = self.tools / "services" / "app" / "service.yaml"
        manifest.write_text(manifest.read_text() + "start-env:\n  - script: start/values\n"
                            "    sets: [APP_FOUND]\n")
        self.open()
        for file_name in ("instance.env", "db.env", "app.env"):
            with self.subTest(file=file_name):
                path = self.home / "kz" / file_name
                before = path.read_text()
                path.write_text(before + "APP_FOUND='true'\n")
                with self.assertRaises(instance.InstanceError) as raised:
                    self.open()
                self.assertEqual(str(raised.exception),
                                 f"{path}: APP_FOUND can't be set in a file: app's start/values "
                                 "decides it at each start. Remove it from the file.")
                path.write_text(before)
        # A dotfile isn't the instance's.
        write(self.home / "kz" / ".env", "APP_FOUND=true\n")
        self.open()

    def test_unknown_service_env_file_is_an_error(self):
        write(self.home / "kz" / "opnmrs.env", "")
        with self.assertRaises(instance.InstanceError) as raised:
            self.open()
        self.assertIn(str(self.home / "kz" / "opnmrs.env"), str(raised.exception))

    def test_missing_directory_is_an_error(self):
        with self.assertRaises(instance.InstanceError) as raised:
            self.open("nosuch")
        self.assertIn("nosuch", str(raised.exception))

    def test_invalid_names_are_refused(self):
        for name in ["../kz", "Kz", "help", ""]:
            with self.subTest(name=name):
                with self.assertRaises(instance.InstanceError):
                    self.open(name)

    def test_paths_are_absolute_and_tools_unresolved(self):
        link = self.root / "tools-link"
        link.symlink_to(self.tools)
        os.chdir(self.root)
        self.addCleanup(os.chdir, "/")
        kz = instance.open("home", "kz", tools="tools-link")
        self.assertEqual(kz.dir, self.home / "kz")
        self.assertEqual(kz.tools, link)

    def test_pihx_tools_is_required(self):
        env = {k: v for k, v in os.environ.items() if k != "PIHX_TOOLS"}
        with mock.patch.dict(os.environ, env, clear=True):
            with self.assertRaises(instance.InstanceError) as raised:
                instance.open(self.home, "kz")
        self.assertIn("PIHX_TOOLS", str(raised.exception))

    def test_config_expands_as_compose_does(self):
        write(self.home / "kz" / "app.env", "APP_PORT=9090\nAPP_URL=http://${SERVICE_NAME}:$APP_PORT\n"
                                            "APP_DB='$DB_PORT'\nAPP_DB2=\"$DB_PORT \\$x\"\n")
        config = self.open().config()
        self.assertEqual(config["APP_URL"], "http://kz:9090")
        self.assertEqual(config["APP_DB"], "$DB_PORT")
        self.assertEqual(config["APP_DB2"], "3306 $x")

    def test_tools_defaults_to_pihx_tools(self):
        with mock.patch.dict(os.environ, {"PIHX_TOOLS": str(self.tools)}):
            kz = instance.open(self.home, "kz")
        self.assertEqual(kz.tools, self.tools)

    def test_config_precedence(self):
        config = self.open().config()
        self.assertEqual(config["DB_PASSWORD"], "secret $x")   # single-quoted: literal   # db.env beats db's default
        self.assertEqual(config["DB_PORT"], "3306")            # default kept
        self.assertEqual(config["APP_PORT"], "9090")           # app.env beats app's default
        self.assertEqual(config["TZ"], "Africa/Kigali")        # instance.env applies
        self.assertEqual(config["SHARED"], "instance")         # instance.env beats every service

    def test_instance_defaults_come_first(self):
        files = self.open().env_files()
        self.assertEqual(files[0], self.tools / "instance.env.defaults")
        self.assertEqual(files[1], self.tools / "services" / "app" / "env.defaults")

    def test_instance_defaults_apply_below_everything(self):
        (self.home / "kz" / "instance.env").unlink()
        config = self.open().config()
        self.assertEqual(config["TZ"], "UTC")      # instance.env.defaults
        self.assertEqual(config["SHARED"], "db")   # beaten by the services' defaults

    def test_without_instance_env(self):
        (self.home / "kz" / "instance.env").unlink()
        kz = self.open()
        self.assertEqual(kz.config()["SHARED"], "db")  # defaults in service order: app, then db
        self.assertNotIn(self.home / "kz" / "instance.env", kz.env_files())

    def test_bad_env_file_names_the_file(self):
        write(self.home / "kz" / "app.env", "APP_PORT=1\nbroken\n")
        with self.assertRaises(instance.InstanceError) as raised:
            self.open().config()
        self.assertIn(str(self.home / "kz" / "app.env"), str(raised.exception))
        self.assertIn("line 2", str(raised.exception))


class IncompleteMarkerTest(TempDirTest):
    def setUp(self):
        super().setUp()
        self.home, self.tools = two_service_instance(self.root)
        self.kz = instance.open(self.home, "kz", tools=self.tools)
        self.marker = self.home / "kz" / ".initialize-incomplete"

    def test_write_records_the_archive_and_the_time_for_the_user_alone(self):
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-1")
        lines = self.marker.read_text().splitlines()
        self.assertEqual(lines[0], "archive=/home/x/kz.replaced-1")
        self.assertRegex(lines[1], r"^time=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d")
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)

    def test_no_archive_is_recorded_as_none(self):
        instance.write_incomplete_marker(self.kz, None)
        self.assertEqual(self.marker.read_text().splitlines()[0], "archive=none")

    def test_write_records_the_removed_volumes_and_the_source(self):
        instance.write_incomplete_marker(self.kz, None, ["kz_db-data", "kz_app-data"],
                                         "--from /home/x/run")
        marker = instance.read_incomplete_marker(self.kz)
        self.assertEqual(marker.path, self.marker)
        self.assertEqual(marker.archive, "none")
        self.assertEqual(marker.volumes, ["kz_app-data", "kz_db-data"])
        self.assertEqual(marker.source, "--from /home/x/run")

    def test_a_rewrite_keeps_the_volumes_and_the_archive_of_the_earlier_one(self):
        # A re-run after a partial removal removes only what was left: what the first run removed
        # is still to be restored, and its archive holds all of it.
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-1",
                                         ["kz_db-data", "kz_app-data"], "--from /home/x/run")
        instance.write_incomplete_marker(self.kz, None, ["kz_app-data"],
                                         "--from-image seed:1")
        marker = instance.read_incomplete_marker(self.kz)
        self.assertEqual(marker.volumes, ["kz_app-data", "kz_db-data"])
        self.assertEqual(marker.archive, "/home/x/kz.replaced-1")
        self.assertEqual(marker.source, "--from-image seed:1")

    def test_a_rewrite_keeps_the_first_archive_and_adds_the_later_one(self):
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-1", ["kz_db-data"])
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-2", ["kz_app-data"])
        marker = instance.read_incomplete_marker(self.kz)
        self.assertEqual(marker.archive, "/home/x/kz.replaced-1")
        self.assertEqual(marker.archives, ["/home/x/kz.replaced-1", "/home/x/kz.replaced-2"])
        with self.assertRaises(instance.InstanceError) as raised:
            instance.refuse_if_incomplete(self.kz, "start")
        self.assertIn("/home/x/kz.replaced-1/", str(raised.exception))
        self.assertIn("/home/x/kz.replaced-2/", str(raised.exception))

    def test_an_archive_after_an_unarchived_run_is_the_first(self):
        instance.write_incomplete_marker(self.kz, None, ["kz_db-data"])
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-2", ["kz_app-data"])
        marker = instance.read_incomplete_marker(self.kz)
        self.assertEqual(marker.archives, ["/home/x/kz.replaced-2"])

    def test_the_write_is_a_rename_and_leaves_no_temp_file(self):
        instance.write_incomplete_marker(self.kz, None, ["kz_db-data"])
        with mock.patch.object(instance.os, "replace", wraps=os.replace) as replaced:
            instance.write_incomplete_marker(self.kz, None, ["kz_app-data"])
        replaced.assert_called_once()
        self.assertEqual(sorted(p.name for p in self.marker.parent.glob(".initialize-incomplete*")),
                         [".initialize-incomplete"])
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)

    def test_a_failed_write_keeps_the_earlier_marker_and_cleans_up(self):
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-1", ["kz_db-data"])
        before = self.marker.read_text()
        with mock.patch.object(instance.os, "replace", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                instance.write_incomplete_marker(self.kz, None, ["kz_app-data"])
        self.assertEqual(self.marker.read_text(), before)
        self.assertEqual(sorted(p.name for p in self.marker.parent.glob(".initialize-incomplete*")),
                         [".initialize-incomplete"])

    def test_a_leftover_temp_file_is_not_the_marker(self):
        write(self.marker.parent / ".initialize-incomplete.tmp-1", "archive=none\nvolumes=kz_db-data\n")
        self.assertIsNone(instance.read_incomplete_marker(self.kz))

    def test_an_older_marker_has_no_volume_list(self):
        self.assertIsNone(instance.read_incomplete_marker(self.kz))
        write(self.marker, "archive=none\ntime=2026-12-01T00:00:00Z\n")
        marker = instance.read_incomplete_marker(self.kz)
        self.assertIsNone(marker.volumes)
        self.assertIsNone(marker.source)

    def test_clear_removes_it_and_is_a_no_op_without_it(self):
        instance.clear_incomplete_marker(self.kz)
        instance.write_incomplete_marker(self.kz, None)
        instance.clear_incomplete_marker(self.kz)
        self.assertFalse(self.marker.exists())

    def test_no_marker_no_refusal(self):
        instance.refuse_if_incomplete(self.kz, "start")

    def test_the_refusal_names_the_archive_the_way_out_and_the_override(self):
        instance.write_incomplete_marker(self.kz, "/home/x/kz.replaced-1")
        with self.assertRaises(instance.InstanceError) as raised:
            instance.refuse_if_incomplete(self.kz, "update")
        message = str(raised.exception)
        self.assertIn("kz's last initialize didn't finish", message)
        self.assertIn("so update would start it on missing or empty data", message)
        self.assertIn("'pihx kz initialize --from <dir> --replace'", message)
        self.assertIn("/home/x/kz.replaced-1/, whose RESTORE.txt says how to put them back",
                      message)
        self.assertIn(f"Remove {self.marker} to override.", message)
        # It re-lists and asks again if some of the volumes are still there.
        self.assertNotIn("without asking", message)

    def test_the_refusal_names_the_source_the_marker_records(self):
        for source in ("--from-image seed:1", "--from '/home/x/a run'"):
            with self.subTest(source=source):
                self.marker.unlink(missing_ok=True)
                instance.write_incomplete_marker(self.kz, None, ["kz_db-data"], source)
                with self.assertRaises(instance.InstanceError) as raised:
                    instance.refuse_if_incomplete(self.kz, "start")
                self.assertIn(f"'pihx kz initialize {source} --replace'", str(raised.exception))
                self.assertEqual(instance.finish_command(self.kz),
                                 f"pihx kz initialize {source} --replace")

    def test_without_an_archive_the_refusal_says_to_use_your_own_backup(self):
        instance.write_incomplete_marker(self.kz, None)
        with self.assertRaises(instance.InstanceError) as raised:
            instance.refuse_if_incomplete(self.kz, "start")
        self.assertIn("they weren't archived: use your own backup", str(raised.exception))
        self.assertNotIn("RESTORE.txt", str(raised.exception))
