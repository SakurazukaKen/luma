"""One empty native Mac and one disposable device service. No app or models."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import uuid
from time import perf_counter

TIERS = (1000, 10000, 300000, 500000)
USAGE = "Run via sh deploy/test_web.sh first-sync [1000|10000|300000|500000]"


def isolated_root(count):
    root = os.environ.get("PGHOST", "")
    if (count not in TIERS or not re.fullmatch(r"/tmp/luma48-test\.[A-Za-z0-9]{6}", root)
            or os.getenv("CFFIXED_USER_HOME") != root or os.getenv("HOME") != root
            or os.getenv("PGHOSTADDR") or os.getenv("PGSERVICE") or os.getenv("PGPORT")):
        raise SystemExit(USAGE)
    path = Path(root)
    if path.is_symlink() or not path.is_dir() or path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077:
        raise SystemExit(USAGE)
    return path


def annotate():
    import people
    import protection
    from server import database

    # Protect the secondary copies. Their stars remain visible in ordinary search.
    with database() as db:
        protection.exclude(db, "a", False)
        model = str(uuid.uuid4()).upper()
        profile = dict(id=model, version=str(uuid.uuid4()).upper(),
                       profile=dict(cn="合成档案", aliases="", homepage="", notes=""))
        if people.submit(db, "Web", profile) != "accepted":
            raise RuntimeError("Unable to seed synthetic model profile")
        db.execute("""
            INSERT INTO public.people_events(version,entity,frame,model,edit,active)
            SELECT version,id,photo,%s::uuid,
                jsonb_build_object('id',upper(id::text),'version',upper(version::text),'source','Web',
                    'person',jsonb_build_object('frame',photo,'role','primary','model',%s::text,
                        'look','','session','','representative',false,'box',jsonb_build_array(0.1,0.2,0.9,1))),
                true
            FROM (
                SELECT gen_random_uuid() AS id,gen_random_uuid() AS version,photo
                FROM public.nas_groups WHERE starts_with(location,'a/')
            ) AS edits
        """, (model, model))
        db.execute("ANALYZE public.people_events")


def vectors(count):
    import jobs
    from server import database

    # Produce two orthogonal 1024-float fixtures. No photos, encoder or model.
    with database() as db:
        jobs.install(db)
        for start in range(0, count, 5000):
            first, end = f"b/{start:06}", f"b/{min(start + 5000, count):06}"
            db.execute(f"""
                INSERT INTO {jobs.SEMANTIC_INPUTS}(location,parents,revision,frame)
                SELECT location,ARRAY['.','b'],revision,photo FROM public.nas_groups
                WHERE location >= %s AND location < %s ORDER BY location
            """, (first, end))
            db.execute(f"""
                INSERT INTO luma_ai.jobs(profile,frame,vector)
                SELECT %s,frame,decode(CASE right(location,1) WHEN '3' THEN '0000803f00000000'
                    ELSE '000000000000803f' END || repeat('00',4088),'hex')
                FROM {jobs.SEMANTIC_INPUTS} WHERE location >= %s AND location < %s
            """, (jobs.PROFILE, first, end))
            db.commit()
        for table in (jobs.SEMANTIC_INPUTS, "luma_ai.jobs", jobs.SEMANTIC_DELTA):
            db.execute("ANALYZE " + table)


@contextmanager
def service(count):
    isolated_root(count)
    from metadata import seed
    from web import size
    from web_scenario import check_isolation

    check_isolation()
    with subprocess.Popen([sys.executable, "-c", "from devices import serve; serve('127.0.0.1', 0)"],
                          stdout=subprocess.PIPE, text=True) as child:
        try:
            if not select.select([child.stdout], [], [], 30)[0]:
                raise TimeoutError("Device service startup timed out")
            port = int(child.stdout.readline().split()[-1])
            info = dict(databaseBaseBytes=size())
            start = perf_counter()
            seed(count)
            annotate()
            vectors(count)
            info.update(seedSeconds=perf_counter() - start, databaseBytes=size())
            invitation = subprocess.check_output([sys.executable, "devices.py", "invite", "mac"], text=True)
            yield port, invitation, info
        finally:
            child.terminate()


def loopback(client, port):
    """Count encrypted device bytes without terminating the native TLS session."""
    up = down = 0
    with socket.create_connection(("127.0.0.1", port), timeout=12) as server:
        deadline = perf_counter() + 15
        while True:
            ready = select.select([client, server], [], [], max(0, deadline - perf_counter()))[0]
            if not ready:
                raise TimeoutError("Device response timeout")
            for source in ready:
                try:
                    data = source.recv(65536)
                    if not data:
                        return up, down
                    if source is client:
                        up += len(data)
                        server.sendall(data)
                    else:
                        down += len(data)
                        client.sendall(data)
                except (ConnectionResetError, BrokenPipeError):
                    # NWConnection cancels as soon as the JSON line is complete.
                    # The native caller validates the response before advancing.
                    return up, down


def transfer(child, listener, invitation, port, exchange, count):
    deadline = perf_counter() + 120 + count / 250
    child.stdin.write(invitation.strip() + "\n")
    child.stdin.flush()
    tls = {}
    for phase, following in zip(("pair", "inventory", "ratings", "people", "vectors"),
                                ("inventory", "ratings", "people", "vectors", "disconnect")):
        calls = up = down = 0
        while True:
            ready = select.select([child.stdout, listener], [], [], max(0, min(90, deadline - perf_counter())))[0]
            if not ready or perf_counter() > deadline:
                raise TimeoutError("First sync exceeded time budget at " + phase)
            if child.stdout in ready:
                if child.stdout.readline().strip() != following or not calls or not up or not down:
                    raise RuntimeError("Incomplete native sync at " + phase)
                tls[phase] = dict(calls=calls, up=up, down=down)
                break
            with listener.accept()[0] as client:
                client.settimeout(12)
                sent, received = exchange(client, port)
                up += sent
                down += received
                calls += 1
        if following != "disconnect":
            child.stdin.write("continue\n")
            child.stdin.flush()
    return tls


def native(binary, count, connection, exchange=loopback):
    if count not in TIERS or shutil.disk_usage("/tmp").free < 2**30 + count * 16000:
        raise SystemExit("Check tier and temporary disk space")
    with tempfile.TemporaryDirectory(prefix="luma90.", dir="/tmp") as home:
        command = [binary, home, str(count)]
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home)
        child = None
        try:
            with connection as (port, invitation, info), socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                listener.listen(1)
                child = subprocess.Popen([*command, str(listener.getsockname()[1])], text=True,
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
                tls = transfer(child, listener, invitation, port, exchange, count)
            # Both the test service and the counting socket must be gone before search.
            output, _ = child.communicate("continue\n", timeout=180)
            if child.returncode != 0:
                raise SystemExit("Disconnected search failed")
            first = json.loads(output)
        finally:
            if child is not None:
                if child.poll() is None:
                    child.kill()
                child.wait()
                child.stdin.close()
                child.stdout.close()
        start = perf_counter()
        restart = json.loads(subprocess.check_output([*command, "restart"], env=env, timeout=180))
        restart["processSeconds"] = perf_counter() - start
        for result in (first, restart):
            if (result["copies"] != count * 11 // 10 or result["stars"] != count // 5
                    or result["people"] != count // 10 or result["vectors"] != count):
                raise SystemExit("Wrong offline library")
        mirror, = (p for p in Path(home).glob("*.sqlite") if p.name != "ratings.sqlite")
        return dict(identities=count, copies=first["copies"], first=first, restart=restart, tls=tls,
                    tlsBytes=sum(row["up"] + row["down"] for row in tls.values()), mirrorBytes=mirror.stat().st_size,
                    sqliteBytes=(Path(home) / "ratings.sqlite").stat().st_size, **info)


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in map(str, TIERS):
        raise SystemExit(USAGE)
    n = int(sys.argv[1])
    print(json.dumps(native(isolated_root(n) / "first", n, service(n)), sort_keys=True))
