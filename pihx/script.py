"""Running a service's scripts (restore hooks, summary.sh, commands/*) in pihx's container.

A script's environment is the instance's merged values, then what Compose runs with: PIHX_INSTANCE,
PIHX_INSTANCE_DIR, PIHX_TOOLS, PIHX_HOME, PIHX_SERVICE (the script's own service), SERVICE_NAME (the
instance's name, as compose files interpolate it) and COMPOSE_PROJECT_NAME, COMPOSE_FILE and
COMPOSE_ENV_FILES, so a plain `docker compose ...` targets the instance, and PYTHONPATH (the tools
directory) with PYTHONDONTWRITEBYTECODE, so a script can run `python3 -m pihx...` from anywhere.
Compose 2.40 has no environment variable for the project directory, so a
script that runs Compose passes `--project-directory "$PIHX_INSTANCE_DIR"` itself (relative paths in
the compose files resolve against it).

The environment holds the instance's secrets: scripts must not print it (no `env`, `set -x`)."""

import signal
import subprocess

from pihx import compose as compose_module
from pihx.commands import CliError


def environment(inst, extra_env=None, service=None, extra_files=()):
    """The environment for a script of <inst> (of <service>, named in PIHX_SERVICE); <extra_env>
    (e.g. a restore's values) wins, and <extra_files> are in its COMPOSE_FILE."""
    compose = compose_module.Compose(inst, extra_files=extra_files, extra_env=extra_env)
    env = {**inst.config(), **compose.environment()}
    own = {"PIHX_SERVICE": service.name} if service else {}
    # PIHX_HOME and PYTHONPATH, so a script can run pihx itself (see lifecycle._start) or one of its
    # modules (python3 -m pihx.envfile); no bytecode, since the tools directory may be read-only.
    own["PIHX_HOME"] = str(inst.dir.parent)
    own["PYTHONPATH"] = env["PIHX_TOOLS"]
    own["PYTHONDONTWRITEBYTECODE"] = "1"
    return {**env, **own}


def run(inst, path, args=(), extra_env=None, service=None, label=None, extra_files=(),
        forward_signals=False, **kwargs):
    """Runs <path> with <args> in environment(inst, extra_env, service, extra_files); kwargs go to
    subprocess.run (output isn't captured unless they say so). Returns the CompletedProcess; raises
    CliError if the script can't be started (<label> names it in the message, default its path).

    With <forward_signals>, Ctrl-C (SIGINT), SIGTERM and SIGHUP are passed on to the script and pihx
    waits for it to finish, instead of subprocess.run's default of killing it at once: a command
    that cleans up after itself (e.g. stops a database it started) gets to, while pihx still holds
    the instance lock."""
    env = environment(inst, extra_env, service, extra_files)
    try:
        if not forward_signals:
            return subprocess.run([str(path), *args], env=env, **kwargs)
        return _run_forwarding_signals([str(path), *args], env)
    except OSError as e:
        raise CliError(f"{label or path} couldn't run: {e.strerror or type(e).__name__}") from None


FORWARDED_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def _run_forwarding_signals(argv, env):
    """Runs <argv>, passing FORWARDED_SIGNALS on to it until it exits, and returns its
    CompletedProcess. At a terminal, Ctrl-C reaches the script too (it's in pihx's process group), so
    it may get SIGINT twice; a shell script's EXIT trap runs once either way."""
    process = subprocess.Popen(argv, env=env)

    def forward(signum, _frame):
        if process.poll() is None:
            process.send_signal(signum)

    previous = {signum: signal.signal(signum, forward) for signum in FORWARDED_SIGNALS}
    try:
        returncode = process.wait()
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
    return subprocess.CompletedProcess(argv, returncode)
