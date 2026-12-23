"""Opt-in, offline metadata and preview cache capacity measurement on macOS."""
import base64
import ctypes
from contextlib import contextmanager
import hashlib
import io
import json
import math
import os
from pathlib import Path
import pwd
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid


def require(ok):
    if not ok:
        raise ValueError("Cache benchmark check failed")


@contextmanager
def measured(report, key):
    start, cpu = time.perf_counter(), time.process_time()
    yield
    report[key] = dict(seconds=time.perf_counter() - start, cpuSeconds=time.process_time() - cpu,
                       peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


def synthetic_inputs(source):
    from PIL import Image

    folder = source / "mac"
    folder.mkdir(parents=True)
    rows = []
    image = Image.linear_gradient("L").resize((3200, 1600)).convert("RGB")
    for index in range(20):
        exif = Image.Exif()
        exif[272] = f"Synthetic camera {index}"
        path = folder / f"{index}.jpg"
        image.save(path, exif=exif)
        rows.append(dict(path=f"mac/{path.name}", authorization="synthetic-v1", group=path.stem,
                         sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
    (source / "manifest.json").write_text(json.dumps(rows))
    verification = dict(verifiedSHA256=20, unique=dict(path=20, group=20, sha256=20))
    (source / "verification.json").write_text(json.dumps(verification))


def renders(gallery, revisions, kind):
    from PIL import Image

    report, digests = {}, {}
    edge = 0
    for phase in ("cold", "hot"):
        timings, total = [], 0
        with measured(report, phase):
            for revision in revisions:
                start = time.perf_counter()
                data = gallery.render(revision, kind)
                timings.append(1000 * (time.perf_counter() - start))
                total += len(data)
                require(total < 4 << 30)
                require(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss < 2 << 30)
                digest = hashlib.sha256(data).digest()
                if phase == "cold":
                    with Image.open(io.BytesIO(data), formats=("JPEG",)) as image:
                        edge = max(edge, *image.size)
                        require(edge <= gallery.SIZES[kind])
                    digests[revision] = digest
                else:
                    require(digest == digests[revision])
        report[phase]["p95Ms"] = sorted(timings)[math.ceil(.95 * len(timings)) - 1]
        files = {p: p.stat() for p in gallery.CACHE.glob(f"v1-{kind}-*.jpg")}
        require(len(files) == len(revisions) and sum(s.st_size for s in files.values()) == total)
        stamps = {p: (s.st_ino, s.st_mtime_ns, s.st_size) for p, s in files.items()}
        if phase == "cold":
            published = stamps
        else:
            require(published == stamps)
    return dict(report, files=len(files), longEdge=edge, bytes=total,
                allocatedBytes=sum(s.st_blocks * 512 for s in files.values()))


def worker(synthetic):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "deploy"))
    import gallery
    import ingest
    import psycopg
    from cache_sample import verified_copies
    from PIL import Image

    source = Path(os.environ["SAMPLE"])
    if synthetic:
        synthetic_inputs(source)
    with verified_copies(source, gallery.ROOT, synthetic=synthetic) as hashes:
        expected = {}
        for name, digest in hashes.items():
            path = gallery.ROOT / name
            with Image.open(path, formats=("JPEG",)) as image:
                require(image.width * image.height <= 80_000_000)
            expected[name] = base64.b64encode(bytes.fromhex(digest)).decode()
        report = measure(gallery, ingest, psycopg, expected)
    report.update(synthetic=synthetic, verifiedBeforeAndAfter=len(expected))
    print(json.dumps(report, allow_nan=False))


def dump_size():
    with tempfile.TemporaryFile() as dump:
        subprocess.run(["pg_dump", "-Fc", "--no-owner", "--no-acl"], stdout=dump, check=True)
        # Custom-format pg_dump seeks back to fill its table of contents.
        return os.fstat(dump.fileno()).st_size


def measure(gallery, ingest, psycopg, expected):
    from server import database

    with psycopg.connect(user="postgres", dbname="postgres", autocommit=True) as db:
        require(db.execute("SHOW listen_addresses").fetchone() == ("",))
        db.execute("CREATE ROLE luma LOGIN")
        db.execute("CREATE DATABASE luma")
    with psycopg.connect(user="postgres", dbname="luma") as db:
        db.execute("GRANT CREATE ON SCHEMA public TO luma")

    report = dict(inputBytes=sum(p.stat().st_size for p in gallery.ROOT.iterdir()))
    size = "SELECT pg_database_size(current_database())"
    with database() as db:
        ingest.install(db)
        report["emptyBytes"] = db.execute(size).fetchone()[0]
    report["emptyDumpBytes"] = dump_size()
    for phase in ("coldScan", "incrementalScan", "fullScan"):
        with measured(report, phase):
            if phase == "coldScan":
                require(ingest.scan(gallery.ROOT, settle=0))
            require(ingest.scan(gallery.ROOT, settle=0, full=phase == "fullScan"))
        with database() as db:
            page = ingest.page(db, limit=len(expected) + 1)
            report["databaseBytes"] = db.execute(size).fetchone()[0]
            report[phase]["databaseBytes"] = report["databaseBytes"]
        groups = page["groups"]
        files = [f for g in groups for f in g["files"]]
        require(page["online"] and page["count"] == len(groups) == len(files) == len(expected))
        require({f["path"]: f["sha256"] for f in files} == expected)
        if phase == "coldScan":
            revisions = [g["revision"] for g in groups]
        else:
            require(revisions == [g["revision"] for g in groups])
    report.update(groups=len(groups), copies=len(files))
    for kind in ("thumb", "preview"):
        report[kind] = renders(gallery, revisions, kind)
    with measured(report, "dump"):
        report["dumpBytes"] = dump_size()
        require(report["dumpBytes"] > report["emptyDumpBytes"] > 0)
    # Read the public Mac inventory after measuring storage, without retaining its cursors.
    with database() as db:
        device, cursor, captures = uuid.uuid4(), None, {}
        while True:
            page = ingest.sync(db, device, {"cursor": cursor})
            captures.update((g["revision"], bool(g["capture"])) for g in page["groups"])
            if page["complete"]:
                break
            cursor = page["cursor"]
        require(set(captures) == set(revisions))
        report["withCapture"] = sum(captures.values())
        db.rollback()
    return report


def run(root, synthetic):
    source = root / "sample" if synthetic else Path(pwd.getpwuid(os.getuid()).pw_dir) / (
        "Library/Application Support/LumaAcceptance")
    require(shutil.disk_usage(root).free >= 16 << 30)
    bindir = Path(shutil.which("postgres")).resolve().parent
    env = dict(SAMPLE=str(source), PATH=f"{bindir}:/usr/bin:/bin", HOME=str(root), CFFIXED_USER_HOME=str(root),
               TMPDIR=str(root), PGHOST=str(root), PGUSER="luma", PGDATABASE="luma",
               WEB_PREVIEWS=str(root / "cache"), WEB_ORIGINALS=str(root / "copies"),
               OMP_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1", VECLIB_MAXIMUM_THREADS="1")
    (root / "cache").mkdir()
    (root / "copies").mkdir()
    release = Path(__file__).resolve().parent
    trusted = [release, release.parents[1] / "deploy", bindir.parent, sys.prefix, sys.base_prefix]
    ancestors = " ".join(f"(literal {json.dumps(str(p))})" for p in [source, *source.parents])
    readers = " ".join(f"(subpath {json.dumps(str(p))})" for p in trusted)
    profile = f"""(version 1)
        (allow default)
        (deny network* (with no-log))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes") (with no-log))
        (allow file-read-data {readers} {ancestors}
            (literal {json.dumps(str(source / 'manifest.json'))})
            (literal {json.dumps(str(source / 'verification.json'))})
            (subpath {json.dumps(str(source / 'mac'))}))
        (allow network* (local unix-socket (subpath "{root}"))
                        (remote unix-socket (subpath "{root}")))
        (deny file-write* (with no-log))
        (allow file-write* (subpath "{root}") (literal "/dev/null"))
    """
    sandbox = ["/usr/bin/sandbox-exec", "-p", profile]
    options = dict(cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL)
    subprocess.run([*sandbox, "initdb", "-D", "db", "-U", "postgres", "-A", "trust",
                    "--locale=C", "-E", "UTF8"], **options, check=True)
    server = subprocess.Popen([*sandbox, "postgres", "-D", "db", "-k", str(root), "-h", "",
                               "-c", "shared_buffers=32MB", "-c", "max_parallel_workers=0",
                               "-c", "autovacuum=off", "-c", "temp_file_limit=128MB",
                               "-c", "max_wal_size=128MB"], **options)
    try:
        for _ in range(100):
            require(server.poll() is None)
            if (root / ".s.PGSQL.5432").is_socket() and not subprocess.run(
                    [*sandbox, "pg_isready", "-q", "-U", "postgres", "-d", "postgres"], **options).returncode:
                break
            time.sleep(.1)
        else:
            raise RuntimeError("Database startup failed")
        command = 'import sys; sys.path.insert(0, sys.argv[1]); import cache; cache.worker(sys.argv[2] == "synthetic")'
        options["stdout"] = subprocess.PIPE
        result = subprocess.run([*sandbox, sys.executable, "-IB", "-c", command,
                                 str(release), "synthetic" if synthetic else "owner"], **options,
                                text=True, timeout=1800, check=True)
        return json.loads(result.stdout)
    finally:
        server.send_signal(signal.SIGINT)
        server.wait(timeout=30)


def interrupt(signum, frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    if sys.argv[1:] not in (["--synthetic"], ["--owner-local-only"]):
        print("usage: cache.py --synthetic | --owner-local-only", file=sys.stderr)
        sys.exit(2)
    if sys.platform != "darwin":
        sys.exit("Benchmark unavailable")
    try:
        signal.signal(signal.SIGTERM, interrupt)
        signal.signal(signal.SIGHUP, interrupt)
        os.umask(0o077)
        os.nice(18)
        # macOS IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE.
        require(ctypes.CDLL(None).setiopolicy_np(0, 0, 3) == 0)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        with tempfile.TemporaryDirectory(prefix="luma90-", dir="/private/tmp") as directory:
            report = run(Path(directory), sys.argv[1] == "--synthetic")
    except (Exception, KeyboardInterrupt):
        sys.exit("Benchmark failed. Check the local dependencies, sandbox and sample.")
    print(json.dumps(report))
