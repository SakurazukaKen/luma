"""Public outage harness checks. No mounts, LAN connections or existing credentials."""
import os
from pathlib import Path
import subprocess
import unittest


class OutagePeer(unittest.TestCase):
    def test_rejects_unsafe_or_ambiguous_windows_options_before_services(self):
        for options in (["--windows", "0.0.0.0", "10.0.0.7"],
                        ["--windows", "127.0.0.1", "127.0.0.1"],
                        ["--windows", "172.19.1.4", "172.19.1.4"],
                        ["--windows", "172.19.1.4", "172.19.1.255"],
                        ["--windows", "10.0.0.1", "10.0.1.2"],
                        ["--windows", "192.0.2.1", "192.0.2.2"],
                        ["--windows", "10.0.0.1", "test.local"],
                        ["--windows-loopback", "--windows", "10.0.0.1", "10.0.0.2"],
                        ["--windows-loopback", "--windows-loopback"]):
            with self.subTest(options=options):
                result = subprocess.run(["/bin/sh", "test_web.sh", "outage-core", *options],
                                        cwd=Path(__file__).parent, capture_output=True,
                                        env=dict(os.environ, PATH="/usr/bin:/bin"))
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(b"--windows", result.stderr)


class TemporaryListener(unittest.IsolatedAsyncioTestCase):
    async def test_other_peer_gets_no_tls_and_deadline_closes_the_port(self):
        import asyncio
        import socket
        import ssl
        import outage_peer

        with socket.socket() as server:
            server.setblocking(False)
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            target = server.getsockname()
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            task = asyncio.create_task(outage_peer.serve(server, "127.0.0.2", context, seconds=.5))
            with socket.socket() as client:
                loop = asyncio.get_running_loop()
                client.setblocking(False)
                await loop.sock_connect(client, target)
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(client, 1), 2), b"")
            with self.assertRaises(TimeoutError):
                await task
            with self.assertRaises(ConnectionRefusedError):
                await asyncio.open_connection(*target)
