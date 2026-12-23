"""One synthetic blue JPEG, one worker invitation. No installed runtime or credential file."""
import argparse
import base64
from contextlib import redirect_stdout
import getpass
import hashlib
import hmac
import io
import ipaddress
import os
from pathlib import Path
import socket
import ssl
import struct
import sys
from types import SimpleNamespace

# The three-file kit only needs the stdlib after these two imports.
paths = sys.path[:]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from device_client import DeviceClient, DeviceError
import windows_worker
sys.path[:] = paths

BLUE = "GEBNA2OTBNiyp85RHdsRxRo3ZYQhEdVb5Ott/1EbqkI="
NAME = "Windows CPU"


def private_ip(value):
    ip = ipaddress.IPv4Address(value)
    if ip.packed[-1] in (0, 255) or not any(ip in ipaddress.IPv4Network(block) for block in
                                            ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("expected an individual LAN IPv4 address")
    return str(ip)


def invitation(ticket):
    raw = bytes.fromhex(ticket)
    if len(raw) != 68 or not hmac.compare_digest(hashlib.sha256(raw[:-4]).digest()[:4], raw[-4:]):
        raise ValueError("ticket checksum")
    secret = base64.urlsafe_b64encode(raw[32:64]).decode().rstrip("=")
    return f"luma1.worker.{raw[:32].hex()}.{secret}"


def web_refused(client):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    for path in ("/", "/api/photos", "/api/photos/1/preview", "/ws?gallery=1"):
        with socket.create_connection((client.host, client.port), timeout=8) as sock:
            with context.wrap_socket(sock, server_hostname=client.host) as channel:
                actual = hashlib.sha256(channel.getpeercert(binary_form=True)).hexdigest()
                if not hmac.compare_digest(actual, client.pin):
                    raise DeviceError("wrong endpoint")
                upgrade = "Connection: Upgrade\r\nUpgrade: websocket\r\n" if path.startswith("/ws") else ""
                channel.sendall(f"GET {path} HTTP/1.1\r\nHost: {client.host}\r\n{upgrade}\r\n".encode("ascii"))
                if channel.recv(1):
                    raise DeviceError("unexpected HTTP response")


def encode_blue(data):
    if len(data) != 653 or base64.b64encode(hashlib.sha256(data).digest()).decode() != BLUE:
        raise ValueError("wrong fixture")
    return struct.pack("<2f", 0, 1).ljust(windows_worker.VECTOR.size, b"\0")


def verify(host, port, ticket):
    code = invitation(ticket)
    client = DeviceClient.pair(host, port, code, NAME)
    try:
        DeviceClient.pair(host, port, code, NAME)
    except DeviceError as error:
        if str(error) != "unauthorized":
            raise
    else:
        raise DeviceError("invitation replay")
    web_refused(client)

    class BlueOnly:
        claimed = False

        def call(self, operation, payload):
            response = client.call(operation, payload)
            if operation == "jobs.claim" and response["state"] == "leased":
                if self.claimed or response["frame"] != BLUE:
                    raise DeviceError("unexpected task")
                self.claimed = True
            return response

    args = SimpleNamespace(check=False, serve=False, device="cpu", poll=1)
    with redirect_stdout(io.StringIO()) as output:
        windows_worker.run(BlueOnly(), args, lambda: encode_blue)
    if output.getvalue().splitlines() != ["accepted", "waiting"]:
        raise DeviceError("incomplete worker run")
    # The test coordinator closes the listener on this final simulated pause.
    paused = client.call("jobs.claim", dict(profile=windows_worker.PROFILE, backend="cpu", pressure="game"))
    if paused["state"] != "paused":
        raise DeviceError("expected pause")
    print("PASS replay=unauthorized http=refused blue=653 accepted waiting paused")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--mac", type=private_ip)
    target.add_argument("--loopback", action="store_true")
    parser.add_argument("port", type=int)
    args = parser.parse_args()
    if not (sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode and 49152 <= args.port <= 65535):
        sys.exit("Use python -I -S -B and the temporary high port")
    if args.loopback:
        if sys.stdin.isatty():
            sys.exit("Expected private loopback pipe")
        ticket = sys.stdin.readline(160)
    else:
        if os.name != "nt" or sys.stdin is not sys.__stdin__ or not sys.stdin.isatty():
            sys.exit("Windows console required")
        if windows_worker.gaming():
            sys.exit("Game active")
        ticket = getpass.getpass("Luma outage ticket: ")
    verify(args.mac or "127.0.0.1", args.port, ticket)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        sys.exit(f"Outage QA failed ({type(error).__name__})")
