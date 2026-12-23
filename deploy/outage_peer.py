"""Short-lived second interface of the isolated outage test device service."""
import argparse
import asyncio
import base64
from contextlib import suppress
import hashlib
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys

from outage_windows import NAME, private_ip

LOCAL = ("127.0.0.1", "127.0.0.1")


def lan_pair(host, peer):
    host, peer = private_ip(host), private_ip(peer)
    if host == peer or host.rpartition(".")[0] != peer.rpartition(".")[0]:
        raise ValueError("expected distinct Mac and Windows addresses on the same private /24")
    return host, peer


def options():
    parser = argparse.ArgumentParser(prog="test_web.sh outage-core", allow_abbrev=False)
    parser.add_argument("--mounted-smb", nargs=3, metavar=("SCRATCH", "SHARE", "NONCE"))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--windows", nargs=2, metavar=("MAC", "WINDOWS"))
    mode.add_argument("--windows-loopback", action="store_true")
    args = parser.parse_args()
    if any(sys.argv.count(key) > 1 for key in ("--windows", "--windows-loopback", "--mounted-smb")):
        parser.error("use each option at most once")
    if args.windows:
        try:
            args.windows = lan_pair(*args.windows)
        except ValueError:
            parser.error("expected distinct private Mac and Windows IPv4 addresses on the same /24")
        if not sys.stdin.isatty():
            parser.error("use a private terminal for the live Windows drill")
    elif args.windows_loopback:
        args.windows = LOCAL
    return args.mounted_smb, args.windows


def ticket(invitation):
    version, role, pin, secret = invitation.strip().split(".")
    raw = bytes.fromhex(pin) + base64.urlsafe_b64decode(secret + "=")
    if (version, role) != ("luma1", "worker") or len(raw) != 64:
        raise ValueError("expected worker invitation")
    return raw.hex() + hashlib.sha256(raw).hexdigest()[:8]


async def serve_one(server, peer, context):
    loop = asyncio.get_running_loop()
    client, addr = await loop.sock_accept(server)
    if addr[0] != peer:
        client.close()  # No TLS handshake for another peer.
        return False
    import devices
    reader = asyncio.StreamReader(limit=devices.LIMIT)
    protocol = asyncio.StreamReaderProtocol(reader)
    try:
        transport, _ = await loop.connect_accepted_socket(
            lambda: protocol, client, ssl=context, ssl_handshake_timeout=5, ssl_shutdown_timeout=2)
    except BaseException:
        client.close()
        raise
    writer = asyncio.StreamWriter(transport, protocol, reader, loop)
    try:
        await devices.handle(reader, writer)
        with suppress(OSError, TimeoutError):
            await writer.wait_closed()
    finally:
        transport.abort()
    return True


async def serve(server, peer, context, *, seconds=300):
    try:
        async with asyncio.timeout(seconds):
            for _ in range(32):
                if not await serve_one(server, peer, context):
                    continue
                from analysis_admin import panel
                report = await asyncio.to_thread(panel, {"action": "status"})
                if any(n["name"] == NAME and n["completed"] == 1 and n["pressure"] == "game"
                       for n in report["nodes"]):
                    return
            raise RuntimeError("Unexpected device traffic")
    finally:
        server.close()


async def local_worker(port, code):
    result = await asyncio.to_thread(subprocess.run,
        [sys.executable, "-I", "-S", "-B", "outage_windows.py", "--loopback", str(port)],
        text=True, input=code + "\n", capture_output=True, timeout=30)
    if result.returncode or not result.stdout.startswith("PASS "):
        raise RuntimeError("Isolated loopback worker failed")
    print(result.stdout.strip(), flush=True)


async def run(addresses, invite):
    local = addresses == LOCAL
    host, peer = LOCAL if local else lan_pair(*addresses)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(Path(os.environ["LUMA_DEVICE_DIR"]) / "identity.pem")
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
        server.setblocking(False)
        server.bind((host, 0))
        port = server.getsockname()[1]
        if port < 49152:
            raise RuntimeError("Expected a temporary high port")
        if not local:
            print(f"Caddy 已停。仅允许 {peer} 直连 {host}:{port}。回车后发票并开放 5 分钟。", flush=True)
            if sys.stdin.readline() != "\n":
                raise RuntimeError("Cancelled before listening")
        code = ticket(await invite("worker"))
        server.listen(4)
        async with asyncio.TaskGroup() as tasks:
            tasks.create_task(serve(server, peer, context, seconds=30 if local else 300))
            if local:
                tasks.create_task(local_worker(port, code))
            else:
                with open("/dev/tty", "w") as terminal:
                    print("Luma outage ticket:", code, file=terminal, flush=True)
    print("Windows · 蓝图任务已提交，临时设备入口已关闭", flush=True)


if __name__ == "__main__":
    options()  # Reject bad options before test_web.sh creates even a temporary database.
