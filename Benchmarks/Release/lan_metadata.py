"""Measure authenticated Caddy requests from a separate process.

The host supplies a single authenticated byte stream. No listener, URL, file
name, or proxy destination can be requested through the stream. The standalone
command uses a private socket pair and marks results as loopback only.
"""
import asyncio
import json
import os
from pathlib import Path
import secrets
import select
import socket
import ssl
import struct
import subprocess
import sys
from time import monotonic
import unittest

import aiohttp

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "deploy"))
import metadata
from web_scenario import Browser, check_isolation

TIERS = (1000, 10000, 300000, 500000)
BLOCK = 4092
CONNECTIONS = 1 + 20 * 3 + 1  # warm connection, fresh requests, out-of-range page


class Channel:
    """One serial, length-delimited conversation over TLS or container stdio."""
    def __init__(self, semantic, stream=None):
        self.expected = 1 if semantic else CONNECTIONS
        self.timeout = 90 if semantic else 30
        self.stream = stream
        self.source = stream if stream is not None else 0
        self.connections = self.up = self.down = 0

    def send(self, data):
        if len(data) > BLOCK:
            raise ValueError("Oversize frame")
        packet = struct.pack("!I", len(data)) + data
        if self.stream is not None:
            self.stream.sendall(packet)
        else:
            while packet:
                packet = packet[os.write(3, packet):]

    def ready(self, others=(), timeout=None):
        if isinstance(self.stream, ssl.SSLSocket) and self.stream.pending():
            return [self.stream]
        ready = select.select([self.source, *others], [], [], timeout or self.timeout)[0]
        if not ready:
            raise TimeoutError("No response from peer")
        return ready

    def read(self):
        def exact(n):
            buf = b""
            while len(buf) < n:
                self.ready()
                left = n - len(buf)
                chunk = self.stream.recv(left) if self.stream is not None else os.read(0, left)
                if not chunk:
                    raise EOFError("Peer disconnected")
                buf += chunk
            return buf

        n, = struct.unpack("!I", exact(4))
        if n > BLOCK:
            raise ValueError("Oversize frame")
        return exact(n)

    def exchange(self, endpoint, *, server):
        """Carry one Caddy TLS stream. Both peers acknowledge its end before reuse."""
        self.connections += 1
        if self.connections > self.expected:
            raise ValueError("Too many HTTPS connections")
        closing = False
        endpoint.settimeout(15)
        while True:
            ready = self.ready([] if closing else [endpoint])
            if endpoint in ready:
                try:
                    data = endpoint.recv(BLOCK)
                except ConnectionResetError:
                    data = b""
                self.send(data)
                closing = not data
                if server:
                    self.down += len(data)
                else:
                    self.up += len(data)
            if self.source in ready:
                data = self.read()
                if not data:
                    if not closing:
                        self.send(b"")
                    break
                if server:
                    self.up += len(data)
                else:
                    self.down += len(data)
                if not closing:
                    try:
                        endpoint.sendall(data)
                    except (BrokenPipeError, ConnectionResetError):
                        self.send(b"")
                        closing = True
            if self.up > 512 * 1024 or self.down > 16 * 1024**2:
                raise ValueError("Traffic exceeds the synthetic workload")

    def serve(self, port):
        for _ in range(self.expected):
            if self.read() != b"open":
                raise ValueError("Expected HTTPS connection")
            with socket.create_connection(("127.0.0.1", port), timeout=5) as caddy:
                caddy.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                self.exchange(caddy, server=True)
        if self.read() != b"checked":
            raise ValueError("Missing client verification")
        self.send(json.dumps([self.connections, self.up, self.down]).encode())


def fixture(count, semantic):
    check_isolation()
    channel = Channel(semantic)
    os.set_inheritable(3, False)
    if semantic:
        from hot_semantic import HotSemantic, encoder, isolated, seed
        root = isolated()
    else:
        seed = metadata.seed

    base = HotSemantic if semantic else Browser

    class Server(base):
        async def test_serve(self):
            password = secrets.token_urlsafe(32)
            await self.reset(password)
            before = metadata.size()
            start = monotonic()
            await asyncio.to_thread(seed, count)
            info = dict(identities=count, databaseBaseBytes=before, seedSeconds=monotonic() - start)
            ca = Path(os.environ["XDG_DATA_HOME"]) / "caddy/pki/authorities/local/root.crt"
            if semantic:
                server = await asyncio.start_unix_server(encoder, os.environ["LUMA_ENCODER"])
                self.addCleanup(server.close)
            channel.send(json.dumps([info, self.port, ca.read_text(), password]).encode())
            await asyncio.to_thread(channel.serve, self.port)
            channel.send(str(metadata.size()).encode())
            if semantic:
                await self.stop_web()
                units = 1 if sys.platform == "darwin" else 1024
                channel.send(str(int((root / "rss").read_text()) * units).encode())
            await asyncio.to_thread(channel.ready, timeout=310 if count == 1000 else 30)
            if channel.read() != b"confirmed":
                raise ValueError("Client did not confirm this tier")
            channel.send(b"done")

    if not unittest.TextTestRunner().run(Server("test_serve")).wasSuccessful():
        raise SystemExit("Isolated HTTPS fixture failed")


class Connector(aiohttp.BaseConnector):
    """Feed the normal HTTP/TLS client through a private socket pair, with no Mac port."""
    def __init__(self, client, fresh):
        super().__init__(limit=1, force_close=fresh)
        self.client = client

    async def _create_connection(self, req, traces, timeout):
        if str(req.url.origin()) != self.client.origin:
            raise ValueError("Unexpected HTTPS origin")
        await self.client.idle()
        app, pipe = socket.socketpair()
        self.client.pending = asyncio.create_task(asyncio.to_thread(self.client.forward, pipe))
        try:
            _, protocol = await asyncio.get_running_loop().create_connection(
                self._factory, sock=app, ssl=self.client.context, server_hostname="127.0.0.1",
                ssl_handshake_timeout=10, ssl_shutdown_timeout=2)
            return protocol
        except BaseException:
            app.close()
            raise


class Transport:
    """Run the same scenario as the single-process benchmark over a pinned Caddy connection."""
    pending = None

    async def idle(self):
        if self.pending is not None:
            await self.pending
            self.pending = None

    def forward(self, pipe):
        with pipe:
            self.channel.send(b"open")
            self.channel.exchange(pipe, server=False)

    def session(self, cookies, fresh):
        return aiohttp.ClientSession(self.origin, cookie_jar=cookies, connector=Connector(self, fresh),
                                     timeout=aiohttp.ClientTimeout(total=self.channel.timeout))

    def fresh_client(self, cookies):
        return self.session(cookies, True)

    async def run_requests(self, port, ca, password, count):
        self.origin = f"https://127.0.0.1:{port}"
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        self.context.load_verify_locations(cadata=ca)
        self.client = self.session(aiohttp.CookieJar(unsafe=True), False)
        try:
            self.assertEqual((await self.client.get("/api/session")).status, 401)
            self.assertEqual((await self.login(password)).status, 303)
            return await self.measure(count)
        finally:
            await self.client.close()
            await self.idle()


def measure(stream, count, *, confirm=None, semantic=False):
    if count not in TIERS:
        raise ValueError("Invalid tier")
    if (isinstance(stream, ssl.SSLSocket) and stream.server_side
            and stream.context.verify_mode == ssl.CERT_REQUIRED and stream.getpeercert(binary_form=True)):
        transport = "mutualTLSLoopback" if stream.getpeername()[0] == "127.0.0.1" else "mutualTLS"
    elif stream.family == socket.AF_UNIX and not stream.getpeername():
        transport = "loopback"
    else:
        raise ValueError("Expected authenticated TLS or a private socket pair")
    channel = Channel(semantic, stream)
    startup = 360 if semantic else 150
    channel.ready(timeout=startup)
    info, port, ca, password = json.loads(channel.read())
    if (set(info) != {"identities", "databaseBaseBytes", "seedSeconds"} or info["identities"] != count
            or not 0 < info["databaseBaseBytes"] < 10**9 or not 0 < info["seedSeconds"] < startup
            or type(port) is not int or not 1024 < port <= 65535):
        raise ValueError("Unexpected fixture")
    if semantic:
        from hot_semantic import HotSemantic

        scenario = HotSemantic
    else:
        scenario = metadata.Metadata

    class Client(Transport, scenario):
        pass

    client = Client()
    client.channel = channel
    result = asyncio.run(client.run_requests(port, ca, password, count))
    if semantic:
        info.update(eligibleAndCovered=result["eligibleAndCovered"], timingsMs=result["timingsMs"])
    else:
        info["timingsMs"] = result
    channel.send(b"checked")
    if json.loads(channel.read()) != [channel.expected, channel.up, channel.down]:
        raise ValueError("HTTPS traffic mismatch")
    info.update(httpsConnections=channel.connections, uploadBytes=channel.up, downloadBytes=channel.down,
                databaseBytes=int(channel.read()), transport=transport)
    if semantic:
        info["maxRSSBytes"] = int(channel.read())
    if confirm:
        confirm(info)
    channel.send(b"confirmed")
    if channel.read() != b"done":
        raise ValueError("Fixture did not acknowledge this tier")
    return info


def loopback(count, semantic):
    client, service = socket.socketpair()
    command = ["sh", HERE / "lan_metadata.sh", "--loopback", str(count)]
    if semantic:
        command.append("--semantic")
    with client, service, subprocess.Popen(command, stdin=service, stdout=service) as process:
        service.close()
        try:
            result = measure(client, count, semantic=semantic)
        finally:
            client.close()
            if process.wait(timeout=25):
                raise RuntimeError("Service or cleanup failed")
    return result


if __name__ == "__main__":
    semantic = sys.argv[3:] == ["--semantic"]
    if len(sys.argv) < 3 or (sys.argv[3:] and not semantic) or sys.argv[2] not in tuple(map(str, TIERS)):
        sys.exit("Use --loopback with one supported tier and optionally --semantic")
    count = int(sys.argv[2])
    if sys.argv[1] == "--loopback" and sys.platform == "darwin":
        print(json.dumps(loopback(count, semantic)))
    elif sys.argv[1] == "--fixture":
        fixture(count, semantic)
    else:
        sys.exit("Use --loopback on macOS")
