import contextlib
import hashlib
import importlib.util
import io
import os
import plistlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "archify_cli",
    ROOT / "archify.py",
)
archify = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(archify)


class ArchifyCLITests(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory(
            prefix="archify-cli-tests-"
        )
        self.root = Path(self.tempdir.name)

    def tearDown(self):
        self.tempdir.cleanup()

    def make_app(self, name="Test.app"):
        app = self.root / name
        (app / "Contents" / "MacOS").mkdir(parents=True)
        return app

    def make_signed_app(
        self, name="Test.app", folder=None, tool="/usr/bin/true"
    ):
        """A signed app whose program holds code for both kinds of Mac."""
        app = (folder or self.root) / name
        runner = app / "Contents" / "MacOS" / "Runner"
        runner.parent.mkdir(parents=True)
        self.copy_tool(tool, runner)
        (app / "Contents" / "Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "CFBundleExecutable": "Runner",
                    "CFBundleIdentifier": f"test.archify.{Path(name).stem}",
                    "CFBundlePackageType": "APPL",
                }
            )
        )
        self.sign(app)
        return app

    def copy_tool(self, tool, path, architecture=None):
        path.parent.mkdir(parents=True, exist_ok=True)
        if architecture:
            self.assertTrue(
                archify.extract_slice(tool, architecture, str(path))
            )
        else:
            shutil.copyfile(tool, path)
        path.chmod(0o755)

    def sign(self, path, entitlements=None):
        options = []
        if entitlements:
            file = self.root / "entitlements.plist"
            file.write_bytes(plistlib.dumps(entitlements))
            options = ["--entitlements", str(file)]
        subprocess.run(
            [archify.CODESIGN, "--force", "--sign", "-", *options, str(path)],
            check=True,
            capture_output=True,
        )

    def make_mach(self, path, architectures, file_type):
        """A Mach-O file that is only headers: enough to read, not to run."""
        processors = {
            "i386": (7, 3),
            "x86_64": (0x01000007, 3),
            "x86_64h": (0x01000007, 8),
            "arm64": (0x0100000C, 0),
            "arm64e": (0x0100000C, 2),
        }
        size = 8192
        slices = [
            struct.pack("<IIII", 0xFEEDFACF, *processors[name], file_type)
            .ljust(size, b"\0")
            for name in architectures
        ]
        data = slices[0]
        if len(slices) > 1:
            data = struct.pack(">II", 0xCAFEBABE, len(slices))
            for index, name in enumerate(architectures):
                data += struct.pack(
                    ">IIIII", *processors[name], size * (index + 1), size, 13
                )
            data = data.ljust(size, b"\0") + b"".join(slices)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def make_program(self, path, *architectures):
        self.make_mach(path, architectures, archify.MH_EXECUTE)

    def make_library(self, path, *architectures):
        self.make_mach(path, architectures, 6)

    def run_cli(self, *arguments):
        """Runs main and returns its exit status and printed messages."""
        output = io.StringIO()
        with mock.patch(
            "sys.argv", ["archify.py", *map(str, arguments)]
        ), contextlib.redirect_stdout(output):
            status = archify.main()
        return status, output.getvalue()

    def make_output(self):
        output = self.root / "Output"
        output.mkdir()
        return output

    @staticmethod
    def tree(folder):
        return {
            str(path.relative_to(folder)): (
                path.lstat().st_mode,
                path.lstat().st_mtime_ns,
                path.read_bytes() if path.is_file() else None,
            )
            for path in [folder, *folder.rglob("*")]
        }

    def test_is_mach_uses_header_not_executable_bit(self):
        binary = self.root / "binary"
        binary.write_bytes(
            b"\xca\xfe\xba\xbe" + b"payload"
        )
        binary.chmod(0o644)
        self.assertTrue(
            archify.is_mach(str(binary))
        )

        text = self.root / "text"
        text.write_text("hello", encoding="utf-8")
        self.assertFalse(
            archify.is_mach(str(text))
        )

    def test_preferred_architecture_matches_rules(self):
        self.assertEqual(
            archify.preferred_architecture(
                ["x86_64", "arm64"],
                "arm64",
            ),
            "arm64",
        )
        self.assertEqual(
            archify.preferred_architecture(
                ["x86_64", "arm64e"],
                "arm64",
            ),
            "arm64e",
        )
        self.assertEqual(
            archify.preferred_architecture(
                ["i386", "x86_64"],
                "x86_64",
            ),
            "x86_64",
        )
        # Never code for the other kind of Mac.
        self.assertIsNone(
            archify.preferred_architecture(
                ["i386", "x86_64"],
                "arm64",
            )
        )
        self.assertIsNone(
            archify.preferred_architecture(
                ["arm64"],
                "arm64",
            )
        )
        self.assertEqual(
            archify.preferred_architecture(
                ["x86_64", "arm64e.x1"],
                "arm64",
            ),
            "arm64e.x1",
        )
        self.assertEqual(
            archify.preferred_architecture(
                ["arm64", "x86_64h"],
                "x86_64",
            ),
            "x86_64h",
        )

    def test_mach_parser_handles_modern_fat_slices_without_lipo(self):
        binary = self.root / "fat-binary"
        data = bytearray(b"\xca\xfe\xba\xbe")
        data += struct.pack(">I", 3)
        data += struct.pack(
            ">IIIII",
            0x01000007,
            3,
            0x1000,
            0x2000,
            12,
        )
        data += struct.pack(
            ">IIIII",
            0x0100000C,
            0x80000002,
            0x3000,
            0x4000,
            12,
        )
        data += struct.pack(
            ">IIIII",
            0x0100000C,
            0x8000000C,
            0x7000,
            0x5000,
            12,
        )
        binary.write_bytes(data)

        with mock.patch.object(
            archify,
            "run_process",
            side_effect=AssertionError(
                "architecture inspection must not spawn lipo"
            ),
        ):
            self.assertEqual(
                archify.get_mach_slices(str(binary)),
                [
                    ("x86_64", 0x2000),
                    ("arm64e", 0x4000),
                    ("arm64e.x1", 0x5000),
                ],
            )
            self.assertEqual(
                archify.get_architectures(str(binary)),
                ["x86_64", "arm64e", "arm64e.x1"],
            )

    def test_mach_parser_handles_fat64_and_rejects_symlink(self):
        binary = self.root / "fat64"
        data = bytearray(b"\xca\xfe\xba\xbf")
        data += struct.pack(">I", 2)
        data += struct.pack(
            ">IIQQII",
            0x01000007,
            8,
            0x100000000,
            0x12345,
            14,
            0,
        )
        data += struct.pack(
            ">IIQQII",
            0x0100000C,
            2,
            0x200000000,
            0x23456,
            14,
            0,
        )
        binary.write_bytes(data)
        link = self.root / "fat64-link"
        link.symlink_to(binary)

        self.assertEqual(
            archify.get_architectures(str(binary)),
            ["x86_64h", "arm64e"],
        )
        self.assertIsNone(
            archify.get_architectures(str(link))
        )

    def test_machine_architecture_reports_physical_apple_silicon(self):
        if os.uname().sysname != "Darwin":
            self.skipTest("macOS-specific host architecture behavior")

        result = archify.run_process(
            ["/usr/sbin/sysctl", "-n", "hw.optional.arm64"],
            stdout=archify.subprocess.PIPE,
            stderr=archify.subprocess.DEVNULL,
            text=True,
        )
        if result.returncode != 0 or result.stdout.strip() != "1":
            self.skipTest("not running on Apple Silicon hardware")

        self.assertEqual(
            archify.machine_architecture(),
            "arm64",
        )

    def test_duplicate_app_copies_and_refuses_collision(self):
        app = self.make_app()
        runner = (
            app / "Contents" / "MacOS" / "Runner"
        )
        runner.write_bytes(b"payload")
        output = self.root / "Output"
        output.mkdir()

        copied = Path(
            archify.duplicate_app(
                str(app),
                str(output),
            )
        )
        self.assertEqual(
            (
                copied
                / "Contents"
                / "MacOS"
                / "Runner"
            ).read_bytes(),
            b"payload",
        )
        with self.assertRaises(RuntimeError):
            archify.duplicate_app(
                str(app),
                str(output),
            )

    def test_failed_run_removes_only_its_own_copy(self):
        app = self.make_app()
        (app / "Contents" / "MacOS" / "Runner").write_bytes(b"payload")
        before = self.tree(app)
        output = self.make_output()
        other = output / "Other.app"
        other.mkdir()
        copy = output / app.name

        def fail(*_args, **_kwargs):
            # The copy has no visible name until every step succeeded.
            self.assertFalse(copy.exists())
            raise RuntimeError("failed")

        with mock.patch.object(
            archify, "thin_app_transactionally", side_effect=fail
        ):
            status, messages = self.run_cli("-app", app, "-o", output, "-Ns")
        self.assertEqual(status, 1)
        self.assertIn("No optimized copy was made", messages)
        self.assertEqual(list(output.iterdir()), [other])
        self.assertEqual(self.tree(app), before)

        def take_the_name(*_args, **_kwargs):
            copy.mkdir()
            return []

        with mock.patch.object(
            archify, "thin_app_transactionally", side_effect=take_the_name
        ):
            status, _ = self.run_cli("-app", app, "-o", output, "-Ns")
        self.assertEqual(status, 1)
        self.assertEqual(sorted(output.iterdir()), [other, copy])
        self.assertEqual(list(copy.iterdir()), [])

    def test_duplicate_app_cleans_partial_on_failure(self):
        app = self.make_app()
        output = self.root / "Output"
        output.mkdir()
        fake_ditto = self.root / "fake-ditto"
        fake_ditto.write_text(
            "#!/bin/sh\n"
            "for arg in \"$@\"; do dest=\"$arg\"; done\n"
            "mkdir -p \"$dest\"\n"
            "echo partial > \"$dest/partial\"\n"
            "exit 42\n",
            encoding="utf-8",
        )
        fake_ditto.chmod(0o755)

        with mock.patch.object(
            archify,
            "DITTO",
            str(fake_ditto),
        ):
            with self.assertRaises(RuntimeError):
                archify.duplicate_app(
                    str(app),
                    str(output),
                )

        self.assertFalse(
            (output / app.name).exists()
        )
        self.assertEqual(list(output.iterdir()), [])

    def test_duplicate_app_never_merges_into_or_deletes_a_raced_destination(self):
        app = self.make_app()
        output = self.root / "Output"
        output.mkdir()
        planted = output / app.name
        for status in (0, 42):
            fake_ditto = self.root / f"fake-ditto-{status}"
            fake_ditto.write_text(
                "#!/bin/sh\n"
                "for arg in \"$@\"; do dest=\"$arg\"; done\n"
                f"mkdir -p \"$dest\" \"{planted}\"\n"
                f"echo other > \"{planted}/other\"\n"
                f"exit {status}\n",
                encoding="utf-8",
            )
            fake_ditto.chmod(0o755)

            with mock.patch.object(archify, "DITTO", str(fake_ditto)):
                with self.assertRaises(RuntimeError):
                    archify.duplicate_app(str(app), str(output))

            self.assertEqual(sorted(p.name for p in planted.iterdir()), ["other"])
            self.assertEqual(
                (planted / "other").read_text(encoding="utf-8"), "other\n"
            )
            self.assertEqual([p.name for p in output.iterdir()], [app.name])
            shutil.rmtree(planted)

    def test_duplicate_app_refuses_folders_other_users_can_change(self):
        app = self.make_app()
        output = self.root / "Output"
        output.mkdir()
        output.chmod(0o777)
        with self.assertRaises(RuntimeError):
            archify.duplicate_app(str(app), str(output))
        self.assertEqual(list(output.iterdir()), [])

        output.chmod(0o755)
        subprocess.run(
            ["/bin/chmod", "+a", "everyone allow add_file,delete_child", str(output)],
            check=True,
        )
        with self.assertRaises(RuntimeError):
            archify.duplicate_app(str(app), str(output))
        subprocess.run(["/bin/chmod", "-N", str(output)], check=True)

        # Sticky folders such as /tmp are fine: others cannot rename our entries.
        output.chmod(0o1777)
        archify.duplicate_app(str(app), str(output))
        self.assertTrue((output / app.name).is_dir())

    def test_log_is_a_new_private_file(self):
        app = self.make_signed_app()
        target = self.root / "target.txt"
        target.write_text("keep", encoding="utf-8")
        symlink = self.root / "symlink-log.txt"
        symlink.symlink_to(target)
        dangling = self.root / "dangling-log.txt"
        dangling.symlink_to(self.root / "missing.txt")
        hardlink = self.root / "hardlink-log.txt"
        os.link(target, hardlink)
        output = self.make_output()
        for existing in (target, symlink, dangling, hardlink):
            status, _ = self.run_cli(
                "-app", app, "-o", output, "-Ns", "--log_file", existing
            )
            self.assertEqual(status, 1)
        self.assertEqual(target.read_text(encoding="utf-8"), "keep")
        self.assertFalse((self.root / "missing.txt").exists())
        self.assertEqual(list(output.iterdir()), [])

        log = self.root / "new-log.txt"
        previous = os.umask(0)
        try:
            status, messages = self.run_cli(
                "-app", app, "-o", output, "-Ns", "-L", log
            )
        finally:
            os.umask(previous)
        self.assertEqual(status, 0, messages)
        self.assertEqual(log.read_text(encoding="utf-8"), messages)
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)

    def test_no_log_by_default_and_existing_files_are_kept(self):
        app = self.make_signed_app()
        output = self.make_output()
        notes = output / "process_log.txt"
        notes.write_text("mine", encoding="utf-8")
        status, _ = self.run_cli("-app", app, "-o", output, "-Ns", "-l")
        self.assertEqual(status, 0)
        self.assertEqual(notes.read_text(encoding="utf-8"), "mine")
        self.assertEqual(sorted(output.iterdir()), [output / app.name, notes])

    def test_never_writes_inside_an_original_app(self):
        first = self.make_signed_app("First.app")
        second = self.make_signed_app("Second.app")
        nested = self.make_signed_app(
            "Nested.app", second / "Contents" / "Helpers"
        )
        output = self.make_output()
        before = self.tree(first), self.tree(second)
        link = self.root / "link"
        link.symlink_to(second / "Contents")

        for apps, folder in (
            ([first], first),
            ([first], first / "Contents" / "MacOS"),
            # Every app counts, not only the one being copied.
            ([first, second], second / "Contents"),
            ([first, second], link),
            # So does an app around the one being copied.
            ([nested], second / "Contents"),
            # And an app that is already where the copies go.
            ([nested, second], self.root),
        ):
            with mock.patch.object(archify, "duplicate_app") as duplicate:
                status, messages = self.run_cli("-app", *apps, "-o", folder)
            self.assertEqual(status, 1, (apps, folder))
            self.assertIn("Choose another output folder", messages)
            duplicate.assert_not_called()
        with self.assertRaises(RuntimeError):
            archify.duplicate_app(str(first), str(first / "Contents"))

        status, _ = self.run_cli(
            "-app", first, "-o", output, "-L", second / "Contents" / "log.txt"
        )
        self.assertEqual(status, 1)
        self.assertEqual(list(output.iterdir()), [])
        self.assertEqual((self.tree(first), self.tree(second)), before)

    def test_launching_is_opt_in_and_stops_on_failure(self):
        app = self.make_signed_app()
        output = self.make_output()
        with mock.patch.object(archify, "open_and_quit_app") as launch:
            status, _ = self.run_cli("-app", app, "-o", output, "-Ns")
            self.assertEqual(status, 0)
            launch.assert_not_called()
            shutil.rmtree(output / app.name)

            launch.side_effect = RuntimeError("did not open")
            with mock.patch.object(
                archify, "thin_app_transactionally"
            ) as thin:
                status, _ = self.run_cli(
                    "-app", app, "-o", output, "-Ns", "--launch"
                )
                self.assertEqual(status, 1)
                self.assertEqual(list(output.iterdir()), [])

                # A copy that is still open stays, but never looks finished.
                launch.side_effect = archify.CopyStillOpen("still open")
                status, messages = self.run_cli(
                    "-app", app, "-o", output, "-Ns", "--launch"
                )
                self.assertEqual(status, 1)
                self.assertIn("still open", messages)
                thin.assert_not_called()
        (hidden,) = output.iterdir()
        self.assertTrue(hidden.name.startswith(".archify-copy-"))

    def test_keeps_the_copy_when_checking_for_processes_fails(self):
        app = self.make_app()
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                output = self.root / str(interrupted)
                output.mkdir()
                errors = [OSError("could not start ps")]
                expected = archify.CopyStillOpen
                if interrupted:
                    errors.insert(0, KeyboardInterrupt(signal.SIGINT))
                    expected = archify.StoppedWhileOpen
                with mock.patch.object(archify, "OPEN", "/usr/bin/true"), \
                        mock.patch.object(archify, "processes_in", side_effect=errors), \
                        self.assertRaises(expected) as caught:
                    archify.duplicate_app(app, output, archify.open_and_quit_app)
                (folder,) = output.iterdir()
                self.assertEqual(folder.resolve(), caught.exception.folder)
                self.assertTrue((folder / app.name).is_dir())

    def test_quits_only_what_it_started_and_never_by_force(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        outside = self.root / "Outside"
        for tool in (runner, outside):
            self.copy_tool("/bin/sleep", tool)
            # macOS stops a plain copy of its own tools.
            self.sign(tool)
        opener = self.root / "open"
        opener.write_text(
            "#!/bin/sh\n"
            '"$2/Contents/MacOS/Runner" 60 >/dev/null 2>&1 &\n',
            encoding="utf-8",
        )
        opener.chmod(0o755)
        other = subprocess.Popen([str(outside), "60"])
        self.addCleanup(other.wait)
        self.addCleanup(other.kill)

        with mock.patch.object(archify, "OPEN", str(opener)):
            archify.open_and_quit_app(str(app), 1, 5)
            self.assertEqual(archify.processes_in(str(app)), set())

            opener.write_text(
                "#!/bin/sh\ntrap '' TERM\n"
                '"$2/Contents/MacOS/Runner" 60 >/dev/null 2>&1 &\n',
                encoding="utf-8",
            )
            with self.assertRaises(archify.CopyStillOpen):
                archify.open_and_quit_app(str(app), 1, 1)
            running = archify.processes_in(str(app))
            self.assertEqual(len(running), 1)
            for pid in running:
                os.kill(pid, signal.SIGKILL)

            # Nothing opened here, but macOS may have opened it elsewhere.
            opener.write_text("#!/bin/sh\n", encoding="utf-8")
            with self.assertRaises(archify.CopyStillOpen):
                archify.open_and_quit_app(str(app), 0.5, 1)
            opener.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            with self.assertRaises(RuntimeError):
                archify.open_and_quit_app(str(app), 0.5, 1)
        self.assertIsNone(other.poll())

    def test_stop_records_the_unfinished_folder_in_the_log(self):
        app = self.make_app()
        output = self.make_output()
        log = self.root / "stop.log"
        args = [
            "archify.py", "-app", str(app), "-o", str(output),
            "-Ns", "--launch", "-L", str(log),
        ]
        stopped = archify.StoppedWhileOpen(signal.SIGTERM)
        messages = io.StringIO()
        with mock.patch("sys.argv", args), mock.patch.object(signal, "signal"), \
             mock.patch.object(archify, "open_and_quit_app", side_effect=stopped), \
             contextlib.redirect_stdout(messages):
            self.assertEqual(archify.run(), 128 + signal.SIGTERM)
        (folder,) = output.iterdir()
        self.assertIn(str(folder.resolve()), log.read_text())
        self.assertEqual(log.read_text(), messages.getvalue())

    def test_stopping_while_the_copy_is_open(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        self.copy_tool("/bin/sleep", runner)
        self.sign(runner)
        opener = self.root / "open"
        script = (
            "import os, signal, sys, threading, archify\n"
            "archify.OPEN = sys.argv.pop()\n"
            "wait = float(sys.argv.pop())\n"
            "end = archify.end_processes\n"
            "archify.end_processes = lambda app, _: end(app, wait)\n"
            "threading.Timer(\n"
            "    3, os.kill, (os.getpid(), signal.SIGTERM)\n"
            ").start()\n"
            "raise SystemExit(archify.run())\n"
        )
        # One that quits when asked, one that doesn't, and one that hasn't
        # opened yet. The first gets longer, for a busy Mac: the wait is over
        # as soon as it quits.
        run = '"$2/Contents/MacOS/Runner" 60 >/dev/null 2>&1 &\n'
        for name, body, wait, is_kept in (
            ("quits", run, 30, False),
            ("stays", "trap '' TERM\n" + run, 1, True),
            ("unseen", "", 1, True),
        ):
            with self.subTest(name):
                opener.write_text("#!/bin/sh\n" + body, encoding="utf-8")
                opener.chmod(0o755)
                output = self.root / f"Output {name}"
                output.mkdir()
                result = subprocess.run(
                    [
                        sys.executable, "-c", script, "-app", str(app),
                        "-Ns", "--launch", "-o", str(output),
                        str(wait), str(opener),
                    ],
                    cwd=Path(archify.__file__).parent,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                self.assertEqual(
                    result.returncode, 128 + signal.SIGTERM, result
                )
                kept = list(output.iterdir())
                self.assertEqual(len(kept), int(is_kept), result)
                for folder in kept:
                    self.assertIn(str(folder), result.stdout)
                    for pid in archify.processes_in(str(folder)):
                        os.kill(pid, signal.SIGKILL)

    def test_keeps_one_cpu_family_for_the_whole_app(self):
        def kept(target="arm64"):
            return archify.architecture_to_keep(app, target)

        app = self.make_app()
        contents = app / "Contents"
        library = contents / "Frameworks" / "Library.dylib"
        self.make_library(library, "x86_64", "arm64")
        self.assertEqual(kept(), "arm64")

        # Every program has the wanted family. What macOS can't run or load
        # anymore, object files and debug symbols don't count.
        program = contents / "MacOS" / "Runner"
        self.make_program(program, "x86_64", "arm64")
        self.make_program(contents / "MacOS" / "Old", "i386")
        self.make_library(contents / "PlugIns" / "Old.dylib", "i386")
        self.make_mach(contents / "Resources" / "object.o", ["x86_64"], 1)
        self.make_mach(contents / "Resources" / "symbols", ["x86_64"], 10)
        self.assertEqual(kept(), "arm64")
        self.assertEqual(kept("x86_64"), "x86_64")

        # A nested helper, even one kept as a resource, without it.
        helper = contents / "Resources" / "Helper.app" / "Contents" / "MacOS"
        self.make_program(helper / "Helper", "x86_64")
        self.assertIsNone(kept())
        self.assertEqual(kept("x86_64"), "x86_64")

        # Only for the other kind of Mac.
        self.make_program(program, "i386", "x86_64")
        self.assertEqual(kept(), "x86_64")
        self.make_program(program, "arm64")
        self.make_program(helper / "Helper", "arm64", "arm64e")
        self.assertEqual(kept("x86_64"), "arm64")

    def test_a_library_or_plugin_for_the_other_family_keeps_all_code(self):
        app = self.make_app()
        contents = app / "Contents"
        program = contents / "MacOS" / "Runner"
        library = contents / "Frameworks" / "Library.dylib"
        plugin = contents / "PlugIns" / "Legacy"
        self.make_program(program, "x86_64", "arm64")
        self.make_library(library, "x86_64", "arm64")
        for file_type in (6, 8):
            for only, target, fine in (
                ("x86_64", "arm64", "x86_64"),
                ("arm64", "x86_64", "arm64"),
            ):
                self.make_mach(plugin, [only], file_type)
                self.assertIsNone(archify.architecture_to_keep(app, target))
                self.assertEqual(
                    archify.architecture_to_keep(app, fine), fine
                )

        self.make_mach(plugin, ["x86_64"], 8)
        before = self.tree(app)
        status, messages = self.run_cli("-app", app, "-arch", "arm64", "-n")
        self.assertEqual(status, 0)
        self.assertIn(archify.MIXED_APP, messages)
        self.assertEqual(
            archify.thin_app_transactionally(str(app), "arm64"), []
        )
        self.assertEqual(self.tree(app), before)

        # The programs only run on Intel, and a library lacks that.
        self.make_program(program, "x86_64")
        self.assertEqual(archify.architecture_to_keep(app, "arm64"), "x86_64")
        self.make_library(library, "arm64")
        self.assertIsNone(archify.architecture_to_keep(app, "arm64"))

        # Without any program, the libraries decide.
        program.unlink()
        self.assertIsNone(archify.architecture_to_keep(app, "arm64"))
        library.unlink()
        self.assertEqual(archify.architecture_to_keep(app, "arm64"), "x86_64")

    def test_stop_does_not_claim_failed_cleanup_succeeded(self):
        app = self.make_app()
        output = self.root / "Output"
        output.mkdir()

        def interrupt(_):
            raise KeyboardInterrupt(signal.SIGINT)

        def run_copy():
            return archify.duplicate_app(app, output, finish=interrupt)

        messages = io.StringIO()
        with mock.patch.object(archify, "main", run_copy), \
             mock.patch.object(signal, "signal"), \
             mock.patch.object(shutil, "rmtree"), \
             contextlib.redirect_stdout(messages):
            self.assertEqual(archify.run(), 128 + signal.SIGINT)
        self.assertEqual(len(list(output.iterdir())), 1)
        self.assertIn("Unfinished files are still at", messages.getvalue())
        self.assertNotIn("copy was removed", messages.getvalue())

    def test_sizes_use_decimal_units_like_finder(self):
        self.assertEqual(archify.human_readable_size(1_000), "1.00 KB")
        self.assertEqual(archify.human_readable_size(1_000_000), "1.00 MB")
        self.assertEqual(archify.human_readable_size(1_000_000_000_000_000), "1.00 PB")

    def test_stopping_a_run_leaves_no_copy(self):
        app = self.make_app()
        program = app / "Contents" / "MacOS" / "Runner"
        self.make_program(program, "x86_64", "arm64")
        # Stops in the middle, once there is something to clean up.
        script = (
            "import os, signal, sys, time, archify\n"
            "number = int(sys.argv.pop())\n"
            # Shells have their background jobs ignore this one.
            "signal.signal(signal.SIGINT, signal.default_int_handler)\n"
            "def thin(*_, **__):\n"
            "    assert os.listdir(sys.argv[-1])\n"
            "    os.kill(os.getpid(), number)\n"
            "    time.sleep(30)\n"
            "archify.thin_app_transactionally = thin\n"
            "raise SystemExit(archify.run())\n"
        )
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=number):
                output = self.root / f"Stopped {int(number)}"
                output.mkdir()
                result = subprocess.run(
                    [
                        sys.executable, "-c", script,
                        "-app", str(app), "-Ns", "-o", str(output),
                        str(int(number)),
                    ],
                    cwd=Path(archify.__file__).parent,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                self.assertEqual(result.returncode, 128 + number, result)
                self.assertIn("Stopped.", result.stdout)
                self.assertNotIn("Traceback", result.stderr)
                self.assertEqual(os.listdir(output), [])

    def test_never_mixes_the_two_apple_silicon_kinds(self):
        app = self.make_app()
        program = app / "Contents" / "MacOS" / "Runner"
        helper = app / "Contents" / "MacOS" / "Helper"
        self.make_program(program, "x86_64", "arm64e")
        self.assertEqual(archify.architecture_to_keep(app, "arm64"), "arm64e")
        self.make_program(helper, "x86_64", "arm64")
        self.assertIsNone(archify.architecture_to_keep(app, "arm64"))
        self.make_program(program, "x86_64", "arm64", "arm64e")
        self.assertEqual(archify.architecture_to_keep(app, "arm64"), "arm64")
        self.assertEqual(archify.architecture_to_keep(app, "x86_64"), "x86_64")

        # Nor can a program load a library that lacks what it keeps.
        library = app / "Contents" / "Frameworks" / "Library.dylib"
        self.make_library(library, "x86_64", "arm64e")
        self.assertIsNone(archify.architecture_to_keep(app, "arm64"))
        self.make_library(library, "x86_64h", "arm64")
        self.assertEqual(archify.architecture_to_keep(app, "arm64"), "arm64")
        self.assertIsNone(archify.architecture_to_keep(app, "x86_64"))
        for path in (program, helper):
            self.make_program(path, "x86_64h", "arm64")
        self.make_library(library, "x86_64", "arm64")
        self.assertEqual(
            archify.architecture_to_keep(app, "x86_64"), "x86_64h"
        )

    def test_an_unreadable_library_stops_the_estimate(self):
        app = self.make_app()
        self.make_program(
            app / "Contents" / "MacOS" / "Runner", "x86_64", "arm64"
        )
        library = app / "Contents" / "Frameworks" / "Library.dylib"
        self.make_library(library, "x86_64")
        for path in (library, library.parent):
            with self.subTest(path=path):
                mode = path.stat().st_mode
                path.chmod(0)
                try:
                    status, log = self.run_cli("-app", app, "-arch", "arm64", "-n")
                finally:
                    path.chmod(mode)
                self.assertEqual(status, 1, log)
                self.assertNotIn("Would remove", log)

    def test_a_link_loop_is_reported_without_a_traceback(self):
        app = self.make_app()
        loop = self.root / "Loop.app"
        loop.symlink_to(loop)
        output = self.make_output()
        for arguments in (
            ("-app", loop, "-n"),
            ("-app", loop, "-o", output, "-Ns"),
            ("-app", app, "-o", loop, "-Ns"),
            ("-app", app, "-n", "-L", loop / "log.txt"),
        ):
            with self.subTest(arguments=arguments):
                status, log = self.run_cli(*arguments)
                self.assertEqual(status, 1)
                self.assertIn(loop.name, log)
        self.assertEqual(list(output.iterdir()), [])

    def test_the_same_app_counts_once(self):
        app = self.make_app()
        self.make_program(
            app / "Contents" / "MacOS" / "Runner", "x86_64", "arm64"
        )
        link = self.root / "Link.app"
        link.symlink_to(app)
        _, once = self.run_cli("-app", app, "-n")
        _, twice = self.run_cli("-app", app, link, "-n")
        self.assertEqual(once, twice)

        output = self.make_output()
        status, _ = self.run_cli("-app", app, link, "-o", output, "-Ns")
        self.assertEqual(status, 0)
        self.assertEqual(os.listdir(output), [app.name])

    def test_apps_with_one_name_are_flagged_before_copying(self):
        app = self.make_app()
        other = self.root / "Other" / app.name
        shutil.copytree(app, other)
        output = self.make_output()
        status, messages = self.run_cli(
            "-app", app, other, "-o", output, "-Ns"
        )
        self.assertEqual(status, 1)
        self.assertIn("same name", messages)
        self.assertEqual(os.listdir(output), [])

    def test_app_for_the_other_kind_of_mac_keeps_its_own_code(self):
        app = self.make_app()
        program = app / "Contents" / "MacOS" / "Runner"
        library = app / "Contents" / "Frameworks" / "Library.dylib"
        self.make_program(program, "i386", "x86_64")
        self.make_library(library, "x86_64", "arm64")
        with contextlib.redirect_stdout(io.StringIO()):
            estimate = archify.dry_run(str(app), "arm64", False)
        self.assertEqual(estimate, 2 * 8192)
        changed = archify.thin_app_transactionally(str(app), "arm64")
        self.assertEqual(len(changed), 2)
        for path in (program, library):
            self.assertEqual(archify.get_architectures(str(path)), ["x86_64"])

    def test_file_without_the_kept_family_stays_whole(self):
        app = self.make_app()
        program = app / "Contents" / "MacOS" / "Runner"
        symbols = app / "Contents" / "Resources" / "symbols"
        self.make_program(program, "x86_64", "arm64")
        self.make_mach(symbols, ["i386", "x86_64"], 10)
        before = symbols.read_bytes()
        changed = archify.thin_app_transactionally(str(app), "arm64")
        self.assertEqual(changed, [str(program.resolve())])
        self.assertEqual(symbols.read_bytes(), before)

    ATTRIBUTES = {
        "com.example.note": "keep",
        "com.apple.quarantine": "0081;66000000;Test;",
        "com.apple.ResourceFork": "unique",
    }

    def add_attributes(self, path, names):
        for name in names:
            subprocess.run(
                [
                    "/usr/bin/xattr", "-w", name, self.ATTRIBUTES[name],
                    str(path),
                ],
                check=True,
            )

    def assert_attributes(self, path, names):
        self.assertEqual(
            archify.extended_attributes(path),
            {
                name.encode(): self.ATTRIBUTES[name].encode()
                for name in names
            },
        )

    def test_thinning_keeps_attributes_and_the_resource_fork(self):
        # codesign refuses to sign a file with a resource fork.
        plain = ["com.example.note", "com.apple.quarantine"]
        for index, (names, options) in enumerate(
            (
                (list(self.ATTRIBUTES), ["-Ns"]),
                (list(self.ATTRIBUTES), ["-Ns", "-Nc"]),
                (plain, ["-Ns"]),
                (plain, ["-Ns"]),
                (plain, ["-Ns", "-cs"]),
            )
        ):
            app = self.make_signed_app(f"App{index}.app", tool="/bin/ls")
            name = Path("Contents", "MacOS", "Runner")
            self.add_attributes(app / name, names)
            has_list = index < 3
            if has_list:
                subprocess.run(
                    [
                        "/bin/chmod", "+a", "everyone deny writeattr",
                        str(app / name),
                    ],
                    check=True,
                )
            output = self.root / f"Output{index}"
            output.mkdir()
            status, messages = self.run_cli("-app", app, "-o", output, *options)
            self.assertEqual(status, 0, messages)
            copied = output / app.name / name
            self.assertEqual(len(archify.get_architectures(str(copied))), 1)
            self.assert_attributes(copied, names)
            # An access list could forbid the steps of compression.
            self.assertEqual(
                bool(copied.lstat().st_flags & archify.UF_COMPRESSED),
                not has_list,
            )
            self.assert_attributes(app / name, names)
            listing = subprocess.run(
                ["/bin/ls", "-le", str(copied)],
                check=True, capture_output=True, text=True,
            ).stdout
            self.assertEqual("deny writeattr" in listing, has_list)

    def test_file_whose_attributes_cannot_be_kept_stays_whole(self):
        app = self.make_signed_app()
        output = self.make_output()
        real = archify.extended_attributes

        def forget(path):
            found = real(path)
            if "prepared-" in str(path):
                found.pop(b"com.example.note")
            return found

        runner = app / "Contents" / "MacOS" / "Runner"
        self.add_attributes(runner, ["com.example.note"])
        with mock.patch.object(
            archify, "extended_attributes", side_effect=forget
        ):
            status, messages = self.run_cli("-app", app, "-o", output, "-Ns")
        self.assertEqual(status, 0)
        self.assertIn("Runner keeps all its code", messages)
        copied = output / app.name / "Contents" / "MacOS" / "Runner"
        self.assertEqual(copied.read_bytes(), runner.read_bytes())
        self.assert_attributes(copied, ["com.example.note"])

    def test_tells_apart_why_a_signature_is_not_valid(self):
        app = self.make_signed_app()
        note = app / "Contents" / "Resources" / "note.txt"
        note.parent.mkdir()
        note.write_text("sealed", encoding="utf-8")
        self.sign(app)
        self.assertEqual(archify.signature_state(app), "valid")
        note.chmod(0)
        self.assertEqual(archify.signature_state(app), "unchecked")
        note.chmod(0o644)
        with mock.patch.object(archify, "CODESIGN", "/nonexistent"):
            self.assertEqual(archify.signature_state(app), "unchecked")
        note.write_text("changed", encoding="utf-8")
        self.assertEqual(archify.signature_state(app), "invalid")
        subprocess.run(
            [archify.CODESIGN, "--remove-signature", str(app)],
            check=True, capture_output=True,
        )
        self.assertEqual(archify.signature_state(app), "unsigned")

    def test_reports_a_signature_problem_even_if_launch_fails(self):
        app = self.make_app()
        output = self.make_output()
        for state, warning in archify.SOURCE_SIGNATURE_WARNINGS.items():
            with mock.patch.object(archify, "signature_state", return_value=state), \
                    mock.patch.object(archify, "open_and_quit_app", side_effect=RuntimeError("launch failed")):
                status, messages = self.run_cli("-app", app, "-o", output, "-Ns", "--launch")
            self.assertEqual(status, 1)
            self.assertIn(warning, messages)
            self.assertLess(messages.index(warning), messages.index("launch failed"))

    def test_explicit_ldid_is_never_replaced_by_another_program(self):
        with mock.patch.object(shutil, "which", return_value="/usr/bin/true"), \
                mock.patch.object(archify, "get_architectures", return_value=[archify.machine_architecture()]):
            self.assertIsNone(archify.find_compatible_ldid(str(self.root / "missing")))

    def test_a_missing_folder_does_not_count_as_an_empty_app(self):
        self.assertIsNone(archify.calculate_app_size(self.root / "missing.app"))

    def test_full_log_does_not_hide_the_result(self):
        log = mock.Mock()
        log.write.side_effect = OSError("disk full")
        with mock.patch.object(archify.Log, "log_file", log), mock.patch("builtins.print") as output:
            archify.Log.append("Copy finished")
            archify.Log.append("Next app")
            self.assertIsNone(archify.Log.log_file)
            output.assert_any_call("Next app")

    def test_dry_run_does_not_claim_a_failed_log_was_saved(self):
        log = mock.Mock()
        log.flush.side_effect = OSError("disk full")
        args = mock.Mock(log_file="test.log")
        with mock.patch.object(archify.Log, "log_file", log), mock.patch("builtins.print") as output:
            archify.report_dry_run([], args)
            self.assertNotIn("Only the log was written", str(output.call_args_list))

    def test_reports_a_signature_that_was_not_valid_before(self):
        app = self.make_signed_app()
        output = self.make_output()
        arguments = ["-app", app, "-o", output, "-Ns"]
        status, messages = self.run_cli(*arguments)
        self.assertEqual(status, 0)
        self.assertNotIn("Warning", messages)
        shutil.rmtree(output / app.name)

        # Not sealed, so the original is not valid, and that is no failure.
        (app / "Contents" / "extra.txt").write_text("x", encoding="utf-8")
        warning = "The original app's signature was already not valid"
        status, messages = self.run_cli(*arguments)
        self.assertEqual(status, 0)
        self.assertIn(warning, messages)
        self.assertIn("not checked either", messages)
        self.assertLess(messages.index(warning), messages.index("Saved:"))
        shutil.rmtree(output / app.name)
        status, messages = self.run_cli(*arguments, "-cs")
        self.assertEqual(status, 0)
        self.assertIn(warning, messages)
        self.assertIn("new ad-hoc signature, which is valid", messages)
        shutil.rmtree(output / app.name)

        for state, warning in archify.SOURCE_SIGNATURE_WARNINGS.items():
            with mock.patch.object(
                archify, "signature_state", return_value=state
            ):
                status, messages = self.run_cli(*arguments)
            self.assertEqual(status, 0)
            self.assertIn(warning, messages)
            shutil.rmtree(output / app.name)

    def test_copy_of_a_valid_app_has_to_be_valid(self):
        app = self.make_signed_app()
        output = self.make_output()

        def break_seal(copy, *_, **__):
            Path(copy, "Contents", "extra.txt").write_text("x")
            return []

        with mock.patch.object(
            archify, "thin_app_transactionally", side_effect=break_seal
        ):
            status, messages = self.run_cli("-app", app, "-o", output, "-Ns")
        self.assertEqual(status, 1)
        self.assertIn("signature is not valid", messages)
        self.assertEqual(list(output.iterdir()), [])

    def test_a_damaged_copy_is_neither_opened_nor_signed(self):
        app = self.make_signed_app()
        output = self.make_output()
        run = archify.run_process

        def change_copy(arguments, **options):
            result = run(arguments, **options)
            if arguments[0] == archify.DITTO:
                Path(arguments[-1], "Contents", "extra.txt").write_text("x")
            return result

        with mock.patch.object(archify, "run_process", side_effect=change_copy), \
                mock.patch.object(archify, "open_and_quit_app") as launch, \
                mock.patch.object(archify, "sign_app_with_codesign") as sign:
            status, log = self.run_cli(
                "-app", app, "-o", output, "-Ns", "-cs", "--launch"
            )
        self.assertEqual(status, 1, log)
        launch.assert_not_called()
        sign.assert_not_called()
        self.assertEqual(list(output.iterdir()), [])

    def test_a_finished_copy_must_keep_the_original_strict_signature(self):
        app = self.make_signed_app()
        output = self.make_output()
        self.assertTrue(archify.has_valid_code_signature(str(app), deep=True))

        def add_finder_info(copy, *_, **__):
            subprocess.run(
                [
                    "/usr/bin/xattr", "-wx", "com.apple.FinderInfo",
                    "00000000000000000000FFFFFFFF0000" + "0" * 32, copy,
                ],
                check=True,
            )
            self.assertEqual(archify.signature_state(copy), "valid")
            self.assertFalse(archify.has_valid_code_signature(copy, deep=True))
            return []

        with mock.patch.object(
            archify, "thin_app_transactionally", side_effect=add_finder_info
        ):
            status, log = self.run_cli("-app", app, "-o", output, "-Ns")
        self.assertEqual(status, 1, log)
        self.assertEqual(list(output.iterdir()), [])

    def test_mixed_app_is_only_compressed(self):
        app = self.make_signed_app()
        helper = app / "Contents" / "Helpers" / "Helper"
        self.copy_tool("/usr/bin/true", helper, "x86_64")
        self.sign(helper)
        self.sign(app)
        before = self.tree(app)
        output = self.make_output()

        status, messages = self.run_cli("-app", app, "-arch", "arm64", "-n")
        self.assertEqual(status, 0)
        self.assertIn(archify.MIXED_APP, messages)
        self.assertNotIn("keep arm64", messages)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(archify.dry_run(str(app), "arm64", False), 0)

        status, messages = self.run_cli(
            "-app", app, "-o", output, "-arch", "arm64", "-Ns"
        )
        self.assertEqual(status, 0)
        self.assertIn(archify.MIXED_APP, messages)
        copy = output / app.name
        for name, (_, _, contents) in before.items():
            if contents is not None:
                self.assertEqual((copy / name).read_bytes(), contents)
        runner = copy / "Contents" / "MacOS" / "Runner"
        self.assertTrue(runner.lstat().st_flags & archify.UF_COMPRESSED)
        self.assertTrue(archify.has_valid_code_signature(str(copy), deep=True))
        self.assertEqual(self.tree(app), before)

    def test_unknown_architecture_is_refused(self):
        status, _ = self.run_cli("-app", self.make_app(), "-arch", "arm46")
        self.assertEqual(status, 1)

    def test_codesign_does_not_look_for_ldid(self):
        app = self.make_signed_app(tool="/bin/ls")
        output = self.make_output()
        with mock.patch.object(archify, "find_compatible_ldid", return_value=None) as find:
            status, messages = self.run_cli("-app", app, "-o", output, "-cs")
        self.assertEqual(status, 0, messages)
        find.assert_not_called()
        self.assertNotIn("ldid", messages.lower())

    def test_failed_signing_leaves_no_copy(self):
        app = self.make_signed_app(tool="/bin/ls")
        output = self.make_output()
        arguments = ["-app", app, "-o", output, "-Ns", "-cs"]
        with mock.patch.object(
            archify, "sign_app_with_codesign", return_value=False
        ):
            self.assertEqual(self.run_cli(*arguments)[0], 1)
        self.assertEqual(list(output.iterdir()), [])

        # Signing that reports success is checked too.
        def break_seal(copy, _no_entitlements):
            shutil.copyfile("/bin/cat", Path(copy, "Contents/MacOS/Runner"))
            return True

        with mock.patch.object(
            archify, "sign_app_with_codesign", side_effect=break_seal
        ):
            self.assertEqual(self.run_cli(*arguments)[0], 1)
        self.assertEqual(list(output.iterdir()), [])

        status, _ = self.run_cli(*arguments)
        self.assertEqual(status, 0)
        copy = output / app.name
        self.assertTrue(archify.has_valid_code_signature(str(copy), deep=True))
        # codesign rewrites the program, so it is compressed afterwards.
        runner = copy / "Contents" / "MacOS" / "Runner"
        self.assertTrue(runner.lstat().st_flags & archify.UF_COMPRESSED)

    def test_ldid_signature_is_checked(self):
        # An app whose signature is broken already is signed with ldid.
        app = self.make_signed_app(tool="/bin/ls")
        (app / "Contents" / "_CodeSignature" / "CodeResources").unlink()
        output = self.make_output()
        ldid = self.root / "ldid"
        ldid.write_text(
            "#!/bin/sh\nprintf broken | "
            'dd of="$2" bs=1 seek=16384 conv=notrunc 2>/dev/null\n',
            encoding="utf-8",
        )
        ldid.chmod(0o755)
        with mock.patch.object(
            archify, "find_compatible_ldid", return_value=str(ldid)
        ):
            status, messages = self.run_cli("-app", app, "-o", output)
            self.assertEqual(status, 1)
            self.assertIn("is not valid", messages)
            self.assertEqual(list(output.iterdir()), [])

            ldid.write_text(
                '#!/bin/sh\nexec /usr/bin/codesign -f -s - "$2"\n',
                encoding="utf-8",
            )
            self.sign(
                app / "Contents" / "MacOS" / "Runner",
                {"com.apple.security.cs.allow-jit": True},
            )
            (app / "Contents" / "_CodeSignature" / "CodeResources").unlink()
            status, messages = self.run_cli("-app", app, "-o", output)
        self.assertEqual(status, 0)
        self.assertIn("macOS ignores the entitlements", messages)

    def test_ldid_does_not_lose_attributes(self):
        app = self.make_signed_app(tool="/bin/ls")
        runner = app / "Contents" / "MacOS" / "Runner"
        self.add_attributes(runner, self.ATTRIBUTES)
        runner.chmod(0o555)
        (app / "Contents" / "_CodeSignature" / "CodeResources").unlink()
        output = self.make_output()
        # Like ldid, this leaves a new file without any attributes.
        ldid = self.root / "ldid"
        ldid.write_text(
            '#!/bin/sh\nset -e\ncat "$2" > "$2.new"\n'
            '/usr/bin/codesign -f -s - "$2.new"\nmv -f "$2.new" "$2"\n',
            encoding="utf-8",
        )
        ldid.chmod(0o755)
        with mock.patch.object(
            archify, "find_compatible_ldid", return_value=str(ldid)
        ):
            status, messages = self.run_cli("-app", app, "-o", output)
        self.assertEqual(status, 0, messages)
        copied = output / app.name / "Contents" / "MacOS" / "Runner"
        self.assert_attributes(copied, self.ATTRIBUTES)
        self.assertEqual(copied.stat().st_mode & 0o777, 0o555)

    def test_signing_keeps_the_entitlements_of_each_program(self):
        allow_jit = "com.apple.security.cs.allow-jit"
        camera = "com.apple.security.device.camera"
        team = "com.apple.developer.team-identifier"
        app = self.make_signed_app("Outer.app")
        contents = app / "Contents"
        helper = self.make_signed_app("Helper.app", contents / "Helpers")
        tool = contents / "MacOS" / "tool"
        resource = contents / "Resources" / "resource-tool"
        plain = contents / "MacOS" / "plain"
        for path in (tool, resource, plain):
            self.copy_tool("/usr/bin/true", path)
        self.sign(tool, {camera: True})
        self.sign(resource, {"com.apple.security.network.client": True})
        self.sign(plain)
        self.sign(helper, {allow_jit: True, team: "ABCDE12345"})
        self.sign(app, {"com.apple.security.device.audio-input": True})
        output = self.make_output()

        status, messages = self.run_cli(
            "-app", app, "-o", output, "-Ns", "-cs"
        )
        self.assertEqual(status, 0, messages)
        copy = output / app.name / "Contents"
        for path, expected in (
            (copy.parent, {"com.apple.security.device.audio-input": True}),
            (copy / "Helpers" / "Helper.app", {allow_jit: True}),
            (copy / "MacOS" / "tool", {camera: True}),
            (copy / "MacOS" / "plain", {}),
            (
                copy / "Resources" / "resource-tool",
                {"com.apple.security.network.client": True},
            ),
        ):
            self.assertEqual(archify.read_entitlements(str(path)), expected)
        # What an ad-hoc signature can't carry is reported.
        self.assertIn("Helper.app/Contents/MacOS/Runner loses", messages)
        self.assertIn(team, messages)
        self.assertTrue(
            archify.has_valid_code_signature(str(copy.parent), deep=True)
        )

        shutil.rmtree(copy.parent)
        status, _ = self.run_cli(
            "-app", app, "-o", output, "-Ns", "-cs", "-Ne"
        )
        self.assertEqual(status, 0)
        for path in (copy.parent, copy / "Helpers" / "Helper.app"):
            self.assertEqual(archify.read_entitlements(str(path)), {})

    def test_signing_reseals_nested_apps_kept_as_resources(self):
        # codesign --deep doesn't sign code in Resources, but thinning the
        # add-on breaks the seal of the app that holds it.
        app = self.make_signed_app("Outer.app")
        nested = self.make_signed_app(
            "Nested.app", app / "Contents" / "Resources"
        )
        self.copy_tool(
            "/usr/bin/true", nested / "Contents" / "Resources" / "addon.node"
        )
        self.sign(nested)
        self.sign(app)
        output = self.make_output()
        status, _ = self.run_cli("-app", app, "-o", output, "-Ns", "-cs")
        self.assertEqual(status, 0)
        copied = output / "Outer.app" / "Contents" / "Resources" / "Nested.app"
        self.assertEqual(
            len(
                archify.get_architectures(
                    str(copied / "Contents" / "Resources" / "addon.node")
                )
            ),
            1,
        )
        self.assertTrue(archify.has_valid_code_signature(str(copied), deep=True))

    def test_hard_links_are_one_file(self):
        app = self.make_app()
        first = app / "Contents" / "MacOS" / "First"
        second = app / "Contents" / "MacOS" / "Second"
        self.copy_tool("/usr/bin/true", first)
        alone = archify.calculate_app_size(app)
        target = archify.machine_architecture()
        with contextlib.redirect_stdout(io.StringIO()):
            estimate = archify.dry_run(str(app), target, False)
            os.link(first, second)
            self.assertEqual(
                archify.dry_run(str(app), target, False), estimate
            )
        self.assertEqual(archify.calculate_app_size(app), alone)

        changed = archify.thin_app_transactionally(str(app), target)
        self.assertEqual(len(changed), 2)
        self.assertTrue(first.samefile(second))
        self.assertEqual(len(archify.get_architectures(str(second))), 1)

    def test_hard_link_to_a_sealed_file_is_not_thinned(self):
        app, runner, resource = self.make_signed_app_with_sealed_resource()
        runner.unlink()
        os.link(resource, runner)
        self.sign(app)
        # Signing replaced the program, so link the sealed file again.
        tool = app / "Contents" / "MacOS" / "tool"
        os.link(resource, tool)
        planned = archify.plan_thinning(
            app.resolve(), archify.machine_architecture(), keep_signature=True
        )
        self.assertNotIn(str(tool.resolve()), [path for path, _ in planned])

    def test_estimate_of_a_compressed_binary_is_its_share_on_disk(self):
        path = self.root / "tool"
        self.copy_tool("/usr/bin/true", path)
        kept = archify.preferred_architecture(
            archify.get_architectures(str(path)),
            archify.machine_architecture(),
        )
        plain = archify.removable_size(str(path), kept)
        self.assertEqual(archify.compress_file(str(path)), "compressed")
        self.assertLess(archify.removable_size(str(path), kept), plain // 2)

    def test_thins_binaries_that_are_already_compressed(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        self.copy_tool("/usr/bin/true", runner)
        target = archify.machine_architecture()
        kept = archify.preferred_architecture(
            archify.get_architectures(str(runner)), target
        )
        expected = self.root / "expected"
        archify.extract_slice(str(runner), kept, str(expected))
        for compress in (True, False):
            self.copy_tool("/usr/bin/true", runner)
            self.assertEqual(archify.compress_file(str(runner)), "compressed")
            archify.thin_app_transactionally(
                str(app), target, compress=compress
            )
            self.assertEqual(runner.read_bytes(), expected.read_bytes())

    def test_compression_memory_does_not_grow_with_the_file(self):
        path = self.root / "large"
        with path.open("wb") as file:
            for index in range(64):
                file.write(bytes([index]) * (1024 * 1024))
        result = subprocess.run(
            [
                sys.executable,
                "-B",
                "-c",
                "import resource, sys\n"
                "sys.path.insert(0, sys.argv[1])\n"
                "import archify\n"
                "used = lambda: resource.getrusage("
                "resource.RUSAGE_SELF).ru_maxrss\n"
                "before = used()\n"
                "print(archify.compress_file(sys.argv[2]), used() - before)",
                str(ROOT),
                str(path),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        outcome, growth = result.stdout.split()
        self.assertEqual(outcome, "compressed")
        self.assertLess(int(growth), 24 * 1024 * 1024)

    def test_failed_compression_restores_the_file(self):
        payload = b"".join(
            index.to_bytes(4, "little") for index in range(700_000)
        )
        path = self.root / "payload"
        path.write_bytes(payload)
        reads_back = archify._reads_back_as
        with mock.patch.object(
            archify,
            "_reads_back_as",
            side_effect=lambda *arguments: (
                reads_back(*arguments)
                and not path.lstat().st_flags & archify.UF_COMPRESSED
            ),
        ):
            self.assertEqual(archify.compress_file(str(path)), "unchanged")
        self.assertEqual(path.read_bytes(), payload)
        self.assertFalse(path.lstat().st_flags & archify.UF_COMPRESSED)
        self.assertEqual([p.name for p in self.root.iterdir()], ["payload"])
        self.assertEqual(archify.compress_file(str(path)), "compressed")
        self.assertEqual(path.read_bytes(), payload)

    def test_read_only_binaries_are_thinned(self):
        app = self.make_signed_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        runner.chmod(0o555)
        output = self.make_output()
        for options in ([], ["-cs"]):
            status, _ = self.run_cli(
                "-app", app, "-o", output, "-Ns", *options
            )
            self.assertEqual(status, 0)
            copied = output / app.name / "Contents" / "MacOS" / "Runner"
            self.assertEqual(copied.stat().st_mode & 0o777, 0o555)
            self.assertEqual(len(archify.get_architectures(str(copied))), 1)
            shutil.rmtree(output / app.name)

    def test_non_apps_are_rejected_before_scanning(self):
        folder = self.root / "Folder"
        folder.mkdir()
        file = self.root / "File.app"
        file.touch()
        output = self.make_output()
        for source in (folder, file):
            with self.subTest(source=source), \
                 mock.patch.object(archify, "calculate_app_size", return_value=0) as size, \
                 mock.patch.object(archify, "signature_state", return_value="unsigned") as signature:
                status, messages = self.run_cli("-app", source, "-o", output, "-Ns")
                self.assertEqual(status, 1)
                self.assertIn("not an application bundle", messages)
                size.assert_not_called()
                signature.assert_not_called()
        self.assertEqual(list(output.iterdir()), [])

    def test_refuses_untrusted_output_folder_before_writing_anything(self):
        output = self.root / "Output"
        output.mkdir()
        output.chmod(0o777)
        with mock.patch.object(archify, "parse_arguments") as parse, \
                mock.patch.object(archify, "duplicate_app") as duplicate:
            parse.return_value = mock.Mock(
                app_dir=[str(self.make_app())], output_dir=str(output),
                dry_run=False, arch="arm64", log_file=None,
            )
            self.assertEqual(archify.main(), 1)
            duplicate.assert_not_called()
        self.assertEqual(list(output.iterdir()), [])

    def test_refuses_to_run_as_root(self):
        with mock.patch.object(archify.os, "geteuid", return_value=0), \
                mock.patch.object(archify, "parse_arguments") as parse, \
                mock.patch.object(archify, "duplicate_app") as duplicate:
            parse.return_value = mock.Mock(
                app_dir=[str(self.make_app())], output_dir=str(self.root),
                dry_run=False, arch="arm64", log_file=None,
            )
            self.assertEqual(archify.main(), 1)
            duplicate.assert_not_called()

    def test_dry_run_reports_savings_without_changing_anything(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)
        runner.chmod(0o755)
        output = self.root / "Output"
        output.mkdir()
        before = hashlib.sha256(runner.read_bytes()).hexdigest()

        target = archify.machine_architecture()
        slices = archify.get_mach_slices(str(runner))
        kept = archify.preferred_architecture([n for n, _ in slices], target)
        expected = sum(size for name, size in slices if name != kept)

        status, log = self.run_cli("-app", app, "-o", output, "-n")
        self.assertEqual(status, 0)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(archify.dry_run(str(app), target, False), expected)
        self.assertEqual(hashlib.sha256(runner.read_bytes()).hexdigest(), before)
        self.assertEqual(list(output.iterdir()), [])
        self.assertIn(f"Contents/MacOS/Runner: keep {kept}", log)
        self.assertIn("no app was copied or changed", log)
        self.assertNotIn("the log was written", log)
        log_file = self.root / "dry-run.txt"
        _, log = self.run_cli("-app", app, "-n", "-L", log_file)
        self.assertIn(f"Only the log was written: {log_file}", log)
        self.assertEqual(log_file.read_text(encoding="utf-8"), log)

        # Inputs a real run would refuse are reported, not estimated.
        not_an_app = self.root / "notes.txt"
        not_an_app.write_text("x", encoding="utf-8")
        for bad in (not_an_app, self.root / "Output"):
            with self.assertRaises(RuntimeError):
                archify.dry_run(str(bad), target, False)
        self.assertEqual(self.run_cli("-app", not_an_app, "-n")[0], 1)

    def test_transactional_thinning_preserves_signature(self):
        app = self.make_app()
        runner = (
            app / "Contents" / "MacOS" / "Runner"
        )
        shutil.copyfile("/usr/bin/true", runner)
        runner.chmod(0o755)
        info = app / "Contents" / "Info.plist"
        info.write_bytes(
            archify.plistlib.dumps(
                {
                    "CFBundleExecutable": "Runner",
                    "CFBundleIdentifier": "test.archify.cli",
                    "CFBundlePackageType": "APPL",
                }
            )
        )
        sign_result = archify.run_process(
            [
                archify.CODESIGN,
                "--force",
                "--deep",
                "--sign",
                "-",
                str(app),
            ],
            stdout=archify.subprocess.DEVNULL,
            stderr=archify.subprocess.DEVNULL,
        )
        self.assertEqual(sign_result.returncode, 0)

        before_arches = archify.get_architectures(
            str(runner)
        )
        target = archify.machine_architecture()
        expected = archify.preferred_architecture(
            before_arches,
            target,
        )
        self.assertIsNotNone(expected)
        self.assertTrue(
            archify.has_valid_code_signature(
                str(app),
                deep=True,
            )
        )

        changed = archify.thin_app_transactionally(
            str(app),
            target,
        )

        self.assertEqual(
            changed,
            [str(runner.resolve())],
        )
        self.assertEqual(
            archify.get_architectures(
                str(runner)
            ),
            [expected],
        )
        self.assertTrue(
            archify.has_valid_code_signature(
                str(app),
                deep=True,
            )
        )
        self.assertFalse(
            any(
                child.name.startswith(
                    ".archify-"
                )
                for child in runner.parent.iterdir()
            )
        )
        self.assertFalse(
            any(
                child.name.startswith(
                    ".archify-transaction-"
                )
                for child in app.parent.iterdir()
            )
        )

    def test_thinning_stores_binaries_compressed(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)
        runner.chmod(0o755)

        archify.thin_app_transactionally(str(app), archify.machine_architecture())

        self.assertTrue(os.lstat(runner).st_flags & archify.UF_COMPRESSED)
        self.assertEqual(len(archify.get_architectures(str(runner))), 1)
        self.assertEqual(os.lstat(runner).st_mode & 0o777, 0o755)

    def test_thinning_without_compression_leaves_plain_files(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)

        archify.thin_app_transactionally(
            str(app),
            archify.machine_architecture(),
            compress=False,
        )

        self.assertFalse(os.lstat(runner).st_flags & archify.UF_COMPRESSED)

    def test_compress_file_reads_back_identically(self):
        payload = bytes(
            (index if index % 251 == 0 else index % 7) & 0xFF
            for index in range(300 * 1024)
        )
        path = self.root / "payload"
        path.write_bytes(payload)
        os.chmod(path, 0o751)
        os.utime(path, (1_000_000, 1_000_000))

        self.assertEqual(archify.compress_file(str(path)), "compressed")
        info = os.lstat(path)
        self.assertTrue(info.st_flags & archify.UF_COMPRESSED)
        self.assertEqual(path.read_bytes(), payload)
        self.assertEqual(info.st_mode & 0o777, 0o751)
        self.assertEqual(int(info.st_mtime), 1_000_000)
        self.assertLess(info.st_blocks * 512, len(payload) // 2)
        self.assertEqual(archify.compress_file(str(path)), "unchanged")

    def test_compress_file_leaves_incompressible_and_tiny_files(self):
        noise = os.urandom(200 * 1024)
        random_path = self.root / "random"
        random_path.write_bytes(noise)
        self.assertEqual(archify.compress_file(str(random_path)), "unchanged")
        self.assertEqual(random_path.read_bytes(), noise)

        tiny = self.root / "tiny"
        tiny.write_bytes(b"hello")
        self.assertEqual(archify.compress_file(str(tiny)), "unchanged")
        self.assertEqual(tiny.read_bytes(), b"hello")

    def test_compress_file_keeps_resource_forks_and_hard_links(self):
        payload = bytes(index % 7 for index in range(300 * 1024))
        forked = self.root / "forked"
        forked.write_bytes(payload)
        archify.subprocess.run(
            ["/usr/bin/xattr", "-w", "com.apple.ResourceFork", "resource data", str(forked)],
            check=True,
        )
        self.assertEqual(archify.compress_file(str(forked)), "unchanged")
        fork = archify.subprocess.run(
            ["/usr/bin/xattr", "-p", "com.apple.ResourceFork", str(forked)],
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertEqual(fork.stdout.strip(), "resource data")

        linked = self.root / "linked"
        linked.write_bytes(payload)
        os.link(linked, self.root / "other-name")
        self.assertEqual(archify.compress_file(str(linked)), "unchanged")
        self.assertFalse(os.lstat(linked).st_flags & archify.UF_COMPRESSED)

    def test_failed_install_and_restore_keeps_the_original(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)
        original = runner.read_bytes()
        real_replace = os.replace

        # Moving the original out succeeds; every later move fails, so the
        # only copy of the original is the backup in the transaction folder.
        def replace(source, destination):
            if Path(source).resolve() == runner.resolve():
                return real_replace(source, destination)
            raise OSError("simulated failure")

        with mock.patch.object(archify.os, "replace", side_effect=replace):
            with self.assertRaises(RuntimeError) as raised:
                archify.thin_app_transactionally(
                    str(app),
                    archify.machine_architecture(),
                )

        self.assertIn("Recovery data remains", str(raised.exception))
        backups = list(app.parent.glob(".archify-transaction-*/backup-*"))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_bytes(), original)

    def make_signed_app_with_sealed_resource(self):
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)
        runner.chmod(0o755)
        resource = app / "Contents" / "Resources" / "addon.node"
        resource.parent.mkdir(parents=True)
        shutil.copyfile("/usr/bin/true", resource)
        (app / "Contents" / "Info.plist").write_bytes(
            archify.plistlib.dumps(
                {
                    "CFBundleExecutable": "Runner",
                    "CFBundleIdentifier": "test.archify.cli",
                    "CFBundlePackageType": "APPL",
                }
            )
        )
        sign_result = archify.run_process(
            [archify.CODESIGN, "--force", "--sign", "-", str(app)],
            stdout=archify.subprocess.DEVNULL,
            stderr=archify.subprocess.DEVNULL,
        )
        self.assertEqual(sign_result.returncode, 0)
        return app, runner, resource

    def test_thinning_skips_binaries_sealed_as_resources(self):
        app, runner, resource = self.make_signed_app_with_sealed_resource()
        resource_before = resource.read_bytes()
        target = archify.machine_architecture()

        self.assertTrue(
            archify.SealedResourceIndex(app.resolve()).is_sealed_resource(
                str(resource.resolve())
            )
        )

        changed = archify.thin_app_transactionally(str(app), target)

        self.assertEqual(changed, [str(runner.resolve())])
        self.assertEqual(resource.read_bytes(), resource_before)
        self.assertTrue(
            archify.has_valid_code_signature(str(app), deep=True)
        )

    def test_thinning_keeps_a_signature_only_strict_checking_rejects(self):
        # Chromium's updater leaves this Finder flag on its framework.
        app, runner, resource = self.make_signed_app_with_sealed_resource()
        resource_before = resource.read_bytes()
        subprocess.run(
            [
                "/usr/bin/xattr",
                "-wx",
                "com.apple.FinderInfo",
                "00000000000000000000FFFFFFFF0000" + "0" * 32,
                str(app),
            ],
            check=True,
        )
        self.assertFalse(
            archify.has_valid_code_signature(str(app), deep=True)
        )
        self.assertTrue(
            archify.has_valid_code_signature(str(app), deep=True, strict=False)
        )

        changed = archify.thin_app_transactionally(
            str(app), archify.machine_architecture()
        )

        self.assertEqual(changed, [str(runner.resolve())])
        self.assertEqual(resource.read_bytes(), resource_before)
        self.assertTrue(
            archify.has_valid_code_signature(str(app), deep=True, strict=False)
        )

    def test_thinning_for_resign_includes_sealed_resources(self):
        app, runner, resource = self.make_signed_app_with_sealed_resource()
        target = archify.machine_architecture()

        changed = archify.thin_app_transactionally(
            str(app),
            target,
            will_resign=True,
        )

        self.assertEqual(
            sorted(changed),
            sorted([str(runner.resolve()), str(resource.resolve())]),
        )
        self.assertEqual(
            len(archify.get_architectures(str(resource))),
            1,
        )

    def test_thinning_works_without_developer_tools(self):
        # /usr/bin/lipo only forwards to Xcode or the Command Line Tools.
        app = self.make_app()
        runner = app / "Contents" / "MacOS" / "Runner"
        shutil.copyfile("/usr/bin/true", runner)
        runner.chmod(0o755)

        with mock.patch.dict(
            os.environ, {"DEVELOPER_DIR": "/nonexistent"}
        ):
            changed = archify.thin_app_transactionally(
                str(app),
                archify.machine_architecture(),
            )

        self.assertEqual(changed, [str(runner.resolve())])
        self.assertEqual(len(archify.get_architectures(str(runner))), 1)

    def test_extracted_slices_match_lipo(self):
        for path in ("/usr/bin/true", "/bin/ls", "/usr/bin/ssh"):
            for architecture in archify.get_architectures(path):
                ours = self.root / f"ours-{architecture}"
                lipo = self.root / f"lipo-{architecture}"
                self.assertTrue(
                    archify.extract_slice(path, architecture, str(ours))
                )
                subprocess.run(
                    ["/usr/bin/lipo", path, "-thin", architecture,
                     "-output", str(lipo)],
                    check=True,
                )
                self.assertEqual(ours.read_bytes(), lipo.read_bytes())
                ours.unlink()

    def test_thinning_leaves_universal_files_without_code_alone(self):
        app = self.make_app()
        archive = app / "Contents" / "MacOS" / "library.a"
        data = b"\xca\xfe\xba\xbe" + struct.pack(">I", 2)
        data += struct.pack(">IIIII", 0x01000007, 3, 4096, 4096, 12)
        data += struct.pack(">IIIII", 0x0100000C, 0, 8192, 4096, 12)
        data = data.ljust(4096, b"\0")
        data += b"!<arch>\n".ljust(4096, b"\0") * 2
        archive.write_bytes(data)
        with contextlib.redirect_stdout(io.StringIO()):
            estimate = archify.dry_run(
                str(app), archify.machine_architecture(), False
            )
        self.assertEqual(estimate, 0)

        changed = archify.thin_app_transactionally(
            str(app),
            archify.machine_architecture(),
        )

        self.assertEqual(changed, [])
        self.assertEqual(archive.read_bytes(), data)

    def test_preparation_failure_leaves_originals(self):
        app = self.make_app()
        good = (
            app / "Contents" / "MacOS" / "Good"
        )
        fail = (
            app / "Contents" / "MacOS" / "Fail"
        )
        shutil.copyfile("/usr/bin/true", good)
        # A universal binary cut short, so its last slice ends past the file.
        fail.write_bytes(Path("/bin/ls").read_bytes()[:20_000])
        good.chmod(0o755)
        fail.chmod(0o755)
        before = {
            good: hashlib.sha256(
                good.read_bytes()
            ).digest(),
            fail: hashlib.sha256(
                fail.read_bytes()
            ).digest(),
        }

        with self.assertRaises(RuntimeError):
            archify.thin_app_transactionally(
                str(app),
                archify.machine_architecture(),
            )

        self.assertEqual(
            hashlib.sha256(
                good.read_bytes()
            ).digest(),
            before[good],
        )
        self.assertEqual(
            hashlib.sha256(
                fail.read_bytes()
            ).digest(),
            before[fail],
        )
        self.assertFalse(
            any(
                child.name.startswith(
                    ".archify-"
                )
                for child in good.parent.iterdir()
            )
        )
        self.assertFalse(
            any(
                child.name.startswith(
                    ".archify-transaction-"
                )
                for child in app.parent.iterdir()
            )
        )


if __name__ == "__main__":
    unittest.main()
