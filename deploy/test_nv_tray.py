"""Exercise the portable Windows desktop entry point without a real device."""
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from test_windows_kit import checkout, fixture_git, SOURCES


class DesktopKit(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.root = checkout(self.folder)
        self.output = self.folder / "桌面 节点.zip"
        self.builder = self.root / "deploy/build_windows_desktop.py"
        (self.root / "deploy/nv").mkdir()
        for name in ("nv_engine.py", "nv_web.py", "nv_tray.py", "nv/index.html",
                     "nv/style.css", "nv/app.js", "WINDOWS_DESKTOP.md"):
            shutil.copyfile(HERE / name, self.root / "deploy" / name)
        shutil.copyfile(HERE.parent / "Luma.icns", self.root / "Luma.icns")
        fixture_git(self.root, "add", "deploy/nv", "deploy/nv_*.py", "deploy/WINDOWS_DESKTOP.md", "Luma.icns")
        fixture_git(self.root, "commit", "-qm", "desktop")
        (self.root / "deploy/nv_web.py").write_text("private token")
        (self.root / "deploy/nv/note.txt").write_text("private name")

    def build(self):
        shutil.copyfile(HERE / self.builder.name, self.builder)
        return subprocess.run([sys.executable, "-I", "-B", self.builder, self.output],
                              cwd=self.folder, text=True, capture_output=True, timeout=15)

    def test_committed_desktop_and_cli_files_have_verifiable_hashes(self):
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), hashlib.sha256(self.output.read_bytes()).hexdigest())
        with zipfile.ZipFile(self.output) as archive:
            files = [*SOURCES, "precheck.cmd", "README.md", "requirements-windows.txt", "requirements-windows-gemma.txt",
                     "deploy/nv_engine.py", "deploy/nv_web.py", "deploy/nv_tray.py",
                     "deploy/nv/index.html", "deploy/nv/style.css", "deploy/nv/app.js",
                     "WINDOWS_DESKTOP.md", "Luma.ico"]
            self.assertCountEqual(archive.namelist(), [*files, "manifest.json"])
            manifest = json.loads(archive.read("manifest.json"))
            self.assertEqual(manifest["sha256"], {
                name: hashlib.sha256(archive.read(name)).hexdigest() for name in files})
            for name in (*SOURCES, "deploy/nv_web.py"):
                self.assertEqual(archive.read(name), (HERE.parent / name).read_bytes(), name)
            instructions = archive.read("WINDOWS_DESKTOP.md").decode("utf-8")
            self.assertIn(f"$entries.Count -ne {len(files)} -or", instructions)
            self.assertIn(b"\r\n", archive.read("precheck.cmd"))
            icon = archive.read("Luma.ico")
            self.assertEqual(struct.unpack_from("<HHH", icon), (0, 1, 4))
            for index, pixels in enumerate((32, 64, 128, 256)):
                width, height, _, _, _, _, length, offset = struct.unpack_from("<BBBBHHII", icon, 6 + 16 * index)
                self.assertEqual((width or 256, height or 256), (pixels, pixels))
                self.assertTrue(icon[offset:offset+length].startswith(b"\x89PNG\r\n\x1a\n"))
                self.assertIn(icon[offset:offset+length], (HERE.parent / "Luma.icns").read_bytes())

    def test_unpacked_desktop_and_worker_help_need_no_site_packages(self):
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        kit = self.folder / "桌面 节点"
        with zipfile.ZipFile(self.output) as archive:
            archive.extractall(kit)
        for script, flags in (("nv_tray.py", ("--status", "--quit")),
                              ("windows_worker.py", ("--sam3d", "--rtmpose", "--gemma", "--face"))):
            with self.subTest(script=script):
                result = subprocess.run([sys.executable, "-I", "-B", "-S", kit / "deploy" / script, "--help"],
                                        cwd=self.folder, text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                for flag in flags:
                    self.assertIn(flag, result.stdout)

    def test_repeatable_export_refuses_to_replace_a_kit_or_guess_missing_sources(self):
        self.assertEqual(self.build().returncode, 0)
        original = self.output.read_bytes()
        self.output.write_bytes(b"keep")
        self.assertNotEqual(self.build().returncode, 0)
        self.assertEqual(self.output.read_bytes(), b"keep")
        self.output = self.folder / "another.zip"
        self.assertEqual(self.build().returncode, 0)
        self.assertEqual(self.output.read_bytes(), original)
        fixture_git(self.root, "rm", "-q", "--cached", "deploy/nv/app.js")
        fixture_git(self.root, "commit", "-qm", "incomplete")
        self.output = self.folder / "missing.zip"
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.output.exists())


class NotificationArea(unittest.TestCase):
    def test_auto_standby_offers_pause_and_only_local_pause_offers_resume(self):
        import nv_tray

        idle = dict(state="waiting", ready=True, paired=True, running=True, task="auto", largeAvailable=True,
                    gemmaAvailable=True, poseAvailable=False, model="secret", profile="secret")
        self.assertEqual(nv_tray.title(idle), "Luma RTX · 自动待命")
        report = nv_tray.status(idle, True)
        self.assertEqual((report["task"], report["profile"], report["model"], report["dimensions"]),
                         ("auto", "", "", None))
        self.assertTrue(report["largeAvailable"] and report["gemmaAvailable"])
        self.assertNotIn("secret", str(report))
        for state in ["waiting", "game", "offline", "paused"]:
            controls = nv_tray.menu(dict(idle, state=state))
            self.assertIn(("pause", "暂停本机", True), controls)
            self.assertFalse(any(action == "start" for action, _, _ in controls))
        paused = dict(idle, state="paused", running=False)
        self.assertIn(("start", "继续自动接收", True), nv_tray.menu(paused))
        self.assertFalse(any(action == "start" for action, _, _ in nv_tray.menu(dict(paused, state="idle"))))

    def test_gemma_status_reports_its_pinned_profile_and_no_model_path(self):
        import nv_tray
        node = dict(state="idle", ready=True, paired=True, running=False, task="gemma",
                    gemmaAvailable=True, model="private", profile="private")
        self.assertIn("Gemma 2", nv_tray.title(node))
        report = nv_tray.status(node, True)
        self.assertEqual(report["profile"], "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1")
        self.assertEqual(report["dimensions"], 768)
        self.assertTrue(report["gemmaAvailable"])
        self.assertNotIn("private", str(report))

    def test_face_status_distinguishes_the_cuda_detector_without_forwarding_observations(self):
        import nv_tray
        node = dict(state="working", ready=True, paired=True, running=True, task="face",
                    faceAvailable=True, model="private", profile="private", faces={"vector": "private"})
        self.assertIn("人脸候选 · CUDA", nv_tray.title(node))
        report = nv_tray.status(node, True)
        self.assertEqual(report["profile"], "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2")
        self.assertEqual((report["task"], report["dimensions"], report["faceAvailable"]), ("face", 512, True))
        self.assertNotIn("private", str(report))

    def test_pose_is_identifiable_in_the_tray_even_when_models_are_unavailable(self):
        import nv_tray

        snapshot = dict(state="idle", ready=False, paired=True, running=False,
                        task="pose-v4", poseAvailable=False, model="private")
        self.assertEqual(nv_tray.title(snapshot), "Luma 三维姿态 · 实验 · 待检查")

    def test_surface_availability_uses_strict_booleans_and_does_not_change_tray_actions(self):
        import nv_tray

        pose = dict(state="waiting", ready=True, paired=True, running=True, task="pose-v4", poseAvailable=True)
        for value in (True, "true", 1, False, {"private": 1}):
            snapshot = dict(pose, surfaceInstalled=True, surfaceAvailable=value, guide="private", lease="private")
            self.assertEqual(nv_tray.menu(snapshot), nv_tray.menu(pose))
            self.assertEqual("SAM 原生网格可用" in nv_tray.title(snapshot), value is True)
            report = nv_tray.status(snapshot, True)
            self.assertIs(report["surfaceInstalled"], True)
            self.assertIs(report["surfaceAvailable"], value is True)
            self.assertNotIn("private", json.dumps(report))
            self.assertNotIn("SAM", nv_tray.title(dict(snapshot, task="semantic")))

    def test_only_authenticated_ready_nodes_can_start_and_busy_nodes_can_pause(self):
        import nv_tray

        for state, ready, paired, running, label, enabled in (
            ("checking", False, False, False, "检查本机", set()),
            ("idle", True, False, False, "待配对", {"check"}),
            ("idle", True, True, False, "已就绪", {"check"}),
            ("error", False, True, False, "需要处理", {"check"}),
            ("starting", True, True, True, "正在启动", {"pause"}),
            ("working", True, True, True, "正在分析", {"pause"}),
            ("game", True, True, True, "游戏中暂停", {"pause"}),
            ("paused", True, True, True, "NAS 已暂停", {"pause"}),
            ("paused", True, True, False, "本机已暂停", {"check", "start"}),
            ("stopping", True, True, True, "正在暂停", set()),
        ):
            with self.subTest(state=state, running=running):
                snapshot = dict(state=state, ready=ready, paired=paired, running=running,
                                message="private details", host="private address")
                self.assertEqual(nv_tray.title(snapshot), "Luma Large 256 · " + label)
                items = nv_tray.menu(snapshot)
                self.assertEqual({name for name, _, allowed in items if allowed},
                                 {"open", "quit"} | enabled)
                self.assertNotIn("private", str(items))

    def test_diagnostics_allow_only_known_states_and_boolean_flags(self):
        import nv_tray

        snapshot = dict(state="working", paired=True, ready=True, running=True,
                        host="private host", name="private user", message=r"D:\secret\path",
                        url="http://127.0.0.1:8080/#token")
        self.assertEqual(nv_tray.status(snapshot, True),
                         dict(active=True, icon=True, state="working",
                              paired=True, ready=True, running=True, model="SigLIP 2 Large 256",
                              dimensions=1024, profile="semantic/Siglip2-787800c8-sRGB2560-v1"))
        snapshot.update(state="private text", paired="secret")
        self.assertEqual(nv_tray.status(snapshot, False),
                         dict(active=True, icon=False, state="error",
                              paired=False, ready=True, running=True, model="SigLIP 2 Large 256",
                              dimensions=1024, profile="semantic/Siglip2-787800c8-sRGB2560-v1"))

    def test_semantic_status_keeps_the_large_target_and_only_advertises_boolean_availability(self):
        import nv_tray

        snapshot = dict(state="idle", ready=True, paired=False, running=False, task="semantic",
                        model="private path", profile="private token")
        for available in (True, False, "private"):
            report = nv_tray.status(dict(snapshot, poseAvailable=available), True)
            self.assertEqual(report, dict(active=True, icon=True, state="idle", ready=True, paired=False,
                                          running=False, task="semantic", poseAvailable=available is True,
                                          model="SigLIP 2 Large 256", dimensions=1024,
                                          profile="semantic/Siglip2-787800c8-sRGB2560-v1"))


class Launcher(unittest.TestCase):
    def test_local_shortcut_supports_unicode_and_spaces_without_overwriting(self):
        import nv_tray

        with tempfile.TemporaryDirectory() as tmp:
            kit = Path(tmp) / "计算 节点"
            (kit / "deploy").mkdir(parents=True)
            model = Path(tmp) / "语义 模型"
            model.mkdir()
            (kit / "Luma.ico").write_bytes(b"ico")
            program = kit / "deploy/nv_tray.py"
            program.write_bytes(b"")
            link = Mock()
            def save(name, remember):
                Path(name).write_bytes(b"shortcut")
            link.QueryInterface.return_value.Save.side_effect = save
            com = Mock()
            com.CoCreateInstance.return_value = link
            with patch.dict(sys.modules, {"pythoncom": com, "win32com.shell": Mock(),
                                          "win32con": Mock(SW_SHOWMINNOACTIVE=7)}):
                nv_tray.install(kit, model)
                target = kit / "Luma RTX Large 256.lnk"
                self.assertEqual(target.read_bytes(), b"shortcut")
                link.SetPath.assert_called_once_with(sys.executable)
                link.SetArguments.assert_called_once_with(f'-I -B "{program}" --model "{model}"')
                link.SetIconLocation.assert_called_once_with(str(kit / "Luma.ico"), 0)
                target.write_bytes(b"keep")
                with self.assertRaises(FileExistsError):
                    nv_tray.install(kit, model)
                self.assertEqual(target.read_bytes(), b"keep")
                other = Path(tmp) / "new"
                other.mkdir()
                with patch.object(nv_tray, "KIT", other):
                    nv_tray.main(["--install"])
                self.assertTrue((other / "Luma RTX Large 256.lnk").is_file())
                self.assertTrue(link.SetArguments.call_args.args[0].endswith(r" --model D:\Luma2Node\model-large256"))
                self.assertCountEqual([p.name for p in kit.iterdir()], ["deploy", "Luma.ico", "Luma RTX Large 256.lnk"])


class TrayEvents(unittest.TestCase):
    def test_explorer_restart_clicks_status_and_exit_with_a_fake_windows_shell(self):
        import nv_tray

        gui = Mock(NIM_ADD=0, NIM_MODIFY=1, NIM_DELETE=2, NIF_ICON=2, NIF_MESSAGE=1,
                   NIF_TIP=4, error=OSError)
        con = Mock(WM_USER=1024, WM_LBUTTONUP=514, WM_RBUTTONUP=517, WM_CLOSE=16,
                   WM_DESTROY=2, WM_NULL=0, WM_ENDSESSION=22, WM_QUERYENDSESSION=17,
                   MF_GRAYED=1, MF_STRING=0, MF_SEPARATOR=2048, TPM_NONOTIFY=128,
                   TPM_RETURNCMD=256, TPM_RIGHTBUTTON=2)
        timer = Mock()
        gui.CreateWindow.return_value = 42
        gui.RegisterWindowMessage.side_effect = lambda key: hash(key)
        gui.GetCursorPos.return_value = (30, 60)
        gui.TrackPopupMenu.return_value = 3
        state = dict(state="paused", ready=True, paired=True, running=False, message="private")
        addresses, commands = [], []
        def events():
            callback = gui.WNDCLASS.return_value.lpfnWndProc
            notify = gui.Shell_NotifyIcon.call_args.args[1][3]
            self.assertEqual(addresses, [])  # --background
            callback[hash("TaskbarCreated")](42, 0, 0, 0)
            callback[notify](42, notify, 0, con.WM_LBUTTONUP)
            callback[notify](42, notify, 0, con.WM_RBUTTONUP)
            state.update(state="working", running=True)
            timer.set_timer.call_args.args[1](1, 0)
            callback[notify](42, notify, 0, con.WM_RBUTTONUP)
            callback[con.WM_CLOSE](42, con.WM_CLOSE, 0, 0)
        gui.PumpMessages.side_effect = events
        with patch.dict(sys.modules, {"win32api": Mock(), "win32gui": gui,
                                      "win32con": con, "timer": timer}), \
                patch("os.startfile", create=True, side_effect=addresses.append):
            nv_tray.notification_area("fixture", state.copy, lambda op, args: commands.append((op, args)),
                                      "http://127.0.0.1:123/#private", background=True)
        self.assertEqual(addresses, ["http://127.0.0.1:123/#private"])
        self.assertEqual(commands, [("start", {}), ("pause", {})])
        calls = gui.Shell_NotifyIcon.call_args_list
        self.assertEqual([call.args[0] for call in calls], [0, 0, 1, 2])
        self.assertEqual(calls[2].args[1][-1], "Luma Large 256 · 正在分析")
        self.assertNotIn("private", repr(calls) + repr(gui.SetWindowText.call_args_list))
        gui.PostQuitMessage.assert_called_once_with(0)

    def test_second_launch_targets_only_the_large_tray_and_reports_active_profile(self):
        import nv_tray

        gui = Mock()
        gui.FindWindow.return_value = 54
        gui.GetWindowText.return_value = "Luma RTX " + json.dumps(dict(
            icon=True, state="waiting", paired=True, ready=True, running=True,
            message="private", url="http://127.0.0.1/#token"))
        gui.RegisterWindowMessage.side_effect = lambda key: hash(key)
        security = Mock()
        security.ConvertSidToStringSid.return_value = "fixture-user"
        security.GetTokenInformation.return_value = (42, 0)
        with patch.dict(sys.modules, {"win32api": Mock(), "win32gui": gui,
                                      "win32security": security, "win32con": Mock()}), \
                patch("subprocess.Popen") as launch, patch("builtins.print") as output:
            nv_tray.main([])
            nv_tray.main(["--background"])
            nv_tray.main(["--status"])
            report = json.loads(output.call_args.args[0])
            self.assertEqual(report, dict(active=True, icon=True, state="waiting",
                                          paired=True, ready=True, running=True,
                                          model="SigLIP 2 Large 256", dimensions=1024,
                                          profile="semantic/Siglip2-787800c8-sRGB2560-v1"))
            pose = dict(model="RTMPose-m + SAM 3D Body", dimensions=None,
                        profile="pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4")
            pose_caption = "Luma RTX " + json.dumps(dict(
                icon=True, state="working", paired=True, ready=True, running=True,
                task="pose-v4", poseAvailable=True, model="private path", profile="private token",
                dimensions=1024, url="private URL"))
            with patch("nv_engine.POSE_TARGET", dict(pose, path="private"), create=True), \
                    patch.object(gui, "GetWindowText", return_value=pose_caption):
                nv_tray.main(["--status"])
            self.assertEqual(json.loads(output.call_args.args[0]), dict(
                active=True, icon=True, state="working", paired=True, ready=True, running=True,
                task="pose-v4", poseAvailable=True, **pose))
            nv_tray.main(["--quit"])
            self.assertEqual([call.args for call in gui.PostMessage.call_args_list],
                             [(54, hash("Luma2Large.Tray.Open"), 0, 0),
                              (54, hash("Luma2Large.Tray.Quit"), 0, 0)])
            self.assertEqual(gui.FindWindow.call_args.args[0], "Luma2Large.Tray.fixture-user")
            gui.FindWindow.return_value = 0
            nv_tray.main(["--quit"])
            self.assertEqual(gui.PostMessage.call_count, 2)
            launch.assert_not_called()

    def test_launcher_creates_a_console_free_isolated_process_only_on_a_desktop(self):
        import nv_tray

        gui = Mock()
        model = HERE.parent / "语义 模型"
        gui.FindWindow.side_effect = [0, 0]
        with patch.dict(sys.modules, {"win32gui": gui}), \
                patch("subprocess.CREATE_NO_WINDOW", 0x08000000, create=True), \
                patch("subprocess.Popen") as launch:
            with self.assertRaises(RuntimeError):
                nv_tray.launch("fixture", model, False)
            launch.assert_not_called()
            gui.FindWindow.side_effect = [42, 80]
            gui.GetWindowText.return_value = "Luma RTX " + json.dumps(dict(
                icon=True, state="idle", paired=False, ready=True, running=False))
            nv_tray.launch("fixture", model, True)
            arguments = launch.call_args
            self.assertEqual(arguments.args[0], [sys.executable, "-I", "-B", str(HERE / "nv_tray.py"),
                                                "--session", "--model", str(model), "--background"])
            self.assertEqual(arguments.kwargs["creationflags"], 0x08000000)
            for stream in ("stdin", "stdout", "stderr"):
                self.assertEqual(arguments.kwargs[stream], subprocess.DEVNULL)

    def test_simultaneous_launch_loser_waits_for_existing_tray_without_creating_a_second_node(self):
        import nv_tray

        event = Mock(WAIT_TIMEOUT=258, WAIT_OBJECT_0=0, WAIT_ABANDONED=128)
        event.WaitForSingleObject.return_value = 258
        gui = Mock()
        gui.FindWindow.side_effect = [0, 54]
        gui.GetWindowText.return_value = "Luma RTX " + json.dumps(dict(
            icon=True, state="checking", paired=False, ready=False, running=False))
        with patch.dict(sys.modules, {"win32gui": gui, "win32event": event,
                                      "nv_web": None, "nv_engine": None}):
            nv_tray.run_session("fixture", HERE, False)
        gui.PostMessage.assert_called_once_with(54, gui.RegisterWindowMessage.return_value, 0, 0)
        event.ReleaseMutex.assert_not_called()

    @unittest.skipIf(sys.platform == "win32", "no Windows runtime required")
    def test_isolated_unsupported_runtime_never_prints_paths(self):
        result = subprocess.run([sys.executable, "-I", "-B", "-S", HERE / "nv_tray.py",
                                 "--model", str(HERE / "private name"), "--background"],
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("private", result.stderr)
        self.assertNotIn(str(HERE), result.stderr)
        self.assertNotIn("Traceback", result.stderr)
