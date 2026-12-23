"""Run Luma in the current user's Windows notification area."""

import argparse
from contextlib import ExitStack, suppress
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
KIT = HERE.parent
# -I and the embeddable runtime omit the trusted kit directory.
sys.path.insert(0, str(HERE))
ICON = "Luma.ico"
SHORTCUT = "Luma RTX Large 256.lnk"
TITLES = {
    "idle": "待检查", "checking": "检查本机", "pairing": "正在配对",
    "starting": "正在启动", "working": "正在分析", "waiting": "等待任务",
    "paused": "本机已暂停", "game": "游戏中暂停", "offline": "NAS 已离线",
    "disabled": "节点已停用", "error": "需要处理", "stopping": "正在暂停",
}


def title(status):
    state = status["state"]
    label = TITLES.get(state, "需要处理")
    if state == "idle" and status["ready"]:
        label = "已就绪" if status["paired"] else "待配对"
    if state == "paused" and status["running"]:
        label = "NAS 已暂停"
    if status.get("task") == "auto":
        return "Luma RTX · " + ("自动待命" if state == "waiting" else label)
    task = {"pose-v4": "三维姿态 · 实验", "gemma": "EmbeddingGemma 2 · 560",
            "face": "人脸候选 · CUDA"}.get(status.get("task"), "Large 256")
    if status.get("task") == "pose-v4" and status.get("surfaceAvailable") is True:
        task += " · SAM 原生网格可用"
    return f"Luma {task} · {label}"


def menu(status):
    state = status["state"]
    idle = not status["running"] and state not in ("checking", "pairing", "starting", "stopping")
    items = [("open", "打开管理页", True), ("check", "检查本机", idle)]
    if status["running"]:
        items.append(("pause", "暂停本机", state != "stopping"))
    elif state == "paused" and status["ready"] and status["paired"]:
        items.append(("start", "继续自动接收", True))
    items.append(("quit", "退出 Luma 计算节点", True))
    return items


def status(snapshot, icon):
    task = snapshot.get("task")
    if task == "auto":
        from nv_engine import AUTO_TARGET as target
    elif task == "pose-v4":
        from nv_engine import POSE_TARGET as target
    elif task == "gemma":
        from windows_worker import GEMMA_TARGET as target
    elif task == "face":
        from windows_worker import FACE_TARGET as target
    else:
        from windows_worker import TARGET as target

    # This small allowlist is also all that crosses the process boundary.
    state = snapshot["state"]
    report = dict(active=True, icon=icon is True, state=state if state in TITLES else "error",
                  paired=snapshot["paired"] is True, ready=snapshot["ready"] is True,
                  running=snapshot["running"] is True, model=target["model"],
                  profile=target["profile"], dimensions=target["dimensions"])
    if task in ("auto", "semantic", "gemma", "pose-v4", "face"):
        report.update(task=task, poseAvailable=snapshot.get("poseAvailable") is True)
        for key in ("surfaceInstalled", "surfaceAvailable", "surfaceFailed",
                    "largeAvailable", "gemmaAvailable", "faceAvailable"):
            if key in snapshot:
                report[key] = snapshot[key] is True
    return report


def install(kit, model):
    """Create a user-movable shortcut beside the verified kit, never in Startup."""
    import pythoncom
    import win32con
    from win32com.shell import shell

    target = kit / SHORTCUT
    if target.exists() or target.is_symlink():
        raise FileExistsError
    link = pythoncom.CoCreateInstance(shell.CLSID_ShellLink, None, pythoncom.CLSCTX_INPROC_SERVER,
                                      shell.IID_IShellLink)
    link.SetPath(sys.executable)
    link.SetArguments(subprocess.list2cmdline(["-I", "-B", str(kit / "deploy/nv_tray.py"),
                                             "--model", str(model)]))
    link.SetWorkingDirectory(str(kit))
    link.SetIconLocation(str(kit / ICON), 0)
    link.SetDescription("Luma RTX · 自动接收已授权的分析任务")
    link.SetShowCmd(win32con.SW_SHOWMINNOACTIVE)
    # IPersistFile.Save replaces files. Stage it separately, then publish exclusively.
    with tempfile.TemporaryDirectory(dir=kit) as tmp:
        stage = Path(tmp) / SHORTCUT
        link.QueryInterface(pythoncom.IID_IPersistFile).Save(str(stage), 0)
        data = stage.read_bytes()
        with target.open("xb") as output:
            output.write(data)


CAPTION = "Luma RTX "
OPEN = "Luma2Large.Tray.Open"
QUIT = "Luma2Large.Tray.Quit"


def notification_area(name, snapshot, action, url, background):
    """Own the hidden top-level window that receives Explorer's tray events."""
    import timer
    import win32api
    import win32con as con
    import win32gui as gui

    notify = con.WM_USER + 20
    tip = caption = None

    def refresh(*_):
        nonlocal tip, caption
        current = snapshot()
        label = title(current)
        if label != tip:
            flags = gui.NIF_MESSAGE | gui.NIF_ICON | gui.NIF_TIP
            try:
                gui.Shell_NotifyIcon(gui.NIM_MODIFY if tip else gui.NIM_ADD,
                                     (hwnd, 1, flags, notify, icon, label))
                tip = label
            except gui.error:
                # Explorer may still be starting. Retry on the next timer tick.
                tip = None
        text = CAPTION + json.dumps(status(current, bool(tip)))
        if text != caption:
            gui.SetWindowText(hwnd, text)
            caption = text

    def restart(*_):
        nonlocal tip
        tip = None
        refresh()
        return 0

    def open_page(*_):
        try:
            os.startfile(url)
        except OSError:
            gui.MessageBox(hwnd, "无法打开管理页，请检查默认浏览器。", "Luma", con.MB_ICONWARNING)
        return 0

    def quit_node(*_):
        gui.PostQuitMessage(0)
        return 0

    def popup():
        current = snapshot()
        items = menu(current)
        handle = gui.CreatePopupMenu()
        try:
            gui.AppendMenu(handle, con.MF_GRAYED, 0, title(current))
            gui.AppendMenu(handle, con.MF_SEPARATOR, 0, "")
            for index, (command, text, enabled) in enumerate(items, 1):
                if command == "quit":
                    gui.AppendMenu(handle, con.MF_SEPARATOR, 0, "")
                gui.AppendMenu(handle, con.MF_STRING if enabled else con.MF_GRAYED, index, text)
            x, y = gui.GetCursorPos()
            gui.SetForegroundWindow(hwnd)
            flags = con.TPM_RETURNCMD | con.TPM_NONOTIFY | con.TPM_RIGHTBUTTON
            index = gui.TrackPopupMenu(handle, flags, x, y, 0, hwnd, None)
            gui.PostMessage(hwnd, con.WM_NULL, 0, 0)
        finally:
            gui.DestroyMenu(handle)
        if not index or not 1 <= index <= len(items):
            return
        command, _, allowed = items[index - 1]
        if not allowed:
            return
        if command == "open":
            open_page()
        elif command == "quit":
            quit_node()
        else:
            try:
                action(command, {})
            except ValueError:
                # The page may have changed the state while the menu was open.
                open_page()
            refresh()

    def click(_hwnd, _message, _icon, event):
        if event == con.WM_LBUTTONUP:
            open_page()
        elif event == con.WM_RBUTTONUP:
            popup()
        return 0

    wc = gui.WNDCLASS()
    wc.hInstance = win32api.GetModuleHandle(None)
    wc.lpszClassName = name
    wc.lpfnWndProc = {
        gui.RegisterWindowMessage("TaskbarCreated"): restart,
        gui.RegisterWindowMessage(OPEN): open_page,
        gui.RegisterWindowMessage(QUIT): quit_node,
        notify: click,
        con.WM_CLOSE: quit_node,
        con.WM_QUERYENDSESSION: lambda *_: 1,
        con.WM_ENDSESSION: lambda _h, _m, ending, _l: quit_node() if ending else 0,
    }
    gui.RegisterClass(wc)
    with ExitStack() as cleanup:
        cleanup.callback(gui.UnregisterClass, name, wc.hInstance)
        icon = gui.LoadImage(0, str(KIT / ICON), con.IMAGE_ICON,
                             win32api.GetSystemMetrics(con.SM_CXSMICON),
                             win32api.GetSystemMetrics(con.SM_CYSMICON), con.LR_LOADFROMFILE)
        cleanup.callback(gui.DestroyIcon, icon)
        hwnd = gui.CreateWindow(name, "", con.WS_OVERLAPPED, 0, 0, 0, 0, 0, 0, wc.hInstance, None)
        cleanup.callback(gui.DestroyWindow, hwnd)
        refresh()
        if not tip:
            raise RuntimeError("no taskbar")
        try:
            cleanup.callback(timer.kill_timer, timer.set_timer(1000, refresh))
            if not background:
                open_page()
            gui.PumpMessages()
        finally:
            with suppress(gui.error):
                gui.Shell_NotifyIcon(gui.NIM_DELETE, (hwnd, 1))


def window_class():
    import win32api
    import win32security

    token = win32security.OpenProcessToken(win32api.GetCurrentProcess(), win32security.TOKEN_QUERY)
    try:
        sid, _ = win32security.GetTokenInformation(token, win32security.TokenUser)
        return "Luma2Large.Tray." + win32security.ConvertSidToStringSid(sid)
    finally:
        token.Close()


def find(name):
    import win32gui as gui

    hwnd = gui.FindWindow(name, None)
    if hwnd:
        text = gui.GetWindowText(hwnd)
        if text.startswith(CAPTION):
            data = json.loads(text[len(CAPTION):])
            return hwnd, status(data, data["icon"])
    return 0, dict(active=False, icon=False, state="stopped", paired=False, ready=False, running=False)


def main(argv=None):
    parser = argparse.ArgumentParser(prog="Luma RTX", description=__doc__, allow_abbrev=False)
    parser.add_argument("--model", type=Path, help="absolute local model directory")
    parser.add_argument("--background", action="store_true", help="skip opening the browser")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--install", action="store_true", help="create a shortcut inside this desktop kit")
    mode.add_argument("--status", action="store_true", help="report the current session's tray state")
    mode.add_argument("--quit", action="store_true", help="ask this user's tray to exit normally")
    mode.add_argument("--session", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if (args.status or args.quit) and (args.model or args.background) or args.install and args.background:
        parser.error("use --status or --quit alone, --background only when launching")
    from windows_worker import DEFAULT_MODEL
    model = args.model or DEFAULT_MODEL
    if args.model and (not model.is_absolute() or model.drive.startswith("\\\\")):
        parser.error("choose an absolute local model directory")
    if args.install:
        install(KIT, model)
        return
    import win32gui as gui

    name = window_class()
    hwnd, report = find(name)
    if args.status:
        print(json.dumps(report))
    elif args.quit:
        if hwnd:
            gui.PostMessage(hwnd, gui.RegisterWindowMessage(QUIT), 0, 0)
    elif hwnd:
        if not args.background:
            gui.PostMessage(hwnd, gui.RegisterWindowMessage(OPEN), 0, 0)
    elif args.session:
        run_session(name, model, args.background)
    else:
        launch(name, model, args.background)


def wait_for_icon(name, child=None):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        hwnd, report = find(name)
        if hwnd and report["icon"]:
            return hwnd
        if child is not None and child.poll() is not None:
            break
        time.sleep(0.05)
    raise RuntimeError("no icon")


def launch(name, model, background):
    import win32gui as gui

    if not gui.FindWindow("Shell_TrayWnd", None):
        raise RuntimeError("no interactive desktop")
    command = [sys.executable, "-I", "-B", str(HERE / "nv_tray.py"), "--session", "--model", str(model)]
    if background:
        command.append("--background")
    child = subprocess.Popen(command, cwd=KIT, creationflags=subprocess.CREATE_NO_WINDOW,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait_for_icon(name, child)


def run_session(name, model, background):
    import win32event as event
    import win32gui as gui

    with ExitStack() as cleanup:
        mutex = event.CreateMutex(None, False, "Local\\" + name)
        cleanup.callback(mutex.Close)
        result = event.WaitForSingleObject(mutex, 0)
        if result == event.WAIT_TIMEOUT:
            # A simultaneous first launch won, but its panel may not be ready yet.
            if not background:
                gui.PostMessage(wait_for_icon(name), gui.RegisterWindowMessage(OPEN), 0, 0)
            return
        if result not in (event.WAIT_OBJECT_0, event.WAIT_ABANDONED):
            raise RuntimeError("no instance lock")
        cleanup.callback(event.ReleaseMutex, mutex)

        from device_client import windows_state
        from nv_engine import NodeManager
        from nv_web import Panel

        manager = NodeManager(model, windows_state())
        cleanup.callback(manager.close)
        panel = Panel(manager)
        cleanup.callback(panel.close)
        url = panel.start()
        manager.action("check", {})
        notification_area(name, manager.snapshot, manager.action, url, background)


if __name__ == "__main__":
    try:
        main()
    except FileExistsError:
        sys.exit("Luma RTX shortcut already exists. Use a new kit directory.")
    except Exception:
        # Native exceptions can include the user's directories or panel URL.
        sys.exit("Luma RTX unavailable. Check the Windows desktop session, runtime and kit.")
