"""Luma direct device transport. Windows credential storage uses pywin32."""
import argparse
from contextlib import contextmanager
from dataclasses import asdict, dataclass, field
import getpass
import hashlib
import hmac
import json
import os
from pathlib import Path
import socket
import ssl
import stat
import sys
import tempfile

PREFIX = b"LUMA1 "
LIMIT = 4 * 1024 * 1024


class DeviceError(Exception):
    pass


class DeviceOffline(DeviceError):
    pass


def windows_dpapi():
    if os.name == "nt":
        try:
            import win32crypt
        except ImportError:
            raise DeviceError("install pywin32 in the worker environment") from None
        return win32crypt


@contextmanager
def new_credential(path):
    windows_dpapi()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_BINARY", 0)
    try:
        fd = os.open(path, flags, 0o600)
    except FileExistsError:
        raise DeviceError("credential already exists; choose another --config") from None
    created = os.fstat(fd)
    try:
        with os.fdopen(fd, "wb") as output:
            yield output
    except BaseException:
        if path.exists() and os.path.samestat(created, path.lstat()):
            path.unlink()
        raise


@dataclass(frozen=True)
class DeviceClient:
    host: str
    port: int
    pin: str
    token: str = field(repr=False)

    @classmethod
    def pair(cls, host, port, code, name):
        version, role, pin, secret = code.strip().split(".")
        if version != "luma1" or role not in ("mac", "worker"):
            raise ValueError("invalid Luma invitation")
        result = cls(host, port, pin, secret).call("pair", {"role": role, "name": name})
        return cls(host, port, pin, result["token"])

    def call(self, op, payload=None):
        # The invitation carries the identity out of band. Never send a credential
        # until we have matched the exact leaf, even for a system-trusted peer.
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        with socket.create_connection((self.host, self.port), timeout=10) as sock:
            with context.wrap_socket(sock, server_hostname=self.host) as channel:
                actual = hashlib.sha256(channel.getpeercert(binary_form=True)).hexdigest()
                if not hmac.compare_digest(actual, self.pin):
                    raise DeviceError("identity mismatch")
                body = {"op": op, "token": self.token, "payload": payload or {}}
                channel.sendall(PREFIX + json.dumps(body).encode() + b"\n")
                with channel.makefile("rb") as source:
                    return self._response(source, op, body["payload"])

    @staticmethod
    def _response(source, op, payload):
        line = source.readline(LIMIT)
        if not line.endswith(b"\n"):
            if len(line) == LIMIT:
                raise DeviceError("response too large")
            raise DeviceOffline("incomplete response")
        response = json.loads(line)
        if "error" in response:
            raise DeviceError(response["error"])
        result = response["result"]
        if op == "jobs.input" and result.get("encoding") == "binary-v1":
            length = result.get("length")
            if (payload.get("encoding") != "binary-v1" or result.get("state") != "ok"
                    or type(result.get("offset")) != int or result["offset"] != payload.get("offset")
                    or type(length) != int or not 0 < length <= 2 * 1024 * 1024 or len(line) + length > LIMIT):
                raise DeviceError("invalid input header")
            result["data"] = source.read(length)
            if len(result["data"]) != length:
                raise DeviceOffline("incomplete input")
        return result

    def write(self, output):
        data = json.dumps(asdict(self)).encode()
        if dpapi := windows_dpapi():
            try:
                data = dpapi.CryptProtectData(data, "Luma", None, None, None, 1)
            except Exception:
                raise DeviceError("cannot protect this credential with Windows DPAPI") from None
        output.write(data)

    def save(self, path):
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=path.parent) as directory:
            temporary = Path(directory) / "credential"
            with new_credential(temporary) as output:
                self.write(output)
            temporary.replace(path)

    @classmethod
    def load(cls, path):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_size > 65536:
            raise DeviceError("expected a local credential file")
        data = path.read_bytes()
        if dpapi := windows_dpapi():
            try:
                data = dpapi.CryptUnprotectData(data, None, None, None, 1)[1]
            except Exception:
                raise DeviceError("cannot read this credential with Windows DPAPI") from None
        client = cls(**json.loads(data))
        if (not isinstance(client.host, str) or not client.host or type(client.port) is not int
                or not 1 <= client.port <= 65535 or not isinstance(client.pin, str)
                or len(client.pin) != 64 or not isinstance(client.token, str) or not client.token):
            raise DeviceError("invalid credential")
        return client


def check_local_directory(path):
    # Avoid following a UNC path, directory symlink or Windows junction.
    if path.drive.startswith("\\\\"):
        raise ValueError("expected a local directory")
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if (not stat.S_ISDIR(info.st_mode) or
            getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
        raise ValueError("expected a local directory")


def windows_state():
    state = Path(os.environ["LOCALAPPDATA"]) / "Luma2Large" / "state"
    if not state.is_absolute():
        raise DeviceError("expected a local state directory")
    # Refuse junctions and symlinks back into a previous installation.
    check_local_directory(state.parent)
    check_local_directory(state)
    return state


def worker_credential():
    if os.name == "nt":
        return windows_state() / "worker.dpapi"
    return Path.home() / ".luma" / "worker"


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", type=Path)
    commands = parser.add_subparsers(required=True, dest="command")
    pair = commands.add_parser("pair")
    pair.add_argument("host")
    pair.add_argument("name")
    pair.add_argument("--port", type=int, default=7443)
    commands.add_parser("status")
    commands.add_parser("forget", help="remove only the local credential; revoke the node on the Server first")
    args = parser.parse_args()
    try:
        args.config = args.config or worker_credential()
        if args.command == "pair":
            # Reserve a new private file before the single-use invitation is consumed.
            with new_credential(args.config) as output:
                code = getpass.getpass("Worker pairing code: ") if sys.stdin.isatty() else sys.stdin.readline()
                if not code.startswith("luma1.worker."):
                    parser.error("expected a Worker invitation")
                client = DeviceClient.pair(args.host, args.port, code, args.name)
                client.write(output)
        elif args.command == "forget":
            original = args.config.lstat()
            DeviceClient.load(args.config)
            if not os.path.samestat(original, args.config.lstat()):
                raise DeviceError("credential changed")
            args.config.unlink()
            print("Local credential removed. Server authorization is managed separately.")
            sys.exit(0)
        else:
            client = DeviceClient.load(args.config)
        print(json.dumps(client.call("status")))
    except DeviceError as error:
        parser.error(str(error))
    except (OSError, ValueError, TypeError):
        parser.error("check device address, pairing code and local credential file")
