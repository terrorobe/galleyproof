from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import install_app


RUN = subprocess.run


class FakeRuntime(install_app.ViewerRuntime):
    """A temporary profile owner using the same lifetime lock as the application."""

    def __init__(self, app, home):
        super().__init__(app, home)
        self.owner = None
        self.tabs = []
        self.review_state = {"protocolVersion": 3, "reviewBusy": False}
        self.quit_requested = False
        self.refuse_quit = False
        self.after_quit = lambda: None

    def start(self):
        self.owner = install_app.exclusive_lock(self.profile_lock)
        self.owner.__enter__()

    def close(self):
        if self.owner:
            self.owner.__exit__(None, None, None)
            self.owner = None

    def pids(self):
        return ["4242"] if self.owner else []

    def state(self, executable):
        assert executable.is_file()
        return {"ok": True, "running": bool(self.owner), "tabs": self.tabs, "profile": "default",
                **self.review_state}

    def quit(self, pid, *, timeout=5):
        assert pid == "4242"
        self.quit_requested = True
        if self.refuse_quit:
            raise install_app.InstallError("Quit canceled")
        self.close()
        self.after_quit()


class BuildAppTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.home = self.root / "home with 'quotes'"
        self.home.mkdir()
        self.addCleanup(patch.stopall)
        patch.dict(os.environ, HOME=str(self.home), GALLEY_PROFILE="unrelated-test-profile").start()
        self.app = self.home / "Applications/Galley Proof.app"
        self.runtime = FakeRuntime(self.app, self.home)
        self.addCleanup(self.runtime.close)
        self.restarts = []
        self.stages = []
        self.package_hook = lambda: None
        patch("install_app.ViewerRuntime", return_value=self.runtime).start()
        self.package = patch("install_app.package_app", side_effect=self.package_app).start()
        self.commands = patch("install_app.subprocess.run", side_effect=self.command).start()

    def bundle(self, path, payload):
        executable = path / "Contents/MacOS/GalleyProof"
        executable.parent.mkdir(parents=True)
        executable.write_text("fake executable; never run")
        (path / "payload").write_text(payload)

    def package_app(self, root, binaries, destination):
        self.stages.append(destination)
        self.assertEqual(destination.parent.parent, self.app.parent)
        self.assertEqual(destination.parent.stat().st_mode & 0o777, 0o700)
        self.bundle(destination, "new build")
        self.package_hook()
        return destination

    def command(self, arguments, **kwargs):
        if arguments == ["swift", "build", "-c", "release", "--show-bin-path"]:
            return subprocess.CompletedProcess(arguments, 0, stdout=str(self.root / "binaries"))
        if arguments == ["swift", "build", "-c", "release"]:
            return subprocess.CompletedProcess(arguments, 0)
        if arguments == ["/usr/bin/open", "-g", "-a", str(self.app)]:
            self.assertEqual(kwargs["env"]["GALLEY_PROFILE"], "")
            # A restart must be outside the lifetime lock but inside the installer lock.
            self.assert_lock_held(self.app.parent / ".Galley Proof.install.lock")
            self.runtime.start()
            self.restarts.append((self.app / "payload").read_text())
            return subprocess.CompletedProcess(arguments, 0)
        if arguments == ["/usr/bin/mdimport", "-i", str(self.app)]:
            return subprocess.CompletedProcess(arguments, 0)
        self.fail(f"Unexpected command (no real applications may be invoked): {arguments}")

    def assert_lock_held(self, path):
        with self.assertRaises(install_app.InstallError):
            with install_app.exclusive_lock(path):
                pass

    def assert_payload(self, expected):
        self.assertEqual((self.app / "payload").read_text(), expected)

    def install(self, root=None, *, eager_restart=False):
        return install_app.install_app(root or self.root, self.home, eager_restart=eager_restart)

    def test_closed_viewer_installs_without_quit_or_restart(self):
        self.assertEqual(self.install(), self.app)
        self.assert_payload("new build")
        self.install(self.root / "another checkout")
        self.assertFalse(self.runtime.quit_requested)
        self.assertEqual(self.restarts, [])
        self.assertNotEqual(*self.stages)
        self.assertTrue(all(not stage.parent.exists() for stage in self.stages))

    def test_clean_running_viewer_restarts_after_swap_and_preserves_profile(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        saved = self.runtime.profile_lock.parent / "draft.json"
        saved.write_text("retained private work")
        lock_inode = self.runtime.profile_lock.stat().st_ino
        self.install()
        self.assertTrue(self.runtime.quit_requested)
        self.assertEqual(self.restarts, ["new build"])
        self.assertEqual(saved.read_text(), "retained private work")
        self.assertEqual(self.runtime.profile_lock.stat().st_ino, lock_inode)

    def test_dirty_editing_working_and_unknown_tabs_refuse_quit(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        clean = dict(dirty=False, editing=False, working=False)
        tabs = [[dict(clean, **{key: True})] for key in clean]
        tabs += [[{}], None, {}, [None], [dict(clean, dirty=None)], [dict(clean, editing=0)]]
        for value in tabs:
            with self.subTest(tabs=value):
                self.runtime.tabs = value
                with self.assertRaises(install_app.InstallError):
                    self.install()
                self.assert_payload("old build")
                self.assertFalse(self.runtime.quit_requested)
                self.assertEqual(self.restarts, [])

    def test_busy_or_unverifiable_reviews_refuse_quit_even_with_no_document_tabs(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        listing = {"protocolVersion": 3, "reviews": [{"id": "code-only"}]}
        for state in [dict(listing, reviewBusy=True), listing, dict(listing, reviewBusy=0),
                      dict(listing, reviewBusy=None), {"protocolVersion": 2}]:
            with self.subTest(state=state):
                self.runtime.review_state = state
                with self.assertRaisesRegex(install_app.InstallError, "wait for Pi"):
                    self.install()
                self.assertFalse(self.runtime.quit_requested)
                self.assert_payload("old build")
                self.assertEqual(self.restarts, [])

    def test_eager_restart_leaves_busy_quit_decision_to_the_viewer(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        self.runtime.review_state["reviewBusy"] = True
        self.runtime.tabs = [dict(dirty=True, working=False, editing=True)]
        self.runtime.refuse_quit = True
        with self.assertRaisesRegex(install_app.InstallError, "Quit canceled"):
            self.install(eager_restart=True)
        self.assertTrue(self.runtime.quit_requested)
        self.assert_payload("old build")
        self.assertEqual(self.restarts, [])

        self.runtime.refuse_quit = False
        self.install(eager_restart=True)
        self.assertEqual(self.restarts, ["new build"])

    def test_eager_restart_still_requires_verifiable_state(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        for tabs, review in [([{}], {"reviewBusy": True}), ([], {"reviews": [{"id": "open"}]})]:
            with self.subTest(tabs=tabs, review=review):
                self.runtime.tabs = tabs
                self.runtime.review_state = {"protocolVersion": 3, **review}
                with self.assertRaises(install_app.InstallError):
                    self.install(eager_restart=True)
                self.assertFalse(self.runtime.quit_requested)
                self.assert_payload("old build")

    def test_idle_reviews_and_legacy_full_list_without_reviews_allow_normal_quit(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        for state in [{"reviews": [{"id": "code-only"}], "reviewBusy": False},
                      {}, {"reviews": []}]:
            with self.subTest(state=state):
                self.runtime.review_state = {"protocolVersion": 3, **state}
                self.runtime.quit_requested = False
                self.install()
                self.assertTrue(self.runtime.quit_requested)
                self.assert_payload("new build")

    def test_refused_quit_preserves_running_bundle(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        self.runtime.refuse_quit = True
        with self.assertRaisesRegex(install_app.InstallError, "Quit canceled"):
            self.install()
        self.assert_payload("old build")
        self.assertTrue(self.runtime.owner)
        self.assertEqual(self.restarts, [])

    def test_owner_mismatch_or_multiple_processes_refuse_quit(self):
        self.bundle(self.app, "old build")
        for pids, running in [([], True), (["4242"], False), (["4242", "4243"], True)]:
            with self.subTest(pids=pids, running=running):
                with patch.object(self.runtime, "pids", return_value=pids), patch.object(
                        self.runtime, "state", return_value={"running": running}):
                    with self.assertRaises(install_app.InstallError):
                        self.install()
                self.assert_payload("old build")
                self.assertFalse(self.runtime.quit_requested)

    def test_profile_owner_blocks_swap_even_without_visible_process_or_socket(self):
        self.bundle(self.app, "old build")
        with install_app.exclusive_lock(self.runtime.profile_lock):
            with self.assertRaises(install_app.InstallError):
                self.install()
        self.assert_payload("old build")

    def test_new_owner_after_quit_prevents_swap(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        self.runtime.after_quit = self.runtime.start
        with self.assertRaises(install_app.InstallError):
            self.install()
        self.assert_payload("old build")
        self.assertEqual(self.restarts, [])

    def test_final_process_and_control_rechecks_are_inside_both_locks(self):
        self.bundle(self.app, "old build")
        for signal in ("pids", "state"):
            with self.subTest(signal=signal):
                original = getattr(self.runtime, signal)
                calls = 0

                def appeared(*args):
                    nonlocal calls
                    calls += 1
                    if calls == 1:
                        return original(*args)
                    self.assert_lock_held(self.runtime.profile_lock)
                    self.assert_lock_held(self.app.parent / ".Galley Proof.install.lock")
                    return ["4243"] if signal == "pids" else {"running": True}

                with patch.object(self.runtime, signal, side_effect=appeared):
                    with self.assertRaisesRegex(install_app.InstallError, "appeared"):
                        self.install()
                self.assert_payload("old build")

    def test_new_app_cannot_acquire_profile_during_swap_gap(self):
        self.bundle(self.app, "old build")
        rename = Path.rename
        attempted = []

        def swap(path, target):
            result = rename(path, target)
            if path == self.app:
                self.assertFalse(self.app.exists())
                self.assert_lock_held(self.app.parent / ".Galley Proof.install.lock")
                # Separate process, not merely a mocked lock: a new app cannot own this profile.
                probe = RUN([sys.executable, "-B", "-c", """
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print('blocked')
else:
    sys.exit('unexpected profile ownership during swap')
finally:
    os.close(fd)
""", str(self.runtime.profile_lock)], text=True, capture_output=True, timeout=10)
                self.assertEqual(probe.returncode, 0, probe.stderr)
                self.assertEqual(probe.stdout.strip(), "blocked")
                attempted.append(True)
            return result

        with patch.object(Path, "rename", swap):
            self.install()
        self.assertTrue(attempted)
        self.assert_payload("new build")

    def test_competing_checkout_cannot_build_or_touch_staging(self):
        self.bundle(self.app, "old build")
        competing = self.root / "another checkout"
        competing.mkdir()
        script_dir = Path(__file__).resolve().parent

        def compete():
            payload = self.stages[-1] / "payload"
            result = RUN([sys.executable, "-B", "-c", """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from install_app import InstallError, install_app
try:
    install_app(Path(sys.argv[2]), Path.home())
except InstallError as error:
    print(error)
else:
    sys.exit('competing installer was not blocked')
""", str(script_dir), str(competing)], env=dict(os.environ, PATH=""),
                         text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("another installer owns", result.stdout)
            self.assertEqual(payload.read_text(), "new build")
            self.assert_payload("old build")

        self.package_hook = compete
        self.install()
        self.assert_payload("new build")

    def test_replacement_failure_or_cancellation_rolls_back_under_lock_and_restarts(self):
        self.bundle(self.app, "old build")
        rename = Path.rename
        for failure in (OSError("failed swap"), KeyboardInterrupt()):
            with self.subTest(failure=type(failure).__name__):
                self.runtime.start()

                def fail_stage(path, target):
                    self.assert_lock_held(self.runtime.profile_lock)
                    self.assert_lock_held(self.app.parent / ".Galley Proof.install.lock")
                    if path.name == "Galley Proof.app" and path != self.app:
                        raise failure
                    return rename(path, target)

                with patch.object(Path, "rename", fail_stage), self.assertRaises(type(failure)):
                    self.install()
                self.assert_payload("old build")
                self.assertEqual(self.restarts[-1], "old build")
                self.assertFalse(self.stages[-1].parent.exists())
                self.runtime.close()

    def test_rollback_failure_retains_backup_even_across_a_later_install(self):
        self.bundle(self.app, "old build")
        rename = Path.rename

        def fail_restore(path, target):
            if path != self.app:
                raise OSError("move failed")
            return rename(path, target)

        with patch.object(Path, "rename", fail_restore), patch("sys.stderr"), self.assertRaisesRegex(
                install_app.InstallError, "Rollback failed"):
            self.install()
        backup = self.stages[-1].parent / "previous.app"
        self.assertEqual((backup / "payload").read_text(), "old build")
        self.install()
        self.assert_payload("new build")
        self.assertEqual((backup / "payload").read_text(), "old build")

    def test_build_or_packaging_failure_does_not_quit_or_replace(self):
        self.bundle(self.app, "old build")
        self.runtime.start()
        for target in (self.commands, self.package):
            original = target.side_effect
            target.side_effect = OSError("build failed")
            try:
                with self.assertRaises(OSError):
                    self.install()
            finally:
                target.side_effect = original
            self.assert_payload("old build")
            self.assertFalse(self.runtime.quit_requested)
            self.assertEqual(list(self.app.parent.glob(".Galley-Proof-install-*")), [])

    def test_symlink_destination_is_not_replaced(self):
        other = self.root / "other.app"
        self.bundle(other, "unrelated")
        self.app.parent.mkdir(parents=True)
        self.app.symlink_to(other, target_is_directory=True)
        with self.assertRaises(install_app.InstallError):
            self.install()
        self.assertEqual((other / "payload").read_text(), "unrelated")
        self.commands.assert_not_called()


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.environment = patch.dict(os.environ, HOME=str(self.home), GALLEY_PROFILE="test")
        self.environment.start()
        self.addCleanup(self.environment.stop)
        self.runtime = install_app.ViewerRuntime(self.home / "Applications/Galley Proof.app", self.home)

    def test_detection_uses_full_executable_path_not_argv_or_name_alone(self):
        for arguments in ("", " --review /a checkout", " /a draft.md"):
            with self.subTest(arguments=arguments):
                def command(argv, **kwargs):
                    if argv == ["pgrep", "-x", "GalleyProof"]:
                        output = "4242\n4243\n4244\n"
                    elif argv == ["ps", "-ww", "-p", "4242", "-o", "comm="]:
                        output = str(self.runtime.executable)
                    elif argv == ["ps", "-ww", "-p", "4243", "-o", "comm="]:
                        output = str(self.home / "Other.app/Contents/MacOS/GalleyProof")
                    elif argv == ["ps", "-ww", "-p", "4244", "-o", "comm="]:
                        return subprocess.CompletedProcess(argv, 1, stdout="")
                    elif argv[-1] == "command=":
                        output = str(self.runtime.executable) + arguments
                    else:
                        self.fail(f"unexpected process query: {argv}")
                    return subprocess.CompletedProcess(argv, 0, stdout=output)
                with patch("install_app.subprocess.run", side_effect=command):
                    self.assertEqual(self.runtime.pids(), ["4242"])

    def test_process_query_failures_do_not_look_like_a_stopped_app(self):
        with patch("install_app.subprocess.run", return_value=subprocess.CompletedProcess([], 2)):
            with self.assertRaises(subprocess.CalledProcessError):
                self.runtime.pids()

    def test_control_uses_default_profile_and_rejects_malformed_or_wrong_owner_state(self):
        states = [None, [], {}, {"ok": False, "running": False}, {"ok": True, "running": 0},
                  {"ok": True, "running": True, "profile": "other"}]
        for state in states:
            with self.subTest(state=state), patch("install_app.subprocess.run", return_value=
                    subprocess.CompletedProcess([], 0, stdout=json.dumps(state))):
                with self.assertRaises(install_app.InstallError):
                    self.runtime.state(self.runtime.executable)
        state = {"ok": True, "running": False, "profile": "default", "tabs": []}
        with patch("install_app.subprocess.run", return_value=
                subprocess.CompletedProcess([], 0, stdout=json.dumps(state))) as run:
            self.assertEqual(self.runtime.state(self.runtime.executable), state)
        self.assertEqual(run.call_args.args[0], [str(self.runtime.executable), "--control-list", "--json"])
        self.assertEqual(run.call_args.kwargs["env"]["GALLEY_PROFILE"], "")

    def test_unreadable_control_reply_explains_safe_upgrade(self):
        for args in [{"side_effect": subprocess.CalledProcessError(1, "--control-list")},
                     {"return_value": subprocess.CompletedProcess([], 0, stdout="not JSON")}]:
            with patch("install_app.subprocess.run", **args), self.assertRaisesRegex(
                    install_app.InstallError, "wait for Pi.*Command-Q"):
                self.runtime.state(self.runtime.executable)

    def test_normal_quit_targets_inspected_pid_and_never_escalates_on_timeout(self):
        with patch("install_app.subprocess.run") as run, patch.object(
                self.runtime, "pids", return_value=["4242"]), patch("install_app.time.sleep"), patch(
                "install_app.time.monotonic", side_effect=[0, 1, 6]):
            with self.assertRaisesRegex(install_app.InstallError, "did not quit"):
                self.runtime.quit("4242")
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0][-2:], [str(self.runtime.executable), "4242"])
        self.assertIn("app.terminate;", run.call_args.kwargs["input"])
        self.assertNotIn("forceTerminate", run.call_args.kwargs["input"])

    def test_another_profile_owner_prevents_restart(self):
        self.runtime.app.mkdir(parents=True)
        with install_app.exclusive_lock(self.runtime.profile_lock), patch.object(
                self.runtime, "pids", return_value=[]), patch("install_app.subprocess.run") as run:
            with self.assertRaises(install_app.InstallError):
                self.runtime.restart_if_stopped()
        run.assert_not_called()

    def test_build_shell_only_delegates_to_transaction(self):
        commands = self.home / "commands"
        commands.mkdir()
        python = commands / "python3"
        python.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
        python.chmod(0o755)
        script = Path(__file__).with_name("build-app.sh").resolve()
        for args in ([], ["--eager-restart"]):
            result = RUN(["/bin/bash", str(script), *args], env=dict(os.environ, PATH=f"{commands}:/usr/bin:/bin"),
                         capture_output=True, text=True, check=True)
            self.assertEqual(result.stdout.splitlines(), [str(script.with_name("install_app.py")), *args])


if __name__ == "__main__":
    unittest.main()
