"""
Unit tests for the headless launch plumbing in src/server/windows.py.

These cover the part that decides *how* a new Recaf process is started, which is
where Linux headless support lives. No Recaf, no display and no network needed:

    python -m unittest discover -s mcp-server/tests -v
"""

import os
import shutil
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

SERVER_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER_DIR))

from src.server import windows  # noqa: E402


class HeadlessCommandTest(unittest.TestCase):
    def setUp(self):
        self.java = shutil.which("java") or "java"
        windows.configure_launch(
            plugins="/opt/recaf/plugins",
            data="/tmp/recaf-data",
            java=self.java,
            java_args=["-Xmx2g", "-Dfile.encoding=UTF-8"],
        )
        windows.launch_jar = None
        windows.headless = None
        major = mock.patch.object(windows, "java_major", return_value=25)
        major.start()
        self.addCleanup(major.stop)
        self.addCleanup(windows.configure_launch, None, None, None, None, None, [], None)
        self.addCleanup(setattr, windows, "launch_jar", None)
        self.addCleanup(setattr, windows, "headless", None)

    def test_headless_command_has_idle_and_plugin_dir(self):
        windows.headless = True
        command = windows._headless_command("/opt/recaf/recaf.jar")
        self.assertEqual(command[0], self.java)
        jvm = command[1:command.index("-jar")]
        self.assertEqual(jvm, [*windows.LEAN_JAVA_ARGS, "-Xmx2g", "-Dfile.encoding=UTF-8"])
        self.assertIn("-jar", command)
        self.assertEqual(command[command.index("-jar") + 1], "/opt/recaf/recaf.jar")
        self.assertIn("--headless", command)
        self.assertIn("--idle", command)
        self.assertEqual(command[command.index("-r") + 1], "/opt/recaf/plugins")
        self.assertEqual(command[command.index("-d") + 1], "/tmp/recaf-data")

    def test_gui_command_has_no_headless_flags(self):
        windows.headless = False
        command = windows._window_command("/opt/recaf/recaf.jar")
        self.assertNotIn("--headless", command)
        self.assertNotIn("--idle", command)
        self.assertIn("-Xmx2g", command)

    def test_user_options_replace_the_lean_defaults_they_name(self):
        windows.configure_launch(java_args=["-XX:MaxHeapFreeRatio=40", "-Xmx1g"])
        args = windows.java_args(25)
        self.assertEqual(args[-2:], ["-XX:MaxHeapFreeRatio=40", "-Xmx1g"])
        self.assertNotIn("-XX:MaxHeapFreeRatio=20", args)
        self.assertNotIn("-XX:MinHeapFreeRatio=10", args)
        self.assertIn("-XX:+UseCompactObjectHeaders", args)

    def test_a_flag_turned_off_by_the_user_is_not_turned_on_again(self):
        windows.configure_launch(java_args=["-XX:-UseCompactObjectHeaders", "-XX:+UseZGC"])
        args = windows.java_args(25)
        self.assertNotIn("-XX:+UseCompactObjectHeaders", args)
        self.assertEqual(args[-2:], ["-XX:-UseCompactObjectHeaders", "-XX:+UseZGC"])

    def test_a_stale_installed_plugin_is_reported(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        (root / "build").mkdir()
        (root / "home" / "plugins").mkdir(parents=True)
        (root / "build" / "recaf-mcp-plugin-0.1.0.jar").write_bytes(b"new")
        installed = root / "home" / "plugins" / "recaf-mcp-plugin-0.1.0.jar"
        installed.write_bytes(b"old")
        logged = []
        with mock.patch.object(windows, "_recaf_home", return_value=root / "home"), \
                mock.patch.object(windows, "_log", logged.append), \
                mock.patch.object(windows, "_shadow_warned", set()):
            windows._warn_if_shadowed(root / "build")
            self.assertEqual(len(logged), 1)
            self.assertIn(str(installed), logged[0])
            installed.write_bytes(b"new")
            windows._shadow_warned.clear()
            windows._warn_if_shadowed(root / "build")
            self.assertEqual(len(logged), 1)

    def test_compact_headers_only_where_the_jvm_accepts_them(self):
        self.assertIn("-XX:+UseCompactObjectHeaders", windows.java_args(25))
        for major in (24, 22, 0):
            args = windows.java_args(major)
            self.assertNotIn("-XX:+UseCompactObjectHeaders", args)
            self.assertIn("-XX:MaxHeapFreeRatio=20", args)

    def test_java_major_reads_the_release_file(self):
        home = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, home, True)
        (home / "bin").mkdir()
        java = home / "bin" / "java"
        java.write_text("")
        for text, major in (('JAVA_VERSION="25.0.4"', 25), ('JAVA_VERSION="22"', 22),
                            ('JAVA_VERSION="1.8.0_402"', 8)):
            (home / "release").write_text(text + "\n")
            self.assertEqual(windows._read_java_major(str(java)), major)

    def test_lean_defaults_can_be_turned_off(self):
        windows.configure_launch(lean=False)
        self.addCleanup(windows.configure_launch, lean=True)
        self.assertEqual(windows.java_args(), ["-Xmx2g", "-Dfile.encoding=UTF-8"])

    def test_a_per_call_choice_wins_over_the_server_setting(self):
        windows.headless = False
        self.assertTrue(windows._headless_requested(requested=True))
        windows.headless = True
        self.assertFalse(windows._headless_requested(requested=False))
        self.assertTrue(windows._headless_requested())

    @unittest.skipIf(sys.platform == "win32", "DISPLAY-based auto detection is Linux only")
    def test_auto_detection_follows_display(self):
        windows.headless = None
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("DISPLAY", None)
            self.assertTrue(windows._headless_requested())
            os.environ["DISPLAY"] = ":0"
            self.assertFalse(windows._headless_requested())

    def test_explicit_mode_wins_over_display(self):
        windows.headless = True
        with mock.patch.dict(os.environ, {"DISPLAY": ":0"}):
            self.assertTrue(windows._headless_requested())
        windows.headless = False
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("DISPLAY", None)
            self.assertFalse(windows._headless_requested())

    def test_launch_command_reuses_a_window_in_the_same_mode(self):
        windows.headless = True
        gui_command = [self.java, "-jar", "/opt/recaf/recaf.jar"]
        headless_command = [self.java, "-jar", "/opt/recaf/recaf.jar", "--headless", "--idle"]
        found = [{"pid": 1, "instance_id": "a"}, {"pid": 2, "instance_id": "b"}]
        with mock.patch.object(windows, "_command_line_of", side_effect=[gui_command, headless_command]):
            self.assertEqual(windows._launch_command(found), headless_command)

    def test_launch_command_falls_back_to_env_jar(self):
        windows.headless = True
        with tempfile.TemporaryDirectory() as tmp:
            jar = Path(tmp) / "recaf.jar"
            jar.write_bytes(b"")
            with mock.patch.dict(os.environ, {"RECAF_JAR": str(jar)}):
                command = windows._launch_command([])
        self.assertIn("--headless", command)
        self.assertIn(str(jar), command)

    def test_launch_command_errors_when_no_jar_is_known(self):
        windows.headless = True
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("RECAF_JAR", None)
            with mock.patch.object(windows, "REPO_ROOT", Path("/nonexistent")):
                with self.assertRaises(windows.WindowError) as ctx:
                    windows._launch_command([])
        self.assertIn("headless", str(ctx.exception).lower())

    def test_describe_exposes_headless_flag(self):
        window = {
            "window": 1, "label": "1:client.jar", "port": 8750, "instance_id": "x",
            "jar_name": "client.jar", "jar_path": "/tmp/client.jar", "has_workspace": True,
            "pid": 42, "headless": True,
        }
        described = windows.describe(window)
        self.assertTrue(described["headless"])
        self.assertEqual(described["label"], "1:client.jar")


    def test_gui_launch_skips_a_jar_built_for_another_os(self):
        windows.headless = False
        other = {"win32": "linux-natives.so"}.get(sys.platform, "windows-natives.dll")
        mine = {"win32": "glass.dll", "darwin": "libglass.dylib"}.get(sys.platform, "libglass.so")
        native_name = f"recaf-{windows.platform_tag()}.jar"
        with tempfile.TemporaryDirectory() as tmp:
            libs = Path(tmp) / "libs"
            libs.mkdir()
            with zipfile.ZipFile(libs / "recaf.jar", "w") as archive:
                archive.writestr(other, b"")
            with mock.patch.dict(os.environ, {}, clear=False), mock.patch.object(windows, "REPO_ROOT", Path(tmp)):
                os.environ.pop("RECAF_JAR", None)
                with self.assertRaises(windows.WindowError) as ctx:
                    windows._launch_command([])
                self.assertIn("JavaFX natives", str(ctx.exception))
                with zipfile.ZipFile(libs / native_name, "w") as archive:
                    archive.writestr(mine, b"")
                command = windows._launch_command([])
        self.assertTrue(command[command.index("-jar") + 1].endswith(native_name))
        self.assertNotIn("--headless", command)

    def test_headless_launch_does_not_need_natives(self):
        windows.headless = True
        with tempfile.TemporaryDirectory() as tmp:
            jar = Path(tmp) / "recaf.jar"
            with zipfile.ZipFile(jar, "w") as archive:
                archive.writestr("libglass-elsewhere.bin", b"")
            with mock.patch.dict(os.environ, {"RECAF_JAR": str(jar)}):
                command = windows._launch_command([])
        self.assertIn("--headless", command)


class CommandLineFallbackTest(unittest.TestCase):
    def test_current_process_command_line_is_readable(self):
        command = windows._command_line_of(os.getpid())
        self.assertTrue(command)
        self.assertTrue(any("python" in part.lower() for part in command[:2]))


if __name__ == "__main__":
    unittest.main()
