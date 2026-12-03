import os
import signal
import stat
import subprocess
from unittest import mock

from pihx import instance, lock, services
from pihx import script as pihx_script
from pihx.commands import service_cmds, wait
from pihx.tests.fixtures import two_service_instance, write
from pihx.tests.test_instance_cmds import CommandTest, run


def script(path, body):
    write(path, "#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class ServiceCommandTest(CommandTest):
    def setUp(self):
        super().setUp()
        self.home, self.tools = two_service_instance(self.root)
        self.set_env({"PIHX_CWD": str(self.root)})
        self.app = self.tools / "services" / "app"

    def inst(self):
        return instance.open(self.home, "kz", tools=self.tools)


class CommandsTest(ServiceCommandTest):
    def test_a_service_lists_its_commands_with_their_descriptions(self):
        script(self.app / "commands" / "hello", "# Says hello\n# more\n")
        script(self.app / "commands" / "bye", "# pihx: no-lock\n# Says bye\n")
        status, out, err = run(["kz", "app"])
        self.assertEqual(status, 0, err)
        self.assertIn("Commands of app:", out)
        self.assertIn("hello", out)
        self.assertIn("Says hello", out)
        self.assertIn("Says bye", out)
        self.assertNotIn("no-lock", out)
        self.assertIn("db has no commands.", run(["kz", "db"])[1])

    def test_a_description_is_the_first_sentence_across_comment_lines(self):
        for name, body, expected in [
            ("two-lines", "# Sets the accounts to the passwords now\n# in the env files. Then more.\n",
             "Sets the accounts to the passwords now in the env files."),
            ("blank", "# pihx: no-lock\n# Lists things\n# still the same\n#\n# Details. Later.\n",
             "Lists things still the same"),
            ("one", "# Just one sentence.\nset -e\n", "Just one sentence."),
            ("none", "set -e\n", ""),
        ]:
            path = self.app / "commands" / name
            script(path, body)
            self.assertEqual(service_cmds.description(path), expected, name)

    def test_a_command_runs_with_the_script_environment_and_its_arguments(self):
        script(self.app / "commands" / "hello",
               'echo "$PIHX_INSTANCE $PIHX_SERVICE $SERVICE_NAME $COMPOSE_PROJECT_NAME $DB_PASSWORD'
               ' $APP_PORT $PIHX_INSTANCE_DIR $PIHX_TOOLS $1 $2"\n')
        # run() captures Python's stdout, not the child's: write where the test can read it.
        out = self.root / "out"
        script(self.app / "commands" / "bye", f'echo "$PIHX_INSTANCE $DB_PASSWORD" > {out}\n')
        status, _, err = run(["kz", "app", "bye"])
        self.assertEqual(status, 0, err)
        self.assertEqual(out.read_text(), "kz secret $x\n")

    def test_the_environment_has_the_instances_values_and_pihx_variables(self):
        env = self.root / "env"
        script(self.app / "commands" / "hello", f'env > {env}\n')
        status, _, err = run(["kz", "app", "hello"])
        self.assertEqual(status, 0, err)
        found = dict(line.split("=", 1) for line in env.read_text().splitlines() if "=" in line)
        self.assertEqual(found["PIHX_INSTANCE"], "kz")
        self.assertEqual(found["PIHX_SERVICE"], "app")
        self.assertEqual(found["SERVICE_NAME"], "kz")
        self.assertEqual(found["COMPOSE_PROJECT_NAME"], "kz")
        self.assertEqual(found["PIHX_INSTANCE_DIR"], str(self.home / "kz"))
        self.assertEqual(found["PIHX_TOOLS"], str(self.tools))
        # So `python3 -m pihx...` works from a script, whatever its working directory.
        self.assertEqual(found["PYTHONPATH"], str(self.tools))
        self.assertEqual(found["PYTHONDONTWRITEBYTECODE"], "1")
        self.assertEqual(found["APP_PORT"], "9090")
        self.assertEqual(found["TZ"], "Africa/Kigali")
        self.assertIn(str(self.app / "compose.yaml"), found["COMPOSE_FILE"])
        self.assertIn("db.env", found["COMPOSE_ENV_FILES"])

    def test_its_exit_status_is_pihxs(self):
        script(self.app / "commands" / "hello", "exit 7\n")
        self.assertEqual(run(["kz", "app", "hello"])[0], 7)

    def test_arguments_reach_the_command(self):
        out = self.root / "out"
        script(self.app / "commands" / "hello", f'echo "$#:$1:$2" > {out}\n')
        self.assertEqual(run(["kz", "app", "hello", "a b", "--c"])[0], 0)
        self.assertEqual(out.read_text(), "2:a b:--c\n")

    def test_a_command_holds_the_lock_unless_it_says_not_to(self):
        script(self.app / "commands" / "hello", "exit 0\n")
        script(self.app / "commands" / "bye", "# pihx: no-lock\nexit 0\n")
        with lock.hold(self.inst(), 0, command="initialize"):
            status, _, err = run(["kz", "app", "hello"])
            self.assertEqual(status, 1)
            self.assertIn("kz is busy: pihx kz initialize", err)
            self.assertEqual(run(["kz", "app", "bye"])[0], 0)

    def test_the_no_lock_marker_may_be_indented_or_trailed_by_spaces(self):
        script(self.app / "commands" / "hello", "#!/bin/sh\n  # pihx: no-lock  \nexit 0\n")
        with lock.hold(self.inst(), 0, command="initialize"):
            self.assertEqual(run(["kz", "app", "hello"])[0], 0)

    def test_the_lock_names_the_command_not_its_arguments(self):
        seen = self.root / "lock"
        script(self.app / "commands" / "hello", f'cat "$PIHX_INSTANCE_DIR/.lock" > {seen}\n')
        run(["kz", "app", "hello", "--password=hunter2"])
        self.assertIn("pihx kz app hello", seen.read_text())
        self.assertNotIn("hunter2", seen.read_text())

    def test_an_unknown_command_a_missing_service_and_an_unknown_word_are_errors(self):
        status, _, err = run(["kz", "app", "nosuch"])
        self.assertEqual((status, "app has no command 'nosuch'" in err), (2, True))
        os.rename(self.home / "kz" / "app.env", self.home / "kz" / "gone")
        status, _, err = run(["kz", "app", "hello"])
        self.assertEqual(status, 1)
        self.assertIn("kz doesn't have the service 'app' (add it: 'pihx kz add-service app')", err)
        status, _, err = run(["kz", "nosuch"])
        self.assertEqual(status, 2)
        self.assertIn("unknown command 'nosuch'", err)

    def interrupted_command(self, signum, terminal=False, before_start=False):
        """Runs a command that, while running a program in the foreground (as `sql` waits for the
        database), has pihx sent <signum>: from the script, a second in, or, <before_start>, just
        before the script starts. Without <terminal>, as Ctrl-C without a terminal reaches only
        pihx. Returns pihx's status and what the command's slow EXIT trap wrote: the lock it saw,
        once its clean-up was done."""
        out = self.root / "out"
        path = self.app / "commands" / "hello"
        # $PPID is pihx's process (this test's) in the subshell too. stderr is dropped, for bash's
        # "Terminated".
        kill = "" if before_start else f'( sleep 1; kill -{signum.name[3:]} "$PPID" ) &\n'
        write(path, "#!/bin/bash\n"
                    "exec 2>/dev/null\n"
                    f'trap \'sleep 1; cat "$PIHX_INSTANCE_DIR/.lock" > {out}\' EXIT\n'
                    f"{kill}"
                    "sleep 5\n"
                    f"echo not-interrupted >> {out}\n")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        before = signal.getsignal(signum)
        stdin = mock.Mock()
        stdin.isatty.return_value = terminal
        real_popen = subprocess.Popen

        def popen_after_a_signal(*args, **kwargs):
            os.kill(os.getpid(), signum)
            return real_popen(*args, **kwargs)

        with mock.patch("pihx.script.sys.stdin", stdin), \
                mock.patch("pihx.script.subprocess.Popen",
                           popen_after_a_signal if before_start else real_popen):
            status, _, err = run(["kz", "app", "hello"])
        self.assertIs(signal.getsignal(signum), before)
        self.assertIsNone(lock.holder(self.inst()))
        return status, out.read_text() if out.exists() else "", err

    def test_without_a_terminal_ctrl_c_ends_the_program_the_command_is_running_and_waits_for_its_clean_up(self):
        status, out, err = self.interrupted_command(signal.SIGINT)
        self.assertEqual(status, 130, err)
        # the trap ran (after its own sleep) while pihx still held the lock, and the script stopped
        self.assertIn("pihx kz app hello", out)
        self.assertNotIn("not-interrupted", out)

    def test_sigterm_is_passed_on_the_same_way(self):
        status, out, err = self.interrupted_command(signal.SIGTERM)
        self.assertEqual(status, 143, err)
        self.assertIn("pihx kz app hello", out)
        self.assertNotIn("not-interrupted", out)

    def test_sighup_is_passed_on_the_same_way(self):
        status, out, err = self.interrupted_command(signal.SIGHUP)
        self.assertEqual(status, 129, err)
        self.assertIn("pihx kz app hello", out)
        self.assertNotIn("not-interrupted", out)

    def test_at_a_terminal_sigterm_reaches_the_script_and_pihx_waits_for_its_clean_up(self):
        status, out, err = self.interrupted_command(signal.SIGTERM, terminal=True)
        self.assertEqual(status, 143, err)
        self.assertIn("pihx kz app hello", out)
        self.assertNotIn("not-interrupted", out)

    def test_a_signal_that_comes_before_the_script_exists_is_passed_on_once_it_does(self):
        status, out, err = self.interrupted_command(signal.SIGTERM, before_start=True)
        self.assertEqual(status, 143, err)
        # (it reaches the script before its trap is set, so there is no clean-up to see)
        self.assertNotIn("not-interrupted", out)

    def test_a_signal_for_a_script_that_has_just_exited_doesnt_change_its_result(self):
        script(self.app / "commands" / "hello", "sleep 2; exit 3\n")
        no_terminal = mock.Mock()
        no_terminal.isatty.return_value = False
        gone = mock.Mock(side_effect=ProcessLookupError)
        with mock.patch("pihx.script.sys.stdin", no_terminal), mock.patch("pihx.script.os.killpg", gone):
            before = signal.signal(signal.SIGALRM, lambda *_: os.kill(os.getpid(), signal.SIGTERM))
            signal.setitimer(signal.ITIMER_REAL, 0.5)
            try:
                status, _, err = run(["kz", "app", "hello"])
            finally:
                signal.signal(signal.SIGALRM, before)
        self.assertTrue(gone.called)
        self.assertEqual(status, 3, err)
        self.assertNotIn("couldn't run", err)

    def test_forwarding_signals_takes_no_subprocess_options(self):
        script(self.app / "commands" / "hello", "exit 0\n")
        with self.assertRaises(TypeError):
            pihx_script.run(self.inst(), self.app / "commands" / "hello", forward_signals=True,
                            capture_output=True)

    def test_a_script_that_cant_start_is_an_error_naming_it(self):
        write(self.app / "commands" / "hello", "no shebang, not executable\n")
        status, _, err = run(["kz", "app", "hello"])
        self.assertEqual(status, 1)
        self.assertIn("app hello couldn't run", err)


class SummaryTest(ServiceCommandTest):
    def setUp(self):
        super().setUp()
        script(self.app / "summary.sh", 'echo "[app]"; echo "port $APP_PORT"\n')
        script(self.tools / "services" / "db" / "summary.sh",
               'echo "[db]"; echo "include ${PIHX_SUMMARY_INCLUDE_DISTRIBUTION_ARTIFACTS:-no}"\n')

    def test_sections_come_in_service_order_with_the_required_service_first(self):
        # app sorts first by name, but requires db
        names = [s.name for s in services.in_order(self.inst().services)]
        self.assertEqual(names, ["db", "app"])
        out_file = self.root / "summary.txt"
        status, _, err = run(["kz", "summary", f"--output={out_file}", "--include-distribution-artifacts"])
        self.assertEqual(status, 0, err)
        self.assertEqual(out_file.read_text(), "[db]\ninclude true\n[app]\nport 9090\n")
        self.assertIn(f"Wrote {out_file}.", err)

    def test_without_output_it_prints(self):
        status, out, _ = run(["kz", "summary"])
        self.assertEqual(status, 0)
        self.assertEqual(out, "[db]\ninclude no\n[app]\nport 9090\n")

    def test_a_failing_summary_writes_nothing(self):
        script(self.app / "summary.sh", "echo partial; exit 3\n")
        out_file = self.root / "summary.txt"
        status, out, err = run(["kz", "summary", "--output", str(out_file)])
        self.assertEqual(status, 1)
        self.assertIn("app: summary.sh failed (exit 3); nothing written", err)
        self.assertFalse(out_file.exists())
        self.assertNotIn("partial", out + err)

    def test_it_holds_the_instance_lock(self):
        # A stopped instance's summary may start a server on a volume: no start meanwhile.
        with lock.hold(self.inst(), 0, command="start"):
            status, _, err = run(["kz", "summary"])
        self.assertEqual(status, 1)
        self.assertIn("kz is busy: pihx kz start", err)

    def test_options_are_checked(self):
        status, _, err = run(["kz", "summary", "--bogus"])
        self.assertEqual(status, 2)
        self.assertIn("unknown option '--bogus' for summary", err)


class WaitTest(ServiceCommandTest):
    def test_the_timeout_is_a_positive_number_of_seconds(self):
        self.assertEqual(wait.timeout_seconds(), 3600)
        for value in ("soon", "0", "-5", ""):
            with self.subTest(value=value):
                self.set_env({"PIHX_WAIT_TIMEOUT": value})
                with self.assertRaises(wait.CliError):
                    wait.timeout_seconds()
        self.set_env({"PIHX_WAIT_TIMEOUT": "90"})
        self.assertEqual(wait.timeout_seconds(), 90)

    def test_it_takes_no_arguments(self):
        status, _, err = run(["kz", "wait", "now"])
        self.assertEqual(status, 2)
        self.assertIn("unknown option 'now' for wait", err)
