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

import os
import signal
import subprocess
import sys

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
    if forward_signals and kwargs:
        raise TypeError(f"forward_signals takes no subprocess options: {sorted(kwargs)}")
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
    CompletedProcess.

    Without a terminal (stdin redirected, ssh without -t, cron), Ctrl-C reaches only pihx, and a
    signal sent to the script alone would wait: bash acts on SIGINT only once the program it's
    running has finished, and only if that program died of it too. So the script runs in a process
    group of its own, and the signal goes to the whole group: the script and whatever it's running.
    At a terminal (stdin is one; the launcher gives pihx one only when its own stdin and stdout
    both are), the script stays in pihx's group, the terminal's foreground group (a password
    prompt or `docker exec -it` needs that), and Ctrl-C from the keyboard already reaches all of
    it. The signal is passed to the script alone as well, which is all that SIGTERM or SIGHUP sent
    to pihx then reach: a bash script that doesn't trap them runs its EXIT trap at once, leaving the
    program it was running to go on; one that traps them acts on them once that program has
    finished. A shell script's EXIT trap runs once either way.

    The handlers are in place before the script starts, so a signal can't arrive in between and end
    pihx (releasing the lock) with the script still running; one that comes before the script exists
    is passed on as soon as it does."""
    own_group = not sys.stdin.isatty()
    started = []   # the process, once it exists
    pending = []   # signals that came before it did

    def send(process, signum):
        if process.poll() is not None:
            return
        if own_group:
            # The group can be gone already: the script may have exited just now, before Popen noted it.
            try:
                os.killpg(process.pid, signum)
            except ProcessLookupError:
                pass
        else:
            process.send_signal(signum)

    def forward(signum, _frame):
        if started:
            send(started[0], signum)
        else:
            pending.append(signum)

    previous = {signum: signal.signal(signum, forward) for signum in FORWARDED_SIGNALS}
    try:
        process = subprocess.Popen(argv, env=env, process_group=0 if own_group else None)
        started.append(process)
        for signum in pending:
            send(process, signum)
        returncode = process.wait()
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
    return subprocess.CompletedProcess(argv, returncode)
