"""Run from test_database.sh with a disposable Luma database and private socket."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import socket
import ssl
import subprocess
import sys
import unittest

from device_client import DeviceClient, DeviceError, PREFIX


def admin(*args):
    return subprocess.check_output([sys.executable, 'devices.py', *args], text=True).strip()


class DeviceIsolation(unittest.TestCase):
    def setUp(self):
        self.host = "127.0.0.1"
        self.start_server()

    def start_server(self):
        self.server = subprocess.Popen([sys.executable, "-c",
            "from devices import serve; serve('127.0.0.1', 0)"], stdout=subprocess.PIPE, text=True)
        self.addCleanup(self.stop)
        self.port = int(self.server.stdout.readline().split()[-1])

    def stop(self):
        self.server.terminate()
        self.server.wait(timeout=10)
        self.server.stdout.close()

    def test_worker_scope_and_revocation(self):
        code = admin("invite", "worker")
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            DeviceClient.pair(self.host, self.port, code.replace(".worker.", ".mac."), "冒领")
        worker = DeviceClient.pair(self.host, self.port, code, "分析节点")
        status = worker.call("status")
        self.assertEqual(status["role"], "worker")
        for action in ("semantic.sync", "semantic.model", "library.sync", "ratings.sync", "ratings.check", "ratings.set", "originals.write", "database.admin", "web.login", "admin"):
            with self.assertRaisesRegex(DeviceError, "forbidden"):
                worker.call(action, {"role": "mac"})
        def record():
            return next(row for row in json.loads(admin("list")) if row["id"] == status["id"])
        self.assertEqual(record()["state"], "active")
        seen = record()["last_seen"]
        worker.call("status")
        self.assertGreater(record()["last_seen"], seen)
        admin("revoke", status["id"])
        self.assertEqual(record()["state"], "revoked")
        for action in ("status", "jobs.claim", "jobs.input", "library.sync"):
            with self.assertRaisesRegex(DeviceError, "unauthorized"):
                worker.call(action, {"encoding": "binary-v1"} if action == "jobs.input" else {})

    @unittest.skipUnless(sys.platform == "darwin", "Mac client requires Network.framework")
    def test_mac_client(self):
        binary = os.path.join(os.environ["LUMA_DEVICE_DIR"], "..", "test_mac")
        subprocess.run(["swiftc", "../Sources/MacDevice.swift", "test_mac.swift", "-o", binary],
                       check=True)
        run = [binary, str(self.port)]
        code = admin("invite", "mac")
        mismatch = code.split(".")
        mismatch[2] = "0" * 64
        self.assertIn("身份", subprocess.check_output(run, input=".".join(mismatch), text=True))
        with subprocess.Popen(run, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as mac:
            mac.stdin.write(code + "\n")
            mac.stdin.flush()
            answer = mac.stdout.readline()
            self.assertTrue(answer.startswith("mac "), answer)
            admin("revoke", answer.split()[1])
            result, _ = mac.communicate("\n", timeout=15)
            self.assertIn("撤销", result)

    def test_worker_cli_without_web(self):
        path = os.path.join(os.environ["LUMA_DEVICE_DIR"], "worker.json")
        run = [sys.executable, "device_client.py", "--config", path]
        code = admin("invite", "worker")
        failed = subprocess.run(run + ["pair", self.host, "工作站", "--port", str(self.port)],
                                text=True, input="luma1.worker.invalid", capture_output=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(os.path.exists(path))
        result = subprocess.check_output(run + ["pair", self.host, "工作站", "--port", str(self.port)],
                                         text=True, input=code)
        self.assertNotIn(code, result)
        self.assertEqual(json.loads(result)["role"], "worker")
        self.assertEqual(os.stat(path).st_mode & 0o077, 0)
        self.assertEqual(json.loads(subprocess.check_output(run + ["status"])), json.loads(result))
        replacement = admin("invite", "worker")
        attempt = subprocess.run(run + ["pair", self.host, "另一台", "--port", str(self.port)],
                                 text=True, input=replacement, capture_output=True)
        self.assertNotEqual(attempt.returncode, 0)
        self.assertNotIn(replacement, attempt.stdout + attempt.stderr)
        self.assertEqual(json.loads(subprocess.check_output(run + ["status"])), json.loads(result))
        self.assertEqual(DeviceClient.pair(self.host, self.port, replacement, "另一台").call("status")["role"],
                         "worker", "a local path conflict must not consume the invitation")
        admin("revoke", json.loads(result)["id"])
        self.doCleanups()  # Forget must also work with the Server offline.
        forgotten = subprocess.run(run + ["forget"], text=True, capture_output=True)
        self.assertEqual(forgotten.returncode, 0, forgotten.stderr)
        self.assertFalse(os.path.exists(path))
        with open(path, "wb") as file:
            file.write(b"unrelated data")
        self.assertNotEqual(subprocess.run(run + ["forget"], capture_output=True).returncode, 0)
        with open(path, "rb") as file:
            self.assertEqual(file.read(), b"unrelated data")

    def test_non_device_traffic_and_wrong_pin(self):
        code = admin("invite", "worker")
        version, role, pin, secret = code.split(".")
        with self.assertRaisesRegex(DeviceError, "identity mismatch"):
            DeviceClient.pair(self.host, self.port, ".".join([version, role, "0"*64, secret]), "错服")
        context = ssl._create_unverified_context()
        for msg in (b"GET / HTTP/1.1", b"POST /admin HTTP/1.1", b"Cookie: session=browser"):
            with socket.create_connection((self.host, self.port), timeout=5) as raw:
                with context.wrap_socket(raw) as conn:
                    conn.sendall(msg + b"\r\n\r\n")
                    self.assertEqual(conn.recv(1), b"")
        worker = DeviceClient.pair(self.host, self.port, code, "工作站")
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            DeviceClient(self.host, self.port, pin, "browser-session").call("status")
        self.assertEqual(worker.call("status")["name"], "工作站")

    def test_restart_and_revoke_before_next_request(self):
        code = admin("invite", "mac")
        mac = DeviceClient.pair(self.host, self.port, code, "现场")
        status = mac.call("status")
        self.doCleanups()
        self.start_server()
        restored = DeviceClient(self.host, self.port, mac.pin, mac.token)
        self.assertEqual(restored.call("status"), status)
        with socket.create_connection((self.host, self.port), timeout=5) as raw:
            with ssl._create_unverified_context().wrap_socket(raw) as channel:
                self.assertEqual(hashlib.sha256(channel.getpeercert(binary_form=True)).hexdigest(), mac.pin)
                admin("revoke", status["id"])
                request = {"op": "status", "token": mac.token, "payload": {}}
                channel.sendall(PREFIX + json.dumps(request).encode() + b"\n")
                with channel.makefile("rb") as response:
                    self.assertEqual(json.loads(response.readline(1024)), {"error": "unauthorized"})

    def test_simultaneous_pairing(self):
        code = admin("invite", "worker")

        def attempt(name):
            try:
                return DeviceClient.pair(self.host, self.port, code, name).call("status")["role"]
            except DeviceError as error:
                return str(error)

        with ThreadPoolExecutor(max_workers=2) as clients:
            self.assertCountEqual(clients.map(attempt, ("A", "B")), ("worker", "unauthorized"))

    def test_pair_once(self):
        code = admin("invite", "mac")
        mac = DeviceClient.pair(self.host, self.port, code, "选片机")
        self.assertEqual(mac.call("status")["role"], "mac")
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            DeviceClient.pair(self.host, self.port, code, "另一台")


if __name__ == "__main__":
    if not (os.environ.get("PGHOST", "").startswith("/tmp/luma40.") and
            os.environ.get("LUMA_DEVICE_DIR") == os.environ["PGHOST"] + "/devices"):
        sys.exit("Run from test_database.sh in an isolated cluster")
    unittest.main()
