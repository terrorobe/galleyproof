#!/usr/bin/env python3
"""Build and replace the installed viewer without bypassing its normal Quit gates."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from package_app import package_app


class InstallError(RuntimeError):
    pass


@contextmanager
def exclusive_lock(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise InstallError(f"Viewer or another installer owns {path}; retry after it settles") from error
        yield
    finally:
        # Never unlink a lock file: another process may already have it open.
        os.close(descriptor)


# Address only the inspected PID, not an application name that could launch a stopped app.
# NSRunningApplication.terminate requests normal Quit, including editor/Pi-work safeguards.
QUIT_APPLICATION = r"""
ObjC.import('AppKit');
function run(args) {
  const [expectedPath, pid] = args;
  const apps = ObjC.unwrap($.NSRunningApplication.runningApplicationsWithBundleIdentifier('io.github.terrorobe.GalleyProof'));
  for (const app of apps) {
    if (app.processIdentifier !== Number(pid)) continue;
    const path = ObjC.unwrap(app.executableURL.URLByResolvingSymlinksInPath.path);
    if (path !== expectedPath) throw Error('Viewer executable changed; refusing to quit it.');
    app.terminate;
  }
}
"""


MANUAL_QUIT_GUIDANCE = ("Finish editing, wait for Pi to settle, then quit Galley Proof normally "
                        "(Command-Q) and retry")


class ViewerRuntime:
    def __init__(self, app: Path, home: Path):
        self.app = app
        self.executable = app / "Contents/MacOS/GalleyProof"
        self.profile_lock = home / "Library/Application Support/Galley Proof/instance.lock"
        # An empty value selects the real default profile; the literal "default" does not.
        self.environment = dict(os.environ, GALLEY_PROFILE="")

    def pids(self) -> list[str]:
        result = subprocess.run(["pgrep", "-x", self.executable.name], text=True, capture_output=True)
        if result.returncode == 1:
            return []
        result.check_returncode()
        pids = []
        for pid in result.stdout.split():
            # comm omits launch arguments; -ww preserves long executable paths on macOS.
            process = subprocess.run(["ps", "-ww", "-p", pid, "-o", "comm="],
                                     text=True, capture_output=True)
            if process.returncode == 1:  # The process exited since pgrep.
                continue
            process.check_returncode()
            if Path(process.stdout.strip()).resolve() == self.executable.resolve():
                pids.append(pid)
        return pids

    def state(self, executable: Path) -> dict:
        try:
            result = subprocess.run([str(executable), "--control-list", "--json"],
                                    env=self.environment, text=True, capture_output=True, check=True)
            state = json.loads(result.stdout)
        except (subprocess.CalledProcessError, ValueError) as error:
            # A staged client's decoder can reject an incompatible installed viewer's reply.
            detail = (error.stderr or "").strip() if isinstance(error, subprocess.CalledProcessError) else ""
            raise InstallError(f"Cannot inspect the default viewer profile: {detail or error}\n"
                               f"{MANUAL_QUIT_GUIDANCE}") from error
        if (not isinstance(state, dict) or state.get("ok") is not True
                or type(state.get("running")) is not bool
                or state.get("profile", "default") != "default"):
            raise InstallError(f"Cannot inspect the default viewer profile. {MANUAL_QUIT_GUIDANCE}")
        return state

    def quit(self, pid: str, *, timeout: float = 5) -> None:
        print("Waiting for normal Galley Proof Quit. Save or cancel any prompt in its window.", flush=True)
        subprocess.run(["osascript", "-l", "JavaScript", "-", str(self.executable.resolve()), pid],
                       input=QUIT_APPLICATION, text=True, capture_output=True, check=True)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if not self.pids():
                return
            time.sleep(0.1)
        raise InstallError("Viewer did not quit; no bundle was replaced. Resolve any prompt and retry")

    def restart_if_stopped(self) -> None:
        if self.pids() or not self.app.is_dir():
            return
        # Do not launch over another default-profile owner, including one at another path.
        with exclusive_lock(self.profile_lock):
            if self.state(self.executable)["running"]:
                return
        # The new app must be able to acquire its lifetime lock when it starts.
        subprocess.run(["/usr/bin/open", "-g", "-a", str(self.app)],
                       env=self.environment, check=True)


def check_quit_state(state: dict, *, eager_restart: bool) -> None:
    tabs = state.get("tabs")
    if (not isinstance(tabs, list) or any(
            not isinstance(tab, dict)
            or any(type(tab.get(key)) is not bool for key in ("dirty", "working", "editing"))
            for tab in tabs)):
        raise InstallError(f"Installed viewer cannot report editor state. {MANUAL_QUIT_GUIDANCE}")
    if not eager_restart and any(tab[key] for tab in tabs for key in ("dirty", "working", "editing")):
        raise InstallError("Viewer has active editing or Pi work. Finish editing and wait for Pi "
                           "to settle, then retry")

    # A full protocol-3 list from before reviewBusy omitted reviews only when none were open.
    # Earlier protocols did not always inventory review windows at all.
    if ("reviewBusy" not in state and state.get("protocolVersion") == 3
            and state.get("reviews", []) == []):
        return
    if type(state.get("reviewBusy")) is not bool:
        raise InstallError(f"Installed viewer cannot verify review activity. {MANUAL_QUIT_GUIDANCE}")
    if state["reviewBusy"] and not eager_restart:
        raise InstallError("Review activity blocks installation. Finish editing, resolve any prompts or "
                           "save errors, and wait for Pi to settle before retrying")


def replace_bundle(current: Path, staged: Path, backup: Path) -> None:
    """Same-filesystem renames, called only while both installer and lifetime locks are held."""
    try:
        if current.exists():
            current.rename(backup)
        staged.rename(current)
    except BaseException:
        if backup.exists() and not current.exists():
            try:
                backup.rename(current)
            except OSError as error:
                raise InstallError(f"Rollback failed; the previous bundle is preserved at {backup}") from error
        raise


def activate_build(current: Path, staged: Path, runtime: ViewerRuntime, *, eager_restart: bool) -> None:
    executable = staged / "Contents/MacOS/GalleyProof"
    backup = staged.parent / "previous.app"
    restart = False
    try:
        pids = runtime.pids()
        state = runtime.state(executable)
        if len(pids) > 1 or bool(pids) != state["running"]:
            raise InstallError("Installed viewer and default profile owner do not match; no viewer was stopped")
        if pids:
            check_quit_state(state, eager_restart=eager_restart)
            restart = True
            # Eager mode gives the human time to answer the viewer's normal Quit prompt.
            runtime.quit(pids[0], timeout=60 if eager_restart else 5)
        with exclusive_lock(runtime.profile_lock):
            if runtime.pids() or runtime.state(executable)["running"]:
                raise InstallError("A viewer appeared during the update; no bundle was replaced")
            replace_bundle(current, staged, backup)
            if backup.exists():
                shutil.rmtree(backup)
    finally:
        if restart:
            try:
                runtime.restart_if_stopped()
            except (InstallError, OSError, ValueError, subprocess.SubprocessError) as error:
                # Preserve the original transaction failure, if any, and never force a restart.
                print(f"Could not restart Galley Proof: {error}", file=sys.stderr)


def install_app(root: Path, home: Path, *, eager_restart: bool = False) -> Path:
    applications = (home / "Applications").resolve()
    current = applications / "Galley Proof.app"
    # This path is independent of the checkout and remains stable across bundle replacements.
    with exclusive_lock(applications / ".Galley Proof.install.lock"):
        if current.is_symlink() or (current.exists() and not current.is_dir()):
            raise InstallError(f"Refusing to replace a symlink or non-directory: {current}")
        temporary = Path(tempfile.mkdtemp(prefix=".Galley-Proof-install-", dir=applications))
        try:
            result = subprocess.run(["swift", "build", "-c", "release", "--show-bin-path"],
                                    cwd=root, text=True, capture_output=True, check=True)
            subprocess.run(["swift", "build", "-c", "release"], cwd=root, check=True)
            staged = package_app(root, Path(result.stdout.strip()), temporary / "Galley Proof.app")
            activate_build(current, staged, ViewerRuntime(current, home), eager_restart=eager_restart)
        finally:
            if (temporary / "previous.app").exists():
                # A failed rollback or cleanup must not delete the only recoverable old bundle.
                print(f"Previous bundle retained at {temporary / 'previous.app'}", file=sys.stderr)
            else:
                shutil.rmtree(temporary)
        subprocess.run(["/usr/bin/mdimport", "-i", str(current)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return current


def canceled(signum, frame):
    raise InstallError("Installation canceled")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--eager-restart", action="store_true",
                        help="request normal Quit even when the viewer reports activity")
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, canceled)
    try:
        print(install_app(Path(__file__).resolve().parent.parent, Path.home(),
                          eager_restart=args.eager_restart))
    except (InstallError, OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        print(f"Installation failed: {error}", file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        sys.exit(1)
