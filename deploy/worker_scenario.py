"""Loopback device fault injection. Called only inside test_jobs.sh."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import ssl
import sys

from device_client import DeviceClient, DeviceError, DeviceOffline, LIMIT, PREFIX
from devices import dispatch


def check_kit(service):
    """Pair and process one synthetic PNG using only files extracted from the ZIP."""
    import subprocess
    import tempfile
    import zipfile
    from device_scenario import admin
    from test_windows_kit import build, checkout

    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp)
        output = home / "worker.zip"
        with tempfile.TemporaryDirectory() as source:
            result = build(checkout(Path(source)), output)
            assert result.returncode == 0, result.stderr
        kit = home / "kit"
        with zipfile.ZipFile(output) as bundle:
            bundle.extractall(kit)

        def launch(*args, code=None, check=True):
            return subprocess.run([sys.executable, "-I", "-B", *args], cwd=kit,
                                  env=dict(HOME=tmp, CFFIXED_USER_HOME=tmp, TMPDIR=tmp, PATH=os.defpath),
                                  input=code, text=True, capture_output=True, timeout=15, check=check)

        client = "deploy/device_client.py"
        probe = ("deploy/windows_worker.py", "--check")
        invitation = admin("invite", "worker")
        result = launch(client, "pair", service.host, "Kit", "--port", str(service.port), code=invitation)
        assert invitation not in result.stdout + result.stderr
        status = json.loads(launch(client, "status").stdout)
        assert status["role"] == "worker" and launch(*probe).stdout.strip() == "ready"
        # Keep the test encoder out of the shipping CLI. Exercise real TLS, binary
        # framing, digest checks, decoding and the same run loop used on Windows.
        completed = launch("-c", """
from pathlib import Path
import struct
import sys
from types import SimpleNamespace
sys.path.insert(0, str(Path.cwd() / "deploy"))
import windows_worker as worker
from device_client import DeviceClient, DeviceError, worker_credential
client = DeviceClient.load(worker_credential())
for op in ("library.sync", "ratings.sync", "originals.write", "database.admin"):
    try:
        client.call(op)
    except DeviceError as error:
        assert str(error) == "forbidden"
    else:
        raise AssertionError(op)
def encode(data):
    image = worker.decode(data)
    assert image.size == (1024, 1024) and image.getpixel((512, 512)) == (255, 0, 0)
    return struct.pack("<f", 1) + bytes(4092)
worker.run(client, SimpleNamespace(check=False, serve=False, device="cpu", poll=1), lambda: encode)
""")
        assert completed.stdout.splitlines() == ["accepted", "waiting"], completed.stdout
        admin("revoke", status["id"])
        revoked = launch(*probe, check=False)
        assert revoked.returncode and "unauthorized" in revoked.stderr
        launch(client, "forget")
        assert not (home / ".luma/worker").exists()


@contextmanager
def faulty_service(reply):
    """Use the disposable server's TLS identity and override individual replies."""
    identity = Path(os.environ["LUMA_DEVICE_DIR"]) / "identity.pem"
    assert str(identity).startswith("/tmp/luma62.")
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(identity)
    with socket.create_server(("127.0.0.1", 0)) as listener, ThreadPoolExecutor(1) as thread:
        listener.settimeout(10)
        def serve():
            while True:
                with listener.accept()[0] as sock, tls.wrap_socket(sock, server_side=True) as channel:
                    with channel.makefile("rb") as source:
                        request = json.loads(source.readline(LIMIT)[len(PREFIX):])
                    response, finished = reply(request)
                    channel.sendall(response)
                    if finished:
                        return
        future = thread.submit(serve)
        yield listener.getsockname()[1]
        future.result()


def check_framing(worker):
    for length in (LIMIT - 1, LIMIT):
        with faulty_service(lambda _: (b"x" * length, True)) as port:
            try:
                DeviceClient(worker.host, port, worker.pin, worker.token).call("status")
            except DeviceError as error:
                assert isinstance(error, DeviceOffline) == (length < LIMIT), (length, error)
            else:
                raise AssertionError("accepted an unterminated device reply")
    for offset, size, error in ((False, 3, DeviceError), (1, 3, DeviceError),
                                (0, 2097153, DeviceError), (0, 4, DeviceOffline)):
        header = dict(state="ok", encoding="binary-v1", length=size, offset=offset)
        reply = json.dumps({"result": header}).encode() + b"\nabc"
        with faulty_service(lambda _: (reply, True)) as port:
            try:
                DeviceClient(worker.host, port, worker.pin, worker.token).call(
                    "jobs.input", dict(encoding="binary-v1", offset=0))
            except DeviceError as caught:
                assert type(caught) is error, caught
            else:
                raise AssertionError("accepted an invalid or truncated input block")


def run_portable(port, code):
    from types import SimpleNamespace
    from windows_worker import run
    import struct
    client = DeviceClient.pair("127.0.0.1", port, code, "Portable")
    args = SimpleNamespace(check=False, serve=True, device="cuda", poll=1)
    pauses = []
    def prepare():
        assert len(pauses) == 2, "must wait for server and local pressure before warmup"
        return lambda data: struct.pack("<f", 1) + bytes(4092)
    try:
        run(client, args, prepare, busy=lambda: len(pauses) == 1, sleep=pauses.append)
    except DeviceError as error:
        assert not isinstance(error, DeviceOffline)
        return
    raise AssertionError("incompatible reply did not stop worker")


def check_interrupt(client):
    from types import SimpleNamespace
    from windows_worker import run
    def stop(data):
        raise KeyboardInterrupt
    try:
        run(client, SimpleNamespace(check=False, serve=False, device="cuda", poll=1), lambda: stop)
    except KeyboardInterrupt:
        return
    raise AssertionError("worker did not stop on Ctrl+C")


def check_gaming(client, active):
    from types import SimpleNamespace
    from windows_worker import run
    import struct
    args = SimpleNamespace(check=False, serve=False, device="cuda", poll=1)
    pauses = []
    def after_task(delay):
        if len(pauses) < 3:
            assert delay == args.poll and not active(), "yield the lease and wait before trying again"
            pauses.append(delay)
    def encode(data):
        assert len(pauses) == 3, "do not encode while gaming"
        return struct.pack("<f", 1) + bytes(4092)
    run(client, args, lambda: encode, busy=lambda: len(pauses) < 3 and active(), sleep=after_task)


def check_worker(native, fault):
    import subprocess
    from device_scenario import admin
    code = admin("invite", "worker")
    checks = 0
    failures = []
    dropped = []
    finished = False

    def reply(request):
        nonlocal checks, finished
        op, data = request["op"], request["payload"]
        assert not dropped or len(failures) == len(dropped) or op == "jobs.fail", op
        if op == "jobs.check":
            checks += 1
        if op == "jobs.check" and checks == 1:
            response = {"result": {"state": "paused"}}
        elif op == "jobs.claim" and fault != "reconnect":
            finished = True
            if fault == "oversized":
                return b"x" * LIMIT, True
            response = {"result": fault}
        else:
            if op == "jobs.input":
                # Simulate a legacy endpoint that ignores a requested binary encoding.
                data.pop("encoding", None)
            response = dispatch(request)
            result = response["result"]
            if op == "jobs.input" and data["offset"] and not dropped:
                dropped.append(data["lease"])
                return b'{"result":', False
            if op == "jobs.submit":
                assert result["state"] == "accepted" and len(dropped) == 1
                dropped.append(data["lease"])
                return b"", False
            if op == "jobs.fail":
                assert data["reason"] == "interrupted" and data["lease"] == dropped[-1]
                failures.append(result["state"])
            if op == "jobs.claim" and result["state"] == "waiting":
                finished = True
                response = {"result": {"state": "unexpected"}}
        return json.dumps(response).encode() + b"\n", finished

    with faulty_service(reply) as port:
        command = [os.path.join(os.environ["PGHOST"], "worker-test")] if native else [sys.executable, __file__]
        subprocess.run(command + [str(port)], input=code, text=True, check=True, timeout=10)
    assert checks == 3 and finished
    if fault == "reconnect":
        assert failures == ["retry", "stale"]
        assert len(set(dropped)) == 2


if __name__ == "__main__":
    run_portable(int(sys.argv[1]), sys.stdin.readline())
